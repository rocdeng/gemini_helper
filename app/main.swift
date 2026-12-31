import AppKit
import Combine
import ServiceManagement
import SwiftUI

typealias PendingCommand = PendingCommandRequest

enum AppVersion {
    static let short: String = {
        if let value = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return "0.4.0"
    }()

    static let build: String? = {
        if let value = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }()

    static var display: String {
        if let build {
            return "v\(short) (\(build))"
        }
        return "v\(short)"
    }
}

struct CommandLog: Identifiable {
    private static let alwaysAllowBlockedCommands = PendingCommandRequest.alwaysAllowBlockedCommands
    private static var searchPaths: [String] { CommandRunner.searchPaths }

    let id: String
    let date: Date
    let durationMS: Int?
    let request: [String: Any]
    let result: [String: Any]
    let detail: String

    var arguments: [String: Any] { request["arguments"] as? [String: Any] ?? [:] }
    var payload: [String: Any] {
        guard let text = (result["content"] as? [[String: Any]])?.first?["text"] as? String,
              let data = text.data(using: .utf8) else { return [:] }
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }
    var executable: String? { payload["executable"] as? String }
    var resolvedExecutable: String? {
        if let executable, !executable.isEmpty { return executable }
        guard let raw = arguments["command"] as? String, !raw.isEmpty else { return nil }
        let fm = FileManager.default
        if raw.hasPrefix("/") || raw.hasPrefix("~") {
            let expanded = (raw as NSString).expandingTildeInPath
            guard fm.isExecutableFile(atPath: expanded) else { return nil }
            return URL(fileURLWithPath: expanded).resolvingSymlinksInPath().path
        }
        for dir in Self.searchPaths {
            let candidate = (dir as NSString).appendingPathComponent(raw)
            if fm.isExecutableFile(atPath: candidate) {
                return URL(fileURLWithPath: candidate).resolvingSymlinksInPath().path
            }
        }
        return nil
    }
    var exitCode: Int? { payload["exit_code"] as? Int }
    var command: String {
        let command = arguments["command"] as? String ?? request["name"] as? String ?? "未知调用"
        return ([command] + (arguments["args"] as? [String] ?? [])).joined(separator: " ")
    }
    var cwd: String { (payload["cwd"] as? String) ?? (arguments["cwd"] as? String) ?? "—" }
    var resolvedCwd: String? {
        guard cwd != "—", !cwd.isEmpty else { return nil }
        let expanded = (cwd as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded).resolvingSymlinksInPath().path
    }
    var folderName: String {
        cwd == "—" ? "—" : URL(fileURLWithPath: cwd).lastPathComponent
    }
    var program: String {
        let raw = resolvedExecutable ?? (arguments["command"] as? String ?? "")
        return URL(fileURLWithPath: raw).lastPathComponent
    }
    var canAlwaysAllow: Bool {
        guard let exec = resolvedExecutable, resolvedCwd != nil else { return false }
        return !Self.alwaysAllowBlockedCommands.contains(URL(fileURLWithPath: exec).lastPathComponent)
    }
    var approval: String? {
        if let value = arguments["approval"] as? String { return value }
        return payload["approval"] as? String
    }
    var isError: Bool { result["isError"] as? Bool ?? false }
    var status: String {
        switch approval {
        case "rejected": return "已拒绝"
        case "timeout": return "审批超时"
        default: return isError ? "失败" : "已完成"
        }
    }
    var statusTint: Color {
        switch approval {
        case "rejected": return .orange
        case "timeout": return .orange
        default: return isError ? .red : .green
        }
    }
    var approvalText: String {
        switch approval {
        case "once": return "本次允许"
        case "always": return "始终允许"
        case "remembered": return "永久授权自动放行"
        case "auto": return "自动允许"
        case "rejected": return "已拒绝"
        case "timeout": return "审批超时"
        default: return "—"
        }
    }

    static func parse(_ line: String, index: Int) -> CommandLog? {
        guard let data = line.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let request = object["request"] as? [String: Any],
              let result = object["result"] as? [String: Any] else { return nil }
        let pretty = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        return CommandLog(
            id: "\(object["ts"] ?? index)-\(index)",
            date: Date(timeIntervalSince1970: object["ts"] as? TimeInterval ?? 0),
            durationMS: object["duration_ms"] as? Int,
            request: request, result: result,
            detail: String(data: pretty ?? data, encoding: .utf8) ?? line
        )
    }
}

enum ConnectionStatus {
    case never, connected, disconnected

    var label: String {
        switch self {
        case .never: return "Gemini 尚未连接"
        case .connected: return "Gemini 已连接"
        case .disconnected: return "Gemini 连接已断开，新开会话可恢复"
        }
    }
}

enum AppWorkspaceTab: String, CaseIterable, Identifiable {
    case command = "本机命令"
    case dock = "Agent 派活"
    var id: String { rawValue }
}

@MainActor
final class DockController: ObservableObject {
    @Published var roots: [String] = []
    @Published var status = "本机服务已停止"
    @Published var isRunning = false
    @Published var isStarting = false
    @Published var pending: PendingCommand?
    @Published var records: [CommandLog] = []
    @Published var selectedID: String?
    @Published var hoveredID: String?
    @Published var justCopied = false
    @Published var isSearchExpanded = false
    @Published var searchQuery = ""
    @Published var logWarning = ""
    @Published var connectionStatus = ConnectionStatus.never
    @Published var activeTab: AppWorkspaceTab = .command
    @Published var showCopyToast = false

    private var commandService: CommandMCPService?
    private var timer: Timer?
    private var lastRequestLogSignature: String?
    private var lastMCPLogSignature: String?
    private var permissionRules: [String: [String: Bool]] = [:]
    private var permissionsSignature: String?
    private let base = PrivateStorage.defaultStateDir

    var autoStartService: Bool {
        get { UserDefaults.standard.bool(forKey: "autoStartService") }
        set { UserDefaults.standard.set(newValue, forKey: "autoStartService") }
    }

    var filteredRecords: [CommandLog] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return records }
        return records.filter { record in
            record.command.localizedCaseInsensitiveContains(query)
                || record.cwd.localizedCaseInsensitiveContains(query)
                || record.program.localizedCaseInsensitiveContains(query)
                || record.status.localizedCaseInsensitiveContains(query)
                || record.approvalText.localizedCaseInsensitiveContains(query)
        }
    }
    var selected: CommandLog? { records.first { $0.id == selectedID } }

    func toggleSearch() {
        if isSearchExpanded {
            isSearchExpanded = false
            searchQuery = ""
        } else {
            isSearchExpanded = true
        }
    }

    func clearSearch() {
        searchQuery = ""
    }

    var canRevokeSelected: Bool {
        guard let selected else { return false }
        return canRevokePermission(for: selected)
    }

    var canGrantSelected: Bool {
        guard let selected else { return false }
        return canGrantPermission(for: selected)
    }

    func isPermanentlyAllowed(_ record: CommandLog) -> Bool {
        guard let cwd = record.resolvedCwd, let executable = record.resolvedExecutable else { return false }
        return permission(cwd: cwd, executable: executable)
    }

    func canRevokePermission(for record: CommandLog) -> Bool {
        isPermanentlyAllowed(record)
    }

    func canGrantPermission(for record: CommandLog) -> Bool {
        record.canAlwaysAllow && !isPermanentlyAllowed(record)
    }

    private static let authorizedRootKey = "authorizedRoot"
    /// 是否已指定授权根目录。没有默认值，未指定前 MCP 命令和派活自动加入不可用。
    @Published var rootConfigured = UserDefaults.standard.string(forKey: authorizedRootKey) != nil

    var authorizedRoot: String { roots.first ?? "" }

    private func runningStatus(port: UInt16) -> String {
        rootConfigured ? "本机服务运行中 (:\(port))" : "请先指定授权根目录"
    }

    /// 修改授权根目录并立即生效，不重启服务，避免中断正在执行的命令。
    func setAuthorizedRoot(_ path: String) throws {
        let canonical = try FileChannelManager.directoryPath(path)
        try commandService?.runner.updateRoots([canonical])
        UserDefaults.standard.set(canonical, forKey: Self.authorizedRootKey)
        roots = [canonical]
        rootConfigured = true
        if let service = commandService {
            status = runningStatus(port: service.boundPort)
        }
        // 派活自动加入的白名单条目按新根目录重新判断
        if let service = commandService {
            FileChannelManager.shared.attach(runner: service.runner)
        }
    }

    init() {
        roots = UserDefaults.standard.string(forKey: Self.authorizedRootKey).map { [$0] } ?? []
        refresh()
    }

    func setRefreshTimerActive(_ active: Bool) {
        if active {
            refresh()
            guard timer == nil else { return }
            timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.refresh() }
            }
        } else {
            timer?.invalidate()
            timer = nil
        }
    }

    func refresh() {
        let running = commandService?.isRunning == true
        if isRunning != running {
            isRunning = running
        }
        let newStatus: String
        if running {
            if isStarting { isStarting = false }
            newStatus = "本机服务运行中 (:\(commandService?.boundPort ?? 18766))"
        } else if !isStarting {
            newStatus = "本机服务已停止"
        } else {
            newStatus = status
        }
        if status != newStatus {
            status = newStatus
        }
        refreshLogs()
        refreshConnection()
        refreshPermissions()
    }

    private func fileSignature(_ url: URL) -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(size)-\(mtime)"
    }

    private func refreshLogs() {
        let path = base.appendingPathComponent("request-log.jsonl")
        let signature = fileSignature(path)
        guard signature != lastRequestLogSignature else { return }
        lastRequestLogSignature = signature
        guard signature != nil else {
            records = []
            logWarning = ""
            return
        }
        do {
            let content = try String(contentsOf: path, encoding: .utf8)
            var invalidLines = 0
            records = content.split(separator: "\n", omittingEmptySubsequences: true).enumerated().compactMap { index, line in
                let record = CommandLog.parse(String(line), index: index)
                if record == nil { invalidLines += 1 }
                return record
            }.reversed()
            logWarning = invalidLines > 0 ? "已跳过 \(invalidLines) 行损坏日志" : ""
            if selectedID == nil || !records.contains(where: { $0.id == selectedID }) {
                selectedID = records.first?.id
            }
        } catch CocoaError.fileReadNoSuchFile {
            records = []
            logWarning = ""
        } catch {
            logWarning = "日志读取失败：\(error.localizedDescription)"
        }
    }

    private func readTail(_ url: URL, maxBytes: Int = 64 * 1024) -> String? {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        let size = (try? fh.seekToEnd()) ?? 0
        let start = size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0
        try? fh.seek(toOffset: start)
        var data = (try? fh.readToEnd()) ?? Data()
        if start > 0, let newline = data.firstIndex(of: 0x0A) {
            data = Data(data[data.index(after: newline)...])
        }
        return String(decoding: data, as: UTF8.self)
    }

    private func refreshConnection() {
        let path = base.appendingPathComponent("mcp.log")
        let signature = fileSignature(path)
        guard signature != lastMCPLogSignature else { return }
        lastMCPLogSignature = signature
        guard signature != nil, let content = readTail(path) else {
            if connectionStatus != .never { connectionStatus = .never }
            return
        }
        var latest: ConnectionStatus?
        for line in content.split(separator: "\n", omittingEmptySubsequences: true).suffix(200) where line.contains("[bridge]") {
            if line.contains("桥接进程启动") {
                latest = .connected
            } else if line.contains("ERROR 转发失败") || (line.contains("桥接已断开") && !line.contains("属正常行为")) {
                latest = .disconnected
            }
        }
        let nextStatus = latest ?? .never
        if connectionStatus != nextStatus {
            connectionStatus = nextStatus
        }
    }

    private func refreshPermissions() {
        let path = base.appendingPathComponent("permissions.json")
        let signature = fileSignature(path)
        guard signature != permissionsSignature else { return }
        permissionsSignature = signature
        if let data = try? Data(contentsOf: path),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let rules = object["always_allow"] as? [String: [String: Bool]] {
            permissionRules = rules
        } else {
            permissionRules = [:]
        }
    }

    private func permission(cwd: String, executable: String) -> Bool {
        if permissionsSignature == nil { refreshPermissions() }
        return permissionRules[cwd]?[executable] == true
    }

    func grantPermission(for record: CommandLog) {
        guard record.canAlwaysAllow, let cwd = record.resolvedCwd, let executable = record.resolvedExecutable else { return }
        let path = base.appendingPathComponent("permissions.json")
        let lockPath = base.appendingPathComponent("permissions.lock")
        do {
            try PrivateStorage.withFileLock(lockPath, shared: false) {
                var object = (try? Data(contentsOf: path))
                    .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
                var rules = object["always_allow"] as? [String: [String: Bool]] ?? [:]
                var dirRules = rules[cwd] ?? [:]
                dirRules[executable] = true
                rules[cwd] = dirRules
                object["always_allow"] = rules
                let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
                try PrivateStorage.writePrivateData(data, to: path)
            }
            permissionsSignature = nil
            refreshPermissions()
            objectWillChange.send()
        } catch {
            status = "追加永久授权失败：\(error.localizedDescription)"
        }
    }

    func revokePermission(for record: CommandLog) {
        guard let cwd = record.resolvedCwd, let executable = record.resolvedExecutable else { return }
        let path = base.appendingPathComponent("permissions.json")
        let lockPath = base.appendingPathComponent("permissions.lock")
        do {
            try PrivateStorage.withFileLock(lockPath, shared: false) {
                guard let data = try? Data(contentsOf: path),
                      var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      var rules = object["always_allow"] as? [String: [String: Bool]] else { return }
                rules[cwd]?.removeValue(forKey: executable)
                object["always_allow"] = rules
                let encoded = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
                try PrivateStorage.writePrivateData(encoded, to: path)
            }
            permissionsSignature = nil
            refreshPermissions()
            objectWillChange.send()
        } catch {
            status = "撤销授权失败：\(error.localizedDescription)"
        }
    }

    func revokeSelectedPermission() {
        guard let selected else { return }
        revokePermission(for: selected)
    }

    func grantSelectedPermission() {
        guard let selected else { return }
        grantPermission(for: selected)
    }

    func decide(_ action: String, pending: PendingCommand) -> Bool {
        guard let service = commandService else {
            self.pending = nil
            return false
        }
        let ok = service.runner.submitDecision(jobID: pending.job_id, action: action)
        if ok {
            self.pending = nil
        }
        return ok
    }

    func start() {
        guard !isRunning, !isStarting else { return }
        isStarting = true
        status = "正在启动本机服务…"
        do {
            let service = try CommandMCPService(roots: roots, port: 18766, stateDir: base)
            service.runner.onPendingChanged = { [weak self] req in
                Task { @MainActor in
                    self?.pending = req
                }
            }
            service.runner.onLogUpdated = { [weak self] in
                Task { @MainActor in
                    self?.refreshLogs()
                }
            }
            try service.start()
            commandService = service
            FileChannelManager.shared.attach(runner: service.runner)
            isRunning = true
            isStarting = false
            status = runningStatus(port: service.boundPort)
        } catch {
            commandService = nil
            isRunning = false
            isStarting = false
            status = "启动失败：\(error.localizedDescription)"
        }
    }

    func stop() {
        FileChannelManager.shared.detach()
        commandService?.stop()
        commandService = nil
        pending = nil
        isRunning = false
        isStarting = false
        status = "本机服务已停止"
    }

    func restart() {
        stop()
        start()
    }

    func copy(_ record: CommandLog) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(record.detail, forType: .string)
        justCopied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in
            self?.justCopied = false
        }
    }

    func copySelected() {
        guard let selected else { return }
        copy(selected)
    }
}

// MARK: - Menu Bar Vector Icon

enum MenuBarIconState: Equatable {
    case stopped
    case running
    case pending
}

enum MenuBarIconFactory {
    static func make(state: MenuBarIconState) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            let strokeColor = NSColor.labelColor
            let badgeRect = NSRect(x: 1.6, y: 1.8, width: 12.8, height: 12.2)
            let badgePath = NSBezierPath(roundedRect: badgeRect, xRadius: 3.2, yRadius: 3.2)

            let sparkleCenter = NSPoint(x: 14.0, y: 13.7)
            let sparkleOuter: CGFloat = state == .pending ? 3.4 : 3.25
            let sparkleInner: CGFloat = sparkleOuter * 0.30
            let sparklePath = Self.sparklePath(center: sparkleCenter, outer: sparkleOuter, inner: sparkleInner)

            switch state {
            case .running:
                strokeColor.setFill()
                badgePath.fill()

                let haloPath = Self.sparklePath(center: sparkleCenter, outer: sparkleOuter + 1.35, inner: sparkleInner + 0.55)
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current?.compositingOperation = .clear
                haloPath.fill()

                let prompt = Self.promptPath(in: badgeRect)
                prompt.lineWidth = 1.45
                prompt.lineCapStyle = .round
                prompt.lineJoinStyle = .round
                prompt.stroke()
                NSGraphicsContext.restoreGraphicsState()

                strokeColor.setFill()
                sparklePath.fill()

            case .stopped:
                badgePath.lineWidth = 1.35
                strokeColor.setStroke()
                badgePath.stroke()

                let haloPath = Self.sparklePath(center: sparkleCenter, outer: sparkleOuter + 1.2, inner: sparkleInner + 0.45)
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current?.compositingOperation = .clear
                haloPath.fill()
                NSGraphicsContext.restoreGraphicsState()

                let prompt = Self.promptPath(in: badgeRect)
                prompt.lineWidth = 1.35
                prompt.lineCapStyle = .round
                prompt.lineJoinStyle = .round
                strokeColor.setStroke()
                prompt.stroke()

                sparklePath.lineWidth = 1.2
                sparklePath.lineJoinStyle = .round
                strokeColor.setStroke()
                sparklePath.stroke()

            case .pending:
                strokeColor.setFill()
                badgePath.fill()

                let haloPath = NSBezierPath(ovalIn: NSRect(
                    x: sparkleCenter.x - 4.3,
                    y: sparkleCenter.y - 4.3,
                    width: 8.6,
                    height: 8.6
                ))
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current?.compositingOperation = .clear
                haloPath.fill()

                let prompt = Self.promptPath(in: badgeRect)
                prompt.lineWidth = 1.45
                prompt.lineCapStyle = .round
                prompt.lineJoinStyle = .round
                prompt.stroke()
                NSGraphicsContext.restoreGraphicsState()

                let dotRect = NSRect(x: sparkleCenter.x - 3.2, y: sparkleCenter.y - 3.2, width: 6.4, height: 6.4)
                strokeColor.setFill()
                NSBezierPath(ovalIn: dotRect).fill()

                let innerSparkle = Self.sparklePath(center: sparkleCenter, outer: 2.25, inner: 0.72)
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current?.compositingOperation = .clear
                innerSparkle.fill()
                NSGraphicsContext.restoreGraphicsState()
            }

            return true
        }
        image.isTemplate = true
        return image
    }

    private static func promptPath(in rect: NSRect) -> NSBezierPath {
        let path = NSBezierPath()
        path.move(to: NSPoint(x: rect.minX + 3.0, y: rect.midY + 2.1))
        path.line(to: NSPoint(x: rect.minX + 5.6, y: rect.midY))
        path.line(to: NSPoint(x: rect.minX + 3.0, y: rect.midY - 2.1))
        path.move(to: NSPoint(x: rect.minX + 7.2, y: rect.midY - 2.0))
        path.line(to: NSPoint(x: rect.minX + 10.3, y: rect.midY - 2.0))
        return path
    }

    private static func sparklePath(center: NSPoint, outer: CGFloat, inner: CGFloat) -> NSBezierPath {
        let path = NSBezierPath()
        let top = NSPoint(x: center.x, y: center.y + outer)
        let right = NSPoint(x: center.x + outer, y: center.y)
        let bottom = NSPoint(x: center.x, y: center.y - outer)
        let left = NSPoint(x: center.x - outer, y: center.y)

        path.move(to: top)
        path.curve(
            to: right,
            controlPoint1: NSPoint(x: center.x + inner * 0.45, y: center.y + inner * 1.15),
            controlPoint2: NSPoint(x: center.x + inner * 1.15, y: center.y + inner * 0.45)
        )
        path.curve(
            to: bottom,
            controlPoint1: NSPoint(x: center.x + inner * 1.15, y: center.y - inner * 0.45),
            controlPoint2: NSPoint(x: center.x + inner * 0.45, y: center.y - inner * 1.15)
        )
        path.curve(
            to: left,
            controlPoint1: NSPoint(x: center.x - inner * 0.45, y: center.y - inner * 1.15),
            controlPoint2: NSPoint(x: center.x - inner * 1.15, y: center.y - inner * 0.45)
        )
        path.curve(
            to: top,
            controlPoint1: NSPoint(x: center.x - inner * 1.15, y: center.y + inner * 0.45),
            controlPoint2: NSPoint(x: center.x - inner * 0.45, y: center.y + inner * 1.15)
        )
        path.close()
        return path
    }
}

// MARK: - Liquid Glass Design System

struct WindowGlassBackdrop: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .underWindowBackground
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

struct AutoFocusSearchField: NSViewRepresentable {
    let placeholder: String
    @Binding var text: String
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.placeholderString = placeholder
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 13)
        field.lineBreakMode = .byTruncatingTail
        field.delegate = context.coordinator
        field.stringValue = text
        let focus = {
            if let window = field.window, window.firstResponder != field.currentEditor() {
                window.makeFirstResponder(field)
            }
        }
        DispatchQueue.main.async(execute: focus)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06, execute: focus)
        return field
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        context.coordinator.parent = self
        if nsView.stringValue != text {
            nsView.stringValue = text
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: AutoFocusSearchField
        init(_ parent: AutoFocusSearchField) { self.parent = parent }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                parent.onCancel()
                return true
            }
            return false
        }
    }
}

struct LiquidGlassBackdropLayer: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack {
            WindowGlassBackdrop()
            Color(white: colorScheme == .dark ? 0.0 : 1.0)
                .opacity(colorScheme == .dark ? 0.06 : 0.08)
        }
        .ignoresSafeArea()
    }
}

extension View {
    @ViewBuilder
    func liquidGlassPanel(cornerRadius: CGFloat = 20, tint: Color? = nil) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if #available(macOS 26.0, *) {
            if let tint {
                self.glassEffect(.regular.tint(tint), in: shape)
            } else {
                self.glassEffect(.regular, in: shape)
            }
        } else {
            self
                .background(.ultraThinMaterial, in: shape)
                .overlay(
                    shape.strokeBorder(
                        LinearGradient(
                            colors: [.white.opacity(0.45), .white.opacity(0.12), .white.opacity(0.05)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.8
                    )
                )
                .shadow(color: .black.opacity(0.12), radius: 14, x: 0, y: 6)
        }
    }

    @ViewBuilder
    func liquidGlassCapsule(tint: Color? = nil, interactive: Bool = false) -> some View {
        if #available(macOS 26.0, *) {
            switch (tint, interactive) {
            case let (color?, true):
                self.glassEffect(.regular.tint(color).interactive(), in: .capsule)
            case let (color?, false):
                self.glassEffect(.regular.tint(color), in: .capsule)
            case (nil, true):
                self.glassEffect(.regular.interactive(), in: .capsule)
            case (nil, false):
                self.glassEffect(.regular, in: .capsule)
            }
        } else {
            self
                .background((tint ?? Color.primary).opacity(0.12), in: Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(0.28), lineWidth: 0.75))
        }
    }

    @ViewBuilder
    func liquidGlassButton(prominent: Bool = false) -> some View {
        if #available(macOS 26.0, *) {
            if prominent {
                self.buttonStyle(.glassProminent)
            } else {
                self.buttonStyle(.glass)
            }
        } else {
            if prominent {
                self.buttonStyle(.borderedProminent)
            } else {
                self.buttonStyle(.bordered)
            }
        }
    }
}

struct GlassActionGroup<Content: View>: View {
    let spacing: CGFloat
    @ViewBuilder let content: Content

    init(spacing: CGFloat = 8, @ViewBuilder content: () -> Content) {
        self.spacing = spacing
        self.content = content()
    }

    var body: some View {
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                HStack(spacing: spacing) {
                    content
                }
            }
        } else {
            HStack(spacing: spacing) {
                content
            }
        }
    }
}

struct GeminiAppEmblem: View {
    var size: CGFloat = 34
    var isRunning: Bool = true

    private static let bundledIcon: NSImage? = {
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let img = NSImage(contentsOf: url) {
            return img
        }
        return NSApp.applicationIconImage
    }()

    var body: some View {
        Group {
            if let icon = Self.bundledIcon {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: size * 1.18, height: size * 1.18)
                    .saturation(isRunning ? 1.0 : 0.25)
                    .opacity(isRunning ? 1.0 : 0.68)
            } else {
                RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                    .fill(.quaternary)
            }
        }
        .frame(width: size, height: size)
    }
}

struct StatusPill: View {
    let text: String
    let tint: Color
    var coloredText: Bool = false
    var icon: String? = nil
    var iconLeading: Bool = false

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(tint)
                .frame(width: 6.5, height: 6.5)
            if let icon, iconLeading {
                Image(systemName: icon)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            Text(text)
                .font(.caption.weight(.medium))
                .foregroundStyle(coloredText ? tint : .primary.opacity(0.86))
                .lineLimit(1)
            if let icon, !iconLeading {
                Image(systemName: icon)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 24)
        .liquidGlassCapsule()
    }
}

struct MetadataChip: View {
    let icon: String
    let label: String
    var tint: Color = .secondary

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(tint)
            Text(label)
                .font(.caption)
                .foregroundStyle(.primary.opacity(0.84))
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(.primary.opacity(0.05), in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 0.6))
    }
}

struct RecordRowCard: View {
    let record: CommandLog
    let isSelected: Bool
    let isHovered: Bool
    let isPermanentlyAllowed: Bool
    let formattedDate: String
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Circle()
                    .fill(record.statusTint)
                    .frame(width: 6, height: 6)
                Text(record.status)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(record.statusTint)
                if isPermanentlyAllowed && (record.approval == "timeout" || record.approval == "rejected" || record.approval == "once") {
                    Text("已追授权")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(formattedDate)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Text(record.command)
                .font(.callout.monospaced())
                .foregroundStyle(.primary)
                .lineLimit(2)
                .multilineTextAlignment(.leading)

            HStack(spacing: 6) {
                Image(systemName: "folder")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(record.folderName)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                if let duration = record.durationMS {
                    Text("\(duration) ms")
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

// MARK: - Main Window View

struct RootView: View {
    @ObservedObject var controller: DockController
    @ObservedObject var claudeDock: ClaudeDockController
    let onOpenMCPLogs: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @State private var showFileChannels = false

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm:ss"
        return formatter
    }()

    private var activeChannelRunning: Bool {
        controller.activeTab == .command ? controller.isRunning : claudeDock.isRunning
    }

    private var activeChannelTint: Color {
        if controller.activeTab == .command {
            if controller.isRunning { return .green }
            if controller.isStarting { return .orange }
            return .secondary
        } else {
            return claudeDock.isRunning ? .green : .secondary
        }
    }

    var body: some View {
        ZStack {
            LiquidGlassBackdropLayer()

            VStack(alignment: .leading, spacing: 14) {
                // Top Liquid Glass Header Bar
                HStack(alignment: .center, spacing: 12) {
                    GeminiAppEmblem(size: 36, isRunning: controller.isRunning || claudeDock.isRunning)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .center, spacing: 8) {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text("Gemini Helper")
                                    .font(.title3.weight(.semibold))
                                    .lineLimit(1)
                                    .fixedSize()
                                Text(AppVersion.display)
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .frame(height: 18, alignment: .center)

                        HStack(alignment: .center, spacing: 8) {
                            Button {
                                if controller.activeTab == .command {
                                    let wrapper = PrivateStorage.defaultStateDir.appendingPathComponent("gemini-helper-bridge").path
                                    let command = FileManager.default.isExecutableFile(atPath: wrapper)
                                        ? wrapper
                                        : "\"/Applications/Gemini Helper.app/Contents/MacOS/GeminiHelperBridge\""
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(command, forType: .string)
                                    controller.showCopyToast = true
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                                        controller.showCopyToast = false
                                    }
                                }
                            } label: {
                                StatusPill(
                                    text: controller.activeTab == .command ? controller.status : claudeDock.statusText,
                                    tint: activeChannelTint,
                                    icon: controller.activeTab == .command ? "doc.on.doc" : nil
                                )
                            }
                            .buttonStyle(.plain)
                            .help(controller.activeTab == .command ? "点击复制 Gemini 本地 MCP 连接器命令" : "")

                            HStack(alignment: .center, spacing: 4) {
                                Circle()
                                    .fill((controller.activeTab == .command ? controller.connectionStatus == .connected : claudeDock.isRunning) ? Color.green : Color.secondary)
                                    .frame(width: 6, height: 6)
                                Text(controller.activeTab == .command ? controller.connectionStatus.label : claudeDock.endpointURL)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }
                        }
                        .frame(height: 24, alignment: .center)
                    }
                    .frame(height: 44, alignment: .center)
                    .frame(maxWidth: .infinity, alignment: .leading)

                    Picker("工作区", selection: $controller.activeTab) {
                        ForEach(AppWorkspaceTab.allCases) { tab in
                            Text(tab.rawValue).tag(tab)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                    .onChange(of: controller.activeTab) { _, tab in
                        if tab == .dock {
                            claudeDock.refreshEnvironment(reconcilePool: true)
                            if !controller.rootConfigured {
                                showFileChannels = true
                            }
                        }
                    }

                    GlassActionGroup(spacing: 8) {
                        Button {
                            if controller.activeTab == .command {
                                controller.start()
                            } else {
                                claudeDock.start()
                            }
                        } label: {
                            Label("启动", systemImage: "play.fill")
                                .font(.callout.weight(.medium))
                        }
                        .liquidGlassButton(prominent: !activeChannelRunning)
                        .disabled(controller.activeTab == .command ? (controller.isRunning || controller.isStarting) : claudeDock.isRunning)

                        Button {
                            if controller.activeTab == .command {
                                controller.stop()
                            } else {
                                claudeDock.stop()
                            }
                        } label: {
                            Label("停止", systemImage: "stop.fill")
                                .font(.callout.weight(.medium))
                        }
                        .liquidGlassButton()
                        .disabled(controller.activeTab == .command ? (!controller.isRunning && !controller.isStarting) : !claudeDock.isRunning)

                        Button {
                            showFileChannels = true
                        } label: {
                            Label("白名单", systemImage: "folder.badge.gearshape")
                                .font(.callout.weight(.medium))
                        }
                        .liquidGlassButton()
                        .help("管理文件通道白名单目录")

                        Button {
                            onOpenMCPLogs()
                        } label: {
                            Label("日志", systemImage: "doc.plaintext")
                                .font(.callout.weight(.medium))
                        }
                        .liquidGlassButton()
                        .help("查看双向通道实时日志")
                    }
                }
                .frame(height: 44, alignment: .center)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .liquidGlassPanel(cornerRadius: 20)

                if controller.activeTab == .command {
                    commandWorkspace
                } else {
                    ClaudeDockWorkspaceView(dock: claudeDock)
                }

                if controller.activeTab == .command && !controller.logWarning.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(controller.logWarning)
                            .font(.caption)
                            .foregroundStyle(.primary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .liquidGlassCapsule(tint: .orange.opacity(0.25))
                }
            }
            .padding(.top, 4)
            .padding(.horizontal, 18)
            .padding(.bottom, 18)
        }
        .frame(minWidth: 820, minHeight: 500)
        .sheet(isPresented: $showFileChannels) {
            FileChannelSheet(controller: controller)
        }
        .overlay(alignment: .bottom) {
            if controller.showCopyToast {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text("MCP 接入命令已复制到剪贴板")
                        .font(.caption)
                        .foregroundStyle(.primary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .liquidGlassCapsule(tint: .green.opacity(0.3))
                .shadow(radius: 8)
                .padding(.bottom, 24)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: controller.showCopyToast)
        .onAppear {
            if controller.activeTab == .dock {
                claudeDock.refreshEnvironment(reconcilePool: true)
            }
        }
    }

    private var commandWorkspace: some View {
        HStack(spacing: 14) {
            // Left: Invocation History Panel
            VStack(alignment: .leading, spacing: 10) {
                ZStack(alignment: .trailing) {
                    HStack(spacing: 8) {
                        Label("调用记录(\(controller.filteredRecords.count)条)", systemImage: "clock.arrow.circlepath")
                            .font(.headline.monospacedDigit())
                            .lineLimit(1)
                        Spacer()
                    }
                    .opacity(controller.isSearchExpanded ? 0 : 1)
                    .allowsHitTesting(!controller.isSearchExpanded)

                    if controller.isSearchExpanded {
                        HStack(spacing: 6) {
                            Image(systemName: "magnifyingglass")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            AutoFocusSearchField(
                                placeholder: "搜索命令、目录或状态…",
                                text: $controller.searchQuery
                            ) {
                                withAnimation(.spring(response: 0.26, dampingFraction: 0.86)) {
                                    controller.toggleSearch()
                                }
                            }
                            Button {
                                withAnimation(.spring(response: 0.26, dampingFraction: 0.86)) {
                                    controller.toggleSearch()
                                }
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 18, height: 18)
                            }
                            .buttonStyle(.plain)
                            .help("关闭搜索")
                        }
                        .padding(.horizontal, 10)
                        .frame(maxWidth: .infinity, minHeight: 28, maxHeight: 28)
                        .liquidGlassCapsule()
                        .transition(.asymmetric(
                            insertion: .scale(scale: 0.2, anchor: .trailing).combined(with: .opacity),
                            removal: .scale(scale: 0.2, anchor: .trailing).combined(with: .opacity)
                        ))
                    } else {
                        Button {
                            withAnimation(.spring(response: 0.26, dampingFraction: 0.86)) {
                                controller.toggleSearch()
                            }
                        } label: {
                            Image(systemName: "magnifyingglass")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary.opacity(0.85))
                                .frame(width: 28, height: 28)
                                .contentShape(Circle())
                                .liquidGlassCapsule(interactive: true)
                        }
                        .buttonStyle(.plain)
                        .help("搜索调用记录")
                        .transition(.opacity)
                    }
                }
                .frame(height: 28)
                .padding(.horizontal, 14)
                .padding(.top, 14)

                if controller.records.isEmpty {
                    VStack(spacing: 10) {
                        Spacer()
                        Image(systemName: "sparkles.rectangle.stack")
                            .font(.system(size: 28))
                            .foregroundStyle(.secondary.opacity(0.75))
                        Text("尚无调用记录")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .frame(maxWidth: .infinity)
                } else if controller.filteredRecords.isEmpty {
                    VStack(spacing: 10) {
                        Spacer()
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 26))
                            .foregroundStyle(.secondary.opacity(0.75))
                        Text("没有匹配的命令")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.secondary)
                        Button("清除搜索") {
                            controller.clearSearch()
                        }
                        .liquidGlassButton()
                        .controlSize(.small)
                        Spacer()
                    }
                    .frame(maxWidth: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 8) {
                            ForEach(controller.filteredRecords) { record in
                                RecordRowCard(
                                    record: record,
                                    isSelected: controller.selectedID == record.id,
                                    isHovered: controller.hoveredID == record.id,
                                    isPermanentlyAllowed: controller.isPermanentlyAllowed(record),
                                    formattedDate: Self.dateFormatter.string(from: record.date)
                                )
                                .onHover { hovering in
                                    withAnimation(.easeOut(duration: 0.14)) {
                                        controller.hoveredID = hovering ? record.id : (controller.hoveredID == record.id ? nil : controller.hoveredID)
                                    }
                                }
                                .onTapGesture {
                                    withAnimation(.easeOut(duration: 0.15)) {
                                        controller.selectedID = record.id
                                    }
                                }
                                .contextMenu {
                                    if controller.canGrantPermission(for: record) {
                                        Button("永久授权此目录下的 \(record.program)") {
                                            controller.grantPermission(for: record)
                                        }
                                    }
                                    if controller.canRevokePermission(for: record) {
                                        Button("撤销此目录下的 \(record.program) 永久授权", role: .destructive) {
                                            controller.revokePermission(for: record)
                                        }
                                    }
                                    Divider()
                                    Button("复制详细 JSON") {
                                        controller.copy(record)
                                    }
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

            // Right: Detailed Log Panel
            VStack(alignment: .leading, spacing: 12) {
                if let record = controller.selected {
                    HStack(alignment: .center, spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 8) {
                                Text("详细日志")
                                    .font(.headline)
                                StatusPill(text: record.status, tint: record.statusTint, coloredText: true)
                            }
                            Text(Self.dateFormatter.string(from: record.date))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }

                        Spacer()

                        GlassActionGroup(spacing: 8) {
                            if controller.canRevokeSelected {
                                Button {
                                    controller.revokeSelectedPermission()
                                } label: {
                                    Label("撤销 \(record.program) 的永久授权", systemImage: "hand.raised.slash")
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(.red)
                                }
                                .liquidGlassButton()
                            } else if controller.canGrantSelected {
                                Button {
                                    controller.grantSelectedPermission()
                                } label: {
                                    Label("永久授权 \(record.program)", systemImage: "checkmark.shield")
                                        .font(.caption.weight(.medium))
                                }
                                .liquidGlassButton()
                            }

                            Button {
                                controller.copySelected()
                            } label: {
                                Label(controller.justCopied ? "已复制" : "复制 JSON", systemImage: controller.justCopied ? "checkmark" : "doc.on.doc")
                                    .font(.caption.weight(.medium))
                            }
                            .liquidGlassButton()
                        }
                    }

                    HStack(spacing: 7) {
                        Image(systemName: "folder.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(record.cwd)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 7)
                    .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(.white.opacity(0.16), lineWidth: 0.6)
                    )

                    HStack(spacing: 8) {
                        MetadataChip(icon: "checkmark.shield", label: "审批：\(record.approvalText)")
                        if let exitCode = record.exitCode {
                            MetadataChip(
                                icon: "number",
                                label: "退出码：\(exitCode)",
                                tint: exitCode == 0 ? .secondary : .red
                            )
                        }
                        if let duration = record.durationMS {
                            MetadataChip(icon: "timer", label: "耗时：\(duration) ms", tint: .secondary)
                        }
                        Spacer()
                    }

                    ScrollView([.vertical, .horizontal]) {
                        Text(record.detail)
                            .font(.system(size: 12, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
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
                        Text("尚无调用记录")
                            .font(.headline)
                            .foregroundStyle(.secondary)
                        Text("当 Gemini 请求执行本机命令时，完整参数与输出会显示在这里")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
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
}

// MARK: - Command Approval Floating Glass Dialog

struct HighRiskPulseBorder: View {
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.0 / 20.0)) { context in
            let pulse = (sin(context.date.timeIntervalSinceReferenceDate * 4.5) + 1.0) * 0.5
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.red.opacity(0.22 + 0.50 * pulse), lineWidth: 5 + 3 * pulse)
                    .blur(radius: 4 + 4 * pulse)
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.red.opacity(0.32 + 0.68 * pulse), lineWidth: 2.2 + 1.8 * pulse)
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)
        }
    }
}

@MainActor
final class ApprovalCountdown: ObservableObject {
    @Published var remainingSeconds: Int?
    private var timer: Timer?

    func start(seconds: Int = 5, onExpire: @escaping @MainActor () -> Void) {
        cancel()
        remainingSeconds = seconds
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let current = self.remainingSeconds else { return }
                if current <= 1 {
                    self.cancel()
                    onExpire()
                } else {
                    self.remainingSeconds = current - 1
                }
            }
        }
    }

    func cancel() {
        timer?.invalidate()
        timer = nil
        remainingSeconds = nil
    }
}

struct ApprovalView: View {
    let pending: PendingCommand
    @ObservedObject var countdown: ApprovalCountdown
    let decide: (String) -> Void
    @Environment(\.colorScheme) private var colorScheme

    private var isLongCommand: Bool {
        pending.fullCommand.contains("\n") || pending.fullCommand.count > 68
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: pending.isHighRisk
                                    ? [Color.red.opacity(0.92), Color.red.opacity(0.68)]
                                    : (colorScheme == .dark
                                        ? [Color(white: 0.34), Color(white: 0.20)]
                                        : [Color(white: 0.26), Color(white: 0.14)]),
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 40, height: 40)
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(.white.opacity(0.35), lineWidth: 0.75)
                        )
                    Image(systemName: "exclamationmark.shield.fill")
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(.white)
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text("Gemini 请求执行本机命令")
                            .font(.title3.weight(.semibold))
                        if pending.isHighRisk {
                            StatusPill(text: "高危命令", tint: .red, coloredText: true)
                        }
                    }
                    Text(pending.isHighRisk ? "高危操作仅支持逐次放行，请仔细核对命令与目录" : "请核对完整命令与执行目录后再放行")
                        .font(.caption)
                        .foregroundStyle(pending.isHighRisk ? .red.opacity(0.85) : .secondary)
                }
                Spacer()
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("命令内容")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Group {
                    if isLongCommand {
                        ScrollView {
                            Text(pending.fullCommand)
                                .font(.system(size: 13, weight: .medium, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(height: 88)
                    } else {
                        Text(pending.fullCommand)
                            .font(.system(size: 13, weight: .medium, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(colorScheme == .dark ? Color.black.opacity(0.36) : Color.white.opacity(0.55))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(.white.opacity(colorScheme == .dark ? 0.16 : 0.55), lineWidth: 0.75)
                )
            }

            HStack(spacing: 8) {
                Image(systemName: "folder.fill")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text("执行目录")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(pending.cwd)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                }
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(.white.opacity(0.18), lineWidth: 0.65)
            )

            Text("命令不使用 shell，但程序本身仍可能修改文件、联网或启动子进程。")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack(spacing: 10) {
                if pending.isHighRisk {
                    Button {
                        decide("reject")
                    } label: {
                        Label("拒绝", systemImage: "xmark")
                            .font(.callout.weight(.medium))
                    }
                    .liquidGlassButton(prominent: true)
                    .keyboardShortcut(.defaultAction)
                } else {
                    Button {
                        decide("reject")
                    } label: {
                        Label("拒绝", systemImage: "xmark")
                            .font(.callout.weight(.medium))
                    }
                    .liquidGlassButton()
                    .keyboardShortcut(.cancelAction)
                }

                Spacer()

                GlassActionGroup(spacing: 8) {
                    if pending.canAlwaysAllow {
                        Button("始终允许此目录下的 \(pending.programName)") {
                            decide("always_allow")
                        }
                        .liquidGlassButton()
                    }

                    if pending.isHighRisk {
                        Button {
                            decide("allow_once")
                        } label: {
                            Label("允许一次", systemImage: "checkmark")
                                .font(.callout.weight(.medium))
                                .foregroundStyle(.secondary)
                        }
                        .liquidGlassButton()
                    } else {
                        Button {
                            decide("allow_once")
                        } label: {
                            let title = countdown.remainingSeconds.map { "允许一次 (\($0)s)" } ?? "允许一次"
                            Label(title, systemImage: "checkmark")
                                .font(.callout.weight(.medium).monospacedDigit())
                        }
                        .liquidGlassButton(prominent: true)
                        .keyboardShortcut(.defaultAction)
                    }
                }
            }
            .padding(.top, 2)
        }
        .padding(20)
        .frame(width: 560)
        .fixedSize(horizontal: false, vertical: true)
        .background(LiquidGlassBackdropLayer())
        .overlay {
            if pending.isHighRisk {
                HighRiskPulseBorder()
            }
        }
    }
}

// MARK: - Live MCP Log Viewer

struct MCPLogEntry: Identifiable, Equatable {
    let id: Int
    let text: String
}

@MainActor
final class MCPLogController: ObservableObject {
    @Published var entries: [MCPLogEntry] = []
    @Published var autoScroll = true
    @Published var justCopied = false
    @Published var fileSizeText = "0 B"
    private var timer: Timer?
    private var lastSignature = ""
    private let maxLines = 600
    let logURL = PrivateStorage.defaultStateDir.appendingPathComponent("mcp.log")

    func startTailing() {
        refresh(force: true)
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh(force: false) }
        }
    }

    func stopTailing() {
        timer?.invalidate()
        timer = nil
    }

    func refresh(force: Bool) {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: logURL.path) else {
            if !entries.isEmpty || force {
                entries = []
                fileSizeText = "0 B"
                lastSignature = ""
            }
            return
        }
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let sig = "\(size)-\(mtime)"
        guard force || sig != lastSignature else { return }
        lastSignature = sig
        fileSizeText = ByteCountFormatter.string(fromByteCount: size, countStyle: .file)

        guard let data = try? readTail(url: logURL, maxBytes: 256 * 1024),
              let content = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            return
        }
        let lines = content.split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
            .filter { !$0.isEmpty }
        let sliced = lines.count > maxLines ? Array(lines.suffix(maxLines)) : lines
        entries = sliced.enumerated().map { MCPLogEntry(id: $0.offset, text: $0.element) }
    }

    private func readTail(url: URL, maxBytes: Int64) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let end = try handle.seekToEnd()
        if end > UInt64(maxBytes) {
            try handle.seek(toOffset: end - UInt64(maxBytes))
            let raw = try handle.readToEnd() ?? Data()
            if let firstNewline = raw.firstIndex(of: 0x0A) {
                return raw.suffix(from: raw.index(after: firstNewline))
            }
            return raw
        }
        try handle.seek(toOffset: 0)
        return try handle.readToEnd() ?? Data()
    }

    func copyAll() {
        let text = entries.map(\.text).joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        justCopied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in
            self?.justCopied = false
        }
    }

    func clearLogs() {
        if FileManager.default.fileExists(atPath: logURL.path) {
            _ = truncate(logURL.path, 0)
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: logURL.path)
        lastSignature = ""
        refresh(force: true)
    }
}

struct MCPLogView: View {
    @ObservedObject var logController: MCPLogController
    @Environment(\.colorScheme) private var colorScheme

    private func lineColor(for text: String) -> Color {
        if text.contains("ERROR") || text.contains("失败") || text.contains("Exception") {
            return .red
        }
        if text.contains("WARN") || text.contains("403") {
            return .orange
        }
        if text.contains("[操作]") {
            return colorScheme == .dark
                ? Color(red: 0.82, green: 0.62, blue: 1.0)
                : Color(red: 0.44, green: 0.16, blue: 0.72)
        }
        if text.contains("[bridge]") || text.contains("[dock]") {
            return colorScheme == .dark ? Color(red: 0.56, green: 0.80, blue: 1.0) : Color(red: 0.12, green: 0.42, blue: 0.78)
        }
        return .primary.opacity(0.88)
    }

    var body: some View {
        ZStack {
            LiquidGlassBackdropLayer()

            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 8) {
                            Text("MCP 实时日志")
                                .font(.title3.weight(.semibold))
                            StatusPill(
                                text: logController.autoScroll ? "实时滚动" : "已暂停滚动",
                                tint: logController.autoScroll ? .green : .secondary
                            )
                        }
                        Text("\(logController.logURL.path) · \(logController.entries.count) 行 · \(logController.fileSizeText)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    Spacer()

                    GlassActionGroup(spacing: 8) {
                        Button {
                            logController.autoScroll.toggle()
                        } label: {
                            Label(
                                logController.autoScroll ? "暂停滚动" : "恢复滚动",
                                systemImage: logController.autoScroll ? "pause.fill" : "arrow.down.to.line"
                            )
                            .font(.caption.weight(.medium))
                        }
                        .liquidGlassButton(prominent: !logController.autoScroll)

                        Button {
                            logController.copyAll()
                        } label: {
                            Label(
                                logController.justCopied ? "已复制" : "复制",
                                systemImage: logController.justCopied ? "checkmark" : "doc.on.doc"
                            )
                            .font(.caption.weight(.medium))
                        }
                        .liquidGlassButton()
                        .disabled(logController.entries.isEmpty)

                        Button {
                            logController.clearLogs()
                        } label: {
                            Label("清空", systemImage: "trash")
                                .font(.caption.weight(.medium))
                        }
                        .liquidGlassButton()
                        .disabled(logController.entries.isEmpty)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .liquidGlassPanel(cornerRadius: 18)

                Group {
                    if logController.entries.isEmpty {
                        VStack(spacing: 10) {
                            Spacer()
                            Image(systemName: "doc.plaintext")
                                .font(.system(size: 30))
                                .foregroundStyle(.secondary.opacity(0.7))
                            Text("暂无 MCP 运行日志")
                                .font(.headline)
                                .foregroundStyle(.secondary)
                            Text("启动本机命令或 Agent 派活通道后，实时日志会滚动显示在这里")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                            Spacer()
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ScrollViewReader { proxy in
                            ScrollView(.vertical) {
                                LazyVStack(alignment: .leading, spacing: 3) {
                                    ForEach(logController.entries) { entry in
                                        Text(entry.text)
                                            .font(.system(size: 12, weight: entry.text.contains("[操作]") ? .semibold : .regular, design: .monospaced))
                                            .foregroundStyle(lineColor(for: entry.text))
                                            .textSelection(.enabled)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .id(entry.id)
                                    }
                                    Color.clear
                                        .frame(height: 1)
                                        .id("mcp-log-bottom")
                                }
                                .padding(12)
                                .frame(maxWidth: .infinity)
                            }
                            .onAppear {
                                if logController.autoScroll {
                                    proxy.scrollTo("mcp-log-bottom", anchor: .bottom)
                                }
                            }
                            .onChange(of: logController.entries) { _, _ in
                                if logController.autoScroll {
                                    withAnimation(.easeOut(duration: 0.15)) {
                                        proxy.scrollTo("mcp-log-bottom", anchor: .bottom)
                                    }
                                }
                            }
                            .onChange(of: logController.autoScroll) { _, enabled in
                                if enabled {
                                    withAnimation(.easeOut(duration: 0.15)) {
                                        proxy.scrollTo("mcp-log-bottom", anchor: .bottom)
                                    }
                                }
                            }
                        }
                    }
                }
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(colorScheme == .dark ? Color.black.opacity(0.36) : Color.white.opacity(0.46))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(.white.opacity(colorScheme == .dark ? 0.14 : 0.45), lineWidth: 0.75)
                )
                .liquidGlassPanel(cornerRadius: 18)
            }
            .padding(.top, 4)
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
        }
        .frame(minWidth: 560, minHeight: 320)
        .onAppear { logController.startTailing() }
        .onDisappear { logController.stopTailing() }
    }
}

// MARK: - AppDelegate

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    nonisolated override init() { super.init() }
    private var statusItem: NSStatusItem!
    private var menu: NSMenu!
    private var statusSummaryItem: NSMenuItem!
    private var dockSummaryItem: NSMenuItem!
    private var window: NSWindow?
    private var lastMainWindowFrame: NSRect?
    private var mcpLogWindow: NSWindow?
    private var lastMCPLogWindowFrame: NSRect?
    private var approvalWindow: NSWindow?
    private var approvalJobID: String?
    private var approvalCountdown: ApprovalCountdown?
    private var loginItem: NSMenuItem!
    private var serviceAutostartItem: NSMenuItem!
    private var lockedUseItem: NSMenuItem!
    private var lastIconState: MenuBarIconState?
    private let controller = DockController()
    private let claudeDock = ClaudeDockController()
    private let mcpLogController = MCPLogController()
    private var cancellables = Set<AnyCancellable>()

    func applicationDidFinishLaunching(_ notification: Notification) {
        installEditMenu()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        applyStatusIcon(state: .stopped)

        let menu = NSMenu()
        statusSummaryItem = menu.addItem(withTitle: "○ 本机命令已停止", action: nil, keyEquivalent: "")
        statusSummaryItem.isEnabled = false
        dockSummaryItem = menu.addItem(withTitle: "○ Agent 派活已停止", action: nil, keyEquivalent: "")
        dockSummaryItem.isEnabled = false
        menu.addItem(NSMenuItem.separator())
        menu.addItem(withTitle: "打开 Gemini Helper", action: #selector(openWindow), keyEquivalent: "")
        menu.addItem(withTitle: "查看 MCP 日志", action: #selector(openMCPLogWindow), keyEquivalent: "")
        menu.addItem(NSMenuItem.separator())
        loginItem = menu.addItem(withTitle: "登录时自动启动", action: #selector(toggleLoginItem), keyEquivalent: "")
        serviceAutostartItem = menu.addItem(withTitle: "自动启动双向通道", action: #selector(toggleServiceAutostart), keyEquivalent: "")
        lockedUseItem = menu.addItem(withTitle: "锁屏时自动解锁派活", action: #selector(toggleLockedUse), keyEquivalent: "")
        menu.addItem(NSMenuItem.separator())
        let versionItem = menu.addItem(withTitle: "版本 \(AppVersion.display)", action: nil, keyEquivalent: "")
        versionItem.isEnabled = false
        menu.addItem(withTitle: "退出 Gemini Helper", action: #selector(quit), keyEquivalent: "q")
        self.menu = menu

        updateMenuState()
        statusItem.button?.target = self
        statusItem.button?.action = #selector(statusItemClicked)
        statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])

        controller.objectWillChange
            .merge(with: claudeDock.objectWillChange)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                Task { @MainActor in self?.updatePresentation() }
            }
            .store(in: &cancellables)
        updatePresentation()
        if controller.autoStartService {
            controller.start()
            claudeDock.start()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        closeApprovalWindow()
        claudeDock.shutdownLockedUse()
        controller.stop()
        claudeDock.stop()
    }

    private func closeApprovalWindow() {
        approvalCountdown?.cancel()
        approvalCountdown = nil
        approvalJobID = nil
        approvalWindow?.close()
        approvalWindow = nil
    }

    private func applyStatusIcon(state: MenuBarIconState) {
        guard lastIconState != state else { return }
        lastIconState = state
        statusItem.button?.image = MenuBarIconFactory.make(state: state)
        statusItem.button?.imagePosition = .imageOnly
        switch state {
        case .running:
            statusItem.button?.toolTip = "Gemini Helper \(AppVersion.display) · 通道运行中"
        case .stopped:
            statusItem.button?.toolTip = "Gemini Helper \(AppVersion.display) · 通道已停止"
        case .pending:
            statusItem.button?.toolTip = "Gemini Helper \(AppVersion.display) · 有命令等待审核"
        }
    }

    private func updateMenuState() {
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
        serviceAutostartItem.state = controller.autoStartService ? .on : .off
        lockedUseItem.state = (claudeDock.lockedUseInstalled && claudeDock.lockedUseEnabled && claudeDock.lockedUseFullAccessibility) ? .on : .off
        statusSummaryItem.title = controller.isRunning ? "● \(controller.status)" : "○ \(controller.status)"
        dockSummaryItem.title = claudeDock.isRunning ? "● \(claudeDock.statusText)" : "○ \(claudeDock.statusText)"
    }

    @objc private func toggleLockedUse() {
        claudeDock.toggleLockedUse()
        updateMenuState()
    }

    @objc private func toggleLoginItem() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = "登录启动设置失败"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
        updateMenuState()
    }

    @objc private func toggleServiceAutostart() {
        controller.autoStartService.toggle()
        updateMenuState()
        if controller.autoStartService {
            controller.start()
            claudeDock.start()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { openWindow() }
        return true
    }

    private func updatePresentation() {
        let state: MenuBarIconState
        if controller.pending != nil {
            state = .pending
        } else if controller.isRunning || claudeDock.isRunning {
            state = .running
        } else {
            state = .stopped
        }
        applyStatusIcon(state: state)
        let statusTitle = controller.isRunning ? "● \(controller.status)" : "○ \(controller.status)"
        if statusSummaryItem.title != statusTitle { statusSummaryItem.title = statusTitle }
        let dockTitle = claudeDock.isRunning ? "● \(claudeDock.statusText)" : "○ \(claudeDock.statusText)"
        if dockSummaryItem.title != dockTitle { dockSummaryItem.title = dockTitle }
        updateMenuState()

        guard let pending = controller.pending else {
            closeApprovalWindow()
            return
        }
        if approvalWindow != nil {
            if approvalJobID == pending.job_id { return }
            closeApprovalWindow()
        }
        let countdown = ApprovalCountdown()
        let handleDecision: (String) -> Void = { [weak self] action in
            guard let self else { return }
            self.approvalCountdown?.cancel()
            guard self.controller.decide(action, pending: pending) else { return }
            self.closeApprovalWindow()
        }
        if !pending.isHighRisk {
            countdown.start(seconds: 5) {
                handleDecision("allow_once")
            }
        }
        approvalCountdown = countdown
        approvalJobID = pending.job_id
        let view = ApprovalView(pending: pending, countdown: countdown, decide: handleDecision)
        let hosting = NSHostingController(rootView: view)
        hosting.safeAreaRegions = []
        hosting.sizingOptions = []
        let fitted = hosting.sizeThatFits(in: CGSize(width: 560, height: CGFloat.greatestFiniteMagnitude))
        let size = NSSize(width: 560, height: ceil(fitted.height))
        let targetScreen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let origin: NSPoint
        if let visible = targetScreen?.visibleFrame {
            origin = NSPoint(
                x: round(visible.midX - size.width / 2),
                y: round(visible.midY - size.height / 2)
            )
        } else {
            origin = .zero
        }
        let frame = NSRect(origin: origin, size: size)
        let newWindow = NSWindow(
            contentRect: frame,
            styleMask: [.titled, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        newWindow.contentViewController = hosting
        newWindow.title = "命令审核"
        newWindow.titleVisibility = .hidden
        newWindow.titlebarAppearsTransparent = true
        newWindow.isMovableByWindowBackground = true
        newWindow.isOpaque = false
        newWindow.backgroundColor = .clear
        newWindow.level = .statusBar
        newWindow.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        newWindow.isReleasedWhenClosed = false
        newWindow.setContentSize(size)
        newWindow.setFrameOrigin(origin)
        approvalWindow = newWindow
        NSApplication.shared.activate(ignoringOtherApps: true)
        newWindow.makeKeyAndOrderFront(nil)
        newWindow.orderFrontRegardless()
        // 新审批出现时响一声，避免用户没看到弹窗而超时
        NSSound(named: "Ping")?.play()
    }

    private func installEditMenu() {
        let mainMenu = NSMenu()

        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "关于 Gemini Helper", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: "隐藏 Gemini Helper", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: "退出 Gemini Helper", action: #selector(quit), keyEquivalent: "q")
        let appItem = NSMenuItem()
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = editMenu.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(withTitle: "搜索调用记录", action: #selector(openSearch), keyEquivalent: "f")
        let editItem = NSMenuItem()
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        let windowMenu = NSMenu(title: "窗口")
        windowMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        let windowItem = NSMenuItem()
        windowItem.submenu = windowMenu
        mainMenu.addItem(windowItem)

        NSApplication.shared.mainMenu = mainMenu
    }

    @objc private func openSearch() {
        withAnimation(.spring(response: 0.26, dampingFraction: 0.86)) {
            controller.isSearchExpanded = true
        }
    }

    @objc private func openWindow() {
        if window == nil {
            let hosting = NSHostingController(rootView: RootView(controller: controller, claudeDock: claudeDock) { [weak self] in
                self?.openMCPLogWindow()
            })
            let newWindow = NSWindow(contentViewController: hosting)
            newWindow.title = "Gemini Helper"
            newWindow.titleVisibility = .hidden
            newWindow.titlebarAppearsTransparent = true
            newWindow.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            newWindow.isMovableByWindowBackground = true
            newWindow.isOpaque = false
            newWindow.backgroundColor = .clear
            newWindow.minSize = NSSize(width: 820, height: 500)
            if let savedFrame = lastMainWindowFrame {
                newWindow.setFrame(savedFrame, display: false)
            } else {
                newWindow.setContentSize(NSSize(width: 960, height: 580))
                newWindow.center()
            }
            newWindow.isReleasedWhenClosed = false
            newWindow.delegate = self
            window = newWindow
        }
        controller.setRefreshTimerActive(true)
        claudeDock.setEnvironmentRefreshActive(true)
        NSApplication.shared.setActivationPolicy(.regular)
        window?.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    @objc private func openMCPLogWindow() {
        if mcpLogWindow == nil {
            let hosting = NSHostingController(rootView: MCPLogView(logController: mcpLogController))
            let newWindow = NSWindow(contentViewController: hosting)
            newWindow.title = "MCP 实时日志"
            newWindow.titleVisibility = .hidden
            newWindow.titlebarAppearsTransparent = true
            newWindow.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            newWindow.isMovableByWindowBackground = true
            newWindow.isOpaque = false
            newWindow.backgroundColor = .clear
            newWindow.minSize = NSSize(width: 560, height: 320)
            if let savedFrame = lastMCPLogWindowFrame {
                newWindow.setFrame(savedFrame, display: false)
            } else {
                newWindow.setContentSize(NSSize(width: 760, height: 460))
                newWindow.center()
            }
            newWindow.isReleasedWhenClosed = false
            newWindow.delegate = self
            mcpLogWindow = newWindow
        }
        mcpLogController.startTailing()
        NSApplication.shared.setActivationPolicy(.regular)
        mcpLogWindow?.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        let closingWindow = notification.object as? NSWindow
        if closingWindow === window {
            lastMainWindowFrame = closingWindow?.frame
            controller.setRefreshTimerActive(false)
            claudeDock.setEnvironmentRefreshActive(false)
        } else if closingWindow === mcpLogWindow {
            lastMCPLogWindowFrame = closingWindow?.frame
            mcpLogController.stopTailing()
        }
        Task { @MainActor in
            if let closingWindow, closingWindow === self.window {
                closingWindow.delegate = nil
                closingWindow.contentViewController = nil
                self.window = nil
            } else if let closingWindow, closingWindow === self.mcpLogWindow {
                closingWindow.delegate = nil
                closingWindow.contentViewController = nil
                self.mcpLogWindow = nil
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
            let hasVisibleMain = window?.isVisible == true || window?.isMiniaturized == true
            let hasVisibleLog = mcpLogWindow?.isVisible == true || mcpLogWindow?.isMiniaturized == true
            if !hasVisibleMain && !hasVisibleLog {
                NSApplication.shared.setActivationPolicy(.accessory)
            }
        }
    }

    @objc private func statusItemClicked() {
        guard let event = NSApp.currentEvent, event.type == .rightMouseUp else {
            openWindow()
            return
        }
        updateMenuState()
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func quit() { NSApplication.shared.terminate(nil) }
}

let application = NSApplication.shared
let delegate = AppDelegate()
application.delegate = delegate
application.setActivationPolicy(.accessory)
application.run()
