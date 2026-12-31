import ApplicationServices
import Cocoa
import Foundation

struct AXDriverResult: Sendable {
    var ok: Bool
    var code: Int
    var message: String = ""
    var error: String = ""
    var folderMode: String = ""
    var mountDir: String = ""
    var targetDir: String = ""
    var foregroundSec: Double = 0.0
    var prevApp: String = ""
    var trusted: Bool = false
    var geminiRunning: Bool = false
    var geminiInstalled: Bool = false
    var connectedFolders: [String] = []
    var activeUserAlias: String? = nil
    var backupSkipped: Bool = false
    var convID: String = ""
    var dispatchMode: String = ""
    var poolAllBusy: Bool = false
    var desktopRestored: Bool = false
    var geminiPrevState: String = ""
    var restoreSteps: [String] = []
    var restoreSec: Double = 0.0
    var convFound: Bool = false
    var inProgress: Bool = false
    var needsAttention: Bool = false
    var sidebarBusy: Bool = false
    var hasStopButton: Bool = false
    var sidebarDesc: String = ""
    var continued: Bool = false
    var stopped: Bool = false
    var maybeSent: Bool = false
    var toolAllowed: String? = nil
}

/// In-process macOS Accessibility driver for /Applications/Gemini.app.
/// Runs inside Gemini Helper.app so TCC Accessibility permission binds directly to the signed App bundle.
final class GeminiAXDriver: @unchecked Sendable {
    static let geminiBundleID = "com.google.GeminiMacOS"
    static let geminiAppPath = "/Applications/Gemini.app"
    static let defaultPlistRelPath = "Library/Preferences/com.google.GeminiMacOS.plist"
    static let defaultAccountConfigRelPath = "Library/Application Support/com.google.GeminiMacOS/account_config"
    static let connectedFoldersPlistKeySuffix = "_connected_folders_bookmarks"

    static let defaultMaxAXDepth = 25
    static let defaultPollIntervalMs: UInt32 = 80
    static let menuPollIntervalMs: UInt32 = 25
    static let folderMenuPressTimeoutSec: Float = 4.0
    static let folderMenuAppearTimeoutSec: Double = 2.5
    static let menuCloseWaitSec: Double = 3.0
    static let mainWindowMinHeight: CGFloat = 200
    static let appLaunchTimeoutSec: Double = 15.0
    static let windowAppearTimeoutSec: Double = 5.0
    static let modeSwitchTimeoutSec: Double = 4.0
    static let sendEnableTimeoutSec: Double = 3.0
    /// 派活消息前自动插入的连接器名（Gemini「关联的应用」里的显示名）。插入 @ 标签后，本轮才会把 gemini-helper 的工具交给模型。
    static let helperMentionName = "gemini_helper"
    static let mentionPopoverTimeoutSec: Double = 3.0
    static let submitVerifyTimeoutSec: Double = 3.5
    static let backupPromptPostDispatchWaitSec: Double = 1.5
    static let skipPostWaitSettleUs: UInt32 = 150_000
    static let skipPostWaitQuickVerifySec: Double = 2.0
    static let backupPromptDismissWaitSec: Double = 2.0
    static let maxReuseScanCandidates = 15
    static let sidebarToggleTimeoutSec: Double = 1.5
    static let convSwitchTimeoutSec: Double = 1.5
    static let sidebarScrollStep: Double = 0.08
    static let sidebarMaxScrollSteps = 25
    static let sidebarScrollSettleUs: UInt32 = 150_000
    static let sidebarScrollRestoreUs: UInt32 = 100_000
    static let renameMenuAppearTimeoutSec: Double = 2.0
    static let renameFieldAppearTimeoutSec: Double = 2.0
    static let renameConfirmWaitSec: Double = 1.5
    static let renameMenuScanDepth = 16
    static let renameMenuItemDepth = 8
    static let renameParentMaxHops = 3
    static let renamePollIntervalMs: UInt32 = 40

    init() {}

    // MARK: - Pure Path, Protobuf & Plist Helpers

    static func canonicalPath(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s == "~" {
            s = NSHomeDirectory()
        } else if s.hasPrefix("~/") {
            s = NSHomeDirectory() + String(s.dropFirst(1))
        }
        if let resolved = realpath(s, nil) {
            defer { free(resolved) }
            return String(cString: resolved)
        }
        return URL(fileURLWithPath: s).standardizedFileURL.resolvingSymlinksInPath().path
    }

    static func plistPath() -> String {
        if let custom = ProcessInfo.processInfo.environment["GEMINI_APP_RUN_PLIST"], !custom.isEmpty {
            return canonicalPath(custom)
        }
        return NSHomeDirectory() + "/" + defaultPlistRelPath
    }

    static func isAllowedMountRoot(_ path: String) -> Bool {
        if path == "/" || path == "/Users" || path == "/Volumes" || path == "/tmp" || path == "/private/tmp" {
            return false
        }
        return path.hasPrefix("/")
    }

    static func isPath(_ targetCanonical: String, under rootCanonical: String) -> Bool {
        guard isAllowedMountRoot(rootCanonical) else { return false }
        if targetCanonical == rootCanonical { return true }
        let prefix = rootCanonical.hasSuffix("/") ? rootCanonical : (rootCanonical + "/")
        return targetCanonical.hasPrefix(prefix)
    }

    static func accountConfigPath() -> String? {
        if let custom = ProcessInfo.processInfo.environment["GEMINI_APP_RUN_ACCOUNT_CONFIG"] {
            let trimmed = custom.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : canonicalPath(trimmed)
        }
        if let customPlist = ProcessInfo.processInfo.environment["GEMINI_APP_RUN_PLIST"],
           !customPlist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return nil
        }
        return NSHomeDirectory() + "/" + defaultAccountConfigRelPath
    }

    private static func readProtobufVarint(_ bytes: [UInt8], offset: inout Int) -> UInt64? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while offset < bytes.count {
            let byte = bytes[offset]
            offset += 1
            if shift == 63 && byte > 1 { return nil }
            result |= UInt64(byte & 0x7F) << shift
            if (byte & 0x80) == 0 { return result }
            shift += 7
            if shift > 63 { return nil }
        }
        return nil
    }

    /// Parse Gemini.app `account_config` protobuf field 4 (`active_user_alias`).
    static func parseActiveUserAlias(from data: Data) -> String? {
        let bytes = [UInt8](data)
        var offset = 0
        var activeAlias: String? = nil

        while offset < bytes.count {
            guard let tag = readProtobufVarint(bytes, offset: &offset) else { return nil }
            let fieldNumber = tag >> 3
            let wireType = tag & 0x7
            guard fieldNumber > 0 else { return nil }

            switch wireType {
            case 0:
                guard readProtobufVarint(bytes, offset: &offset) != nil else { return nil }
            case 1:
                guard bytes.count - offset >= 8 else { return nil }
                offset += 8
            case 2:
                guard let lenU64 = readProtobufVarint(bytes, offset: &offset),
                      lenU64 <= UInt64(bytes.count - offset) else { return nil }
                let len = Int(lenU64)
                let start = offset
                offset += len
                if fieldNumber == 4 {
                    if len == 0 {
                        activeAlias = nil
                    } else {
                        guard let raw = String(bytes: bytes[start..<offset], encoding: .utf8) else { return nil }
                        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty,
                              trimmed == raw,
                              trimmed.unicodeScalars.allSatisfy({ $0.value >= 0x21 && $0.value <= 0x7E }) else {
                            return nil
                        }
                        activeAlias = trimmed
                    }
                }
            case 5:
                guard bytes.count - offset >= 4 else { return nil }
                offset += 4
            default:
                return nil
            }
        }
        return activeAlias
    }

    static func resolveActiveUserAlias() -> String? {
        if let raw = ProcessInfo.processInfo.environment["GEMINI_APP_RUN_USER_ALIAS"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            return raw
        }
        if let cfgPath = accountConfigPath(),
           let data = try? Data(contentsOf: URL(fileURLWithPath: cfgPath)),
           let alias = parseActiveUserAlias(from: data) {
            return alias
        }
        return nil
    }

    private static func connectedFolderBookmarkDicts(in dict: NSDictionary, activeUserAlias: String?) -> [[String: Data]] {
        if let alias = activeUserAlias, !alias.isEmpty {
            let key = alias + connectedFoldersPlistKeySuffix
            if let bms = dict[key] as? [String: Data] {
                return [bms]
            }
            return []
        }
        var out: [[String: Data]] = []
        let keys = (dict.allKeys as? [String] ?? []).sorted()
        for key in keys {
            let isBookmarkKey = (key.count > connectedFoldersPlistKeySuffix.count && key.hasSuffix(connectedFoldersPlistKeySuffix))
                || key == "connected_folders_bookmarks"
            guard isBookmarkKey, let bms = dict[key] as? [String: Data] else { continue }
            out.append(bms)
        }
        return out
    }

    static func readAuthorizedConnectedFolders(activeUserAlias: String? = resolveActiveUserAlias()) -> [String] {
        let path = plistPath()
        guard let dict = NSDictionary(contentsOfFile: path) else { return [] }
        var paths: Set<String> = []

        for bms in connectedFolderBookmarkDicts(in: dict, activeUserAlias: activeUserAlias) {
            for (_, data) in bms {
                var isStale = false
                if let url = try? URL(
                    resolvingBookmarkData: data,
                    options: [.withoutUI, .withoutMounting],
                    relativeTo: nil,
                    bookmarkDataIsStale: &isStale
                ), !isStale {
                    let p = canonicalPath(url.path)
                    if isAllowedMountRoot(p) { paths.insert(p) }
                } else if let vals = URL.resourceValues(forKeys: [.pathKey], fromBookmarkData: data),
                          let rawPath = vals.path, !rawPath.isEmpty {
                    let p = canonicalPath(rawPath)
                    if isAllowedMountRoot(p) && FileManager.default.fileExists(atPath: p) {
                        paths.insert(p)
                    }
                }
            }
        }
        if ProcessInfo.processInfo.environment["GEMINI_APP_RUN_PLIST"] != nil,
           let testArr = dict["test_connected_folders"] as? [String] {
            for raw in testArr {
                let p = canonicalPath(raw)
                if isAllowedMountRoot(p) { paths.insert(p) }
            }
        }
        return paths.sorted()
    }

    static func findBestConnectedRoot(targetCanonical: String, roots: [String]) -> String? {
        var best: String? = nil
        for raw in roots {
            let r = canonicalPath(raw)
            guard isPath(targetCanonical, under: r) else { continue }
            if best == nil || r.count > best!.count {
                best = r
            }
        }
        return best
    }

    /// 在能覆盖目标目录的已连接文件夹中，优先选择已有空闲会话的挂载目录；
    /// 都没有空闲会话时退回最长匹配。
    static func findBestMountRoot(
        targetCanonical: String,
        roots: [String],
        idleSlotMounts: Set<String>
    ) -> String? {
        let candidates = roots
            .map { canonicalPath($0) }
            .filter { isPath(targetCanonical, under: $0) }
        guard !candidates.isEmpty else { return nil }
        let withIdleSlots = candidates.filter { idleSlotMounts.contains($0) }
        let pool = withIdleSlots.isEmpty ? candidates : withIdleSlots
        return pool.max { $0.count < $1.count }
    }

    // MARK: - Pure UI Matching & Restore Helpers (Unit-Testable)

    static func computeDesktopRestoreSteps(geminiPrevState: String, hasPrevNonGeminiApp: Bool, hasPrevFocus: Bool) -> [String] {
        var steps: [String] = []
        if geminiPrevState == "minimized" {
            steps.append("minimize_gemini")
        } else if geminiPrevState == "hidden" {
            steps.append("hide_gemini")
        }
        if hasPrevNonGeminiApp {
            steps.append("reactivate_prev_app")
            if hasPrevFocus {
                steps.append("restore_prev_focus")
            }
        }
        return steps
    }

    private static let toolConfirmationRegexes: [NSRegularExpression] = [
        #"^要运行\s*[“「『"]([^”」』"\r\n]+)[”」』"]\s*吗\s*[?？]$"#,
        #"^(?:Do you want to run|Run)\s+[“"]([^”"\r\n]+)[”"]\s*[?？]$"#,
    ].compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    static let shareInfoToolMarker = "share_info"

    /// 新版「允许 Gemini 共享信息来完成任务」确认卡标题（中英文）。
    static func isShareInfoConfirmationTitle(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !t.isEmpty else { return false }
        return t.contains("共享信息来完成任务") || t.contains("share info to complete your task")
    }

    /// 从新版确认卡正文提取工具名（如 "工具：Host run command" → "Host run command"）。
    static func extractShareInfoToolName(from texts: [String]) -> String? {
        let markers = ["工具：", "工具:", "Tool:", "Tool："]
        for raw in texts {
            for line in raw.components(separatedBy: .newlines) {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                for marker in markers {
                    guard let range = trimmed.range(of: marker) else { continue }
                    let value = trimmed[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                    if !value.isEmpty { return value }
                }
            }
        }
        return nil
    }

    static func toolConfirmationName(_ text: String) -> String? {
        let title = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for regex in toolConfirmationRegexes {
            guard let match = regex.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)),
                  let range = Range(match.range(at: 1), in: title) else { continue }
            return String(title[range])
        }
        if isShareInfoConfirmationTitle(title) { return shareInfoToolMarker }
        return nil
    }

    static func isRenameMenuItem(title: String, desc: String) -> Bool {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let d = desc.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return t == "重命名" || d == "重命名" || t == "rename" || d == "rename"
            || t.contains("重命名") || d.contains("重命名") || t.contains("rename") || d.contains("rename")
    }

    static func isRenameConfirmButton(id: String, title: String, desc: String, enabled: Bool?) -> Bool {
        if enabled == false { return false }
        let idTrim = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if ["tab_stop_确认", "tab_stop_confirm", "tab_stop_save"].contains(idTrim) { return true }
        let d = desc.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !Set([d, t]).isDisjoint(with: ["确认", "重命名", "确定", "保存", "完成", "confirm", "rename", "ok", "save", "done"])
    }

    static func isMatchingConversationContextMenu(
        menuId: String,
        hasRenameItem: Bool,
        frameWidth: Double,
        targetConvId: String,
        inTargetCell: Bool
    ) -> Bool {
        if inTargetCell {
            if !menuId.isEmpty && menuId != targetConvId { return false }
            return menuId == targetConvId || hasRenameItem
        }
        if menuId == targetConvId && hasRenameItem { return true }
        return frameWidth > 0 && hasRenameItem
    }

    /// 网络访问权限提示的标题文案（Gemini 运行需要联网命令时弹出）。
    /// @ 候选列表里连接器按钮的描述形如 "gemini_helper, gemini_helper, 关联的应用"。
    static func isHelperMentionCandidate(desc: String, name: String = helperMentionName) -> Bool {
        let first = desc.split(separator: ",", maxSplits: 1).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        return first.caseInsensitiveCompare(name) == .orderedSame
    }

    static func isNetworkAccessPrompt(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // 宽松匹配：包含网络访问相关关键词即可
        return t.contains("网络访问权限") || t.contains("访问互联网") || t.contains("network access")
            || t.contains("access the internet") || t.contains("下载或共享数据")
    }

    /// 新版「在带网络访问的远程计算机上运行任务」确认卡标题。
    static func isRemoteNetworkAccessPrompt(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !t.isEmpty else { return false }
        if t.contains("remote computer with network access") { return true }
        if (t.contains("远程计算机") || t.contains("远程电脑")) && (t.contains("网络") || t.contains("联网")) { return true }
        return false
    }

    /// 该确认卡上的「在此对话中允许 / Allow in this chat」按钮（区别于「允许一次」「不允许」）。
    static func isAllowInChatButton(title: String, desc: String, id: String = "") -> Bool {
        for text in [title, desc] {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = trimmed.lowercased()
            if trimmed.hasPrefix("在此对话中允许") || trimmed.hasPrefix("在此对话中运行") { return true }
            if lower.contains("allow in this chat") || lower.contains("allow in this conversation")
                || lower.contains("allow for this chat") || lower.contains("allow for this conversation") {
                return true
            }
        }
        return false
    }

    /// 网络访问确认卡上的允许按钮（与工具确认按钮保持一致的精确前缀匹配，避免误点）。
    static func isNetworkAllowButton(title: String, desc: String) -> Bool {
        isAllowConfirmationButton(id: "", title: title, desc: desc)
    }

    static func isAllowConfirmationButton(id: String, title: String, desc: String) -> Bool {
        if id == "tab_stop_允许" || id == "tab_stop_Allow" { return true }
        for text in [title, desc] {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            for prefix in ["允许", "Allow"] {
                if trimmed == prefix { return true }
                if trimmed.hasPrefix(prefix) {
                    let rest = trimmed.dropFirst(prefix.count)
                    if rest.hasPrefix("，") || rest.hasPrefix(",") || rest.first?.isWhitespace == true { return true }
                }
            }
        }
        return false
    }

    // MARK: - Public High-Level Driver Methods

    func isAccessibilityTrusted() -> Bool {
        AXIsProcessTrusted()
    }

    func check() -> AXDriverResult {
        let installed = FileManager.default.fileExists(atPath: Self.geminiAppPath)
        let running = getGeminiApp() != nil
        let trusted = AXIsProcessTrusted()
        let activeUser = Self.resolveActiveUserAlias()
        let connected = Self.readAuthorizedConnectedFolders(activeUserAlias: activeUser)
        if !trusted {
            return AXDriverResult(
                ok: false,
                code: 10,
                error: "缺少 macOS 辅助功能权限：请在「系统设置 → 隐私与安全性 → 辅助功能」中启用 Gemini Helper。",
                trusted: false,
                geminiRunning: running,
                geminiInstalled: installed,
                connectedFolders: connected,
                activeUserAlias: activeUser
            )
        }
        return AXDriverResult(
            ok: installed,
            code: installed ? 0 : 11,
            message: installed ? "辅助功能权限与 Gemini.app 就绪" : "未找到 /Applications/Gemini.app",
            error: installed ? "" : "未安装 /Applications/Gemini.app",
            trusted: true,
            geminiRunning: running,
            geminiInstalled: installed,
            connectedFolders: connected,
            activeUserAlias: activeUser
        )
    }

    func resolveMount(targetDir: String, idleSlotMounts: Set<String> = []) -> AXDriverResult {
        let absDir = Self.canonicalPath(targetDir)
        let activeUser = Self.resolveActiveUserAlias()
        let connected = Self.readAuthorizedConnectedFolders(activeUserAlias: activeUser)
        if let best = Self.findBestMountRoot(targetCanonical: absDir, roots: connected, idleSlotMounts: idleSlotMounts) {
            let mode = (best == absDir) ? "exact" : "parent"
            return AXDriverResult(
                ok: true,
                code: 0,
                message: mode == "exact" ? "目标目录已直接连接" : "已命中预连父目录：\(best)",
                folderMode: mode,
                mountDir: best,
                targetDir: absDir,
                connectedFolders: connected,
                activeUserAlias: activeUser
            )
        }
        return AXDriverResult(
            ok: true,
            code: 0,
            message: "目标目录不在任何已连接父目录内",
            folderMode: "unconnected",
            mountDir: "",
            targetDir: absDir,
            connectedFolders: connected,
            activeUserAlias: activeUser
        )
    }

    func preparePoolSlot(targetDir: String, title: String? = nil) -> AXDriverResult {
        guard AXIsProcessTrusted() else {
            return AXDriverResult(ok: false, code: 10, error: "缺少 macOS 辅助功能权限，请先在系统设置中勾选 Gemini Helper。")
        }
        let absDir = Self.canonicalPath(targetDir)
        let connected = Self.readAuthorizedConnectedFolders()
        let initialBestRoot = Self.findBestConnectedRoot(targetCanonical: absDir, roots: connected)
        guard let app = ensureGeminiRunning() else {
            return AXDriverResult(ok: false, code: 11, error: "无法启动或连接 /Applications/Gemini.app")
        }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        guard let mw = ensureMainWindow(axApp, app: app) else {
            return AXDriverResult(ok: false, code: 11, error: "Gemini.app 已运行但未能获取主窗口")
        }
        dismissStaleDialogs(axApp)
        let beforeIds = Set(listSidebarConversations(mw).map(\.id))
        let snapshot = captureDesktopSnapshot(app: app, axApp: axApp, mw: mw)
        var restoreOutcome: (restored: Bool, steps: [String], elapsedSec: Double)? = nil
        func ensureRestored() -> (restored: Bool, steps: [String], elapsedSec: Double) {
            if let existing = restoreOutcome { return existing }
            let r = restoreDesktopAfterFolderMenu(snapshot: snapshot, app: app, axApp: axApp)
            restoreOutcome = r
            return r
        }

        guard startNewTask(axApp, mw) else {
            let r = ensureRestored()
            return AXDriverResult(ok: false, code: 12, error: "未能新建对话或切换到任务模式", prevApp: snapshot.prevAppName, desktopRestored: r.restored, geminiPrevState: snapshot.geminiPrevState, restoreSteps: r.steps, restoreSec: r.elapsedSec)
        }
        let conn = connectFolderViaMenu(axApp, targetDir: initialBestRoot ?? absDir, preferredMountDir: initialBestRoot)
        let r = ensureRestored()
        if !conn.ok {
            return AXDriverResult(ok: false, code: 13, error: conn.error ?? "挂载父目录失败", targetDir: absDir, prevApp: snapshot.prevAppName, desktopRestored: r.restored, geminiPrevState: snapshot.geminiPrevState, restoreSteps: r.steps, restoreSec: r.elapsedSec)
        }
        let bestRoot = conn.mountDir.isEmpty ? (initialBestRoot ?? absDir) : conn.mountDir
        // 给 Gemini 一点时间把全局 MCP 连接器加载进新会话，再发送第一条提示
        Thread.sleep(forTimeInterval: 2.0)
        let sessionTitle = (title?.isEmpty == false ? title! : "[GH] \(URL(fileURLWithPath: bestRoot).lastPathComponent)")
        let initPrompt = "@gemini_helper \(sessionTitle)\n初始化后台可复用会话（mount=\(bestRoot)），后续任务结果将写入 .gemini-task/<task_id>/result.md。请只回复 OK，不要修改任何文件。"
        let sent = inputAndSendPromptBackground(axApp, prompt: initPrompt, mentionHelper: false)
        if !sent.ok {
            return AXDriverResult(ok: false, code: 14, error: sent.error ?? "初始化会话发送失败", mountDir: bestRoot, prevApp: snapshot.prevAppName, desktopRestored: r.restored, geminiPrevState: snapshot.geminiPrevState, restoreSteps: r.steps, restoreSec: r.elapsedSec, maybeSent: sent.maybeSent)
        }
        var newConvId = ""
        _ = waitUntil(timeoutSec: 5.0, intervalMs: 120) {
            guard let w2 = getMainWindow(axApp) else { return false }
            let items = listSidebarConversations(w2)
            if let added = items.first(where: { !beforeIds.contains($0.id) }) {
                newConvId = added.id
                return true
            }
            return false
        }

        // 等待初始化提示真正执行完（检测到 OK 回复或会话就绪）
        if !newConvId.isEmpty {
            _ = waitUntil(timeoutSec: 30.0, intervalMs: 500) {
                guard let w = getMainWindow(axApp) else { return false }
                // 检查会话是否还在初始化（没有 stop_button 且输入框可用）
                let hasStop = axFind(w, maxDepth: 18, pred: { axString($0, "AXIdentifier") == "stop_button" }) != nil
                let taReady = findComposerTextArea(w) != nil
                return !hasStop && taReady
            }
        }
        if !newConvId.isEmpty {
            PrivateStorage.logMCP(component: "dock", message: "[操作] 新建会话 conv=\(newConvId) mount=\(bestRoot) title=\(sessionTitle)", stateDir: PrivateStorage.defaultStateDir)
        }
        if let title, !title.isEmpty, !newConvId.isEmpty {
            // 如果 Gemini 自动标题已经等于目标标题，就不再多做一次重命名
            let currentDesc = getMainWindow(axApp)
                .flatMap { listSidebarConversations($0).first(where: { $0.id == newConvId })?.desc } ?? ""
            if currentDesc.contains(title) {
                PrivateStorage.logMCP(component: "dock", message: "[操作] 会话标题已匹配 conv=\(newConvId) title=\(title)", stateDir: PrivateStorage.defaultStateDir)
            } else {
                var renamed = renameConversation(convID: newConvId, title: title)
                if !renamed.ok {
                    Thread.sleep(forTimeInterval: 0.5)
                    renamed = renameConversation(convID: newConvId, title: title)
                }
                if renamed.ok {
                    // Gemini 的自动标题可能在首轮回复后异步生成并覆盖我们的重命名，稍等后复核一次
                    Thread.sleep(forTimeInterval: 1.5)
                    let latestDesc = getMainWindow(axApp)
                        .flatMap { listSidebarConversations($0).first(where: { $0.id == newConvId })?.desc } ?? ""
                    if !latestDesc.contains(title) {
                        renamed = renameConversation(convID: newConvId, title: title)
                    }
                }
                if renamed.ok {
                    PrivateStorage.logMCP(component: "dock", message: "[操作] 重命名会话 conv=\(newConvId) title=\(title)", stateDir: PrivateStorage.defaultStateDir)
                } else {
                    PrivateStorage.logMCP(component: "dock", message: "WARN 会话 \(newConvId) 重命名失败（已重试一次）：\(renamed.error)，继续使用", stateDir: PrivateStorage.defaultStateDir)
                }
            }
        }
        return AXDriverResult(
            ok: true,
            code: 0,
            message: "已预建挂载 \(bestRoot) 的可复用会话",
            folderMode: conn.mode,
            mountDir: bestRoot,
            targetDir: absDir,
            prevApp: snapshot.prevAppName,
            convID: newConvId,
            dispatchMode: "prepare_pool",
            desktopRestored: r.restored,
            geminiPrevState: snapshot.geminiPrevState,
            restoreSteps: r.steps,
            restoreSec: r.elapsedSec
        )
    }

    /// 重命名侧边栏会话（移植自旧版 ax_helper 的 rename-conv）。
    func renameConversation(convID: String, title: String) -> AXDriverResult {
        let newTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !convID.isEmpty, !newTitle.isEmpty else {
            return AXDriverResult(ok: false, code: 2, error: "renameConversation 需要 convID 与 title")
        }
        guard AXIsProcessTrusted(), let app = getGeminiApp() else {
            return AXDriverResult(ok: false, code: 11, error: "Gemini.app 未运行，无法重命名会话")
        }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        guard ensureSidebarVisible(axApp), getMainWindow(axApp) != nil else {
            return AXDriverResult(ok: false, code: 11, error: "未能读取 Gemini 主窗口或侧边栏，无法重命名会话")
        }
        dismissStaleDialogs(axApp)
        let search = findSidebarConversationWithScroll(axApp, convId: convID)
        defer { _ = restoreSidebarScrollPosition(axApp, scrollBefore: search.scrollBefore, didScroll: search.scrolled) }
        guard let found = search.item else {
            return AXDriverResult(ok: false, code: 13, error: "侧边栏未找到会话 \(convID)，无法重命名")
        }
        let btnNow = found.element

        func findRenameMenuItem(_ menu: AXUIElement) -> AXUIElement? {
            var items: [AXUIElement] = []
            axFindAll(menu, maxDepth: Self.renameMenuItemDepth, pred: {
                axString($0, kAXRoleAttribute) == "AXMenuItem"
            }, out: &items)
            return items.first {
                Self.isRenameMenuItem(title: axString($0, kAXTitleAttribute), desc: axString($0, kAXDescriptionAttribute))
            }
        }

        func menuNearButton(_ menu: AXUIElement) -> Bool {
            guard let mf = axFrame(menu), let bf = axFrame(btnNow), mf.width > 0, mf.height > 0 else { return false }
            return abs(mf.minX - bf.minX) < 420 && abs(mf.minY - bf.minY) < 700
        }

        func findOpenContextMenu() -> AXUIElement? {
            if let parent = axParent(btnNow) {
                for child in axChildren(parent) where axString(child, kAXRoleAttribute) == "AXMenu" {
                    let mid = axString(child, "AXIdentifier")
                    let hasRename = findRenameMenuItem(child) != nil
                    let fw = Double(axFrame(child)?.size.width ?? 0)
                    if Self.isMatchingConversationContextMenu(menuId: mid, hasRenameItem: hasRename, frameWidth: fw, targetConvId: convID, inTargetCell: true) {
                        return child
                    }
                }
            }
            if let mw = getMainWindow(axApp) {
                var menus: [AXUIElement] = []
                axFindAll(mw, maxDepth: Self.renameMenuScanDepth, pred: { axString($0, kAXRoleAttribute) == "AXMenu" }, out: &menus)
                for menu in menus {
                    let mid = axString(menu, "AXIdentifier")
                    let hasRename = findRenameMenuItem(menu) != nil
                    let fw = Double(axFrame(menu)?.size.width ?? 0)
                    if hasRename, (mid == convID || (mid.isEmpty && fw > 0 && menuNearButton(menu))) {
                        return menu
                    }
                }
            }
            for child in axChildren(axApp) where axString(child, kAXRoleAttribute) == "AXMenu" {
                let mid = axString(child, "AXIdentifier")
                let hasRename = findRenameMenuItem(child) != nil
                let fw = Double(axFrame(child)?.size.width ?? 0)
                if hasRename, (mid == convID || (mid.isEmpty && fw > 0 && menuNearButton(child))) {
                    return child
                }
            }
            return nil
        }

        func findSidebarMoreButton(_ convBtn: AXUIElement) -> AXUIElement? {
            var cur: AXUIElement? = convBtn
            for _ in 0..<Self.renameParentMaxHops {
                guard let parent = cur.flatMap({ axParent($0) }) else { break }
                let role = axString(parent, kAXRoleAttribute)
                if role == "AXOutline" || role == "AXScrollArea" { break }
                var candidates: [AXUIElement] = []
                axFindAll(parent, maxDepth: Self.renameParentMaxHops, pred: { el in
                    if CFEqual(el, convBtn) { return false }
                    let r = axString(el, kAXRoleAttribute)
                    if r == "AXMenuButton" { return true }
                    guard r == "AXButton" else { return false }
                    let all = "\(axString(el, "AXIdentifier")) \(axString(el, kAXDescriptionAttribute)) \(axString(el, kAXTitleAttribute)) \(axString(el, kAXHelpAttribute))".lowercased()
                    return all.contains("more") || all.contains("menu") || all.contains("options")
                        || all.contains("ellipsis") || all.contains("更多") || all.contains("选项") || all.contains("菜单")
                }, out: &candidates)
                if let first = candidates.first { return first }
                cur = parent
            }
            return nil
        }

        var openedMenu: AXUIElement?
        if let moreBtn = findSidebarMoreButton(btnNow) {
            _ = axPress(moreBtn)
            _ = waitUntil(timeoutSec: Self.renameMenuAppearTimeoutSec, intervalMs: Self.renamePollIntervalMs) {
                openedMenu = findOpenContextMenu()
                return openedMenu != nil
            }
        }
        if openedMenu == nil {
            _ = AXUIElementPerformAction(btnNow, kAXShowMenuAction as CFString)
            _ = waitUntil(timeoutSec: Self.renameMenuAppearTimeoutSec, intervalMs: Self.renamePollIntervalMs) {
                openedMenu = findOpenContextMenu()
                return openedMenu != nil
            }
        }
        if openedMenu == nil, let parent = axParent(btnNow) {
            _ = AXUIElementPerformAction(parent, kAXShowMenuAction as CFString)
            _ = waitUntil(timeoutSec: Self.renameMenuAppearTimeoutSec, intervalMs: Self.renamePollIntervalMs) {
                openedMenu = findOpenContextMenu()
                return openedMenu != nil
            }
        }
        guard let menu = openedMenu else {
            return AXDriverResult(ok: false, code: 14, error: "未能打开侧边栏会话菜单")
        }
        guard let renameItem = findRenameMenuItem(menu) else {
            _ = axCancel(menu)
            return AXDriverResult(ok: false, code: 14, error: "会话菜单未找到「重命名/Rename」")
        }
        guard axPress(renameItem) == .success else {
            _ = axCancel(menu)
            return AXDriverResult(ok: false, code: 14, error: "点击重命名菜单项失败")
        }

        var renameContainer: AXUIElement?
        var renameContainerIsSheet = false
        var renameField: AXUIElement?
        _ = waitUntil(timeoutSec: Self.renameFieldAppearTimeoutSec, intervalMs: Self.renamePollIntervalMs) {
            guard let mw = getMainWindow(axApp) else { return false }
            if let sheet = axFind(mw, maxDepth: Self.renameMenuItemDepth, pred: {
                let r = axString($0, kAXRoleAttribute)
                return r == "AXSheet" || r == "AXDialog" || r == "AXPopover"
            }), let tf = axFind(sheet, maxDepth: Self.renameMenuItemDepth, pred: {
                axString($0, kAXRoleAttribute) == "AXTextField"
            }) {
                renameContainer = sheet
                renameContainerIsSheet = true
                renameField = tf
                return true
            }
            if let area = findSidebarScrollArea(mw), let tf = axFind(area, maxDepth: Self.renameMenuScanDepth, pred: {
                axString($0, kAXRoleAttribute) == "AXTextField"
            }) {
                renameContainer = area
                renameContainerIsSheet = false
                renameField = tf
                return true
            }
            return false
        }
        guard let tf = renameField else {
            return AXDriverResult(ok: false, code: 14, error: "重命名后未找到标题输入框")
        }
        // 先聚焦输入框再写值，确保 AppKit/SwiftUI 文本控件收到编辑状态变化
        _ = AXUIElementSetAttributeValue(tf, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        guard AXUIElementSetAttributeValue(tf, kAXValueAttribute as CFString, newTitle as CFTypeRef) == .success else {
            return AXDriverResult(ok: false, code: 14, error: "写入重命名标题失败")
        }
        usleep(120_000)

        func sidebarTitleMatches() -> Bool {
            guard let mw = getMainWindow(axApp) else { return false }
            guard let current = listSidebarConversations(mw).first(where: { $0.id == convID }) else { return false }
            return current.desc.contains(newTitle) || axString(current.element, kAXTitleAttribute).contains(newTitle)
        }

        var confirmed = false
        if renameContainerIsSheet, let container = renameContainer,
           let confirmBtn = axFind(container, maxDepth: Self.renameMenuItemDepth, pred: {
               guard axString($0, kAXRoleAttribute) == "AXButton" else { return false }
               return Self.isRenameConfirmButton(
                   id: axString($0, "AXIdentifier"),
                   title: axString($0, kAXTitleAttribute),
                   desc: axString($0, kAXDescriptionAttribute),
                   enabled: axBool($0, kAXEnabledAttribute)
               )
           }), axPress(confirmBtn) == .success {
            confirmed = true
        }
        if !confirmed, AXUIElementPerformAction(tf, kAXConfirmAction as CFString) == .success {
            confirmed = true
        }
        // 内联重命名框有时只接受真实回车键提交；补发 Return 到 Gemini 进程
        var matched = waitUntil(timeoutSec: 1.2, intervalMs: 60) { sidebarTitleMatches() }
        if !matched {
            Self.postKeyToPid(app.processIdentifier, key: 36)
            matched = waitUntil(timeoutSec: 1.5, intervalMs: 60) { sidebarTitleMatches() }
        }
        guard matched else {
            if !confirmed {
                return AXDriverResult(ok: false, code: 14, error: "未能确认重命名")
            }
            return AXDriverResult(ok: false, code: 14, error: "重命名后标题未变更")
        }
        return AXDriverResult(ok: true, code: 0, message: "已重命名会话为 \(newTitle)", convID: convID)
    }

    private static func postKeyToPid(_ pid: pid_t, key: CGKeyCode) {
        guard let src = CGEventSource(stateID: .hidSystemState) else { return }
        let down = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: true)
        let up = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: false)
        down?.postToPid(pid)
        usleep(35_000)
        up?.postToPid(pid)
    }

    func dispatch(
        targetDir: String,
        mountDir: String?,
        prompt: String,
        preferredConvIds: [String],
        excludedConvIds: Set<String>,
        allowFolderMenu: Bool,
        skipPostWait: Bool = true,
        forceNewConv: Bool = false
    ) -> AXDriverResult {
        guard AXIsProcessTrusted() else {
            return AXDriverResult(ok: false, code: 10, error: "缺少 macOS 辅助功能权限，请先在系统设置中勾选 Gemini Helper。")
        }
        var isDir: ObjCBool = false
        let absDir = Self.canonicalPath(targetDir)
        guard FileManager.default.fileExists(atPath: absDir, isDirectory: &isDir), isDir.boolValue else {
            return AXDriverResult(ok: false, code: 2, error: "目标项目文件夹不存在：\(absDir)")
        }

        let connected = Self.readAuthorizedConnectedFolders()
        let resolvedMount: String
        if let md = mountDir, !md.isEmpty {
            resolvedMount = Self.canonicalPath(md)
        } else if let best = Self.findBestConnectedRoot(targetCanonical: absDir, roots: connected) {
            resolvedMount = best
        } else {
            return AXDriverResult(
                ok: false,
                code: 13,
                error: "目标目录 \(absDir) 不在任何已连接父目录内。请先在 Gemini「设置 → 任务 → 关联的文件夹」添加父目录，然后在 Gemini Helper 中点击「预建 1 会话」。",
                folderMode: "unconnected",
                targetDir: absDir
            )
        }

        let prevName = NSWorkspace.shared.frontmostApplication?.localizedName ?? ""
        guard let app = ensureGeminiRunning() else {
            return AXDriverResult(ok: false, code: 11, error: "无法启动或连接 /Applications/Gemini.app")
        }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        guard let mw = ensureMainWindow(axApp, app: app) else {
            return AXDriverResult(ok: false, code: 11, error: "Gemini.app 已运行但未能获取主窗口")
        }

        dismissStaleDialogs(axApp)

        var selectedConvId = ""
        var dispatchMode = "reuse"
        var folderMode = (resolvedMount == absDir) ? "exact" : "parent"

        let reuse: ReuseSelectionOutcome
        if forceNewConv {
            reuse = ReuseSelectionOutcome(ok: false, convId: nil, skippedBusyCount: 0, error: nil)
        } else {
            reuse = selectReusableMountedConversation(
                axApp,
                mountCanonical: resolvedMount,
                preferredConvIds: preferredConvIds,
                excludedConvIds: excludedConvIds
            )
        }
        if reuse.ok, let cid = reuse.convId {
            selectedConvId = cid
            dispatchMode = "reuse"
        } else if allowFolderMenu || forceNewConv {
            let beforeIds = Set(listSidebarConversations(mw).map(\.id))
            let snapshot = captureDesktopSnapshot(app: app, axApp: axApp, mw: mw)
            var restoreOutcome: (restored: Bool, steps: [String], elapsedSec: Double)? = nil
            func ensureRestored() -> (restored: Bool, steps: [String], elapsedSec: Double) {
                if let existing = restoreOutcome { return existing }
                let r = restoreDesktopAfterFolderMenu(snapshot: snapshot, app: app, axApp: axApp)
                restoreOutcome = r
                return r
            }
            guard startNewTask(axApp, mw) else {
                let r = ensureRestored()
                return AXDriverResult(ok: false, code: 12, error: "未能新建对话或切换到 Gemini 任务模式", prevApp: snapshot.prevAppName, desktopRestored: r.restored, geminiPrevState: snapshot.geminiPrevState, restoreSteps: r.steps, restoreSec: r.elapsedSec)
            }
            let conn = connectFolderViaMenu(axApp, targetDir: absDir, preferredMountDir: resolvedMount)
            let r = ensureRestored()
            if !conn.ok {
                return AXDriverResult(ok: false, code: 13, error: conn.error ?? "连接项目文件夹失败", folderMode: conn.mode, mountDir: conn.mountDir, targetDir: absDir, prevApp: snapshot.prevAppName, desktopRestored: r.restored, geminiPrevState: snapshot.geminiPrevState, restoreSteps: r.steps, restoreSec: r.elapsedSec)
            }
            folderMode = conn.mode
            dispatchMode = "new_menu"
            let sent = inputAndSendPromptBackground(axApp, prompt: prompt, skipPostWait: skipPostWait)
            if !sent.ok {
                return AXDriverResult(ok: false, code: 14, error: sent.error ?? "发送任务失败", folderMode: folderMode, mountDir: conn.mountDir, targetDir: absDir, prevApp: snapshot.prevAppName, backupSkipped: sent.backupSkipped, dispatchMode: dispatchMode, desktopRestored: r.restored, geminiPrevState: snapshot.geminiPrevState, restoreSteps: r.steps, restoreSec: r.elapsedSec, maybeSent: sent.maybeSent)
            }
            var newCid = ""
            _ = waitUntil(timeoutSec: 3.0, intervalMs: 120) {
                guard let w2 = getMainWindow(axApp) else { return false }
                if let added = listSidebarConversations(w2).first(where: { !beforeIds.contains($0.id) }) {
                    newCid = added.id
                    return true
                }
                return false
            }
            return AXDriverResult(
                ok: true,
                code: 0,
                message: "任务已通过菜单新建会话派发到 Gemini.app",
                folderMode: folderMode,
                mountDir: conn.mountDir,
                targetDir: absDir,
                prevApp: snapshot.prevAppName,
                backupSkipped: sent.backupSkipped,
                convID: newCid,
                dispatchMode: dispatchMode,
                desktopRestored: r.restored,
                geminiPrevState: snapshot.geminiPrevState,
                restoreSteps: r.steps,
                restoreSec: r.elapsedSec
            )
        } else {
            let allBusy = !preferredConvIds.isEmpty && reuse.skippedBusyCount > 0
            return AXDriverResult(
                ok: false,
                code: 13,
                error: reuse.error ?? "未找到可复用的空闲已挂载会话，请先在 Gemini Helper 的「Agent 派活」页预建会话。",
                folderMode: folderMode,
                mountDir: resolvedMount,
                targetDir: absDir,
                prevApp: prevName,
                dispatchMode: "reuse_failed",
                poolAllBusy: allBusy
            )
        }

        let sent = inputAndSendPromptBackground(axApp, prompt: prompt, skipPostWait: skipPostWait)
        if !sent.ok {
            return AXDriverResult(
                ok: false,
                code: 14,
                error: sent.error ?? "发送任务失败",
                folderMode: folderMode,
                mountDir: resolvedMount,
                targetDir: absDir,
                prevApp: prevName,
                backupSkipped: sent.backupSkipped,
                convID: selectedConvId,
                dispatchMode: dispatchMode,
                maybeSent: sent.maybeSent
            )
        }
        return AXDriverResult(
            ok: true,
            code: 0,
            message: "任务已零弹窗复用会话后台派发",
            folderMode: folderMode,
            mountDir: resolvedMount,
            targetDir: absDir,
            prevApp: prevName,
            backupSkipped: sent.backupSkipped,
            convID: selectedConvId,
            dispatchMode: dispatchMode
        )
    }

    func convStatus(convID: String, allowToolConfirmation: Bool = false) -> AXDriverResult {
        guard AXIsProcessTrusted() else {
            return AXDriverResult(ok: false, code: 10, error: "缺少 macOS 辅助功能权限", convID: convID)
        }
        guard let app = getGeminiApp() else {
            return AXDriverResult(ok: true, code: 0, message: "Gemini.app 未运行", geminiRunning: false, convID: convID, convFound: false)
        }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        guard ensureSidebarVisible(axApp), getMainWindow(axApp) != nil else {
            // 锁屏或窗口暂不可读时不能断言会话丢失，交由轮询等待恢复
            return AXDriverResult(ok: false, code: 11, error: "未能读取 Gemini 主窗口或侧边栏（可能锁屏）", geminiRunning: true, convID: convID, convFound: false)
        }
        let search = findSidebarConversationWithScroll(axApp, convId: convID)
        defer {
            _ = restoreSidebarScrollPosition(axApp, scrollBefore: search.scrollBefore, didScroll: search.scrolled)
        }
        guard let item = search.item else {
            return AXDriverResult(ok: true, code: 0, message: "侧边栏未找到该会话", geminiRunning: true, convID: convID, convFound: false)
        }

        let needsAttention = isSidebarItemNeedsAttention(item.desc)
        let sidebarBusy = isSidebarItemBusy(item.desc)
        let sel = isElementOrRowSelected(item.element)
        let isSelected = sel.btnSelected || sel.btnValueSelected || sel.parentRowSelected
        var toolAllowed: String? = nil

        if needsAttention && allowToolConfirmation {
            if !isSelected { axPress(item.element) }
            let selected = waitUntil(timeoutSec: Self.convSwitchTimeoutSec) {
                guard let window = getMainWindow(axApp),
                      let current = findSidebarConversationById(window, convId: convID) else { return false }
                let st = isElementOrRowSelected(current.element)
                return st.btnSelected || st.btnValueSelected || st.parentRowSelected
            }
            if selected, let window = getMainWindow(axApp) {
                // 网络访问确认暂时停用，只自动处理标准工具运行确认
                toolAllowed = performAllowToolConfirmation(window)
            }
        }

        let mwNow = getMainWindow(axApp)
        let stopRoot = mwNow.flatMap { findContentContainer($0) } ?? mwNow
        let stopDepth = (mwNow != nil && stopRoot === mwNow!) ? 18 : 14
        let hasStop = (isSelected && stopRoot != nil)
            ? (axFind(stopRoot!, maxDepth: stopDepth, pred: { axString($0, "AXIdentifier") == "stop_button" }) != nil)
            : false
        let inProgress = sidebarBusy || hasStop

        return AXDriverResult(
            ok: true,
            code: 0,
            message: needsAttention ? "会话需要注意" : (inProgress ? "会话进行中" : "会话已停止"),
            geminiRunning: true,
            convID: convID,
            convFound: true,
            inProgress: inProgress,
            needsAttention: needsAttention,
            sidebarBusy: sidebarBusy,
            hasStopButton: hasStop,
            sidebarDesc: item.desc,
            toolAllowed: toolAllowed
        )
    }

    func continueConv(convID: String, mountDir: String, prompt: String) -> AXDriverResult {
        guard AXIsProcessTrusted() else {
            return AXDriverResult(ok: false, code: 10, error: "缺少 macOS 辅助功能权限", convID: convID)
        }
        let mountCanonical = Self.canonicalPath(mountDir)
        guard let app = getGeminiApp() else {
            return AXDriverResult(ok: false, code: 11, error: "Gemini.app 未运行，无法续跑", convID: convID)
        }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        guard ensureSidebarVisible(axApp), getMainWindow(axApp) != nil else {
            return AXDriverResult(ok: false, code: 11, error: "未能读取 Gemini 主窗口或侧边栏，无法续跑", convID: convID)
        }
        dismissStaleDialogs(axApp)

        let search = findSidebarConversationWithScroll(axApp, convId: convID)
        defer {
            _ = restoreSidebarScrollPosition(axApp, scrollBefore: search.scrollBefore, didScroll: search.scrolled)
        }
        guard let foundItem = search.item else {
            return AXDriverResult(ok: false, code: 13, error: "防串话护栏拦截：侧边栏未找到会话 \(convID)", mountDir: mountCanonical, convID: convID, convFound: false)
        }
        let btnNow = foundItem.element
        let descNow = axString(btnNow, kAXDescriptionAttribute)
        if isSidebarItemNeedsAttention(descNow) {
            return AXDriverResult(ok: true, code: 0, message: "会话需要注意，跳过续跑", mountDir: mountCanonical, convID: convID, convFound: true, needsAttention: true, sidebarDesc: descNow, continued: false)
        }
        if isSidebarItemBusy(descNow) {
            return AXDriverResult(ok: true, code: 0, message: "会话仍在进行中，跳过续跑", mountDir: mountCanonical, convID: convID, convFound: true, inProgress: true, sidebarBusy: true, sidebarDesc: descNow, continued: false)
        }

        let allConnected = Self.readAuthorizedConnectedFolders()
        let pressErr = axPress(btnNow)
        if pressErr != .success {
            let alreadySelected = getMainWindow(axApp).map {
                isSidebarConversationAlreadySelected(btnNow, convId: convID, window: $0, mountCanonical: mountCanonical, allConnected: allConnected)
            } ?? false
            if !alreadySelected {
                return AXDriverResult(ok: false, code: 14, error: "后台切换到会话 \(convID) 失败（AXError \(pressErr.rawValue)）", mountDir: mountCanonical, convID: convID, convFound: true)
            }
        }

        let settled = waitUntil(timeoutSec: Self.convSwitchTimeoutSec, intervalMs: 60) {
            guard let w2 = getMainWindow(axApp) else { return false }
            return findComposerTextArea(w2) != nil
        }
        guard settled else {
            return AXDriverResult(ok: false, code: 14, error: "切换到会话 \(convID) 后等待输入框就绪超时", mountDir: mountCanonical, convID: convID, convFound: true)
        }
        usleep(120_000)

        guard let wCheck = getMainWindow(axApp) else {
            return AXDriverResult(ok: false, code: 11, error: "切换会话后主窗口句柄失效", convID: convID)
        }
        if axFind(wCheck, maxDepth: 18, pred: { axString($0, "AXIdentifier") == "stop_button" }) != nil {
            return AXDriverResult(ok: true, code: 0, message: "正文检测到 stop_button，会话仍在进行中", mountDir: mountCanonical, convID: convID, convFound: true, inProgress: true, hasStopButton: true, sidebarDesc: descNow, continued: false)
        }
        if findBackupLimitContinueButton(wCheck) != nil {
            if dismissBackupLimitCardIfPresent(axApp, waitTimeoutSec: 0.0) {
                return AXDriverResult(ok: true, code: 0, message: "已后台点击备份上限提示继续", mountDir: mountCanonical, backupSkipped: true, convID: convID, convFound: true, inProgress: true, sidebarDesc: descNow, continued: false)
            }
        }
        var mountVerified = conversationMatchesMountDir(wCheck, mountCanonical: mountCanonical, allConnected: allConnected, requireAutomated: false) &&
            conversationBodyHasMountPath(wCheck, mountCanonical: mountCanonical)
        if !mountVerified {
            // 旧会话消息可能异步渲染，稍等再复核目录芯片与挂载路径
            mountVerified = waitUntil(timeoutSec: 2.0, intervalMs: 150) {
                guard let wRetry = getMainWindow(axApp) else { return false }
                return conversationMatchesMountDir(wRetry, mountCanonical: mountCanonical, allConnected: allConnected, requireAutomated: false) &&
                    conversationBodyHasMountPath(wRetry, mountCanonical: mountCanonical)
            }
        }
        if !mountVerified {
            return AXDriverResult(ok: false, code: 13, error: "防串话护栏拦截：会话 \(convID) 正文未包含挂载路径 \(mountCanonical)", mountDir: mountCanonical, convID: convID, convFound: true)
        }
        if !isConversationIdleAndReady(wCheck) {
            return AXDriverResult(ok: false, code: 14, error: "会话 \(convID) 当前输入框不可用", mountDir: mountCanonical, convID: convID, convFound: true)
        }
        if readComposerDraft(wCheck) != nil {
            return AXDriverResult(ok: false, code: 14, error: "草稿保护拦截：会话 \(convID) 输入框存在未发送草稿，已跳过发送", mountDir: mountCanonical, convID: convID, convFound: true)
        }
        let sent = inputAndSendPromptBackground(axApp, prompt: prompt)
        if !sent.ok {
            return AXDriverResult(ok: false, code: 14, error: sent.error ?? "在原会话发送提示失败", mountDir: mountCanonical, backupSkipped: sent.backupSkipped, convID: convID, convFound: true, maybeSent: sent.maybeSent)
        }
        return AXDriverResult(ok: true, code: 0, message: "已在原会话发送提示", mountDir: mountCanonical, backupSkipped: sent.backupSkipped, convID: convID, convFound: true, sidebarDesc: descNow, continued: true)
    }

    func stopConv(convID: String, waitSec: Double = 6.0) -> AXDriverResult {
        guard AXIsProcessTrusted() else {
            return AXDriverResult(ok: false, code: 10, error: "缺少 macOS 辅助功能权限", convID: convID)
        }
        guard let app = getGeminiApp() else {
            return AXDriverResult(ok: false, code: 11, error: "Gemini.app 未运行", convID: convID)
        }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        guard ensureSidebarVisible(axApp), getMainWindow(axApp) != nil else {
            return AXDriverResult(ok: false, code: 11, error: "未能读取 Gemini 主窗口或侧边栏", convID: convID)
        }
        let search = findSidebarConversationWithScroll(axApp, convId: convID)
        defer {
            _ = restoreSidebarScrollPosition(axApp, scrollBefore: search.scrollBefore, didScroll: search.scrolled)
        }
        guard let foundItem = search.item else {
            return AXDriverResult(ok: false, code: 13, error: "侧边栏未找到会话 \(convID)", convID: convID, convFound: false)
        }
        let btnNow = foundItem.element
        let sel0 = isElementOrRowSelected(btnNow)
        if !(sel0.btnSelected || sel0.btnValueSelected || sel0.parentRowSelected) {
            axPress(btnNow)
            let selected = waitUntil(timeoutSec: Self.convSwitchTimeoutSec) {
                guard let mw = getMainWindow(axApp),
                      let current = listSidebarConversations(mw).first(where: { $0.id == convID }) else { return false }
                let st = isElementOrRowSelected(current.element)
                return st.btnSelected || st.btnValueSelected || st.parentRowSelected
            }
            guard selected else {
                return AXDriverResult(ok: false, code: 14, error: "未确认已切到目标会话", convID: convID)
            }
        }
        guard let mw = getMainWindow(axApp) else {
            return AXDriverResult(ok: false, code: 11, error: "切换会话后主窗口句柄失效", convID: convID, convFound: true)
        }
        let stopBtn = axFind(mw, maxDepth: 18, pred: { axString($0, "AXIdentifier") == "stop_button" })
        let descBefore = axString(btnNow, kAXDescriptionAttribute)
        if stopBtn == nil && !isSidebarItemBusy(descBefore) {
            return AXDriverResult(ok: true, code: 0, message: "会话已处于停止状态", convID: convID, convFound: true, sidebarDesc: descBefore, stopped: true)
        }
        if let sbtn = stopBtn {
            let perr = axPress(sbtn)
            if perr != .success {
                return AXDriverResult(ok: false, code: 14, error: "点击 stop_button 失败（AXError \(perr.rawValue)）", convID: convID, convFound: true, inProgress: true, hasStopButton: true)
            }
        }
        let stoppedOk = waitUntil(timeoutSec: waitSec, intervalMs: 200) {
            guard let wNow = getMainWindow(axApp) else { return false }
            let hasStopNow = axFind(wNow, maxDepth: 18, pred: { axString($0, "AXIdentifier") == "stop_button" }) != nil
            let descNow = axString(btnNow, kAXDescriptionAttribute)
            return !hasStopNow && !isSidebarItemBusy(descNow)
        }
        let descAfter = axString(btnNow, kAXDescriptionAttribute)
        if stoppedOk {
            return AXDriverResult(ok: true, code: 0, message: "已停止会话", convID: convID, convFound: true, sidebarDesc: descAfter, stopped: true)
        }
        return AXDriverResult(ok: false, code: 14, error: "点击停止后超时，会话仍在运行", convID: convID, convFound: true, inProgress: true, hasStopButton: true, sidebarDesc: descAfter, stopped: false)
    }

    func dismissBackupPrompt() -> AXDriverResult {
        guard AXIsProcessTrusted() else {
            return AXDriverResult(ok: false, code: 10, error: "缺少 macOS 辅助功能权限")
        }
        guard let app = getGeminiApp() else {
            return AXDriverResult(ok: true, code: 0, geminiRunning: false, backupSkipped: false)
        }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        guard getMainWindow(axApp) != nil else {
            return AXDriverResult(ok: true, code: 0, geminiRunning: true, backupSkipped: false)
        }
        let skipped = dismissBackupLimitCardIfPresent(axApp, waitTimeoutSec: 0.0)
        return AXDriverResult(ok: true, code: 0, geminiRunning: true, backupSkipped: skipped)
    }

    func hasMainWindowReady() -> Bool {
        guard AXIsProcessTrusted(), let app = getGeminiApp() else { return false }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        return getMainWindow(axApp) != nil
    }

    static func isNonEmptyDraft(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func isGeminiFrontmost() -> Bool {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Self.geminiBundleID
    }

    /// 只读检查当前主窗口输入框是否存在未发送草稿，不切换会话、不修改焦点。
    func currentWindowUnsentDraft() -> String? {
        guard AXIsProcessTrusted(), let app = getGeminiApp() else { return nil }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        guard let mw = getMainWindow(axApp) else { return nil }
        return readComposerDraft(mw)
    }

    // MARK: - Low-Level AX Primitives

    private func axAttr(_ el: AXUIElement, _ name: String) -> AnyObject? {
        var val: AnyObject?
        let err = AXUIElementCopyAttributeValue(el, name as CFString, &val)
        return err == .success ? val : nil
    }

    private func axString(_ el: AXUIElement, _ name: String) -> String {
        axAttr(el, name) as? String ?? ""
    }

    private func axBool(_ el: AXUIElement, _ name: String) -> Bool? {
        if let b = axAttr(el, name) as? Bool { return b }
        if let n = axAttr(el, name) as? NSNumber { return n.boolValue }
        return nil
    }

    private func axDouble(_ el: AXUIElement, _ name: String) -> Double? {
        if let n = axAttr(el, name) as? NSNumber { return n.doubleValue }
        if let d = axAttr(el, name) as? Double { return d }
        if let s = axAttr(el, name) as? String, let d = Double(s) { return d }
        return nil
    }

    private func axChildren(_ el: AXUIElement) -> [AXUIElement] {
        axAttr(el, kAXChildrenAttribute) as? [AXUIElement] ?? []
    }

    private func axActions(_ el: AXUIElement) -> [String] {
        var names: CFArray?
        let err = AXUIElementCopyActionNames(el, &names)
        return (err == .success && names != nil) ? (names as! [String]) : []
    }

    private func axParent(_ el: AXUIElement) -> AXUIElement? {
        guard let obj = axAttr(el, kAXParentAttribute) else { return nil }
        return (obj as! AXUIElement)
    }

    private func axFrame(_ el: AXUIElement) -> CGRect? {
        var pt = CGPoint.zero
        var sz = CGSize.zero
        guard let pVal = axAttr(el, kAXPositionAttribute),
              let sVal = axAttr(el, kAXSizeAttribute) else { return nil }
        guard AXValueGetValue(pVal as! AXValue, .cgPoint, &pt),
              AXValueGetValue(sVal as! AXValue, .cgSize, &sz) else { return nil }
        return CGRect(origin: pt, size: sz)
    }

    private func axFind(_ el: AXUIElement, maxDepth: Int = defaultMaxAXDepth, depth: Int = 0, pred: (AXUIElement) -> Bool) -> AXUIElement? {
        if pred(el) { return el }
        if depth >= maxDepth { return nil }
        for c in axChildren(el) {
            if let f = axFind(c, maxDepth: maxDepth, depth: depth + 1, pred: pred) {
                return f
            }
        }
        return nil
    }

    private func axFindAll(_ el: AXUIElement, maxDepth: Int = defaultMaxAXDepth, depth: Int = 0, pred: (AXUIElement) -> Bool, out: inout [AXUIElement]) {
        if pred(el) { out.append(el) }
        if depth >= maxDepth { return }
        for c in axChildren(el) {
            axFindAll(c, maxDepth: maxDepth, depth: depth + 1, pred: pred, out: &out)
        }
    }

    @discardableResult
    private func axPress(_ el: AXUIElement) -> AXError {
        AXUIElementPerformAction(el, kAXPressAction as CFString)
    }

    @discardableResult
    private func axCancel(_ el: AXUIElement) -> AXError {
        AXUIElementPerformAction(el, kAXCancelAction as CFString)
    }

    private func waitUntil(timeoutSec: Double, intervalMs: UInt32 = defaultPollIntervalMs, _ cond: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSec)
        while Date() < deadline {
            if cond() { return true }
            usleep(intervalMs * 1000)
        }
        return cond()
    }

    private func runProcess(_ path: String, _ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            p.waitUntilExit()
            return p.terminationStatus
        } catch {
            return -1
        }
    }

    private func getGeminiApp() -> NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: Self.geminiBundleID).first
    }

    private func ensureGeminiRunning() -> NSRunningApplication? {
        if let app = getGeminiApp() { return app }
        guard FileManager.default.fileExists(atPath: Self.geminiAppPath) else { return nil }
        _ = runProcess("/usr/bin/open", ["-g", "-j", "-a", Self.geminiAppPath])
        _ = waitUntil(timeoutSec: Self.appLaunchTimeoutSec, intervalMs: 250) { getGeminiApp() != nil }
        usleep(800_000)
        return getGeminiApp()
    }

    private func getMainWindow(_ axApp: AXUIElement) -> AXUIElement? {
        let rawWindows = axAttr(axApp, kAXWindowsAttribute) as? [AXUIElement] ?? []
        // AX 异常时 kAXWindowsAttribute 可能返回应用自身等非窗口元素，只保留真正的 AXWindow
        let windows = rawWindows.filter { axString($0, kAXRoleAttribute) == "AXWindow" }
        let candidates = windows.filter { w in
            let sub = axString(w, kAXSubroleAttribute)
            let id = axString(w, "AXIdentifier")
            if !sub.isEmpty && sub != "AXStandardWindow" { return false }
            if id == "open-panel" { return false }
            if let f = axFrame(w), f.height < Self.mainWindowMinHeight { return false }
            return true
        }
        if let main = candidates.first(where: {
            let t = axString($0, kAXTitleAttribute)
            return t == "Gemini" || t.hasPrefix("Gemini -") || t.hasPrefix("Gemini –")
        }) {
            return main
        }
        if let best = candidates.max(by: { a, b in
            let fa = axFrame(a) ?? .zero
            let fb = axFrame(b) ?? .zero
            return (fa.width * fa.height) < (fb.width * fb.height)
        }) {
            return best
        }
        // 回退：kAXWindowsAttribute 不可用时尝试主窗口/聚焦窗口属性
        for attr in [kAXMainWindowAttribute, kAXFocusedWindowAttribute] {
            if let obj = axAttr(axApp, attr), CFGetTypeID(obj) == AXUIElementGetTypeID() {
                let w = obj as! AXUIElement
                if axString(w, kAXRoleAttribute) == "AXWindow" {
                    let sub = axString(w, kAXSubroleAttribute)
                    if sub.isEmpty || sub == "AXStandardWindow" {
                        return w
                    }
                }
            }
        }
        return nil
    }

    /// 获取主窗口失败时，把 Gemini 的 AX 窗口概况写入 mcp.log 便于排查。
    private func logAXWindowDiagnostics(_ axApp: AXUIElement) {
        let windows = axAttr(axApp, kAXWindowsAttribute) as? [AXUIElement] ?? []
        var parts: [String] = []
        for w in windows {
            let role = axString(w, kAXRoleAttribute)
            let sub = axString(w, kAXSubroleAttribute)
            let id = axString(w, "AXIdentifier")
            let title = axString(w, kAXTitleAttribute)
            let h = axFrame(w)?.height ?? -1
            parts.append("role=\(role) sub=\(sub) id=\(id) title=\(title.prefix(30)) h=\(h)")
        }
        var extra = ""
        for (name, attr) in [("main", kAXMainWindowAttribute), ("focused", kAXFocusedWindowAttribute)] {
            if let obj = axAttr(axApp, attr), CFGetTypeID(obj) == AXUIElementGetTypeID() {
                let el = obj as! AXUIElement
                extra += " \(name)=(role=\(axString(el, kAXRoleAttribute)) title=\(axString(el, kAXTitleAttribute).prefix(20)))"
            } else {
                extra += " \(name)=nil"
            }
        }
        PrivateStorage.logMCP(component: "ax", message: "AX 窗口诊断: count=\(windows.count) [\(parts.joined(separator: " | "))]\(extra)", stateDir: PrivateStorage.defaultStateDir)
    }

    private func getOpenPanel(_ axApp: AXUIElement) -> AXUIElement? {
        let windows = axAttr(axApp, kAXWindowsAttribute) as? [AXUIElement] ?? []
        return windows.first { axString($0, "AXIdentifier") == "open-panel" }
    }

    private func ensureMainWindow(_ axApp: AXUIElement, app: NSRunningApplication) -> AXUIElement? {
        if let mw = getMainWindow(axApp) { return mw }
        let wasHidden = app.isHidden
        var created = false
        if let mb = axAttr(axApp, kAXMenuBarAttribute) {
            let openTitles = Set(["打开应用", "Open App", "Open Gemini"])
            if let openItem = axFind(mb as! AXUIElement, maxDepth: 4, pred: { openTitles.contains(axString($0, kAXTitleAttribute)) }) {
                axPress(openItem)
                created = waitUntil(timeoutSec: Self.windowAppearTimeoutSec, intervalMs: 120) { getMainWindow(axApp) != nil }
            }
        }
        if !created {
            _ = runProcess("/usr/bin/open", ["-g", "googlegemini://newchat"])
            _ = waitUntil(timeoutSec: 8.0, intervalMs: 150) { getMainWindow(axApp) != nil }
        }
        guard let mw = getMainWindow(axApp) else {
            logAXWindowDiagnostics(axApp)
            return nil
        }
        if wasHidden {
            _ = AXUIElementSetAttributeValue(axApp, kAXHiddenAttribute as CFString, kCFBooleanTrue)
        } else {
            _ = AXUIElementSetAttributeValue(mw, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
        }
        return getMainWindow(axApp) ?? mw
    }

    private func dismissStaleDialogs(_ axApp: AXUIElement) {
        if let mw = getMainWindow(axApp),
           let menu = axFind(mw, maxDepth: 15, pred: { axString($0, kAXRoleAttribute) == "AXMenu" }) {
            axCancel(menu)
            _ = waitUntil(timeoutSec: 1.5, intervalMs: 50) {
                guard let w = getMainWindow(axApp) else { return true }
                return axFind(w, maxDepth: 15, pred: { axString($0, kAXRoleAttribute) == "AXMenu" }) == nil
            }
        }
        if let panel = getOpenPanel(axApp),
           let cancelBtn = axFind(panel, maxDepth: 6, pred: { axString($0, "AXIdentifier") == "CancelButton" }) {
            axPress(cancelBtn)
            _ = waitUntil(timeoutSec: 2.0) { getOpenPanel(axApp) == nil }
        }
        if let mw = getMainWindow(axApp),
           let sheet = axFind(mw, maxDepth: 4, pred: { axString($0, kAXRoleAttribute) == "AXSheet" }),
           let cancelBtn = axFind(sheet, maxDepth: 6, pred: {
               axString($0, "AXIdentifier") == "action-button-2" ||
               axString($0, kAXDescriptionAttribute) == "取消" ||
               axString($0, kAXDescriptionAttribute) == "Cancel"
           }) {
            axPress(cancelBtn)
            _ = waitUntil(timeoutSec: 2.0) {
                axFind(mw, maxDepth: 4, pred: { axString($0, kAXRoleAttribute) == "AXSheet" }) == nil
            }
        }
    }

    private func findComposerTextArea(_ mw: AXUIElement) -> AXUIElement? {
        axFind(mw, maxDepth: 20, pred: { el in
            guard axString(el, kAXRoleAttribute) == "AXTextArea" else { return false }
            let desc = axString(el, kAXDescriptionAttribute)
            let help = axString(el, kAXHelpAttribute)
            return desc.contains("分配任务") || desc.contains("接下来做什么") || desc.contains("问问") ||
                   desc.contains("Assign") || desc.contains("Ask") || desc.lowercased().contains("what's next") ||
                   help.contains("Gemini") || !desc.isEmpty
        }) ?? axFind(mw, maxDepth: 20, pred: { axString($0, kAXRoleAttribute) == "AXTextArea" })
    }

    private func findFolderButton(_ mw: AXUIElement) -> AXUIElement? {
        axFind(mw, maxDepth: 15, pred: { el in
            guard axString(el, kAXRoleAttribute) == "AXButton" else { return false }
            let d = axString(el, kAXDescriptionAttribute)
            return d == "文件夹" || d == "Folders" || d == "Folder"
        })
    }

    /// Gemini 在会话选择多个文件夹时把芯片显示为「<主文件夹> +N」，这里同时匹配单文件夹与多文件夹标签。
    private static func folderChipLabelMatches(_ label: String, expectedName: String) -> Bool {
        let l = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let e = expectedName.trimmingCharacters(in: .whitespacesAndNewlines)
        if l == e { return true }
        let prefix = e + " +"
        if l.hasPrefix(prefix) {
            let rest = l.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
            return !rest.isEmpty && rest.allSatisfy { $0.isNumber }
        }
        return false
    }

    private func hasRemoveFolderButton(_ mw: AXUIElement) -> Bool {
        axFind(mw, maxDepth: 15, pred: { el in
            guard axString(el, kAXRoleAttribute) == "AXButton" else { return false }
            let h = axString(el, kAXHelpAttribute)
            let d = axString(el, kAXDescriptionAttribute)
            return h == "移除此选择" || h == "Remove this selection" || (d == "移除" && h.contains("选择"))
        }) != nil
    }

    private func hasExactFolderChip(_ mw: AXUIElement, expectedName: String) -> Bool {
        guard hasRemoveFolderButton(mw) else { return false }
        return axFind(mw, maxDepth: 15, pred: { el in
            guard axString(el, kAXRoleAttribute) == "AXButton" else { return false }
            let d = axString(el, kAXDescriptionAttribute)
            let h = axString(el, kAXHelpAttribute)
            return Self.folderChipLabelMatches(d, expectedName: expectedName) && Self.folderChipLabelMatches(h, expectedName: expectedName)
        }) != nil
    }

    private func hasSelectedFolderChip(_ mw: AXUIElement, expectedName: String) -> Bool {
        axFind(mw, maxDepth: 15, pred: { el in
            guard axString(el, kAXRoleAttribute) == "AXButton" else { return false }
            let d = axString(el, kAXDescriptionAttribute)
            let h = axString(el, kAXHelpAttribute)
            let chipMatch = Self.folderChipLabelMatches(d, expectedName: expectedName) && Self.folderChipLabelMatches(h, expectedName: expectedName)
            return chipMatch || h == "移除此选择" || h == "Remove this selection"
        }) != nil
    }

    private func isInTaskMode(_ mw: AXUIElement) -> Bool {
        if findFolderButton(mw) != nil || hasRemoveFolderButton(mw) { return true }
        if let ta = findComposerTextArea(mw) {
            let d = axString(ta, kAXDescriptionAttribute)
            if d.contains("分配任务") || d.lowercased().contains("assign") || d.lowercased().contains("task") {
                return true
            }
        }
        if let btn = axFind(mw, maxDepth: 15, pred: { axString($0, "AXIdentifier") == "chat-input-mode-assign" }) {
            let h = axString(btn, kAXHelpAttribute)
            if h.contains("切换到对话") || h.lowercased().contains("switch to chat") { return true }
        }
        return false
    }

    private struct SidebarConvItem {
        var id: String
        var desc: String
        var element: AXUIElement
    }

    private func findSplitGroupChildren(_ mw: AXUIElement) -> [AXUIElement] {
        guard let split = axFind(mw, maxDepth: 4, pred: { axString($0, kAXRoleAttribute) == "AXSplitGroup" }) else {
            return []
        }
        return axChildren(split)
    }

    private func findSidebarContainer(_ mw: AXUIElement) -> AXUIElement? {
        findSplitGroupChildren(mw).first
    }

    private func findContentContainer(_ mw: AXUIElement) -> AXUIElement? {
        let groups = findSplitGroupChildren(mw).filter { axString($0, kAXRoleAttribute) == "AXGroup" }
        // 结构通常是 [侧边栏 AXGroup, AXSplitter, 内容区 AXGroup]
        return groups.last
    }

    /// 读取侧边栏当前实际存在的会话 ID；无法读取时返回 nil（避免误删池记录）。
    func existingSidebarConversationIDs(openSidebar: Bool = false) -> Set<String>? {
        guard AXIsProcessTrusted(), let app = getGeminiApp() else { return nil }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        guard let mw = getMainWindow(axApp) else { return nil }
        var ids = Set(listSidebarConversations(mw).map(\.id))
        if ids.isEmpty && openSidebar {
            guard ensureSidebarVisible(axApp), let mw2 = getMainWindow(axApp) else { return nil }
            ids = Set(listSidebarConversations(mw2).map(\.id))
        }
        return ids.isEmpty ? nil : ids
    }

    private func listSidebarConversations(_ mw: AXUIElement) -> [SidebarConvItem] {
        let root = findSidebarContainer(mw) ?? mw
        let depthLimit = (root === mw) ? 16 : 12
        var buttons: [AXUIElement] = []
        axFindAll(root, maxDepth: depthLimit, pred: { el in
            axString(el, kAXRoleAttribute) == "AXButton" &&
            axString(el, "AXIdentifier").hasPrefix("sidebar.conversation.")
        }, out: &buttons)
        return buttons.map { btn in
            SidebarConvItem(id: axString(btn, "AXIdentifier"), desc: axString(btn, kAXDescriptionAttribute), element: btn)
        }
    }

    private func findSidebarConversationById(_ mw: AXUIElement, convId: String) -> SidebarConvItem? {
        let root = findSidebarContainer(mw) ?? mw
        let depthLimit = (root === mw) ? 16 : 12
        guard let btn = axFind(root, maxDepth: depthLimit, pred: { el in
            axString(el, kAXRoleAttribute) == "AXButton" && axString(el, "AXIdentifier") == convId
        }) else { return nil }
        return SidebarConvItem(id: convId, desc: axString(btn, kAXDescriptionAttribute), element: btn)
    }

    private func hasAnySidebarConversation(_ mw: AXUIElement) -> Bool {
        let root = findSidebarContainer(mw) ?? mw
        let depthLimit = (root === mw) ? 16 : 12
        return axFind(root, maxDepth: depthLimit, pred: { el in
            axString(el, kAXRoleAttribute) == "AXButton" &&
            axString(el, "AXIdentifier").hasPrefix("sidebar.conversation.")
        }) != nil
    }

    private func ensureSidebarVisible(_ axApp: AXUIElement) -> Bool {
        guard let mw = getMainWindow(axApp) else { return false }
        if hasAnySidebarConversation(mw) { return true }
        if let toggle = axFind(mw, maxDepth: 10, pred: { axString($0, "AXIdentifier") == "sidebar_toggle" }) {
            axPress(toggle)
            return waitUntil(timeoutSec: Self.sidebarToggleTimeoutSec, intervalMs: 80) {
                guard let w = getMainWindow(axApp) else { return false }
                return hasAnySidebarConversation(w)
            }
        }
        logAXWindowDiagnostics(axApp)
        if let w = getMainWindow(axApp) {
            PrivateStorage.logMCP(component: "ax", message: "侧边栏不可见: mw title=\(axString(w, kAXTitleAttribute)) frame=\(String(describing: axFrame(w)))", stateDir: PrivateStorage.defaultStateDir)
            var lines: [String] = []
            dumpAXTree(w, maxDepth: 8, lines: &lines)
            PrivateStorage.logMCP(component: "ax", message: "mw AX 树(\(lines.count) 行):\n" + lines.prefix(80).joined(separator: "\n"), stateDir: PrivateStorage.defaultStateDir)
        }
        return false
    }

    private func isSidebarItemNeedsAttention(_ desc: String) -> Bool {
        desc.contains("需要注意") || desc.lowercased().contains("needs attention")
    }

    private func isSidebarItemBusy(_ desc: String) -> Bool {
        let lower = desc.lowercased()
        return desc.contains("进行中") || desc.contains("正在") || lower.contains("in progress") || lower.contains("running")
    }

    private func isSidebarItemBusyOrNeedsAttention(_ desc: String) -> Bool {
        isSidebarItemBusy(desc) || isSidebarItemNeedsAttention(desc)
    }

    private func collectNonSidebarTexts(_ el: AXUIElement, maxDepth: Int = 20, depth: Int = 0, out: inout [String]) {
        if depth > maxDepth { return }
        let role = axString(el, kAXRoleAttribute)
        if role == "AXOutline" { return }
        if role == "AXHeading" || role == "AXStaticText" {
            let d = axString(el, kAXDescriptionAttribute)
            let v = axString(el, kAXValueAttribute)
            if !d.isEmpty { out.append(d) }
            if !v.isEmpty && v != d { out.append(v) }
        }
        for c in axChildren(el) {
            collectNonSidebarTexts(c, maxDepth: maxDepth, depth: depth + 1, out: &out)
        }
    }

    private func conversationMatchesMountDir(_ mw: AXUIElement, mountCanonical: String, allConnected: [String], requireAutomated: Bool = true) -> Bool {
        let mountBase = URL(fileURLWithPath: mountCanonical).lastPathComponent
        guard hasExactFolderChip(mw, expectedName: mountBase) else { return false }
        var texts: [String] = []
        collectNonSidebarTexts(mw, maxDepth: 20, out: &texts)
        let joined = texts.joined(separator: "\n")

        if requireAutomated {
            let isAutomated = joined.contains(".gemini-task/") ||
                joined.contains("项目工作目录是 ") ||
                joined.contains("[gapp-pool]") ||
                joined.contains("绝对路径 ")
            guard isAutomated else { return false }
        }

        let sameBaseOthers = allConnected.filter {
            $0 != mountCanonical && URL(fileURLWithPath: $0).lastPathComponent == mountBase
        }
        let mountMarkers = [mountCanonical + "/", mountCanonical + "）", mountCanonical + ")", "mount=" + mountCanonical]
        let hasPositive = mountMarkers.contains { joined.contains($0) }
        for other in sameBaseOthers {
            let otherMarkers = [other + "/", other + "）", other + ")", "mount=" + other]
            if otherMarkers.contains(where: { joined.contains($0) }) && !hasPositive {
                return false
            }
        }
        return sameBaseOthers.isEmpty ? true : hasPositive
    }

    private func conversationBodyHasMountPath(_ mw: AXUIElement, mountCanonical: String) -> Bool {
        var texts: [String] = []
        collectNonSidebarTexts(mw, maxDepth: 20, out: &texts)
        let joined = texts.joined(separator: "\n")
        let mountMarkers = [mountCanonical + "/", mountCanonical + "）", mountCanonical + ")", "mount=" + mountCanonical]
        return mountMarkers.contains { joined.contains($0) }
    }

    private func readComposerDraft(_ mw: AXUIElement) -> String? {
        guard let ta = findComposerTextArea(mw) else { return nil }
        let text = axString(ta, kAXValueAttribute)
        return Self.isNonEmptyDraft(text) ? text : nil
    }

    private func isConversationIdleAndReady(_ mw: AXUIElement) -> Bool {
        if axFind(mw, maxDepth: 18, pred: { axString($0, "AXIdentifier") == "stop_button" }) != nil { return false }
        if findBackupLimitContinueButton(mw) != nil { return false }
        guard let ta = findComposerTextArea(mw) else { return false }
        if let enabled = axBool(ta, kAXEnabledAttribute), !enabled { return false }
        return true
    }

    private func isElementOrRowSelected(_ btn: AXUIElement) -> (btnSelected: Bool, btnValueSelected: Bool, parentRowSelected: Bool) {
        let btnSel = (axBool(btn, kAXSelectedAttribute) == true)
        let valSel = (axBool(btn, kAXValueAttribute) == true) || (axString(btn, kAXValueAttribute) == "1")
        var rowSel = false
        var cur: AXUIElement? = btn
        for _ in 0..<3 {
            guard let parent = cur.flatMap({ axParent($0) }) else { break }
            let role = axString(parent, kAXRoleAttribute)
            if role == "AXRow" || role == "AXCell" || role == "AXGroup" {
                if axBool(parent, kAXSelectedAttribute) == true { rowSel = true; break }
            }
            if role == "AXOutline" || role == "AXScrollArea" { break }
            cur = parent
        }
        return (btnSel, valSel, rowSel)
    }

    private func isSidebarConversationAlreadySelected(
        _ btn: AXUIElement,
        convId: String,
        window mw: AXUIElement,
        mountCanonical: String,
        allConnected: [String]
    ) -> Bool {
        let sel = isElementOrRowSelected(btn)
        if sel.btnSelected || sel.btnValueSelected || sel.parentRowSelected { return true }
        let otherSelected = listSidebarConversations(mw).contains { item in
            if item.id == convId { return false }
            let o = isElementOrRowSelected(item.element)
            return o.btnSelected || o.btnValueSelected || o.parentRowSelected
        }
        let bodyMatches = findComposerTextArea(mw) != nil &&
            conversationMatchesMountDir(mw, mountCanonical: mountCanonical, allConnected: allConnected) &&
            conversationBodyHasMountPath(mw, mountCanonical: mountCanonical)
        return !otherSelected && bodyMatches
    }

    private func findSidebarScrollArea(_ mw: AXUIElement) -> AXUIElement? {
        if let sidebar = findSidebarContainer(mw),
           let area = axFind(sidebar, maxDepth: 6, pred: { axString($0, kAXRoleAttribute) == "AXScrollArea" }) {
            return area
        }
        return axFind(mw, maxDepth: 14, pred: { el in
            guard axString(el, kAXRoleAttribute) == "AXScrollArea" else { return false }
            return axFind(el, maxDepth: 4, pred: { axString($0, kAXRoleAttribute) == "AXOutline" }) != nil
        })
    }

    private func findSidebarVerticalScrollBar(_ mw: AXUIElement) -> AXUIElement? {
        guard let area = findSidebarScrollArea(mw) else { return nil }
        if let obj = axAttr(area, kAXVerticalScrollBarAttribute) { return (obj as! AXUIElement) }
        return axFind(area, maxDepth: 3, pred: {
            axString($0, kAXRoleAttribute) == "AXScrollBar" && axString($0, kAXOrientationAttribute) == "AXVerticalOrientation"
        })
    }

    private func readSidebarScrollPos(_ mw: AXUIElement) -> Double? {
        guard let sb = findSidebarVerticalScrollBar(mw) else { return nil }
        return axDouble(sb, kAXValueAttribute)
    }

    @discardableResult
    private func setSidebarScrollPos(_ mw: AXUIElement, value: Double) -> Bool {
        guard let sb = findSidebarVerticalScrollBar(mw) else { return false }
        let clamped = min(1.0, max(0.0, value))
        return AXUIElementSetAttributeValue(sb, kAXValueAttribute as CFString, NSNumber(value: clamped) as CFTypeRef) == .success
    }

    private struct SidebarScrollSearchResult {
        var item: SidebarConvItem?
        var scrolled: Bool
        var scrollBefore: Double?
    }

    private func findSidebarConversationWithScroll(_ axApp: AXUIElement, convId: String) -> SidebarScrollSearchResult {
        guard let mw = getMainWindow(axApp) else {
            return SidebarScrollSearchResult(item: nil, scrolled: false, scrollBefore: nil)
        }
        let scrollBefore = readSidebarScrollPos(mw)
        if let direct = findSidebarConversationById(mw, convId: convId) {
            return SidebarScrollSearchResult(item: direct, scrolled: false, scrollBefore: scrollBefore)
        }
        guard let origPos = scrollBefore else {
            return SidebarScrollSearchResult(item: nil, scrolled: false, scrollBefore: nil)
        }

        var targets: [Double] = []
        var pos = origPos + Self.sidebarScrollStep
        while pos < 1.0 && targets.count < Self.sidebarMaxScrollSteps {
            targets.append(pos)
            pos += Self.sidebarScrollStep
        }
        if origPos < 1.0 && targets.count < Self.sidebarMaxScrollSteps { targets.append(1.0) }
        if origPos > 0.0 && targets.count < Self.sidebarMaxScrollSteps {
            var topPos = 0.0
            while topPos < origPos && targets.count < Self.sidebarMaxScrollSteps {
                targets.append(topPos)
                topPos += Self.sidebarScrollStep
            }
        }

        var didScroll = false
        for target in targets {
            guard let wNow = getMainWindow(axApp), setSidebarScrollPos(wNow, value: target) else { break }
            didScroll = true
            usleep(Self.sidebarScrollSettleUs)
            guard let wAfter = getMainWindow(axApp) else { break }
            if let found = findSidebarConversationById(wAfter, convId: convId) {
                _ = AXUIElementPerformAction(found.element, "AXScrollToVisible" as CFString)
                return SidebarScrollSearchResult(item: found, scrolled: didScroll, scrollBefore: scrollBefore)
            }
        }
        return SidebarScrollSearchResult(item: nil, scrolled: didScroll, scrollBefore: scrollBefore)
    }

    private func restoreSidebarScrollPosition(_ axApp: AXUIElement, scrollBefore: Double?, didScroll: Bool) -> Double? {
        guard let mw = getMainWindow(axApp) else { return nil }
        if didScroll, let orig = scrollBefore {
            _ = setSidebarScrollPos(mw, value: orig)
            usleep(Self.sidebarScrollRestoreUs)
            if let wAfter = getMainWindow(axApp) { return readSidebarScrollPos(wAfter) }
        }
        return readSidebarScrollPos(mw)
    }

    private struct ReuseSelectionOutcome {
        var ok: Bool
        var convId: String?
        var skippedBusyCount: Int
        var error: String?
    }

    private func selectReusableMountedConversation(
        _ axApp: AXUIElement,
        mountCanonical: String,
        preferredConvIds: [String],
        excludedConvIds: Set<String>
    ) -> ReuseSelectionOutcome {
        guard ensureSidebarVisible(axApp), let mw = getMainWindow(axApp) else {
            return ReuseSelectionOutcome(ok: false, convId: nil, skippedBusyCount: 0, error: "未能展开或读取 Gemini 侧边栏会话列表")
        }
        let mountBase = URL(fileURLWithPath: mountCanonical).lastPathComponent
        let allConnected = Self.readAuthorizedConnectedFolders()
        let allItems = listSidebarConversations(mw)
        var byId: [String: SidebarConvItem] = [:]
        for it in allItems { byId[it.id] = it }
        let initialScroll = readSidebarScrollPos(mw)
        var didScroll = false
        defer {
            if didScroll {
                _ = restoreSidebarScrollPosition(axApp, scrollBefore: initialScroll, didScroll: true)
            }
        }

        var skippedBusy = 0
        var orderedCandidates: [(item: SidebarConvItem, registered: Bool)] = []
        var seen: Set<String> = []

        for cid in preferredConvIds {
            if excludedConvIds.contains(cid) { skippedBusy += 1; continue }
            var item = byId[cid]
            if item == nil {
                // 侧边栏虚拟化时旧会话可能不在当前可见区域，滚动查找池中登记的会话
                let search = findSidebarConversationWithScroll(axApp, convId: cid)
                if search.scrolled { didScroll = true }
                if let found = search.item {
                    byId[cid] = found
                    item = found
                }
            }
            guard let it = item else { continue }
            if isSidebarItemBusyOrNeedsAttention(it.desc) { skippedBusy += 1; continue }
            orderedCandidates.append((it, true))
            seen.insert(cid)
        }

        var extraCount = 0
        for it in allItems {
            if seen.contains(it.id) { continue }
            if excludedConvIds.contains(it.id) { skippedBusy += 1; continue }
            if isSidebarItemBusyOrNeedsAttention(it.desc) { skippedBusy += 1; continue }
            orderedCandidates.append((it, false))
            seen.insert(it.id)
            extraCount += 1
            if extraCount >= Self.maxReuseScanCandidates { break }
        }

        for cand in orderedCandidates {
            guard let wNow = getMainWindow(axApp) else { continue }
            var btnNow = axFind(wNow, maxDepth: 16, pred: {
                axString($0, kAXRoleAttribute) == "AXButton" && axString($0, "AXIdentifier") == cand.item.id
            })
            if btnNow == nil {
                let search = findSidebarConversationWithScroll(axApp, convId: cand.item.id)
                if search.scrolled { didScroll = true }
                btnNow = search.item?.element
            }
            guard let btnNow else { continue }
            if isSidebarItemBusyOrNeedsAttention(axString(btnNow, kAXDescriptionAttribute)) {
                skippedBusy += 1
                continue
            }
            let pressErr = axPress(btnNow)
            if pressErr != .success {
                if !isSidebarConversationAlreadySelected(btnNow, convId: cand.item.id, window: wNow, mountCanonical: mountCanonical, allConnected: allConnected) {
                    continue
                }
            }
            let settled = waitUntil(timeoutSec: Self.convSwitchTimeoutSec, intervalMs: 60) {
                guard let w2 = getMainWindow(axApp) else { return false }
                return findComposerTextArea(w2) != nil
            }
            if !settled { continue }
            usleep(120_000)
            guard let wCheck = getMainWindow(axApp) else { continue }
            if !isConversationIdleAndReady(wCheck) || readComposerDraft(wCheck) != nil { skippedBusy += 1; continue }
            if cand.registered {
                if hasExactFolderChip(wCheck, expectedName: mountBase) {
                    return ReuseSelectionOutcome(ok: true, convId: cand.item.id, skippedBusyCount: skippedBusy, error: nil)
                }
            } else if conversationMatchesMountDir(wCheck, mountCanonical: mountCanonical, allConnected: allConnected) {
                return ReuseSelectionOutcome(ok: true, convId: cand.item.id, skippedBusyCount: skippedBusy, error: nil)
            }
        }

        return ReuseSelectionOutcome(
            ok: false,
            convId: nil,
            skippedBusyCount: skippedBusy,
            error: "未找到已挂载 \(mountCanonical) 的空闲可复用会话（跳过忙碌/不匹配 \(skippedBusy) 个）。"
        )
    }

    private func startNewTask(_ axApp: AXUIElement, _ mw: AXUIElement) -> Bool {
        var triggered = false
        if let mb = axAttr(axApp, kAXMenuBarAttribute) {
            let titles = Set(["发起新对话", "New Chat", "New chat"])
            if let item = axFind(mb as! AXUIElement, maxDepth: 4, pred: { titles.contains(axString($0, kAXTitleAttribute)) }) {
                if axPress(item) == .success { triggered = true }
            }
        }
        if !triggered {
            if let btn = axFind(mw, maxDepth: 12, pred: { el in
                guard axString(el, kAXRoleAttribute) == "AXButton" else { return false }
                let d = axString(el, kAXDescriptionAttribute)
                return d == "发起新对话" || d == "New chat" || d == "New Chat"
            }) {
                if axPress(btn) == .success { triggered = true }
            }
        }
        guard triggered else { return false }

        let ready = waitUntil(timeoutSec: Self.windowAppearTimeoutSec, intervalMs: 80) {
            guard let curWin = getMainWindow(axApp) else { return false }
            return axFind(curWin, maxDepth: 15, pred: { axString($0, "AXIdentifier") == "chat-input-mode-assign" }) != nil
        }
        guard ready, let curWin = getMainWindow(axApp) else { return false }

        if !isInTaskMode(curWin) {
            if let taskBtn = axFind(curWin, maxDepth: 15, pred: { axString($0, "AXIdentifier") == "chat-input-mode-assign" }) {
                axPress(taskBtn)
            } else if let mb = axAttr(axApp, kAXMenuBarAttribute),
                      let swItem = axFind(mb as! AXUIElement, maxDepth: 4, pred: {
                          let t = axString($0, kAXTitleAttribute)
                          return t == "切换到任务" || t.lowercased().contains("switch to task")
                      }) {
                axPress(swItem)
            }
            let switched = waitUntil(timeoutSec: Self.modeSwitchTimeoutSec, intervalMs: 80) {
                guard let w = getMainWindow(axApp) else { return false }
                return isInTaskMode(w)
            }
            if !switched { return false }
        }

        if let w = getMainWindow(axApp),
           let rmBtn = axFind(w, maxDepth: 15, pred: { el in
               guard axString(el, kAXRoleAttribute) == "AXButton" else { return false }
               let h = axString(el, kAXHelpAttribute)
               let d = axString(el, kAXDescriptionAttribute)
               return h == "移除此选择" || h == "Remove this selection" || (d == "移除" && h.contains("选择"))
           }) {
            axPress(rmBtn)
            _ = waitUntil(timeoutSec: 2.0, intervalMs: 60) {
                guard let w2 = getMainWindow(axApp) else { return false }
                return findFolderButton(w2) != nil
            }
        }
        return true
    }

    private func withBackgroundFolderMenu<T>(
        _ axApp: AXUIElement,
        _ handler: (AXUIElement, [AXUIElement]) -> (result: T, keepOpenForOpenPanel: Bool)
    ) -> (ok: Bool, value: T?, error: String?) {
        guard let mw = getMainWindow(axApp) else { return (false, nil, "未找到 Gemini 主窗口") }
        guard let folderBtn = findFolderButton(mw) else { return (false, nil, "未在任务模式界面找到「文件夹」按钮") }

        let sem = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInteractive).async {
            AXUIElementSetMessagingTimeout(folderBtn, Self.folderMenuPressTimeoutSec)
            _ = AXUIElementPerformAction(folderBtn, kAXPressAction as CFString)
            sem.signal()
        }

        var foundMenu: AXUIElement? = nil
        var items: [AXUIElement] = []
        let appeared = waitUntil(timeoutSec: Self.folderMenuAppearTimeoutSec, intervalMs: Self.menuPollIntervalMs) {
            guard let w = getMainWindow(axApp) else { return false }
            var menus: [AXUIElement] = []
            axFindAll(w, maxDepth: 15, pred: { axString($0, kAXRoleAttribute) == "AXMenu" }, out: &menus)
            for m in menus {
                var curItems: [AXUIElement] = []
                axFindAll(m, maxDepth: 8, pred: { axString($0, kAXRoleAttribute) == "AXMenuItem" }, out: &curItems)
                if curItems.contains(where: { !axString($0, kAXValueAttribute).isEmpty || axString($0, "AXIdentifier") == "performAction" }) {
                    foundMenu = m
                    items = curItems
                    return true
                }
            }
            return false
        }

        guard appeared, let menu = foundMenu else {
            if let w = getMainWindow(axApp),
               let staleMenu = axFind(w, maxDepth: 15, pred: { axString($0, kAXRoleAttribute) == "AXMenu" }) {
                axCancel(staleMenu)
            }
            _ = sem.wait(timeout: .now() + Self.menuCloseWaitSec)
            return (false, nil, "点击「文件夹」按钮后未出现文件夹菜单(AXMenu)")
        }

        let (val, keepOpen) = handler(menu, items)
        if !keepOpen {
            if let w = getMainWindow(axApp),
               let stillMenu = axFind(w, maxDepth: 15, pred: { axString($0, kAXRoleAttribute) == "AXMenu" }) {
                axCancel(stillMenu)
            }
        }
        _ = sem.wait(timeout: .now() + Self.menuCloseWaitSec)
        return (true, val, nil)
    }

    private func handleAllowSheetIfPresent(_ axApp: AXUIElement, expectedBase: String) -> (ok: Bool, error: String?) {
        var sheetEl: AXUIElement? = nil
        _ = waitUntil(timeoutSec: 3.0, intervalMs: 60) {
            guard let w = getMainWindow(axApp) else { return false }
            if hasSelectedFolderChip(w, expectedName: expectedBase) { return true }
            if let sh = axFind(w, maxDepth: 4, pred: { axString($0, kAXRoleAttribute) == "AXSheet" }) {
                sheetEl = sh
                return true
            }
            return false
        }

        if let sheet = sheetEl {
            var texts: [AXUIElement] = []
            axFindAll(sheet, maxDepth: 5, pred: { axString($0, kAXRoleAttribute) == "AXStaticText" }, out: &texts)
            let msg = texts.map { axString($0, kAXValueAttribute) }.filter { !$0.isEmpty }.joined(separator: " ")

            if let allowBtn = axFind(sheet, maxDepth: 6, pred: { el in
                let id = axString(el, "AXIdentifier")
                let d = axString(el, kAXDescriptionAttribute)
                return (id == "action-button-1" && (d == "允许" || d == "Allow")) || d == "允许" || d == "Allow"
            }) {
                axPress(allowBtn)
                _ = waitUntil(timeoutSec: 3.0, intervalMs: 60) {
                    guard let w = getMainWindow(axApp) else { return false }
                    return hasSelectedFolderChip(w, expectedName: expectedBase)
                }
            } else {
                if let okBtn = axFind(sheet, maxDepth: 6, pred: { axString($0, kAXRoleAttribute) == "AXButton" }) {
                    axPress(okBtn)
                }
                return (false, "Gemini 拒绝挂载该文件夹：\(msg.isEmpty ? "未知弹窗提示" : msg)")
            }
        }

        guard let finalW = getMainWindow(axApp), hasSelectedFolderChip(finalW, expectedName: expectedBase) else {
            return (false, "选择文件夹「\(expectedBase)」后界面未确认挂载")
        }
        return (true, nil)
    }

    private struct FolderConnectOutcome {
        var ok: Bool
        var mode: String
        var mountDir: String
        var error: String?
    }

    private struct DesktopSnapshot {
        var geminiPrevState: String
        var prevNonGeminiApp: NSRunningApplication?
        var prevFocusedElement: AXUIElement?
        var prevAppName: String
    }

    private func captureDesktopSnapshot(app: NSRunningApplication, axApp: AXUIElement, mw: AXUIElement) -> DesktopSnapshot {
        let frontmost = NSWorkspace.shared.frontmostApplication
        let geminiState: String
        if axBool(mw, kAXMinimizedAttribute) == true {
            geminiState = "minimized"
        } else if app.isHidden {
            geminiState = "hidden"
        } else if frontmost?.bundleIdentifier == Self.geminiBundleID || frontmost?.processIdentifier == app.processIdentifier {
            geminiState = "front"
        } else {
            geminiState = "behind"
        }

        var prevApp: NSRunningApplication? = nil
        var prevFocused: AXUIElement? = nil
        let prevName = frontmost?.localizedName ?? ""
        if let fm = frontmost,
           fm.bundleIdentifier != Self.geminiBundleID,
           fm.processIdentifier != app.processIdentifier,
           !fm.isTerminated {
            prevApp = fm
            let prevAXApp = AXUIElementCreateApplication(fm.processIdentifier)
            if let focusedObj = axAttr(prevAXApp, kAXFocusedUIElementAttribute) {
                prevFocused = (focusedObj as! AXUIElement)
            }
        }
        return DesktopSnapshot(geminiPrevState: geminiState, prevNonGeminiApp: prevApp, prevFocusedElement: prevFocused, prevAppName: prevName)
    }

    private func restoreDesktopAfterFolderMenu(
        snapshot: DesktopSnapshot,
        app: NSRunningApplication,
        axApp: AXUIElement
    ) -> (restored: Bool, steps: [String], elapsedSec: Double) {
        let t0 = Date()
        let planned = Self.computeDesktopRestoreSteps(
            geminiPrevState: snapshot.geminiPrevState,
            hasPrevNonGeminiApp: snapshot.prevNonGeminiApp != nil,
            hasPrevFocus: snapshot.prevFocusedElement != nil
        )
        var executed: [String] = []
        for step in planned {
            switch step {
            case "minimize_gemini":
                if let mw = getMainWindow(axApp),
                   AXUIElementSetAttributeValue(mw, kAXMinimizedAttribute as CFString, kCFBooleanTrue) == .success {
                    executed.append(step)
                }
            case "hide_gemini":
                if AXUIElementSetAttributeValue(axApp, kAXHiddenAttribute as CFString, kCFBooleanTrue) == .success {
                    executed.append(step)
                }
            case "reactivate_prev_app":
                if let prevApp = snapshot.prevNonGeminiApp,
                   prevApp.bundleIdentifier != Self.geminiBundleID,
                   prevApp.processIdentifier != app.processIdentifier,
                   !prevApp.isTerminated {
                    if prevApp.activate() { executed.append(step) }
                }
            case "restore_prev_focus":
                if let focusedEl = snapshot.prevFocusedElement,
                   AXUIElementSetAttributeValue(focusedEl, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success {
                    executed.append(step)
                }
            default:
                break
            }
        }
        let elapsed = (Date().timeIntervalSince(t0) * 1000.0).rounded() / 1000.0
        return (!executed.isEmpty || planned.isEmpty, executed, elapsed)
    }

    // MARK: - Pure-AX NSOpenPanel Folder Authorization

    private static let folderAliasMap: [String: [String]] = [
        "desktop": ["Desktop", "桌面"], "桌面": ["Desktop", "桌面"],
        "documents": ["Documents", "文稿"], "文稿": ["Documents", "文稿"],
        "downloads": ["Downloads", "下载"], "下载": ["Downloads", "下载"],
        "applications": ["Applications", "应用程序"], "应用程序": ["Applications", "应用程序"],
        "users": ["Users", "用户"], "用户": ["Users", "用户"],
    ]

    private func cleanBidi(_ raw: String) -> String {
        var out = String.UnicodeScalarView()
        for scalar in raw.unicodeScalars where !(0x2066...0x2069).contains(scalar.value) {
            out.append(scalar)
        }
        return String(out).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func folderAliases(_ name: String) -> [String] {
        let clean = cleanBidi(name)
        if clean.isEmpty { return [] }
        if let aliases = Self.folderAliasMap[clean.lowercased()] ?? Self.folderAliasMap[clean] {
            return aliases.contains(clean) ? aliases : [clean] + aliases
        }
        return [clean]
    }

    private func openPanelWhereValue(_ panel: AXUIElement) -> String {
        guard let btn = axFind(panel, maxDepth: 10, pred: {
            axString($0, kAXRoleAttribute) == "AXPopUpButton" && axString($0, "AXIdentifier") == "where popup"
        }) else { return "" }
        let v = axString(btn, kAXValueAttribute)
        return cleanBidi(v.isEmpty ? axString(btn, kAXTitleAttribute) : v)
    }

    private func openPanelRows(_ outline: AXUIElement) -> [AXUIElement] {
        if let rows = axAttr(outline, "AXRows") as? [AXUIElement], !rows.isEmpty { return rows }
        return axChildren(outline).filter { axString($0, kAXRoleAttribute) == "AXRow" }
    }

    private func rowTexts(_ row: AXUIElement) -> [String] {
        var texts: [String] = []
        for attr in [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute] {
            let v = cleanBidi(axString(row, attr))
            if !v.isEmpty { texts.append(v) }
        }
        var nodes: [AXUIElement] = []
        axFindAll(row, maxDepth: 5, pred: {
            let r = axString($0, kAXRoleAttribute)
            return r == "AXTextField" || r == "AXStaticText" || r == "AXCell"
        }, out: &nodes)
        for n in nodes {
            for attr in [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute] {
                let v = cleanBidi(axString(n, attr))
                if !v.isEmpty { texts.append(v) }
            }
        }
        return texts
    }

    private func findOpenPanelRow(panel: AXUIElement, name: String) -> (row: AXUIElement, openTarget: AXUIElement)? {
        guard let lv = axFind(panel, maxDepth: 14, pred: {
            axString($0, kAXRoleAttribute) == "AXOutline" && axString($0, "AXIdentifier") == "ListView"
        }) else { return nil }
        let aliases = Set(folderAliases(name))
        for row in openPanelRows(lv) {
            let texts = rowTexts(row)
            if texts.contains(where: { aliases.contains($0) }) {
                var nodes: [AXUIElement] = []
                axFindAll(row, maxDepth: 4, pred: {
                    let r = axString($0, kAXRoleAttribute)
                    return r == "AXTextField" || r == "AXCell"
                }, out: &nodes)
                let target = nodes.first(where: { axString($0, kAXRoleAttribute) == "AXTextField" }) ?? nodes.first ?? row
                return (row, target)
            }
        }
        return nil
    }

    private func clickOpenPanelSidebarLabel(panel: AXUIElement, labels: [String]) -> Bool {
        var outlines: [AXUIElement] = []
        axFindAll(panel, maxDepth: 12, pred: {
            axString($0, kAXRoleAttribute) == "AXOutline" && axString($0, "AXIdentifier") != "ListView"
        }, out: &outlines)
        let want = Set(labels)
        for outline in outlines {
            for row in openPanelRows(outline) {
                guard rowTexts(row).contains(where: { want.contains($0) }) else { continue }
                if want.contains(openPanelWhereValue(panel)) { return true }
                _ = AXUIElementSetAttributeValue(row, kAXSelectedAttribute as CFString, kCFBooleanTrue)
                if waitUntil(timeoutSec: 0.8, intervalMs: 30, { want.contains(openPanelWhereValue(panel)) }) { return true }
                _ = axPress(row)
                if waitUntil(timeoutSec: 0.8, intervalMs: 30, { want.contains(openPanelWhereValue(panel)) }) { return true }
            }
        }
        return false
    }

    private func jumpOpenPanelWhere(panel: AXUIElement, labels: [String]) -> Bool {
        guard let btn = axFind(panel, maxDepth: 10, pred: {
            axString($0, kAXRoleAttribute) == "AXPopUpButton" && axString($0, "AXIdentifier") == "where popup"
        }) else { return false }
        let want = Set(labels)
        let pressDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            guard let self else { pressDone.signal(); return }
            AXUIElementSetMessagingTimeout(btn, 1.5)
            _ = self.axPress(btn)
            pressDone.signal()
        }
        var menu: AXUIElement?
        var items: [AXUIElement] = []
        _ = waitUntil(timeoutSec: 1.5, intervalMs: 20) {
            if menu == nil {
                menu = axFind(btn, maxDepth: 4, pred: { axString($0, kAXRoleAttribute) == "AXMenu" })
                    ?? axFind(panel, maxDepth: 12, pred: { axString($0, kAXRoleAttribute) == "AXMenu" })
            }
            if let m = menu {
                var found: [AXUIElement] = []
                axFindAll(m, maxDepth: 6, pred: { axString($0, kAXRoleAttribute) == "AXMenuItem" }, out: &found)
                items = found
                return !found.isEmpty
            }
            return false
        }
        defer { _ = pressDone.wait(timeout: .now() + 1.5) }
        guard let m = menu else { return false }
        guard let pick = items.first(where: { item in
            let t = cleanBidi(axString(item, kAXTitleAttribute))
            let d = cleanBidi(axString(item, kAXDescriptionAttribute))
            return want.contains(t) || want.contains(d)
        }) else {
            _ = axCancel(m)
            return false
        }
        _ = axPress(pick)
        return waitUntil(timeoutSec: 1.0, intervalMs: 30) { want.contains(openPanelWhereValue(panel)) }
    }

    private func selectOpenPanelRoot(panel: AXUIElement, target: String) -> String? {
        let home = Self.canonicalPath(NSHomeDirectory())
        var bootLabels = ["Macintosh HD", "/"]
        if let vols = try? FileManager.default.contentsOfDirectory(atPath: "/Volumes") {
            for v in vols {
                if let resolved = realpath("/Volumes/\(v)", nil) {
                    defer { free(resolved) }
                    if String(cString: resolved) == "/" { bootLabels.insert(v, at: 0) }
                }
            }
        }
        var roots: [(String, [String])] = [
            (home + "/Documents", ["Documents", "文稿"]),
            (home + "/Desktop", ["Desktop", "桌面"]),
            (home + "/Downloads", ["Downloads", "下载"]),
            ("/Applications", ["Applications", "应用程序"]),
            (home, [URL(fileURLWithPath: home).lastPathComponent]),
            ("/", bootLabels),
        ]
        roots = roots.filter { target == $0.0 || target.hasPrefix($0.0 + "/") }
        roots.sort { $0.0.count > $1.0.count }
        for (root, labels) in roots {
            if clickOpenPanelSidebarLabel(panel: panel, labels: labels) { return root }
            if jumpOpenPanelWhere(panel: panel, labels: labels) { return root }
            if root == home || root == "/" {
                for pivot in [["Downloads", "下载"], ["Desktop", "桌面"], ["Documents", "文稿"]] {
                    if clickOpenPanelSidebarLabel(panel: panel, labels: pivot) {
                        if jumpOpenPanelWhere(panel: panel, labels: labels) { return root }
                        break
                    }
                }
            }
        }
        return nil
    }

    private func ensureOpenPanelListView(panel: AXUIElement) -> AXUIElement? {
        if let lv = axFind(panel, maxDepth: 14, pred: {
            axString($0, kAXRoleAttribute) == "AXOutline" && axString($0, "AXIdentifier") == "ListView"
        }) { return lv }
        guard let btn = axFind(panel, maxDepth: 10, pred: { axString($0, "AXIdentifier") == "View Options" }) else { return nil }
        let sem = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            guard let self else { sem.signal(); return }
            AXUIElementSetMessagingTimeout(btn, 1.5)
            _ = self.axPress(btn)
            sem.signal()
        }
        var menu: AXUIElement?
        var items: [AXUIElement] = []
        _ = waitUntil(timeoutSec: 1.2, intervalMs: 20) {
            if menu == nil {
                menu = axFind(btn, maxDepth: 4, pred: { axString($0, kAXRoleAttribute) == "AXMenu" })
                    ?? axFind(panel, maxDepth: 12, pred: { axString($0, kAXRoleAttribute) == "AXMenu" })
            }
            if let m = menu {
                axFindAll(m, maxDepth: 6, pred: { axString($0, kAXRoleAttribute) == "AXMenuItem" }, out: &items)
                return !items.isEmpty
            }
            return false
        }
        defer { _ = sem.wait(timeout: .now() + 1.2) }
        let labels = ["列表", "作为列表", "List", "as List"]
        if let m = menu {
            if let item = items.first(where: { item in
                let t = cleanBidi(axString(item, kAXTitleAttribute))
                return labels.contains(where: { t == $0 || t.localizedCaseInsensitiveContains($0) })
            }) {
                _ = axPress(item)
            } else {
                _ = axCancel(m)
            }
        }
        _ = waitUntil(timeoutSec: 1.2, intervalMs: 40) {
            axFind(panel, maxDepth: 14, pred: {
                axString($0, kAXRoleAttribute) == "AXOutline" && axString($0, "AXIdentifier") == "ListView"
            }) != nil
        }
        return axFind(panel, maxDepth: 14, pred: {
            axString($0, kAXRoleAttribute) == "AXOutline" && axString($0, "AXIdentifier") == "ListView"
        })
    }

    private func navigateOpenPanel(panel: AXUIElement, target: String) -> String? {
        guard let root = selectOpenPanelRoot(panel: panel, target: target) else {
            return "OPEN_PANEL_ROOT_SELECT_FAILED"
        }
        guard ensureOpenPanelListView(panel: panel) != nil else {
            return "OPEN_PANEL_LIST_VIEW_MISSING"
        }
        let rel: String
        if target == root {
            rel = ""
        } else if target.hasPrefix(root == "/" ? "/" : root + "/") {
            rel = String(target.dropFirst(root == "/" ? 1 : root.count + 1))
        } else {
            return "OPEN_PANEL_ROOT_MISMATCH"
        }
        let segments = rel.split(separator: "/").map(String.init)
        if segments.isEmpty { return nil }
        for (idx, seg) in segments.enumerated() {
            let isLeaf = idx == segments.count - 1
            var found: (row: AXUIElement, openTarget: AXUIElement)?
            let appeared = waitUntil(timeoutSec: 2.0, intervalMs: 40) {
                found = findOpenPanelRow(panel: panel, name: seg)
                return found != nil
            }
            guard appeared, let f = found else {
                return "OPEN_PANEL_SEGMENT_NOT_FOUND:\(seg)"
            }
            _ = AXUIElementPerformAction(f.row, "AXScrollToVisible" as CFString)
            usleep(80_000)
            let aliases = folderAliases(seg)
            _ = AXUIElementPerformAction(f.openTarget, "AXOpen" as CFString)
            var entered = waitUntil(timeoutSec: 1.5, intervalMs: 30) { aliases.contains(openPanelWhereValue(panel)) }
            if !entered {
                _ = AXUIElementSetAttributeValue(f.row, kAXSelectedAttribute as CFString, kCFBooleanTrue)
                if !isLeaf {
                    _ = axPress(f.row)
                    entered = waitUntil(timeoutSec: 1.0, intervalMs: 30) { aliases.contains(openPanelWhereValue(panel)) }
                } else {
                    _ = waitUntil(timeoutSec: 0.4, intervalMs: 30) { axBool(f.row, kAXSelectedAttribute) == true }
                    usleep(200_000)
                    entered = true
                }
            }
            if !isLeaf && !entered {
                return "OPEN_PANEL_ENTER_FAILED:\(seg)"
            }
        }
        return nil
    }

    private func pressOpenPanelOK(panel: AXUIElement, axApp: AXUIElement) -> Bool {
        let okLabels: Set<String> = ["选择文件夹", "Choose", "Open", "打开"]
        guard let btn = axFind(panel, maxDepth: 12, pred: { el in
            if axString(el, "AXIdentifier") == "OKButton" { return true }
            guard axString(el, kAXRoleAttribute) == "AXButton" else { return false }
            return okLabels.contains(axString(el, kAXDescriptionAttribute)) || okLabels.contains(axString(el, kAXTitleAttribute))
        }) else { return false }
        _ = waitUntil(timeoutSec: 1.0, intervalMs: 30) { axBool(btn, kAXEnabledAttribute) != false }
        _ = axPress(btn)
        return waitUntil(timeoutSec: 3.5, intervalMs: 40) { getOpenPanel(axApp) == nil }
    }

    private func handleFolderConsentSheet(axApp: AXUIElement, target: String) -> (ok: Bool, error: String?) {
        let base = URL(fileURLWithPath: target).lastPathComponent
        var sheetEl: AXUIElement?
        _ = waitUntil(timeoutSec: 2.5, intervalMs: 50) {
            guard let mw = getMainWindow(axApp) else { return false }
            if hasSelectedFolderChip(mw, expectedName: base) || hasRemoveFolderButton(mw) { return true }
            if let sh = axFind(mw, maxDepth: 6, pred: {
                let r = axString($0, kAXRoleAttribute)
                return r == "AXSheet" || r == "AXDialog"
            }) {
                sheetEl = sh
                return true
            }
            return false
        }
        if let mw = getMainWindow(axApp), hasSelectedFolderChip(mw, expectedName: base) || hasRemoveFolderButton(mw) {
            return (true, nil)
        }
        guard let sheet = sheetEl else { return (true, nil) }
        var texts: [AXUIElement] = []
        axFindAll(sheet, maxDepth: 8, pred: { axString($0, kAXRoleAttribute) == "AXStaticText" }, out: &texts)
        let joined = texts.map { node -> String in
            let v = axString(node, kAXValueAttribute)
            return cleanBidi(v.isEmpty ? axString(node, kAXTitleAttribute) : v)
        }.filter { !$0.isEmpty }.joined(separator: "\n")
        let lower = joined.lowercased()
        let rejects = ["无法添加该文件夹", "folder not allowed", "无法访问此文件夹", "cannot access it", "不支持添加 google 云端硬盘", "google drive folder", "供 gemini 内部使用", "used internally by gemini"]
        if rejects.contains(where: { lower.contains($0) }) {
            if let cancel = axFind(sheet, maxDepth: 8, pred: { axString($0, kAXRoleAttribute) == "AXButton" }) { _ = axPress(cancel) }
            return (false, "Gemini 拒绝添加该文件夹：\(joined.prefix(120))")
        }
        let leafAliases = folderAliases(base)
        let home = Self.canonicalPath(NSHomeDirectory())
        let tilde = target.hasPrefix(home) ? "~" + target.dropFirst(home.count) : target
        let pathOK = joined.contains(target) || joined.contains(String(tilde)) || (joined.contains("/") ? false : leafAliases.contains(where: { joined.contains($0) }))
        if !pathOK {
            if let cancel = axFind(sheet, maxDepth: 8, pred: {
                axString($0, "AXIdentifier") == "action-button-2" ||
                axString($0, kAXDescriptionAttribute) == "取消" || axString($0, kAXDescriptionAttribute) == "Cancel"
            }) { _ = axPress(cancel) }
            return (false, "文件夹授权弹窗路径不匹配：\(joined.prefix(120))")
        }
        guard let allowBtn = axFind(sheet, maxDepth: 8, pred: { el in
            guard axString(el, kAXRoleAttribute) == "AXButton" else { return false }
            let id = axString(el, "AXIdentifier")
            let d = axString(el, kAXDescriptionAttribute)
            return (id == "action-button-1" && (d == "允许" || d == "Allow")) || d == "允许" || d == "Allow"
        }) else {
            return (false, "文件夹授权弹窗未找到允许按钮")
        }
        _ = axPress(allowBtn)
        let closed = waitUntil(timeoutSec: 2.5, intervalMs: 50) {
            guard let mw = getMainWindow(axApp) else { return true }
            return axFind(mw, maxDepth: 6, pred: {
                let r = axString($0, kAXRoleAttribute)
                return r == "AXSheet" || r == "AXDialog"
            }) == nil
        }
        return closed ? (true, nil) : (false, "文件夹授权弹窗未能关闭")
    }

    private func postKeyComboToPid(_ pid: pid_t, key: CGKeyCode, flags: CGEventFlags) {
        guard let src = CGEventSource(stateID: .hidSystemState) else { return }
        let down = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: true)
        down?.flags = flags
        let up = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: false)
        up?.flags = flags
        down?.postToPid(pid)
        usleep(40_000)
        up?.postToPid(pid)
    }

    /// 在 NSOpenPanel 中通过 Cmd+Shift+G「前往文件夹」直接输入目标路径跳转。
    /// 返回 true 表示已进入目标目录（where popup 显示目标或其目录名）。
    private func jumpOpenPanelByPath(panel: AXUIElement, target: String, pid: pid_t) -> Bool {
        postKeyComboToPid(pid, key: 5, flags: [.maskCommand, .maskShift])
        var field: AXUIElement?
        let appeared = waitUntil(timeoutSec: 2.0, intervalMs: 50) {
            if let sheet = axFind(panel, maxDepth: 6, pred: {
                let r = axString($0, kAXRoleAttribute)
                return r == "AXSheet" || r == "AXDialog"
            }) {
                field = axFind(sheet, maxDepth: 8, pred: {
                    let r = axString($0, kAXRoleAttribute)
                    return r == "AXTextField" || r == "AXComboBox"
                })
                if field != nil { return true }
            }
            field = axFind(panel, maxDepth: 8, pred: {
                let r = axString($0, kAXRoleAttribute)
                return r == "AXTextField" || r == "AXComboBox"
            })
            return field != nil
        }
        guard appeared, let tf = field else { return false }
        _ = AXUIElementSetAttributeValue(tf, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        _ = AXUIElementSetAttributeValue(tf, kAXValueAttribute as CFString, target as CFTypeRef)
        usleep(150_000)
        Self.postKeyToPid(pid, key: 36)
        let base = URL(fileURLWithPath: target).lastPathComponent
        let home = Self.canonicalPath(NSHomeDirectory())
        let tilde = target.hasPrefix(home) ? "~" + target.dropFirst(home.count) : target
        var aliases = Set(folderAliases(base))
        aliases.insert(target)
        aliases.insert(String(tilde))
        return waitUntil(timeoutSec: 2.5, intervalMs: 60) {
            let w = openPanelWhereValue(panel)
            return !w.isEmpty && (aliases.contains(w) || target.hasSuffix("/" + w))
        }
    }

    private func addFolderViaOpenPanelAfterMenuPress(axApp: AXUIElement, target: String) -> (ok: Bool, error: String?) {
        let panelAppeared = waitUntil(timeoutSec: 4.0, intervalMs: 40) { getOpenPanel(axApp) != nil }
        guard panelAppeared, let panel = getOpenPanel(axApp) else {
            return (false, "点击添加文件夹后未出现选择文件夹面板")
        }
        defer {
            if let p = getOpenPanel(axApp) {
                if let menu = axFind(p, maxDepth: 10, pred: { axString($0, kAXRoleAttribute) == "AXMenu" }) { _ = axCancel(menu) }
                if let cancel = axFind(p, maxDepth: 12, pred: { axString($0, "AXIdentifier") == "CancelButton" }) {
                    _ = axPress(cancel)
                } else {
                    _ = axCancel(p)
                }
                _ = waitUntil(timeoutSec: 1.2, intervalMs: 40) { getOpenPanel(axApp) == nil }
            }
            if let mw = getMainWindow(axApp), let sh = axFind(mw, maxDepth: 6, pred: {
                let r = axString($0, kAXRoleAttribute)
                return r == "AXSheet" || r == "AXDialog"
            }) {
                if let cancel = axFind(sh, maxDepth: 8, pred: {
                    axString($0, "AXIdentifier") == "action-button-2" ||
                    axString($0, kAXDescriptionAttribute) == "取消" || axString($0, kAXDescriptionAttribute) == "Cancel"
                }) {
                    _ = axPress(cancel)
                } else {
                    _ = axCancel(sh)
                }
            }
        }
        let pid = getGeminiApp()?.processIdentifier ?? 0
        var ready = pid != 0 && jumpOpenPanelByPath(panel: panel, target: target, pid: pid)
        if !ready {
            if let err = navigateOpenPanel(panel: panel, target: target) {
                return (false, "选择文件夹面板导航失败：\(err)")
            }
        }
        if !pressOpenPanelOK(panel: panel, axApp: axApp) {
            if getOpenPanel(axApp) == nil {
                return (false, "选择文件夹面板确认失败")
            }
            // 直接跳转后 OK 可能因未选中条目不可用，退回逐级导航后再确认一次
            if let err = navigateOpenPanel(panel: panel, target: target) {
                return (false, "选择文件夹面板导航失败：\(err)")
            }
            if !pressOpenPanelOK(panel: panel, axApp: axApp) {
                return (false, "选择文件夹面板确认失败")
            }
        }
        let consent = handleFolderConsentSheet(axApp: axApp, target: target)
        if !consent.ok { return consent }
        let base = URL(fileURLWithPath: target).lastPathComponent
        _ = waitUntil(timeoutSec: 2.0, intervalMs: 80) {
            if let mw = getMainWindow(axApp), hasSelectedFolderChip(mw, expectedName: base) || hasRemoveFolderButton(mw) { return true }
            return Self.readAuthorizedConnectedFolders().contains { Self.canonicalPath($0) == target }
        }
        let roots = Self.readAuthorizedConnectedFolders().map { Self.canonicalPath($0) }
        let mounted = getMainWindow(axApp).map { hasSelectedFolderChip($0, expectedName: base) || hasRemoveFolderButton($0) } ?? false
        if roots.contains(target) || mounted { return (true, nil) }
        return (false, "添加文件夹后未在 Gemini 已连接目录中确认到 \(target)")
    }

    private func connectFolderViaMenu(_ axApp: AXUIElement, targetDir: String, preferredMountDir: String?, allowAdd: Bool = true) -> FolderConnectOutcome {
        let targetCanonical = Self.canonicalPath(targetDir)
        let authorizedSet = Set(Self.readAuthorizedConnectedFolders())

        struct MenuPick {
            var matchedPath: String?
            var pressErr: AXError = .failure
            var needAdd: Bool = false
        }

        let menuRes = withBackgroundFolderMenu(axApp) { menu, items -> (MenuPick, Bool) in
            var pathToItem: [(path: String, item: AXUIElement)] = []
            for it in items {
                let val = axString(it, kAXValueAttribute)
                if val.isEmpty { continue }
                pathToItem.append((Self.canonicalPath(val), it))
            }
            var chosen: (path: String, item: AXUIElement)? = nil
            if let pref = preferredMountDir, !pref.isEmpty {
                let prefCanon = Self.canonicalPath(pref)
                chosen = pathToItem.first(where: { $0.path == prefCanon })
            }
            if chosen == nil {
                let candidates = pathToItem.filter { pair in
                    guard Self.isPath(targetCanonical, under: pair.path) else { return false }
                    return authorizedSet.isEmpty ? (pair.path == targetCanonical) : authorizedSet.contains(pair.path)
                }
                chosen = candidates.max(by: { $0.path.count < $1.path.count })
            }
            if let pick = chosen {
                return (MenuPick(matchedPath: pick.path, pressErr: axPress(pick.item)), true)
            }
            if allowAdd, let addItem = items.first(where: { item in
                guard axBool(item, kAXEnabledAttribute) != false else { return false }
                let t = cleanBidi(axString(item, kAXTitleAttribute))
                let d = cleanBidi(axString(item, kAXDescriptionAttribute))
                let combined = (t + " " + d).lowercased()
                return t.contains("添加新文件夹") || t.contains("添加文件夹")
                    || combined.contains("add new folder") || combined.contains("add folder")
            }) {
                return (MenuPick(matchedPath: nil, pressErr: axPress(addItem), needAdd: true), true)
            }
            axCancel(menu)
            return (MenuPick(matchedPath: nil, pressErr: .failure), false)
        }

        guard menuRes.ok, let pick = menuRes.value else {
            return FolderConnectOutcome(ok: false, mode: "", mountDir: "", error: menuRes.error)
        }
        if pick.needAdd {
            if pick.pressErr != .success {
                return FolderConnectOutcome(ok: false, mode: "", mountDir: "", error: "点击添加新文件夹菜单项失败")
            }
            if !Self.isAllowedMountRoot(targetCanonical) || targetCanonical == Self.canonicalPath(NSHomeDirectory()) {
                return FolderConnectOutcome(ok: false, mode: "", mountDir: "", error: "拒绝自动授权该目录：\(targetCanonical)")
            }
            let add = addFolderViaOpenPanelAfterMenuPress(axApp: axApp, target: targetCanonical)
            if !add.ok {
                return FolderConnectOutcome(ok: false, mode: "unconnected", mountDir: "", error: add.error)
            }
            let base = URL(fileURLWithPath: targetCanonical).lastPathComponent
            if let mw = getMainWindow(axApp), hasSelectedFolderChip(mw, expectedName: base) {
                return FolderConnectOutcome(ok: true, mode: "exact", mountDir: targetCanonical, error: nil)
            }
            return connectFolderViaMenu(axApp, targetDir: targetCanonical, preferredMountDir: targetCanonical, allowAdd: false)
        }
        guard let matchedPath = pick.matchedPath else {
            return FolderConnectOutcome(ok: false, mode: "unconnected", mountDir: "", error: "目标目录 \(targetCanonical) 不在已连接父目录菜单中")
        }
        if pick.pressErr != .success {
            return FolderConnectOutcome(ok: false, mode: "", mountDir: matchedPath, error: "点选文件夹菜单项失败（AXError \(pick.pressErr.rawValue)）")
        }
        let mountBase = URL(fileURLWithPath: matchedPath).lastPathComponent
        let confirm = handleAllowSheetIfPresent(axApp, expectedBase: mountBase)
        if !confirm.ok {
            return FolderConnectOutcome(ok: false, mode: "", mountDir: matchedPath, error: confirm.error)
        }
        let mode = (matchedPath == targetCanonical) ? "exact" : "parent"
        return FolderConnectOutcome(ok: true, mode: mode, mountDir: matchedPath, error: nil)
    }

    private func isContinueActionButton(_ el: AXUIElement) -> Bool {
        guard axString(el, kAXRoleAttribute) == "AXButton" else { return false }
        let id = axString(el, "AXIdentifier")
        let d = axString(el, kAXDescriptionAttribute)
        return id == "tab_stop_继续" || id == "tab_stop_Continue" ||
               d == "继续" || d == "Continue" ||
               d.hasPrefix("继续，") || d.hasPrefix("继续,") ||
               d.hasPrefix("Continue,") || d.hasPrefix("Continue，")
    }

    private func textIndicatesBackupLimit(_ text: String) -> Bool {
        if text.isEmpty { return false }
        let lower = text.lowercased()
        return lower.contains("backup can’t be completed") ||
               lower.contains("backup can't be completed") ||
               lower.contains("backup limit") ||
               lower.contains("failed backups") ||
               lower.contains("continue without a backup") ||
               text.contains("无法完成备份") ||
               text.contains("备份上限") ||
               text.contains("备份失败") ||
               text.contains("不备份继续")
    }

    private func isBackupLimitCardGroup(_ el: AXUIElement) -> Bool {
        guard axString(el, kAXRoleAttribute) == "AXGroup" else { return false }
        if textIndicatesBackupLimit(axString(el, kAXDescriptionAttribute)) { return true }
        if axFind(el, maxDepth: 3, pred: {
            axString($0, kAXRoleAttribute) == "AXLink" && axString($0, "AXIdentifier") == "gemini://settings/tasks"
        }) != nil { return true }
        return axFind(el, maxDepth: 2, pred: { child in
            let role = axString(child, kAXRoleAttribute)
            guard role == "AXHeading" || role == "AXStaticText" else { return false }
            return textIndicatesBackupLimit(axString(child, kAXDescriptionAttribute)) ||
                   textIndicatesBackupLimit(axString(child, kAXValueAttribute))
        }) != nil
    }

    private func findBackupLimitContinueButton(_ mw: AXUIElement) -> AXUIElement? {
        var cards: [AXUIElement] = []
        axFindAll(mw, maxDepth: Self.defaultMaxAXDepth, pred: { isBackupLimitCardGroup($0) }, out: &cards)
        for card in cards {
            if let btn = axFind(card, maxDepth: 3, pred: { isContinueActionButton($0) }) { return btn }
        }
        return nil
    }

    private func dismissBackupLimitCardIfPresent(_ axApp: AXUIElement, waitTimeoutSec: Double = 0.0) -> Bool {
        var targetBtn: AXUIElement? = nil
        if waitTimeoutSec > 0 {
            _ = waitUntil(timeoutSec: waitTimeoutSec, intervalMs: Self.defaultPollIntervalMs) {
                guard let w = getMainWindow(axApp) else { return false }
                if let btn = findBackupLimitContinueButton(w) { targetBtn = btn; return true }
                return false
            }
        } else if let w = getMainWindow(axApp) {
            targetBtn = findBackupLimitContinueButton(w)
        }
        guard let btn = targetBtn, axPress(btn) == .success else { return false }
        _ = waitUntil(timeoutSec: Self.backupPromptDismissWaitSec, intervalMs: Self.defaultPollIntervalMs) {
            guard let w = getMainWindow(axApp) else { return true }
            return findBackupLimitContinueButton(w) == nil
        }
        return true
    }

    /// 在输入框里插入 @gemini_helper 连接器标签：写入 "@" 加名字前缀，等候选列表出现后按下对应按钮。
    /// 成功时输入框内容以 "@gemini_helper" 开头，光标在末尾。
    private func insertHelperMention(_ axApp: AXUIElement, textArea ta: AXUIElement) -> Bool {
        let name = Self.helperMentionName
        let query = "@" + String(name.prefix(max(1, name.count - 3)))
        guard AXUIElementSetAttributeValue(ta, kAXValueAttribute as CFString, query as CFTypeRef) == .success else {
            return false
        }
        var candidate: AXUIElement?
        _ = waitUntil(timeoutSec: Self.mentionPopoverTimeoutSec, intervalMs: 100) {
            guard let w = getMainWindow(axApp),
                  let pop = axFind(w, maxDepth: 22, pred: { axString($0, "AXIdentifier") == "borderlessPopoverWindow" }) else {
                return false
            }
            candidate = axFind(pop, maxDepth: 8, pred: { el in
                axString(el, kAXRoleAttribute) == "AXButton" && Self.isHelperMentionCandidate(desc: axString(el, kAXDescriptionAttribute))
            })
            return candidate != nil
        }
        guard let btn = candidate, axPress(btn) == .success else {
            return false
        }
        return waitUntil(timeoutSec: 1.5, intervalMs: 80) {
            axString(ta, kAXValueAttribute).hasPrefix("@" + name)
        }
    }

    /// 把光标移到输入框末尾并插入文本，保留前面已插入的连接器标签。
    private func appendToComposer(_ ta: AXUIElement, text: String) -> Bool {
        let length = (axAttr(ta, kAXNumberOfCharactersAttribute) as? Int) ?? axString(ta, kAXValueAttribute).utf16.count
        var end = CFRange(location: length, length: 0)
        guard let range = AXValueCreate(.cfRange, &end),
              AXUIElementSetAttributeValue(ta, kAXSelectedTextRangeAttribute as CFString, range) == .success,
              AXUIElementSetAttributeValue(ta, kAXSelectedTextAttribute as CFString, text as CFTypeRef) == .success else {
            return false
        }
        return true
    }

    /// 写入任务文本。mentionHelper 为 true 时先插入 @gemini_helper 标签；插入失败则退回只写纯文本，不阻断派活。
    private func writePrompt(_ axApp: AXUIElement, textArea ta: AXUIElement, prompt: String, mentionHelper: Bool) -> Bool {
        if mentionHelper {
            if insertHelperMention(axApp, textArea: ta), appendToComposer(ta, text: prompt) {
                usleep(180_000)
                let readback = axString(ta, kAXValueAttribute)
                let promptHead = String(prompt.trimmingCharacters(in: .whitespacesAndNewlines).prefix(20))
                if readback.hasPrefix("@" + Self.helperMentionName), readback.contains(promptHead) {
                    return true
                }
            }
            PrivateStorage.logMCP(component: "ax", message: "WARN 未能插入 @\(Self.helperMentionName) 标签，本次只发送纯文本任务", stateDir: PrivateStorage.defaultStateDir)
        }
        for _ in 0..<2 {
            let err = AXUIElementSetAttributeValue(ta, kAXValueAttribute as CFString, prompt as CFTypeRef)
            usleep(180_000)
            let readback = axString(ta, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
            if err == .success && !readback.isEmpty {
                return true
            }
            usleep(150_000)
        }
        return false
    }

    private func inputAndSendPromptBackground(_ axApp: AXUIElement, prompt: String, skipPostWait: Bool = false, mentionHelper: Bool = true) -> (ok: Bool, backupSkipped: Bool, maybeSent: Bool, error: String?) {
        guard let mw = getMainWindow(axApp), let ta = findComposerTextArea(mw) else {
            return (false, false, false, "未找到任务输入框(AXTextArea)")
        }
        guard writePrompt(axApp, textArea: ta, prompt: prompt, mentionHelper: mentionHelper) else {
            return (false, false, false, "后台写入 Gemini 任务输入框失败")
        }

        let hasSend = waitUntil(timeoutSec: Self.sendEnableTimeoutSec, intervalMs: 60) {
            guard let w = getMainWindow(axApp),
                  let sb = axFind(w, maxDepth: 18, pred: { axString($0, "AXIdentifier") == "send_button" }) else { return false }
            return axBool(sb, kAXEnabledAttribute) ?? false
        }
        guard hasSend,
              let w = getMainWindow(axApp),
              let sendBtn = axFind(w, maxDepth: 18, pred: { axString($0, "AXIdentifier") == "send_button" }) else {
            return (false, false, false, "未找到可用的发送按钮(send_button)")
        }

        func verifySubmitted(timeout: Double) -> Bool {
            waitUntil(timeoutSec: timeout, intervalMs: 100) {
                guard let w2 = getMainWindow(axApp) else { return false }
                if axFind(w2, maxDepth: 18, pred: { axString($0, "AXIdentifier") == "stop_button" }) != nil { return true }
                if let ta2 = findComposerTextArea(w2) {
                    return axString(ta2, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                }
                return true
            }
        }

        axPress(sendBtn)
        var backupSkipped = false
        if skipPostWait {
            usleep(Self.skipPostWaitSettleUs)
            if dismissBackupLimitCardIfPresent(axApp, waitTimeoutSec: 0.0) { backupSkipped = true }
            // MAYBE_SENT 防重发：点击一次发送后只等待确认，绝不二次点击 send_button
            let submitted = verifySubmitted(timeout: Self.skipPostWaitQuickVerifySec)
            guard submitted else {
                return (false, backupSkipped, true, "MAYBE_SENT: 后台已点击发送按钮但未确认输入框清空，为避免重复发送已停止重试")
            }
            return (true, backupSkipped, false, nil)
        }

        usleep(400_000)
        if dismissBackupLimitCardIfPresent(axApp, waitTimeoutSec: 0.0) {
            backupSkipped = true
        } else if let wOnb = getMainWindow(axApp),
                  let contBtn = axFind(wOnb, maxDepth: 15, pred: { el in
                      guard axString(el, kAXRoleAttribute) == "AXButton" else { return false }
                      let id = axString(el, "AXIdentifier")
                      let d = axString(el, kAXDescriptionAttribute)
                      return id == "tab_stop_继续" || id == "tab_stop_Continue" || d == "继续" || d == "Continue"
                  }) {
            axPress(contBtn)
            usleep(450_000)
        }

        let submitted = verifySubmitted(timeout: Self.submitVerifyTimeoutSec)
        guard submitted else {
            return (false, backupSkipped, true, "MAYBE_SENT: 后台已点击发送按钮但未确认输入框清空，为避免重复发送已停止重试")
        }
        if !backupSkipped && dismissBackupLimitCardIfPresent(axApp, waitTimeoutSec: Self.backupPromptPostDispatchWaitSec) {
            backupSkipped = true
        }
        return (true, backupSkipped, false, nil)
    }

    /// 只检查当前主窗口里的网络/工具确认提示，不滚动侧边栏、不切换会话。
    func allowPendingPromptsInMainWindow() -> String? {
        guard let app = getGeminiApp() else { return nil }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        guard let mw = getMainWindow(axApp) else { return nil }
        // 先检查窗口级 AXSheet，再扫描内容区，跳过侧边栏和历史列表
        var sheets: [AXUIElement] = []
        axFindAll(mw, maxDepth: 2, pred: { axString($0, kAXRoleAttribute) == "AXSheet" }, out: &sheets)
        for sheet in sheets {
            if let tool = performAllowToolConfirmation(sheet) { return tool }
        }
        let root = findContentContainer(mw) ?? mw
        // 网络访问确认暂时停用，只自动处理标准工具运行确认
        if let tool = performAllowToolConfirmation(root) { return tool }
        if let allowed = performAllowRemoteNetworkAccess(root) { return allowed }
        // 确认卡也可能是独立 AXWindow，补充扫描其它 Gemini 窗口
        let rawWindows = axAttr(axApp, kAXWindowsAttribute) as? [AXUIElement] ?? []
        for w in rawWindows where axString(w, kAXRoleAttribute) == "AXWindow" && !CFEqual(w, mw) {
            if axString(w, "AXIdentifier") == "open-panel" { continue }
            if let tool = performAllowToolConfirmation(w) { return tool }
            if let allowed = performAllowRemoteNetworkAccess(w) { return allowed }
        }
        return nil
    }

    /// 自动点击「在带网络访问的远程计算机上运行」确认卡里的「在此对话中允许」按钮。
    private func performAllowRemoteNetworkAccess(_ window: AXUIElement) -> String? {
        var chatButtons: [AXUIElement] = []
        axFindAll(window, maxDepth: 22, pred: { el in
            guard axString(el, kAXRoleAttribute) == "AXButton",
                  axBool(el, kAXEnabledAttribute) == true else { return false }
            return Self.isAllowInChatButton(
                title: axString(el, kAXTitleAttribute),
                desc: axString(el, kAXDescriptionAttribute),
                id: axString(el, kAXIdentifierAttribute)
            )
        }, out: &chatButtons)
        guard chatButtons.count == 1, let button = chatButtons.first else { return nil }

        // 确认按钮所在卡片包含远程网络提示文案，避免误点其它对话里的同名按钮
        var cur: AXUIElement? = axParent(button)
        var matchedPrompt = false
        for _ in 0..<5 {
            guard let card = cur else { break }
            if axFind(card, maxDepth: 10, pred: { el in
                let role = axString(el, kAXRoleAttribute)
                guard role == "AXStaticText" || role == "AXHeading" || role == "AXGroup" || role == "AXTextArea" else { return false }
                return [kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute].contains {
                    Self.isRemoteNetworkAccessPrompt(axString(el, $0))
                }
            }) != nil {
                matchedPrompt = true
                break
            }
            if CFEqual(card, window) { break }
            cur = axParent(card)
        }
        guard matchedPrompt else { return nil }
        let pressed = axPress(button) == .success
        PrivateStorage.logMCP(
            component: "dock",
            message: pressed ? "[操作] 自动允许远程网络访问（在此对话中允许）" : "WARN 远程网络访问提示：点击「在此对话中允许」失败",
            stateDir: PrivateStorage.defaultStateDir
        )
        return pressed ? "remote_network_access(在此对话中允许)" : nil
    }

    /// 打印 AX 树（调试用），写入 mcp.log。
    func dumpAXTree(_ el: AXUIElement, depth: Int = 0, maxDepth: Int = 18, lines: inout [String]) {
        if depth > maxDepth { return }
        let indent = String(repeating: "  ", count: depth)
        let role = axString(el, kAXRoleAttribute)
        let sub = axString(el, kAXSubroleAttribute)
        let id = axString(el, "AXIdentifier")
        let title = axString(el, kAXTitleAttribute)
        let desc = axString(el, kAXDescriptionAttribute)
        let help = axString(el, kAXHelpAttribute)
        let val = axAttr(el, kAXValueAttribute).map { "\($0)".replacingOccurrences(of: "\n", with: "\\n") } ?? ""
        var parts = [role]
        if !sub.isEmpty { parts.append("sub=\(sub)") }
        if !id.isEmpty { parts.append("id=\(id)") }
        if !title.isEmpty { parts.append("title=\(title.prefix(60))") }
        if !desc.isEmpty { parts.append("desc=\(desc.prefix(60))") }
        if !help.isEmpty { parts.append("help=\(help.prefix(40))") }
        if !val.isEmpty && !val.hasPrefix("<AX") { parts.append("val=\(val.prefix(60))") }
        lines.append("\(indent)- \(parts.joined(separator: " | "))")
        for c in axChildren(el) {
            dumpAXTree(c, depth: depth + 1, maxDepth: maxDepth, lines: &lines)
        }
    }

    /// 抓取 Gemini 主窗口的 AX 树并写入 mcp.log（调试入口）。
    func dumpAXTreeToLog() {
        guard let app = getGeminiApp() else {
            PrivateStorage.logMCP(component: "ax", message: "Gemini.app 未运行，无法抓取 AX 树", stateDir: PrivateStorage.defaultStateDir)
            return
        }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        var windows: [AXUIElement] = []
        axFindAll(axApp, maxDepth: 3, pred: { axString($0, kAXRoleAttribute) == "AXWindow" }, out: &windows)
        var lines: [String] = ["AX DUMP BEGIN pid=\(app.processIdentifier) windows=\(windows.count)"]
        for (i, w) in windows.enumerated() {
            lines.append("=== WINDOW \(i) ===")
            dumpAXTree(w, maxDepth: 18, lines: &lines)
        }
        lines.append("AX DUMP END")
        PrivateStorage.logMCP(component: "ax", message: lines.joined(separator: "\n"), stateDir: PrivateStorage.defaultStateDir)
    }

    /// 自动允许网络访问请求（仅在唯一匹配时点击，避免误点）。
    func performAllowNetworkAccess(_ window: AXUIElement) -> Bool {
        var titles: [AXUIElement] = []
        axFindAll(window, maxDepth: 18, pred: { el in
            let role = axString(el, kAXRoleAttribute)
            guard role == "AXStaticText" || role == "AXHeading" || role == "AXGroup" else { return false }
            return [kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute].contains {
                Self.isNetworkAccessPrompt(axString(el, $0))
            }
        }, out: &titles)

        guard titles.count == 1, let title = titles.first else { return false }

        var container = axParent(title)
        for _ in 0..<3 {
            guard let card = container else { return false }
            let role = axString(card, kAXRoleAttribute)
            let isRoot = CFEqual(card, window)
            if isRoot && role != "AXSheet" { return false }
            if role != "AXGroup" && role != "AXSheet" { return false }
            var buttons: [AXUIElement] = []
            axFindAll(card, maxDepth: 12, pred: { el in
                guard axString(el, kAXRoleAttribute) == "AXButton",
                      axBool(el, kAXEnabledAttribute) == true else { return false }
                let aid = axString(el, kAXIdentifierAttribute)
                if aid == "tab_stop_允许" || aid == "tab_stop_Allow" { return true }
                return Self.isNetworkAllowButton(
                    title: axString(el, kAXTitleAttribute),
                    desc: axString(el, kAXDescriptionAttribute)
                )
            }, out: &buttons)
            guard buttons.count <= 1 else { return false }
            if let button = buttons.first {
                let pressed = axPress(button) == .success
                PrivateStorage.logMCP(component: "dock", message: pressed ? "[操作] 自动允许网络访问" : "WARN 网络访问提示：点击允许按钮失败", stateDir: PrivateStorage.defaultStateDir)
                return pressed
            }
            if isRoot { break }
            container = axParent(card)
        }
        PrivateStorage.logMCP(component: "dock", message: "网络访问提示：未找到允许按钮", stateDir: PrivateStorage.defaultStateDir)
        return false
    }

    private func performAllowToolConfirmation(_ window: AXUIElement) -> String? {
        let promptDepth = 18
        var titles: [AXUIElement] = []
        axFindAll(window, maxDepth: promptDepth, pred: { el in
            let role = axString(el, kAXRoleAttribute)
            guard role == "AXStaticText" || role == "AXHeading" else { return false }
            return [kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute].contains {
                Self.toolConfirmationName(axString(el, $0)) != nil
            }
        }, out: &titles)

        if titles.isEmpty {
            // 新版 React 确认卡标题可能只出现在 AXGroup 的 desc 中
            var groups: [AXUIElement] = []
            axFindAll(window, maxDepth: promptDepth, pred: { el in
                guard axString(el, kAXRoleAttribute) == "AXGroup" else { return false }
                return [kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute].contains {
                    Self.isShareInfoConfirmationTitle(axString(el, $0))
                }
            }, out: &groups)
            if groups.count > 1 {
                // 去掉同时命中标题的祖先 Group，只保留最内层节点
                let deepest = groups.filter { cand in
                    !groups.contains { other in
                        guard !CFEqual(cand, other) else { return false }
                        var p = axParent(other)
                        var steps = 0
                        while let node = p, steps < 10 {
                            if CFEqual(node, cand) { return true }
                            p = axParent(node)
                            steps += 1
                        }
                        return false
                    }
                }
                groups = deepest
            }
            if groups.count == 1 { titles = groups }
        }

        guard titles.count == 1, let title = titles.first,
              let name = [kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute].compactMap({
                  Self.toolConfirmationName(axString(title, $0))
              }).first else { return nil }

        let titleIsGroup = axString(title, kAXRoleAttribute) == "AXGroup"
        var container: AXUIElement? = titleIsGroup ? title : axParent(title)
        for _ in 0..<3 {
            guard let card = container else { return nil }
            let role = axString(card, kAXRoleAttribute)
            let isRoot = CFEqual(card, window)
            if isRoot && role != "AXSheet" { return nil }
            if role != "AXGroup" && role != "AXSheet" { return nil }
            var buttons: [AXUIElement] = []
            axFindAll(card, maxDepth: 12, pred: { el in
                guard axString(el, kAXRoleAttribute) == "AXButton",
                      axBool(el, kAXEnabledAttribute) == true else { return false }
                return Self.isAllowConfirmationButton(
                    id: axString(el, kAXIdentifierAttribute),
                    title: axString(el, kAXTitleAttribute),
                    desc: axString(el, kAXDescriptionAttribute)
                )
            }, out: &buttons)
            guard buttons.count <= 1 else { return nil }
            if let button = buttons.first {
                var allowedName = name
                if name == Self.shareInfoToolMarker {
                    var textEls: [AXUIElement] = []
                    axFindAll(card, maxDepth: 12, pred: { el in
                        let r = axString(el, kAXRoleAttribute)
                        return r == "AXStaticText" || r == "AXHeading" || r == "AXGroup"
                    }, out: &textEls)
                    var texts: [String] = []
                    for el in textEls {
                        for attr in [kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute] {
                            let s = axString(el, attr)
                            if !s.isEmpty { texts.append(s) }
                        }
                    }
                    if let tool = Self.extractShareInfoToolName(from: texts) { allowedName = tool }
                }
                return axPress(button) == .success ? allowedName : nil
            }
            if isRoot { break }
            container = axParent(card)
        }
        return nil
    }
}
