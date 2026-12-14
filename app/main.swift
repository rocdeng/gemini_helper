import AppKit
import ServiceManagement
import SwiftUI

struct PendingCommand: Codable {
    static let highRiskCommands: Set<String> = [
        "rm", "rmdir", "shred", "sudo", "su", "dd", "diskutil", "mkfs", "shutdown", "reboot",
    ]

    let job_id: String
    let command: String
    let args: [String]
    let cwd: String
    let executable: String?
    let can_always_allow: Bool?

    var fullCommand: String { ([command] + args).joined(separator: " ") }
    var program: String { executable ?? URL(fileURLWithPath: command).lastPathComponent }
    var programName: String { URL(fileURLWithPath: program).lastPathComponent }
    var canAlwaysAllow: Bool { can_always_allow ?? true }
    var isHighRisk: Bool { can_always_allow == false || Self.highRiskCommands.contains(programName) }
}

struct ServiceConfig: Codable {
    let pid: Int32
    let roots: [String]
    let token: String
    let url: String
}

struct CommandLog: Identifiable {
    private static let highRiskCommands = PendingCommand.highRiskCommands
    private static let searchPaths = [
        "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin",
    ]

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
        return !Self.highRiskCommands.contains(URL(fileURLWithPath: exec).lastPathComponent)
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

@MainActor
final class DockController: ObservableObject {
    @Published var roots: [String] = []
    @Published var status = "正在检查本机服务…"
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
    private var process: Process?
    private var timer: Timer?
    private var config: ServiceConfig?
    private let base = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".local/share/gemini-helper", isDirectory: true)
    private let servicePath = "/Users/dengpeng/Documents/Coding/gemini_helper/tools/local_command_mcp.py"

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

    init() {
        roots = [UserDefaults.standard.string(forKey: "authorizedRoot") ?? "/Users/dengpeng/Documents/Coding"]
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        refresh()
    }

    func refresh() {
        if let data = try? Data(contentsOf: base.appendingPathComponent("server.json")),
           let value = try? JSONDecoder().decode(ServiceConfig.self, from: data), kill(value.pid, 0) == 0 {
            config = value
            isRunning = true
            isStarting = false
            roots = value.roots
            status = "本机服务运行中"
        } else {
            isRunning = process?.isRunning == true
            isStarting = isRunning
            if !isRunning { config = nil }
            status = isRunning ? "本机服务启动中" : "本机服务已停止"
        }
        refreshPending()
        refreshLogs()
    }

    private func refreshPending() {
        let path = base.appendingPathComponent("pending-command.json")
        guard let data = try? Data(contentsOf: path) else { pending = nil; return }
        pending = try? JSONDecoder().decode(PendingCommand.self, from: data)
    }

    private func writePrivateJSON(_ data: Data, to path: URL) throws {
        let temp = path.deletingLastPathComponent().appendingPathComponent(".\(path.lastPathComponent).\(UUID().uuidString).tmp")
        try data.write(to: temp, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temp.path)
        _ = try FileManager.default.replaceItemAt(path, withItemAt: temp)
    }

    private func refreshLogs() {
        let path = base.appendingPathComponent("request-log.jsonl")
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

    private func permission(cwd: String, executable: String) -> Bool {
        guard let data = try? Data(contentsOf: base.appendingPathComponent("permissions.json")),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rules = object["always_allow"] as? [String: [String: Bool]] else { return false }
        return rules[cwd]?[executable] == true
    }

    func grantPermission(for record: CommandLog) {
        guard record.canAlwaysAllow, let cwd = record.resolvedCwd, let executable = record.resolvedExecutable else { return }
        let path = base.appendingPathComponent("permissions.json")
        let lockPath = base.appendingPathComponent("permissions.lock")
        do {
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            let lock = open(lockPath.path, O_CREAT | O_RDWR, 0o600)
            guard lock >= 0 else { throw POSIXError(.EACCES) }
            defer { close(lock) }
            flock(lock, LOCK_EX)
            defer { flock(lock, LOCK_UN) }
            var object = (try? Data(contentsOf: path))
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
            var rules = object["always_allow"] as? [String: [String: Bool]] ?? [:]
            var dirRules = rules[cwd] ?? [:]
            dirRules[executable] = true
            rules[cwd] = dirRules
            object["always_allow"] = rules
            try writePrivateJSON(JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]), to: path)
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
            let lock = open(lockPath.path, O_CREAT | O_RDWR, 0o600)
            guard lock >= 0 else { throw POSIXError(.EACCES) }
            defer { close(lock) }
            flock(lock, LOCK_EX)
            defer { flock(lock, LOCK_UN) }
            guard let data = try? Data(contentsOf: path),
                  var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  var rules = object["always_allow"] as? [String: [String: Bool]] else { return }
            rules[cwd]?.removeValue(forKey: executable)
            object["always_allow"] = rules
            try writePrivateJSON(JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]), to: path)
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
        let path = base.appendingPathComponent("command-decision.json")
        do {
            let data = try JSONEncoder().encode(["job_id": pending.job_id, "action": action])
            try writePrivateJSON(data, to: path)
            self.pending = nil
            return true
        } catch {
            status = "提交审批失败：\(error.localizedDescription)"
            return false
        }
    }

    func start() {
        guard !isRunning, !isStarting else { return }
        do {
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            task.arguments = [servicePath] + roots.flatMap { ["--root", $0] } + ["--http", "18766"]
            task.currentDirectoryURL = URL(fileURLWithPath: roots[0])
            task.standardOutput = FileHandle.nullDevice
            task.standardError = FileHandle.nullDevice
            try task.run()
            process = task
            isStarting = true
            status = "正在启动本机服务…"
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.refresh() }
        } catch {
            status = "启动失败：\(error.localizedDescription)"
        }
    }

    func stop() {
        if let pid = config?.pid, kill(pid, 0) == 0 { kill(pid, SIGTERM) }
        process?.terminate()
        process = nil
        config = nil
        isRunning = false
        isStarting = false
        status = "本机服务已停止"
    }

    func restart() {
        guard !isStarting else { return }
        let oldPID = config?.pid
        stop()
        isStarting = true
        status = "正在停止旧服务…"
        DispatchQueue.global(qos: .userInitiated).async {
            var waited = 0.0
            while let pid = oldPID, kill(pid, 0) == 0, waited < 5 {
                usleep(100_000)
                waited += 0.1
            }
            DispatchQueue.main.async {
                self.isStarting = false
                if let pid = oldPID, kill(pid, 0) == 0 {
                    self.status = "旧服务尚未退出，请稍后启动"
                    return
                }
                self.start()
            }
        }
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

            // Rounded-square terminal badge (shifted slightly down-left to give the Gemini star room)
            let badgeRect = NSRect(x: 1.6, y: 1.8, width: 12.8, height: 12.2)
            let badgePath = NSBezierPath(roundedRect: badgeRect, xRadius: 3.2, yRadius: 3.2)

            // Four-point Gemini sparkle nested at top-right corner of the badge
            let sparkleCenter = NSPoint(x: 14.0, y: 13.7)
            let sparkleOuter: CGFloat = state == .pending ? 3.4 : 3.25
            let sparkleInner: CGFloat = sparkleOuter * 0.30
            let sparklePath = Self.sparklePath(center: sparkleCenter, outer: sparkleOuter, inner: sparkleInner)

            switch state {
            case .running:
                strokeColor.setFill()
                badgePath.fill()

                // Cut out a crisp halo around the sparkle so it separates cleanly from the filled badge
                let haloPath = Self.sparklePath(center: sparkleCenter, outer: sparkleOuter + 1.35, inner: sparkleInner + 0.55)
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current?.compositingOperation = .clear
                haloPath.fill()

                // Knock out crisp `>_` prompt inside the filled badge
                let prompt = Self.promptPath(in: badgeRect)
                prompt.lineWidth = 1.45
                prompt.lineCapStyle = .round
                prompt.lineJoinStyle = .round
                prompt.stroke()
                NSGraphicsContext.restoreGraphicsState()

                // Draw crisp solid sparkle
                strokeColor.setFill()
                sparklePath.fill()

            case .stopped:
                // Outline-only frame + hollow outlined sparkle for clear visual contrast with running state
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

                // Prominent circular attention badge with knocked-out 4-point star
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
        // Chevron `>`
        path.move(to: NSPoint(x: rect.minX + 3.0, y: rect.midY + 2.1))
        path.line(to: NSPoint(x: rect.minX + 5.6, y: rect.midY))
        path.line(to: NSPoint(x: rect.minX + 3.0, y: rect.midY - 2.1))
        // Underscore `_`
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

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(tint)
                .frame(width: 6.5, height: 6.5)
            Text(text)
                .font(.caption.weight(.medium))
                .foregroundStyle(coloredText ? tint : .primary.opacity(0.86))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4.5)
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
    @Environment(\.colorScheme) private var colorScheme

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm:ss"
        return formatter
    }()

    private var serviceTint: Color {
        if controller.isRunning { return .green }
        if controller.isStarting { return .orange }
        return .secondary
    }

    var body: some View {
        ZStack {
            LiquidGlassBackdropLayer()

            VStack(alignment: .leading, spacing: 14) {
                // Top Liquid Glass Header Bar (spaced cleanly below transparent traffic lights)
                HStack(spacing: 12) {
                    GeminiAppEmblem(size: 36, isRunning: controller.isRunning)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 8) {
                            Text("Gemini Helper")
                                .font(.title3.weight(.semibold))
                            StatusPill(
                                text: controller.status,
                                tint: serviceTint
                            )
                        }
                        Text("本机命令审批与 MCP 服务管理")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    GlassActionGroup(spacing: 8) {
                        Button {
                            controller.start()
                        } label: {
                            Label("启动", systemImage: "play.fill")
                                .font(.callout.weight(.medium))
                        }
                        .liquidGlassButton(prominent: !controller.isRunning && !controller.isStarting)
                        .disabled(controller.isRunning || controller.isStarting)

                        Button {
                            controller.stop()
                        } label: {
                            Label("停止", systemImage: "stop.fill")
                                .font(.callout.weight(.medium))
                        }
                        .liquidGlassButton()
                        .disabled(!controller.isRunning && !controller.isStarting)

                        Button {
                            controller.restart()
                        } label: {
                            Label("重启", systemImage: "arrow.clockwise")
                                .font(.callout.weight(.medium))
                        }
                        .liquidGlassButton()
                        .disabled(controller.isStarting)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .liquidGlassPanel(cornerRadius: 20)

                // Split Glass Workspace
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

                            // Directory bar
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

                            // Metadata chips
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

                            // Recessed Glass Code Well
                            ScrollView([.vertical, .horizontal]) {
                                Text(record.detail)
                                    .font(.system(size: 12, design: .monospaced))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(12)
                            }
                            .background(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(
                                        colorScheme == .dark
                                            ? Color.black.opacity(0.32)
                                            : Color.white.opacity(0.42)
                                    )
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

                if !controller.logWarning.isEmpty {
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
        .frame(minWidth: 780, minHeight: 460)
    }
}

// MARK: - Command Approval Floating Glass Dialog

struct ApprovalView: View {
    let pending: PendingCommand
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

                // Command well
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
                            .fill(
                                colorScheme == .dark
                                    ? Color.black.opacity(0.36)
                                    : Color.white.opacity(0.55)
                            )
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(.white.opacity(colorScheme == .dark ? 0.16 : 0.55), lineWidth: 0.75)
                    )
                }

                // Working directory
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
                                Label("允许一次", systemImage: "checkmark")
                                    .font(.callout.weight(.medium))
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
                TimelineView(.animation) { context in
                    let pulse = (sin(context.date.timeIntervalSinceReferenceDate * 4.5) + 1.0) * 0.5
                    ZStack {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(
                                Color.red.opacity(0.22 + 0.50 * pulse),
                                lineWidth: 5 + 3 * pulse
                            )
                            .blur(radius: 4 + 4 * pulse)
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(
                                Color.red.opacity(0.32 + 0.68 * pulse),
                                lineWidth: 2.2 + 1.8 * pulse
                            )
                    }
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                }
            }
        }
    }
}

// MARK: - AppDelegate

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    nonisolated override init() { super.init() }
    private var statusItem: NSStatusItem!
    private var menu: NSMenu!
    private var statusSummaryItem: NSMenuItem!
    private var window: NSWindow?
    private var approvalWindow: NSWindow?
    private var loginItem: NSMenuItem!
    private var serviceAutostartItem: NSMenuItem!
    private var launchedAtLogin = false
    private var lastIconState: MenuBarIconState?
    private let controller = DockController()

    func applicationDidFinishLaunching(_ notification: Notification) {
        launchedAtLogin = isLoginLaunch()
        installEditMenu()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        applyStatusIcon(state: .stopped)

        let menu = NSMenu()
        statusSummaryItem = menu.addItem(withTitle: "○ 本机服务已停止", action: nil, keyEquivalent: "")
        statusSummaryItem.isEnabled = false
        menu.addItem(NSMenuItem.separator())
        menu.addItem(withTitle: "打开 Gemini Helper", action: #selector(openWindow), keyEquivalent: "")
        menu.addItem(NSMenuItem.separator())
        loginItem = menu.addItem(withTitle: "登录时自动启动", action: #selector(toggleLoginItem), keyEquivalent: "")
        serviceAutostartItem = menu.addItem(withTitle: "自动启动服务", action: #selector(toggleServiceAutostart), keyEquivalent: "")
        menu.addItem(NSMenuItem.separator())
        menu.addItem(withTitle: "退出 Gemini Helper", action: #selector(quit), keyEquivalent: "q")
        self.menu = menu

        updateMenuState()
        statusItem.button?.target = self
        statusItem.button?.action = #selector(statusItemClicked)
        statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])

        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updatePresentation() }
        }
        if !launchedAtLogin { openWindow() }
        if controller.autoStartService { controller.start() }
    }

    private func applyStatusIcon(state: MenuBarIconState) {
        guard lastIconState != state else { return }
        lastIconState = state
        statusItem.button?.image = MenuBarIconFactory.make(state: state)
        statusItem.button?.imagePosition = .imageOnly
        switch state {
        case .running:
            statusItem.button?.toolTip = "Gemini Helper · 本机服务运行中"
        case .stopped:
            statusItem.button?.toolTip = "Gemini Helper · 本机服务已停止"
        case .pending:
            statusItem.button?.toolTip = "Gemini Helper · 有命令等待审核"
        }
    }

    private func isLoginLaunch() -> Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventClass == AEEventClass(kCoreEventClass),
              event.eventID == AEEventID(kAEOpenApplication) else { return false }
        return event.paramDescriptor(forKeyword: keyAEPropData)?
            .paramDescriptor(forKeyword: keyAELaunchedAsLogInItem) != nil
    }

    private func updateMenuState() {
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
        serviceAutostartItem.state = controller.autoStartService ? .on : .off
        statusSummaryItem.title = controller.isRunning ? "● \(controller.status)" : "○ \(controller.status)"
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
        if controller.autoStartService { controller.start() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { openWindow() }
        return true
    }

    private func updatePresentation() {
        let state: MenuBarIconState
        if controller.pending != nil {
            state = .pending
        } else if controller.isRunning {
            state = .running
        } else {
            state = .stopped
        }
        applyStatusIcon(state: state)
        statusSummaryItem.title = controller.isRunning ? "● \(controller.status)" : "○ \(controller.status)"

        guard let pending = controller.pending else {
            approvalWindow?.close()
            approvalWindow = nil
            return
        }
        guard approvalWindow == nil else { return }
        let view = ApprovalView(pending: pending) { [weak self] action in
            guard let self, self.controller.decide(action, pending: pending) else { return }
            self.approvalWindow?.close()
            self.approvalWindow = nil
        }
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
        newWindow.level = .floating
        newWindow.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        newWindow.isReleasedWhenClosed = false
        newWindow.setContentSize(size)
        newWindow.setFrameOrigin(origin)
        approvalWindow = newWindow
        NSApplication.shared.activate(ignoringOtherApps: true)
        newWindow.makeKeyAndOrderFront(nil)
        newWindow.orderFrontRegardless()
    }

    private func installEditMenu() {
        let mainMenu = NSMenu()

        let appMenu = NSMenu()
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
            let hosting = NSHostingController(rootView: RootView(controller: controller))
            let newWindow = NSWindow(contentViewController: hosting)
            newWindow.title = "Gemini Helper"
            newWindow.titleVisibility = .hidden
            newWindow.titlebarAppearsTransparent = true
            newWindow.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            newWindow.isMovableByWindowBackground = true
            newWindow.isOpaque = false
            newWindow.backgroundColor = .clear
            newWindow.minSize = NSSize(width: 780, height: 460)
            newWindow.setContentSize(NSSize(width: 920, height: 560))
            newWindow.isReleasedWhenClosed = false
            newWindow.center()
            window = newWindow
        }
        window?.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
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
