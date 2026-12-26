import AppKit
import SwiftUI

@MainActor
final class ClaudeDockController: ObservableObject {
    @Published var isRunning = false
    @Published var statusText = "派活通道已停止"
    @Published var isAccessibilityTrusted = false
    @Published var isGeminiInstalled = false
    @Published var isGeminiRunning = false
    @Published var lockedUseEnabled = false
    @Published var lockedUseInstalled = false
    @Published var lockedUseFullAccessibility = false
    @Published var isInstallingLockedUse = false
    static let allTasksFilter = ""

    @Published var connectedFolders: [String] = []
    @Published var selectedFolder: String = allTasksFilter {
        didSet {
            if oldValue != selectedFolder {
                if !isPreparingPool {
                    clearBanner()
                }
                recomputeFilteredTasks()
                syncSelectedTaskWithFilter()
            }
        }
    }
    @Published var poolSlots: [String: Int] = [:]
    @Published var tasks: [DockTaskRecord] = []
    @Published var selectedTaskID: String?
    @Published var hoveredTaskID: String?
    @Published var isPreparingPool = false
    @Published var bannerMessage = ""
    @Published var bannerIsError = false
    @Published var toastMessage = ""
    @Published var toastIsError = false
    @Published var justCopiedEndpoint = false

    enum AgentKind {
        case claude, kiro, codex
    }

    let orchestrator: DockOrchestrator
    private var mcpService: DockMCPService?
    private var timer: Timer?
    private var bannerDismissWorkItem: DispatchWorkItem?
    private var toastDismissWorkItem: DispatchWorkItem?
    private var promptWatchTimer: Timer?
    private var isWatchingPrompts = false
    private var briefCache: [String: (signature: String, text: String)] = [:]
    private var resultCache: [String: (signature: String, text: String)] = [:]

    private func fileSig(_ path: String) -> String {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else { return "missing" }
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(size)-\(mtime)"
    }

    var isAllTasksSelected: Bool {
        selectedFolder == Self.allTasksFilter
    }

    @Published private(set) var filteredTasks: [DockTaskRecord] = []

    private func recomputeFilteredTasks() {
        if isAllTasksSelected {
            filteredTasks = tasks
            return
        }
        let selectedCanon = GeminiAXDriver.canonicalPath(selectedFolder)
        filteredTasks = tasks.filter { task in
            if !task.mountDir.isEmpty && GeminiAXDriver.canonicalPath(task.mountDir) == selectedCanon {
                return true
            }
            if !task.dir.isEmpty && GeminiAXDriver.isPath(GeminiAXDriver.canonicalPath(task.dir), under: selectedCanon) {
                return true
            }
            return false
        }
    }

    var selectedTask: DockTaskRecord? {
        filteredTasks.first { $0.taskID == selectedTaskID }
    }

    private func syncSelectedTaskWithFilter() {
        let list = filteredTasks
        if selectedTaskID == nil || !list.contains(where: { $0.taskID == selectedTaskID }) {
            selectedTaskID = list.first?.taskID
        }
    }

    var endpointURL: String {
        "http://127.0.0.1:\(mcpService?.boundPort ?? DockMCPService.defaultPort)/mcp"
    }

    var activeTaskCount: Int {
        tasks.filter { $0.status == "running" }.count
    }

    init() {
        self.orchestrator = DockOrchestrator()
        orchestrator.prepareFileChannel = { FileChannelManager.shared.prepareForDispatch($0) }
        self.lockedUseEnabled = orchestrator.lockedUse.isEnabled
        self.lockedUseInstalled = orchestrator.lockedUse.isInstalled
        self.lockedUseFullAccessibility = orchestrator.lockedUse.hasFullAccessibility
        self.tasks = orchestrator.listTasks()
        recomputeFilteredTasks()
        self.selectedTaskID = filteredTasks.first?.taskID
        self.orchestrator.onTasksChanged = { [weak self] updated in
            Task { @MainActor in
                guard let self else { return }
                self.tasks = updated
                self.recomputeFilteredTasks()
                self.syncSelectedTaskWithFilter()
                let newCounts = self.orchestrator.allPoolSlotCounts()
                if self.poolSlots != newCounts {
                    self.poolSlots = newCounts
                }
                self.syncPromptWatcher()
            }
        }
        self.orchestrator.lockedUse.onAccessibilityStateChanged = { [weak self] granted in
            Task { @MainActor in
                guard let self else { return }
                let changed = self.lockedUseFullAccessibility != granted
                self.lockedUseFullAccessibility = granted
                if changed && granted && self.lockedUseInstalled && self.lockedUseEnabled {
                    self.showToast("锁屏派活已完全授权，可以锁屏派活了。", isError: false, autoDismissSec: 5)
                }
            }
        }
        syncPromptWatcher()
    }

    func setLockedUseEnabled(_ on: Bool) {
        if on {
            if !lockedUseInstalled {
                installLockedUsePlugin()
                return
            }
            if !lockedUseFullAccessibility {
                guideAndOpenLockedUsePermissionSettings()
                return
            }
        }
        lockedUseEnabled = on
        orchestrator.lockedUse.setEnabled(on)
        refreshLockedUseStatus()
        if on {
            showToast("锁屏派活已开启：锁屏时会自动解锁执行派活任务，任务结束或检测到本地输入后立即重新锁屏。", isError: false, autoDismissSec: 5)
        } else {
            showToast("锁屏派活已关闭。", isError: false, autoDismissSec: 4)
        }
    }

    func guideAndOpenLockedUsePermissionSettings() {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let isNew = version.majorVersion > 27 || (version.majorVersion == 27 && version.minorVersion >= 3)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = isNew ? "需要开启「系统与 App 保护覆盖」权限" : "需要开启「辅助功能」权限"
        alert.informativeText = isNew
            ? "锁屏派活需要让 Gemini Helper 控制整台 Mac 和所有 App（不是只控制 Gemini 这 1 个 App）。\n\n请在接下来打开的系统设置中：\n1. 点击列表下方的「+」号\n2. 选择「选择 App…」，添加 /Applications/Gemini Helper.app\n3. 将访问范围设为「控制整台 Mac 和所有 App」（始终允许）\n（如已有 Gemini Helper 的「1 个 App」条目，可先点列表下方的「−」移除再重新添加）\n\n完成后回到 Gemini Helper，顶部会自动变为「锁屏派活已授权」。"
            : "锁屏派活需要完整的辅助功能权限。\n\n请在接下来打开的系统设置中：\n1. 找到 Gemini Helper\n2. 打开右侧开关\n\n完成后回到 Gemini Helper，顶部会自动变为「锁屏派活已授权」。"
        alert.addButton(withTitle: "打开系统设置")
        alert.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            orchestrator.lockedUse.requestFullAccessibilityPrompt()
            orchestrator.lockedUse.openAccessibilitySettings()
            showToast(
                isNew
                    ? "请在「系统与 App 保护覆盖」中点列表下方「+」号添加 Gemini Helper，并设为「控制整台 Mac 和所有 App」，完成后会自动变绿。"
                    : "请在「辅助功能」中打开 Gemini Helper 开关，完成后会自动变绿。",
                isError: false,
                autoDismissSec: 8
            )
        }
    }

    func installLockedUsePlugin() {
        guard !isInstallingLockedUse else { return }
        isInstallingLockedUse = true
        showToast("等待系统授权（优先触控 ID，失败回退密码）…", isError: false, autoDismissSec: 8)
        let manager = orchestrator.lockedUse
        DispatchQueue.global(qos: .userInitiated).async {
            let result = manager.installPluginWithAuthorization()
            Task { @MainActor in
                self.isInstallingLockedUse = false
                self.refreshLockedUseStatus()
                switch result {
                case .success:
                    self.lockedUseEnabled = true
                    self.refreshLockedUseStatus()
                    if !self.lockedUseFullAccessibility {
                        DispatchQueue.main.async {
                            self.guideAndOpenLockedUsePermissionSettings()
                        }
                    } else {
                        self.showToast("锁屏授权插件安装成功，锁屏派活已开启。", isError: false, autoDismissSec: 5)
                    }
                case .cancelled:
                    self.showToast("已取消管理员授权，未安装锁屏授权插件。", isError: false, autoDismissSec: 4)
                case .failed(let msg):
                    self.showToast("安装锁屏授权插件失败：\(msg)", isError: true, autoDismissSec: 8)
                }
            }
        }
    }

    func uninstallLockedUsePlugin() {
        guard !isInstallingLockedUse else { return }
        isInstallingLockedUse = true
        showToast("等待系统授权卸载锁屏授权插件…", isError: false, autoDismissSec: 8)
        let manager = orchestrator.lockedUse
        DispatchQueue.global(qos: .userInitiated).async {
            let result = manager.uninstallPluginWithAuthorization()
            Task { @MainActor in
                self.isInstallingLockedUse = false
                self.refreshLockedUseStatus()
                switch result {
                case .success:
                    self.lockedUseEnabled = false
                    self.showToast("锁屏授权插件已卸载。", isError: false, autoDismissSec: 4)
                case .cancelled:
                    self.showToast("已取消管理员授权，未卸载。", isError: false, autoDismissSec: 4)
                case .failed(let msg):
                    self.showToast("卸载锁屏授权插件失败：\(msg)", isError: true, autoDismissSec: 8)
                }
            }
        }
    }

    func toggleLockedUse() {
        if lockedUseInstalled && lockedUseEnabled && lockedUseFullAccessibility {
            setLockedUseEnabled(false)
        } else {
            setLockedUseEnabled(true)
        }
    }

    func refreshLockedUseStatus() {
        lockedUseEnabled = orchestrator.lockedUse.isEnabled
        lockedUseInstalled = orchestrator.lockedUse.isInstalled
        lockedUseFullAccessibility = orchestrator.lockedUse.hasFullAccessibility
    }

    func shutdownLockedUse() {
        orchestrator.lockedUse.shutdown()
    }

    func setEnvironmentRefreshActive(_ active: Bool) {
        if active {
            refreshEnvironment()
            guard timer == nil else { return }
            timer = Timer.scheduledTimer(withTimeInterval: 10.0, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.refreshEnvironment() }
            }
        } else {
            timer?.invalidate()
            timer = nil
        }
    }

    private func syncPromptWatcher() {
        // 常驻监控：有派活任务或 Gemini 在前台时 5 秒一次，其余空闲时 30 秒一次
        promptWatchTimer?.invalidate()
        let geminiFrontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == GeminiAXDriver.geminiBundleID
        let interval: TimeInterval = (activeTaskCount > 0 || geminiFrontmost) ? 5.0 : 30.0
        promptWatchTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.watchPrompts() }
        }
    }

    private var isScreenLocked: Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        if let b = session["CGSSessionScreenIsLocked"] as? Bool { return b }
        if let n = session["CGSSessionScreenIsLocked"] as? NSNumber { return n.boolValue }
        return false
    }

    private func watchPrompts() {
        let geminiRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: GeminiAXDriver.geminiBundleID).isEmpty
        guard geminiRunning, AXIsProcessTrusted(), !isWatchingPrompts, !isScreenLocked else {
            syncPromptWatcher()
            return
        }
        isWatchingPrompts = true
        let orchestrator = self.orchestrator
        DispatchQueue.global(qos: .utility).async {
            let allowed = orchestrator.allowPendingPromptsFromWatcher()
            Task { @MainActor in
                self.isWatchingPrompts = false
                if let allowed {
                    PrivateStorage.logMCP(
                        component: "dock",
                        message: "[操作] 常驻监控自动允许 \(allowed)",
                        stateDir: PrivateStorage.defaultStateDir
                    )
                }
                self.syncPromptWatcher()
            }
        }
    }

    func refreshEnvironment(reconcilePool: Bool = false) {
        let orch = orchestrator
        DispatchQueue.global(qos: .utility).async {
            if reconcilePool {
                _ = orch.reconcilePoolWithSidebar(openSidebar: true)
            }
            let check = orch.driver.check()
            let counts = orch.allPoolSlotCounts()
            Task { @MainActor in
                if self.isAccessibilityTrusted != check.trusted {
                    self.isAccessibilityTrusted = check.trusted
                }
                if self.isGeminiInstalled != check.geminiInstalled {
                    self.isGeminiInstalled = check.geminiInstalled
                }
                if self.isGeminiRunning != check.geminiRunning {
                    self.isGeminiRunning = check.geminiRunning
                }
                if self.connectedFolders != check.connectedFolders {
                    self.connectedFolders = check.connectedFolders
                }
                if self.poolSlots != counts {
                    self.poolSlots = counts
                }
                if !self.selectedFolder.isEmpty && !check.connectedFolders.contains(self.selectedFolder) {
                    self.selectedFolder = Self.allTasksFilter
                }
            }
        }
    }

    func start() {
        guard !isRunning else { return }
        let service = DockMCPService(orchestrator: orchestrator, port: DockMCPService.defaultPort)
        do {
            try service.start()
            mcpService = service
            isRunning = true
            statusText = "派活通道运行中 (:\(service.boundPort))"
            bannerMessage = ""
        } catch {
            isRunning = false
            statusText = "派活通道启动失败"
            bannerMessage = error.localizedDescription
            bannerIsError = true
        }
    }

    func stop() {
        mcpService?.stop()
        mcpService = nil
        isRunning = false
        statusText = "派活通道已停止"
    }

    func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    func showBanner(_ message: String, isError: Bool, autoDismissSec: Double? = nil) {
        bannerDismissWorkItem?.cancel()
        bannerDismissWorkItem = nil
        bannerMessage = message
        bannerIsError = isError
        if let delay = autoDismissSec {
            let work = DispatchWorkItem { [weak self] in
                Task { @MainActor in
                    guard let self, !self.isPreparingPool else { return }
                    self.bannerMessage = ""
                }
            }
            bannerDismissWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    func clearBanner() {
        bannerDismissWorkItem?.cancel()
        bannerDismissWorkItem = nil
        bannerMessage = ""
    }

    func showToast(_ message: String, isError: Bool, autoDismissSec: Double = 5) {
        toastDismissWorkItem?.cancel()
        toastDismissWorkItem = nil
        toastMessage = message
        toastIsError = isError
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.toastMessage = ""
            }
        }
        toastDismissWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + autoDismissSec, execute: work)
    }

    func clearToast() {
        toastDismissWorkItem?.cancel()
        toastDismissWorkItem = nil
        toastMessage = ""
    }

    func preparePool(count: Int = 2) {
        let target = selectedFolder.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else {
            showBanner("请先在 Gemini「设置 → 任务 → 关联的文件夹」添加至少一个项目目录", isError: true)
            return
        }
        guard !isPreparingPool else { return }
        isPreparingPool = true
        showBanner("正在为 \(URL(fileURLWithPath: target).lastPathComponent) 预建 \(count) 个可复用会话…", isError: false)
        let orch = orchestrator
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = orch.preparePool(dir: target, count: count)
            Task { @MainActor in
                self.isPreparingPool = false
                self.showBanner(outcome.message, isError: !outcome.ok, autoDismissSec: outcome.ok ? 6.0 : nil)
                self.refreshEnvironment()
            }
        }
    }

    func stopTask(_ task: DockTaskRecord) {
        let orch = orchestrator
        let tid = task.taskID
        DispatchQueue.global(qos: .userInitiated).async {
            let res = orch.stopTask(taskID: tid)
            Task { @MainActor in
                self.showBanner(res.message, isError: !res.ok, autoDismissSec: res.ok ? 4.0 : nil)
                self.refreshEnvironment()
            }
        }
    }

    func installAgent(_ target: AgentIntegrationTarget) {
        if !isRunning {
            start()
        }
        guard isRunning else {
            showBanner("派活通道未启动，无法接入 \(target.title)", isError: true)
            return
        }
        let endpoint = endpointURL
        showBanner("正在接入 \(target.title)…", isError: false)
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let message = try AgentIntegration.install(target: target, endpoint: endpoint)
                Task { @MainActor in
                    self.showBanner(message, isError: false, autoDismissSec: 8)
                }
            } catch {
                Task { @MainActor in
                    self.showBanner("接入 \(target.title) 失败：\(error.localizedDescription)", isError: true)
                }
            }
        }
    }

    func installAllDetectedAgents() {
        if !isRunning { start() }
        guard isRunning else {
            showBanner("派活通道未启动，无法接入", isError: true)
            return
        }
        let endpoint = endpointURL
        let targets = AgentIntegrationTarget.allCases.filter { AgentIntegration.isInstalled($0) }
        guard !targets.isEmpty else {
            showBanner("未检测到 Claude Code、Kiro CLI 或 Codex", isError: true)
            return
        }
        showBanner("正在接入 \(targets.map(\.title).joined(separator: "、"))…", isError: false)
        DispatchQueue.global(qos: .userInitiated).async {
            var succeeded: [String] = []
            var failed: [String] = []
            for target in targets {
                do {
                    _ = try AgentIntegration.install(target: target, endpoint: endpoint)
                    succeeded.append(target.title)
                } catch {
                    failed.append("\(target.title)：\(error.localizedDescription)")
                }
            }
            Task { @MainActor in
                if failed.isEmpty {
                    self.showBanner("已接入 \(succeeded.joined(separator: "、"))。请重启对应 App 或新开会话。", isError: false, autoDismissSec: 8)
                } else {
                    self.showBanner("成功：\(succeeded.joined(separator: "、"))；失败：\(failed.joined(separator: "；"))", isError: true)
                }
            }
        }
    }

    func copyRegisterCommand(for agent: AgentKind) {
        let cmd: String
        switch agent {
        case .claude:
            cmd = ["claude", "mcp", "add", "--transport", "http", "-s", "user", "gemini-app", endpointURL].joined(separator: " ")
        case .kiro:
            cmd = ["kiro-cli", "mcp", "add", "--name", "gemini-app", "--url", endpointURL, "--scope", "global"].joined(separator: " ")
        case .codex:
            cmd = ["codex", "mcp", "add", "gemini-app", "--url", endpointURL].joined(separator: " ")
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(cmd, forType: .string)
        justCopiedEndpoint = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
            self?.justCopiedEndpoint = false
        }
    }

    func readResultText(for task: DockTaskRecord) -> String {
        let sig = fileSig(task.resultPath)
        if let cached = resultCache[task.taskID], cached.signature == sig, sig != "missing" {
            return cached.text
        }
        if sig != "missing",
           let data = try? Data(contentsOf: URL(fileURLWithPath: task.resultPath)),
           let text = String(data: data, encoding: .utf8), !text.isEmpty {
            resultCache[task.taskID] = (sig, text)
            return text
        }
        if let preview = task.resultPreview, !preview.isEmpty {
            return preview
        }
        return "（尚未生成 result.md）"
    }

    func readBriefText(for task: DockTaskRecord) -> String {
        let sig = fileSig(task.briefPath)
        if let cached = briefCache[task.taskID], cached.signature == sig, sig != "missing" {
            return cached.text
        }
        if sig != "missing",
           let data = try? Data(contentsOf: URL(fileURLWithPath: task.briefPath)),
           let text = String(data: data, encoding: .utf8), !text.isEmpty {
            briefCache[task.taskID] = (sig, text)
            return text
        }
        return "（任务书文件不存在）"
    }

    /// 列表卡片用的一行摘要：取任务书第一行，过长时截断。
    static func briefSummary(_ text: String, limit: Int = 60) -> String {
        let firstLine = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? ""
        return firstLine.count > limit ? String(firstLine.prefix(limit)) + "…" : firstLine
    }
}

// MARK: - Claude Dock View

struct DockTaskRowCard: View {
    let task: DockTaskRecord
    let briefSummary: String
    let isSelected: Bool
    let isHovered: Bool
    let formattedDate: String
    @Environment(\.colorScheme) private var colorScheme

    private var tint: Color {
        switch task.status {
        case "done": return .green
        case "running": return .blue
        case "stopped": return .orange
        default: return .red
        }
    }

    private var statusLabel: String {
        switch task.status {
        case "done": return "已完成"
        case "running": return "进行中"
        case "timeout": return "超时"
        case "stopped": return "已停止"
        default: return "失败"
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Circle().fill(tint).frame(width: 6, height: 6)
                Text(statusLabel)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(tint)
                if task.isFollowup {
                    Text("追问")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(formattedDate)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Text(task.taskID)
                .font(.callout.monospaced())
                .lineLimit(1)
            if !briefSummary.isEmpty {
                Text(briefSummary)
                    .font(.caption)
                    .foregroundStyle(.primary.opacity(0.85))
                    .lineLimit(2)
            }
            HStack(spacing: 6) {
                Image(systemName: "folder")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(URL(fileURLWithPath: task.dir).lastPathComponent)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                if let code = task.exitCode {
                    Text("exit \(code)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            shape.fill(
                isSelected
                    ? Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.085)
                    : (isHovered ? Color.primary.opacity(0.05) : Color.primary.opacity(0.02))
            )
        )
        .overlay(
            shape.strokeBorder(
                isSelected
                    ? Color.primary.opacity(colorScheme == .dark ? 0.24 : 0.16)
                    : Color.white.opacity(isHovered ? 0.24 : 0.12),
                lineWidth: isSelected ? 0.9 : 0.65
            )
        )
        .contentShape(shape)
    }
}

struct ClaudeDockWorkspaceView: View {
    @ObservedObject var dock: ClaudeDockController
    @Environment(\.colorScheme) private var colorScheme

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss"
        return f
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Environment & Pool Control Strip
            HStack(spacing: 12) {
                HStack(spacing: 8) {
                    StatusPill(
                        text: dock.isAccessibilityTrusted ? "辅助功能已授权" : "缺少辅助功能权限",
                        tint: dock.isAccessibilityTrusted ? .green : .orange,
                        coloredText: !dock.isAccessibilityTrusted
                    )
                    if !dock.isAccessibilityTrusted {
                        Button("打开系统设置") {
                            dock.openAccessibilitySettings()
                        }
                        .liquidGlassButton()
                        .controlSize(.small)
                    }
                    if dock.lockedUseInstalled && dock.lockedUseEnabled && dock.lockedUseFullAccessibility {
                        StatusPill(text: "锁屏派活已授权", tint: .green, icon: "lock.shield", iconLeading: true)
                    } else {
                        Button {
                            dock.setLockedUseEnabled(true)
                        } label: {
                            StatusPill(
                                text: dock.isInstallingLockedUse ? "等待系统授权…" : "锁屏派活授权",
                                tint: .orange,
                                coloredText: true,
                                icon: "lock.shield",
                                iconLeading: true
                            )
                        }
                        .buttonStyle(.plain)
                        .disabled(dock.isInstallingLockedUse)
                        .help("点击安装锁屏授权插件（优先触控 ID，失败回退密码）")
                    }
                    StatusPill(
                        text: dock.isGeminiRunning ? "Gemini.app 运行中" : (dock.isGeminiInstalled ? "Gemini.app 未启动" : "未安装 Gemini.app"),
                        tint: dock.isGeminiRunning ? .green : (dock.isGeminiInstalled ? .secondary : .red)
                    )
                }

                Spacer()

                if !dock.connectedFolders.isEmpty {
                    Picker("挂载目录", selection: $dock.selectedFolder) {
                        Text("所有任务")
                            .tag(ClaudeDockController.allTasksFilter)
                        Divider()
                        ForEach(dock.connectedFolders, id: \.self) { folder in
                            let count = dock.poolSlots[folder] ?? 0
                            Text("\(URL(fileURLWithPath: folder).lastPathComponent)（\(count) 会话）")
                                .tag(folder)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 210)
                }

                GlassActionGroup(spacing: 8) {
                    Button {
                        dock.preparePool(count: 1)
                    } label: {
                        Label(dock.isPreparingPool ? "建会话中…" : "预建 1 会话", systemImage: "rectangle.stack.badge.plus")
                            .font(.caption.weight(.medium))
                    }
                    .liquidGlassButton(prominent: !dock.isAllTasksSelected && (dock.poolSlots[dock.selectedFolder] ?? 0) == 0 && !dock.connectedFolders.isEmpty)
                    .disabled(dock.isAllTasksSelected || dock.isPreparingPool || dock.connectedFolders.isEmpty || !dock.isAccessibilityTrusted)

                    Menu {
                        Button("一键接入 Claude Code") {
                            dock.installAgent(.claude)
                        }
                        Button("一键接入 Kiro CLI") {
                            dock.installAgent(.kiro)
                        }
                        Button("一键接入 Codex") {
                            dock.installAgent(.codex)
                        }
                        Button("一键接入全部已安装") {
                            dock.installAllDetectedAgents()
                        }
                        Divider()
                        Button("复制 Claude Code 命令") {
                            dock.copyRegisterCommand(for: .claude)
                        }
                        Button("复制 Kiro CLI 命令") {
                            dock.copyRegisterCommand(for: .kiro)
                        }
                        Button("复制 Codex 命令") {
                            dock.copyRegisterCommand(for: .codex)
                        }
                    } label: {
                        Label(dock.justCopiedEndpoint ? "已复制接入命令" : "一键接入", systemImage: dock.justCopiedEndpoint ? "checkmark" : "bolt.horizontal.circle")
                            .font(.caption.weight(.medium))
                    }
                    .liquidGlassButton()
                    .help("写入 MCP 配置并安装 gemini-app Skill（修改前自动备份）")
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .liquidGlassPanel(cornerRadius: 16)

            if !dock.bannerMessage.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: dock.bannerIsError ? "exclamationmark.triangle.fill" : "info.circle.fill")
                        .foregroundStyle(dock.bannerIsError ? .orange : .blue)
                    Text(dock.bannerMessage)
                        .font(.caption)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    Spacer()
                    if !dock.isPreparingPool {
                        Button {
                            dock.clearBanner()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 18, height: 18)
                        }
                        .buttonStyle(.plain)
                        .help("关闭提示")
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .liquidGlassCapsule(tint: (dock.bannerIsError ? Color.orange : Color.blue).opacity(0.18))
            }

            // Split Workspace: Tasks + Result Preview
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Label("派活任务(\(dock.filteredTasks.count))", systemImage: "paperplane.circle")
                            .font(.headline.monospacedDigit())
                        Spacer()
                        Button {
                            dock.refreshEnvironment(reconcilePool: true)
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.plain)
                        .help("刷新状态")
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 14)

                    if dock.filteredTasks.isEmpty {
                        VStack(spacing: 10) {
                            Spacer()
                            Image(systemName: "paperplane")
                                .font(.system(size: 28))
                                .foregroundStyle(.secondary.opacity(0.75))
                            Text(dock.tasks.isEmpty ? "尚无派活记录" : "该目录下尚无派活记录")
                                .font(.callout.weight(.medium))
                                .foregroundStyle(.secondary)
                            Text("端口 18767 仅暴露 dispatch / followup / status / wait_for_task")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 12)
                            Spacer()
                        }
                        .frame(maxWidth: .infinity)
                    } else {
                        ScrollView {
                            LazyVStack(spacing: 8) {
                                ForEach(dock.filteredTasks) { task in
                                    DockTaskRowCard(
                                        task: task,
                                        briefSummary: ClaudeDockController.briefSummary(dock.readBriefText(for: task)),
                                        isSelected: dock.selectedTaskID == task.taskID,
                                        isHovered: dock.hoveredTaskID == task.taskID,
                                        formattedDate: Self.dateFormatter.string(from: Date(timeIntervalSince1970: task.startedAt))
                                    )
                                    .onHover { hovering in
                                        dock.hoveredTaskID = hovering ? task.taskID : (dock.hoveredTaskID == task.taskID ? nil : dock.hoveredTaskID)
                                    }
                                    .onTapGesture {
                                        dock.selectedTaskID = task.taskID
                                    }
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.bottom, 12)
                        }
                    }
                }
                .frame(width: 300)
                .frame(maxHeight: .infinity)
                .liquidGlassPanel(cornerRadius: 20)

                // Right Detail Panel
                VStack(alignment: .leading, spacing: 12) {
                    if let task = dock.selectedTask {
                        HStack(alignment: .center, spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 8) {
                                    Text(task.taskID)
                                        .font(.headline.monospaced())
                                    StatusPill(
                                        text: task.status == "done" ? "已完成" : (task.status == "running" ? "进行中" : task.status),
                                        tint: task.status == "done" ? .green : (task.status == "running" ? .blue : .orange),
                                        coloredText: true
                                    )
                                }
                                Text(task.message)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                            Spacer()
                            if task.status == "running" {
                                Button {
                                    dock.stopTask(task)
                                } label: {
                                    Label("停止任务", systemImage: "stop.circle.fill")
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(.red)
                                }
                                .liquidGlassButton()
                            }
                        }

                        HStack(spacing: 8) {
                            MetadataChip(icon: "folder", label: URL(fileURLWithPath: task.dir).lastPathComponent)
                            if !task.convID.isEmpty {
                                MetadataChip(icon: "bubble.left.and.bubble.right", label: String(task.convID.suffix(12)))
                            }
                            if task.autoContinueTotal > 0 {
                                MetadataChip(icon: "arrow.triangle.2.circlepath", label: "自动续跑 \(task.autoContinueTotal) 次")
                            }
                            Spacer()
                        }

                        ScrollView(.vertical) {
                            VStack(alignment: .leading, spacing: 12) {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("任务书")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                    Text(dock.readBriefText(for: task))
                                        .font(.system(size: 12, design: .monospaced))
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                Divider()
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("执行结果")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                    Text(dock.readResultText(for: task))
                                        .font(.system(size: 12, design: .monospaced))
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(colorScheme == .dark ? Color.black.opacity(0.32) : Color.white.opacity(0.42))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(.white.opacity(colorScheme == .dark ? 0.14 : 0.45), lineWidth: 0.75)
                        )
                    } else {
                        VStack(spacing: 10) {
                            Spacer()
                            Image(systemName: "doc.text.magnifyingglass")
                                .font(.system(size: 32))
                                .foregroundStyle(.secondary.opacity(0.7))
                            Text("等待 Claude 派发任务")
                                .font(.headline)
                                .foregroundStyle(.secondary)
                            Text("点击右上角「一键接入」写入 MCP 配置并安装 Skill；没有空闲会话时会自动创建")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: 380)
                            Spacer()
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .liquidGlassPanel(cornerRadius: 20)
            }
        }
        .overlay(alignment: .bottom) {
            if !dock.toastMessage.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: dock.toastIsError ? "exclamationmark.triangle.fill" : "info.circle.fill")
                        .foregroundStyle(dock.toastIsError ? .orange : .blue)
                    Text(dock.toastMessage)
                        .font(.caption)
                        .foregroundStyle(.primary)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.leading)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .liquidGlassCapsule(tint: (dock.toastIsError ? Color.orange : Color.blue).opacity(0.3))
                .shadow(radius: 8)
                .padding(.horizontal, 24)
                .padding(.bottom, 18)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: dock.toastMessage)
    }
}
