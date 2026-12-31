import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import IOKit.pwr_mgt
import LocalAuthentication
import Security

/// 锁屏自动解锁派活（Codex Computer Use 风格）：
/// - 通过已安装的 Authorization 插件参与 system.login.screensaver 解锁流程
/// - 只在 Helper 有活跃派活任务时短时解锁
/// - 解锁后立即用全屏遮罩盖住所有显示器，并监听本地键鼠输入
/// - 检测到本地输入、任务结束或关闭功能时立即重新锁屏
final class LockedUseManager: @unchecked Sendable {
    static let pluginPath = "/Library/Security/SecurityAgentPlugins/GeminiHelperAuthorizationPlugin.bundle"
    static let authRightName = "com.geminihelper.lockeduse.AuthorizationPlugin.remote"
    static let socketDir = "/tmp/com.geminihelper.lockeduse"
    static let socketPath = "/tmp/com.geminihelper.lockeduse/authorize.sock"
    static let enabledDefaultsKey = "lockedUseEnabled"

    private let stateDir: URL
    private let stateLock = NSLock()
    private let unlockQueue = DispatchQueue(label: "com.geminihelper.lockeduse.unlock")
    private let socketQueue = DispatchQueue(label: "com.geminihelper.lockeduse.socket")
    private let timerQueue = DispatchQueue(label: "com.geminihelper.lockeduse.timer")

    private var enabled: Bool
    private var serverFD: Int32 = -1
    private var serverSource: DispatchSourceRead?
    private var timer: DispatchSourceTimer?

    private var attemptExpiry: TimeInterval = 0
    private var lastAttemptAt: TimeInterval = 0
    private var autoUnlocked = false
    private var suppressedUntilManualUnlock = false
    private var overlayWindows: [NSWindow] = []
    private var inputMonitorTokens: [Any] = []
    private var powerAssertionID: IOPMAssertionID = 0
    private var lastUnlockAt: TimeInterval = 0
    private var didRequestScreenRecording = false
    private var lastFullAccessibility: Bool?
    private var lastPluginAllowAt: TimeInterval = 0
    private var autoUnlockBlockedUntil: TimeInterval = 0
    private var failedAttemptTimestamps: [TimeInterval] = []
    private var reportedBiometricLockout = false

    /// 返回当前是否存在运行中的派活任务（由 DockOrchestrator 注入）。
    var hasRunningTasks: (() -> Bool)?
    /// 完全辅助功能权限状态变化回调（主线程派发）。
    var onAccessibilityStateChanged: ((Bool) -> Void)?
    /// 重新锁定后发现 Touch ID 进入 passcode lockout 时回调（主线程派发）。
    var onBiometricLockoutDetected: (() -> Void)?

    init(stateDir: URL = PrivateStorage.defaultStateDir) {
        self.stateDir = stateDir
        self.enabled = UserDefaults.standard.bool(forKey: Self.enabledDefaultsKey)
        startSocketServer()
        startTimer()
    }

    // MARK: - Public State

    var isEnabled: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return enabled
    }

    var isPluginInstalled: Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: Self.pluginPath) else { return false }
        guard let bundled = Bundle.main.resourceURL?.appendingPathComponent("GeminiHelperAuthorizationPlugin.bundle") else {
            return true
        }
        let installedPlist = URL(fileURLWithPath: Self.pluginPath).appendingPathComponent("Contents/Info.plist")
        let bundledPlist = bundled.appendingPathComponent("Contents/Info.plist")
        let installedVer = (NSDictionary(contentsOf: installedPlist)?["CFBundleVersion"] as? String) ?? ""
        let bundledVer = (NSDictionary(contentsOf: bundledPlist)?["CFBundleVersion"] as? String) ?? ""
        if !bundledVer.isEmpty && installedVer != bundledVer { return false }
        return true
    }

    var isAuthorizationRightInstalled: Bool {
        var right: CFDictionary?
        return AuthorizationRightGet(Self.authRightName, &right) == errAuthorizationSuccess
    }

    /// 插件与授权规则均已安装。
    var isInstalled: Bool {
        isPluginInstalled && isAuthorizationRightInstalled
    }

    /// 是否拥有完整辅助功能权限（macOS 27.3+ 需要「控制整台 Mac 和所有 App」，
    /// 仅按目标/Ask First 的有限授权在锁屏时会失效）。
    var hasFullAccessibility: Bool {
        if #available(macOS 27.3, *) {
            let options: CFDictionary = [
                kAXTrustedCheckOptionTargetBundleIdentifier: kAXTrustedCheckTargetAllApplications,
            ] as CFDictionary
            return AXIsProcessTrustedWithOptions(options)
        } else {
            return AXIsProcessTrusted()
        }
    }

    /// 打开系统设置中对应的权限页面（新版与旧版入口不同）。
    func openAccessibilitySettings() {
        guard let url = Self.accessibilitySettingsURL() else { return }
        DispatchQueue.main.async {
            NSWorkspace.shared.open(url)
        }
    }

    /// 向系统发出「控制所有 App」的完整辅助功能授权请求（新版系统会弹出对应提示/登记请求）。
    func requestFullAccessibilityPrompt() {
        let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue()
        if #available(macOS 27.3, *) {
            let options: CFDictionary = [
                promptKey: kCFBooleanTrue as Any,
                kAXTrustedCheckOptionTargetBundleIdentifier: kAXTrustedCheckTargetAllApplications,
            ] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
        } else {
            let options: CFDictionary = [
                promptKey: kCFBooleanTrue as Any,
            ] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
        }
    }

    static func accessibilitySettingsURL() -> URL? {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let isNewSystemSettings = version.majorVersion > 27
            || (version.majorVersion == 27 && version.minorVersion >= 3)
        let string = isNewSystemSettings
            ? "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility"
            : "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        return URL(string: string)
    }

    func setEnabled(_ on: Bool) {
        stateLock.lock()
        let changed = enabled != on
        enabled = on
        stateLock.unlock()
        UserDefaults.standard.set(on, forKey: Self.enabledDefaultsKey)
        if changed {
            log("锁屏派活已\(on ? "开启" : "关闭")")
        }
        if !on {
            unlockQueue.async { [weak self] in
                guard let self else { return }
                self.stateLock.lock()
                let auto = self.autoUnlocked
                self.stateLock.unlock()
                if auto {
                    self.relockAndTeardown(reason: "关闭功能")
                }
            }
        }
    }

    static func isScreenLocked() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        if let b = session["CGSSessionScreenIsLocked"] as? Bool { return b }
        if let n = session["CGSSessionScreenIsLocked"] as? NSNumber { return n.boolValue }
        return false
    }

    // MARK: - In-App Privileged Install / Uninstall

    enum PrivilegedScriptResult: Sendable {
        case success(String)
        case cancelled
        case failed(String)
    }

    /// 在 App 内通过系统授权框（优先触控 ID，失败回退密码）安装授权插件并开启锁屏派活。
    func installPluginWithAuthorization() -> PrivilegedScriptResult {
        let result = runPrivilegedScript(named: "install.sh")
        if case .success = result {
            stateLock.lock()
            enabled = true
            stateLock.unlock()
            UserDefaults.standard.set(true, forKey: Self.enabledDefaultsKey)
            log("锁屏授权插件已通过 App 安装并开启锁屏派活")
        }
        return result
    }

    func uninstallPluginWithAuthorization() -> PrivilegedScriptResult {
        let result = runPrivilegedScript(named: "uninstall.sh")
        if case .success = result {
            stateLock.lock()
            enabled = false
            stateLock.unlock()
            UserDefaults.standard.set(false, forKey: Self.enabledDefaultsKey)
            unlockQueue.async { [weak self] in
                guard let self else { return }
                self.stateLock.lock()
                let auto = self.autoUnlocked
                self.stateLock.unlock()
                if auto {
                    self.relockAndTeardown(reason: "卸载授权插件")
                }
            }
            log("锁屏授权插件已通过 App 卸载")
        }
        return result
    }

    private func runPrivilegedScript(named name: String) -> PrivilegedScriptResult {
        guard let resources = Bundle.main.resourceURL else {
            return .failed("找不到应用资源目录")
        }
        let scriptURL = resources.appendingPathComponent("LockedUse/\(name)")
        guard FileManager.default.fileExists(atPath: scriptURL.path) else {
            return .failed("找不到脚本：\(scriptURL.path)")
        }
        log("尝试 Touch ID 管理员授权：\(name)")
        if let touchResult = runWithTouchIDSudo(scriptURL: scriptURL) {
            log("Touch ID 授权成功：\(name)")
            return touchResult
        }
        log("Touch ID 授权未完成，回退管理员密码授权：\(name)")
        let passwordResult = runWithPasswordAuthorization(scriptURL: scriptURL)
        switch passwordResult {
        case .success:
            log("管理员密码授权成功：\(name)")
        case .cancelled:
            log("管理员密码授权已取消：\(name)")
        case .failed(let msg):
            log("管理员密码授权失败：\(name) \(msg.prefix(300))")
        }
        return passwordResult
    }

    /// 通过 pty + sudo 触发 pam_tid 的 Touch ID 弹窗（与 Codex Provider Switch 相同）。
    /// 未启用 Touch ID / 取消 / 失败时返回 nil，由调用方回退管理员密码授权。
    private func runWithTouchIDSudo(scriptURL: URL) -> PrivilegedScriptResult? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/script")
        proc.arguments = [
            "-q", "/dev/null",
            "/usr/bin/sudo", "-k", "-S", "-p", "",
            "--", "/bin/bash", scriptURL.path,
        ]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        proc.standardInput = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        let output = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard proc.terminationStatus == 0 else {
            if !output.isEmpty {
                log("Touch ID sudo 输出：\(output.prefix(200))")
            }
            return nil
        }
        return .success(output)
    }

    private func runWithPasswordAuthorization(scriptURL: URL) -> PrivilegedScriptResult {
        let escaped = scriptURL.path
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let appleScript = "do shell script \"/bin/bash \" & quoted form of \"\(escaped)\" with administrator privileges"
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", appleScript]
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        do {
            try proc.run()
        } catch {
            return .failed("无法启动系统授权流程：\(error.localizedDescription)")
        }
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        let out = String(data: outData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let err = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if proc.terminationStatus == 0 {
            return .success(out)
        }
        let combined = [out, err].filter { !$0.isEmpty }.joined(separator: "\n")
        let lower = combined.lowercased()
        if lower.contains("user canceled") || lower.contains("user cancelled") || lower.contains("-128") || combined.contains("用户已取消") {
            return .cancelled
        }
        return .failed(combined.isEmpty ? "授权操作失败（退出码 \(proc.terminationStatus)）" : combined)
    }

    // MARK: - Unlock Entry Point

    /// 确保屏幕处于可操作状态。未锁屏直接返回 true；锁屏且已开启功能时尝试自动解锁。
    @discardableResult
    func ensureUnlockedIfNeeded() -> Bool {
        if !Self.isScreenLocked() {
            stateLock.lock()
            let auto = autoUnlocked
            stateLock.unlock()
            if auto {
                ensureOverlayAndMonitor()
            }
            return true
        }
        guard isEnabled else { return false }
        guard isInstalled else {
            log("检测到锁屏，但授权插件/规则未安装，跳过自动解锁")
            return false
        }
        return unlockQueue.sync {
            if !Self.isScreenLocked() { return true }
            stateLock.lock()
            let suppressed = suppressedUntilManualUnlock
            let lastAttempt = lastAttemptAt
            let blockedUntil = autoUnlockBlockedUntil
            stateLock.unlock()
            if suppressed {
                log("自动解锁已因本地输入暂停，等待手动解锁")
                return false
            }
            let now = Date().timeIntervalSince1970
            if now < blockedUntil {
                log("自动解锁处于冷却期（剩余 \(Int(blockedUntil - now)) 秒），跳过")
                return false
            }
            stateLock.lock()
            failedAttemptTimestamps = failedAttemptTimestamps.filter { now - $0 < 300 }
            let recentFailures = failedAttemptTimestamps.count
            stateLock.unlock()
            if recentFailures >= 2 {
                log("5 分钟内自动解锁失败次数已达上限，跳过")
                return false
            }
            if now - lastAttempt < 3.0 {
                return false
            }
            let attempt = performUnlockAttempt()
            if attempt.unlocked {
                if !attempt.authorizedByPlugin {
                    stateLock.lock()
                    attemptExpiry = 0
                    autoUnlockBlockedUntil = max(autoUnlockBlockedUntil, Date().timeIntervalSince1970 + 30.0)
                    stateLock.unlock()
                    log("屏幕已解锁（非授权插件触发，可能为手动解锁），不启用遮罩，30 秒内不再自动解锁")
                    return true
                }
                stateLock.lock()
                autoUnlocked = true
                lastUnlockAt = Date().timeIntervalSince1970
                attemptExpiry = 0
                suppressedUntilManualUnlock = false
                failedAttemptTimestamps.removeAll()
                stateLock.unlock()
                ensureOverlayAndMonitor()
                holdPowerAssertion()
                log("自动解锁成功，已启用全屏遮罩和本地输入监控")
                return true
            } else {
                stateLock.lock()
                attemptExpiry = 0
                autoUnlockBlockedUntil = max(autoUnlockBlockedUntil, Date().timeIntervalSince1970 + 15.0)
                failedAttemptTimestamps.append(Date().timeIntervalSince1970)
                stateLock.unlock()
                log("自动解锁失败（15 秒内不再重试）")
                return false
            }
        }
    }

    private func performUnlockAttempt() -> (unlocked: Bool, authorizedByPlugin: Bool) {
        let attemptStart = Date().timeIntervalSince1970
        stateLock.lock()
        lastAttemptAt = attemptStart
        attemptExpiry = attemptStart + 12.0
        lastPluginAllowAt = 0
        stateLock.unlock()

        log("检测到锁屏，开始自动解锁尝试")
        let summary = LockScreenUnlockTrigger.trigger()
        log("解锁触发结果：\(summary)")

        let deadline = Date().addingTimeInterval(8.0)
        while Date() < deadline {
            if !Self.isScreenLocked() { break }
            Thread.sleep(forTimeInterval: 0.12)
        }
        let unlocked = !Self.isScreenLocked()
        stateLock.lock()
        let allowed = lastPluginAllowAt >= attemptStart
        stateLock.unlock()
        return (unlocked, allowed)
    }

    // MARK: - Authorization Plugin Socket Server

    private func startSocketServer() {
        signal(SIGPIPE, SIG_IGN)
        socketQueue.async { [weak self] in
            guard let self else { return }
            try? FileManager.default.createDirectory(
                atPath: Self.socketDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o755]
            )
            // SecurityAgent/授权插件可能以 _securityagent 用户运行，需要能遍历目录并连接 socket
            chmod(Self.socketDir, 0o755)
            unlink(Self.socketPath)
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else {
                self.log("创建授权 socket 失败 errno=\(errno)")
                return
            }
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let pathBytes = Array(Self.socketPath.utf8)
            let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
            guard pathBytes.count < maxLen else {
                self.log("授权 socket 路径过长")
                close(fd)
                return
            }
            withUnsafeMutableBytes(of: &addr.sun_path) { raw in
                for (i, b) in pathBytes.enumerated() { raw[i] = b }
                raw[pathBytes.count] = 0
            }
            let bindRes = withUnsafePointer(to: &addr) { ptr -> Int32 in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    bind(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard bindRes == 0 else {
                self.log("绑定授权 socket 失败 errno=\(errno)")
                close(fd)
                return
            }
            chmod(Self.socketPath, 0o666)
            guard listen(fd, 8) == 0 else {
                self.log("监听授权 socket 失败 errno=\(errno)")
                close(fd)
                return
            }
            let flags = fcntl(fd, F_GETFL, 0)
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
            let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: self.socketQueue)
            src.setEventHandler { [weak self] in
                self?.acceptConnections(on: fd)
            }
            src.resume()
            self.serverFD = fd
            self.serverSource = src
            self.log("授权 socket 服务已启动")
        }
    }

    private func acceptConnections(on listenFD: Int32) {
        while true {
            var clientAddr = sockaddr_un()
            var len = socklen_t(MemoryLayout<sockaddr_un>.size)
            let cfd = withUnsafeMutablePointer(to: &clientAddr) { ptr -> Int32 in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    accept(listenFD, sa, &len)
                }
            }
            if cfd < 0 { break }
            _ = fcntl(cfd, F_SETFD, FD_CLOEXEC)
            handleClient(cfd)
        }
    }

    private func handleClient(_ fd: Int32) {
        // accept() 会继承监听 socket 的 O_NONBLOCK（BSD 语义），这里恢复阻塞，
        // 否则插件做对端签名校验期间 recv 会立刻返回 EAGAIN 导致误判 DENY。
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK)
        }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 4, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        let startedAt = Date().timeIntervalSince1970
        var buf = [UInt8](repeating: 0, count: 64)
        var recvErrno: Int32 = 0
        let n: Int = buf.withUnsafeMutableBytes { raw in
            let r = recv(fd, raw.baseAddress, raw.count - 1, 0)
            recvErrno = r < 0 ? errno : 0
            return r
        }
        let elapsedMs = Int((Date().timeIntervalSince1970 - startedAt) * 1000)
        let request = n > 0 ? String(decoding: buf[0..<n], as: UTF8.self) : ""
        let contains = request.contains("AUTHORIZE")
        let allow = contains && shouldAllowPluginRequest()
        if n > 0 {
            let response = allow ? "ALLOW\n" : "DENY\n"
            _ = response.withCString { ptr in
                send(fd, ptr, strlen(ptr), 0)
            }
        }
        close(fd)
        stateLock.lock()
        let en = enabled
        let sup = suppressedUntilManualUnlock
        let remaining = attemptExpiry - Date().timeIntervalSince1970
        stateLock.unlock()
        log("授权插件请求：\(allow ? "ALLOW" : "DENY") n=\(n) errno=\(recvErrno) elapsedMs=\(elapsedMs) req=\(request.trimmingCharacters(in: .newlines)) enabled=\(en) suppressed=\(sup) remaining=\(String(format: "%.1f", remaining))")
    }

    private func shouldAllowPluginRequest() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard enabled, !suppressedUntilManualUnlock else { return false }
        let now = Date().timeIntervalSince1970
        guard attemptExpiry >= now else { return false }
        lastPluginAllowAt = now
        return true
    }

    // MARK: - Overlay, Input Monitor & Power Assertion

    private func ensureOverlayAndMonitor() {
        onMainSync { [weak self] in
            guard let self else { return }
            if self.overlayWindows.isEmpty {
                self.showOverlayWindowsOnMain()
            }
            if self.inputMonitorTokens.isEmpty {
                self.startInputMonitorOnMain()
            }
        }
    }

    private func showOverlayWindowsOnMain() {
        for screen in NSScreen.screens {
            let win = LockedUseOverlayWindow(
                contentRect: screen.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false,
                screen: screen
            )
            win.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
            win.backgroundColor = .black
            win.isOpaque = true
            win.hasShadow = false
            win.ignoresMouseEvents = true
            win.isReleasedWhenClosed = false
            win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            win.contentView = LockedUseOverlayView(frame: NSRect(origin: .zero, size: screen.frame.size))
            win.orderFrontRegardless()
            overlayWindows.append(win)
        }
    }

    private func startInputMonitorOnMain() {
        let mask: NSEvent.EventTypeMask = [
            .keyDown, .flagsChanged,
            .leftMouseDown, .rightMouseDown, .otherMouseDown,
            .scrollWheel, .mouseMoved, .leftMouseDragged, .rightMouseDragged,
        ]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] event in
            self?.physicalInputDetected(event)
        }) {
            inputMonitorTokens.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] event in
            self?.physicalInputDetected(event)
            return event
        }) {
            inputMonitorTokens.append(local)
        }
    }

    private func physicalInputDetected(_ event: NSEvent) {
        let now = Date().timeIntervalSince1970
        stateLock.lock()
        let active = autoUnlocked && !suppressedUntilManualUnlock
        if active {
            suppressedUntilManualUnlock = true
            autoUnlockBlockedUntil = max(autoUnlockBlockedUntil, now + 60.0)
        }
        stateLock.unlock()
        guard active else { return }
        log("检测到本地输入(type=\(event.type.rawValue))，立即重新锁定并暂停自动解锁（冷却 60 秒）")
        unlockQueue.async { [weak self] in
            self?.relockAndTeardown(reason: "本地输入")
        }
    }

    private func holdPowerAssertion() {
        stateLock.lock()
        let already = powerAssertionID != 0
        stateLock.unlock()
        if already { return }
        var id: IOPMAssertionID = 0
        let reason = "Gemini Helper locked-use automation" as CFString
        let res = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason,
            &id
        )
        if res == kIOReturnSuccess {
            stateLock.lock()
            powerAssertionID = id
            stateLock.unlock()
        }
    }

    private func releasePowerAssertion() {
        stateLock.lock()
        let id = powerAssertionID
        powerAssertionID = 0
        stateLock.unlock()
        if id != 0 {
            IOPMAssertionRelease(id)
        }
    }

    private func teardownOverlayAndMonitor() {
        onMainSync { [weak self] in
            guard let self else { return }
            for win in self.overlayWindows {
                win.orderOut(nil)
                win.close()
            }
            self.overlayWindows.removeAll()
            for token in self.inputMonitorTokens {
                NSEvent.removeMonitor(token)
            }
            self.inputMonitorTokens.removeAll()
        }
        releasePowerAssertion()
    }

    private func relockAndTeardown(reason: String) {
        teardownOverlayAndMonitor()
        stateLock.lock()
        let wasAuto = autoUnlocked
        autoUnlocked = false
        attemptExpiry = 0
        stateLock.unlock()
        if wasAuto {
            onMainSync {
                Self.lockScreen()
            }
            log("已重新锁定（\(reason)）")
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.8) { [weak self] in
                self?.checkBiometricLockoutAfterRelock()
            }
        }
    }

    /// 自动解锁绕过真实凭据后 keybag 仍为锁定状态；若此后触发了 Touch ID 匹配事件，
    /// biometrickitd 可能将指纹置为 passcode lockout（需输入一次密码恢复）。这里只做检测和提示。
    private func checkBiometricLockoutAfterRelock() {
        let context = LAContext()
        var error: NSError?
        let canUse = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)
        guard !canUse, let err = error,
              err.domain == LAError.errorDomain,
              err.code == LAError.Code.biometryLockout.rawValue else { return }
        log("检测到 Touch ID 进入 passcode lockout（需输入一次密码解锁恢复）")
        stateLock.lock()
        let shouldReport = !reportedBiometricLockout
        reportedBiometricLockout = true
        stateLock.unlock()
        guard shouldReport else { return }
        DispatchQueue.main.async { [weak self] in
            self?.onBiometricLockoutDetected?()
        }
    }

    // MARK: - Periodic State Check

    private func startTimer() {
        let t = DispatchSource.makeTimerSource(queue: timerQueue)
        t.schedule(deadline: .now() + 1.0, repeating: 1.0)
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    private func tick() {
        let locked = Self.isScreenLocked()
        stateLock.lock()
        let auto = autoUnlocked
        let suppressed = suppressedUntilManualUnlock
        let lastUnlock = lastUnlockAt
        stateLock.unlock()

        let fullAccess = hasFullAccessibility
        if fullAccess != lastFullAccessibility {
            lastFullAccessibility = fullAccess
            let callback = onAccessibilityStateChanged
            DispatchQueue.main.async {
                callback?(fullAccess)
            }
        }

        if suppressed && !locked {
            stateLock.lock()
            suppressedUntilManualUnlock = false
            reportedBiometricLockout = false
            autoUnlockBlockedUntil = max(autoUnlockBlockedUntil, Date().timeIntervalSince1970 + 60.0)
            stateLock.unlock()
            log("检测到手动解锁，恢复自动解锁能力（冷却 60 秒）")
        }
        if !locked && enabled && !didRequestScreenRecording && !CGPreflightScreenCaptureAccess() {
            didRequestScreenRecording = true
            DispatchQueue.main.async {
                _ = CGRequestScreenCaptureAccess()
            }
            log("已请求屏幕录制权限（锁屏 AX 需要）")
        }
        if auto && locked {
            teardownOverlayAndMonitor()
            stateLock.lock()
            autoUnlocked = false
            stateLock.unlock()
            log("屏幕已锁定，结束自动解锁会话")
            return
        }
        if auto && !locked {
            let running = hasRunningTasks?() ?? false
            let now = Date().timeIntervalSince1970
            if !running && now - lastUnlock > 2.0 {
                relockAndTeardown(reason: "任务结束")
            }
        }
    }

    // MARK: - Lifecycle

    func shutdown() {
        stateLock.lock()
        let auto = autoUnlocked
        autoUnlocked = false
        stateLock.unlock()
        if auto {
            teardownOverlayAndMonitor()
            onMainSync { Self.lockScreen() }
        }
    }

    // MARK: - Helpers

    private func onMainSync(_ block: @escaping () -> Void) {
        if Thread.isMainThread {
            block()
        } else {
            DispatchQueue.main.sync(execute: block)
        }
    }

    private func log(_ message: String) {
        PrivateStorage.logMCP(component: "locked", message: message, stateDir: stateDir)
    }

    private static func lockScreen() {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/A/login", RTLD_LAZY),
              let sym = dlsym(handle, "SACLockScreenImmediate") else {
            PrivateStorage.logMCP(component: "locked", message: "无法加载 SACLockScreenImmediate", stateDir: PrivateStorage.defaultStateDir)
            return
        }
        typealias LockFn = @convention(c) () -> Void
        let fn = unsafeBitCast(sym, to: LockFn.self)
        fn()
    }
}

private final class LockedUseOverlayWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class LockedUseOverlayView: NSView {
    override var isOpaque: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.setFill()
        dirtyRect.fill()
        let title = "Gemini Helper 正在使用你的 Mac"
        let subtitle = "请勿触碰触控 ID 指纹键；按任意键或点击可立即重新锁定"
        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 28, weight: .semibold),
            .foregroundColor: NSColor(white: 0.5, alpha: 1),
        ]
        let subtitleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 16, weight: .regular),
            .foregroundColor: NSColor(white: 0.36, alpha: 1),
        ]
        let titleSize = (title as NSString).size(withAttributes: titleAttrs)
        let subtitleSize = (subtitle as NSString).size(withAttributes: subtitleAttrs)
        let cx = bounds.midX
        let cy = bounds.midY
        (title as NSString).draw(
            at: NSPoint(x: cx - titleSize.width / 2, y: cy + 8),
            withAttributes: titleAttrs
        )
        (subtitle as NSString).draw(
            at: NSPoint(x: cx - subtitleSize.width / 2, y: cy - subtitleSize.height - 8),
            withAttributes: subtitleAttrs
        )
    }
}
