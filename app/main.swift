import AppKit
import SwiftUI

struct PendingCommand: Codable {
    let job_id: String
    let command: String
    let args: [String]
    let cwd: String
}

struct ServiceConfig: Codable {
    let pid: Int32
    let roots: [String]
    let token: String
    let url: String
}

@MainActor
final class DockController: ObservableObject {
    @Published var root = ""
    @Published var status = "正在检查本机服务…"
    @Published var isRunning = false
    @Published var command = ""
    @Published var commandResult = ""
    @Published var isExecuting = false
    @Published var pending: PendingCommand?
    @Published var alwaysAllowWorkflow = false
    private var process: Process?
    private var timer: Timer?
    private var config: ServiceConfig?
    private let base = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".local/share/gemini-helper", isDirectory: true)
    private let servicePath = "/Users/dengpeng/Documents/Coding/gemini_helper/tools/local_command_mcp.py"

    init() {
        root = UserDefaults.standard.string(forKey: "authorizedRoot") ?? "/Users/dengpeng/Documents/Coding"
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        refresh()
    }

    func refresh() {
        if let data = try? Data(contentsOf: base.appendingPathComponent("server.json")),
           let value = try? JSONDecoder().decode(ServiceConfig.self, from: data), kill(value.pid, 0) == 0 {
            config = value
            isRunning = true
            root = value.roots.first ?? root
            status = "本机协助运行中"
        } else {
            isRunning = process?.isRunning == true
            if !isRunning { config = nil }
            status = isRunning ? "本机协助运行中" : "本机协助已停止"
        }
        refreshPending()
        refreshPermissions()
    }

    private func refreshPending() {
        let path = base.appendingPathComponent("pending-command.json")
        guard let data = try? Data(contentsOf: path) else { pending = nil; return }
        pending = try? JSONDecoder().decode(PendingCommand.self, from: data)
    }

    private func refreshPermissions() {
        let path = base.appendingPathComponent("permissions.json")
        guard let data = try? Data(contentsOf: path),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rules = object["always_allow"] as? [String: [String: Bool]] else {
            alwaysAllowWorkflow = false
            return
        }
        alwaysAllowWorkflow = rules[root]?["gh workflow"] == true
    }

    func decide(_ action: String) {
        guard let pending else { return }
        let path = base.appendingPathComponent("command-decision.json")
        let data = try? JSONEncoder().encode(["job_id": pending.job_id, "action": action])
        try? data?.write(to: path)
        self.pending = nil
        status = action == "reject" ? "已拒绝本次命令" : "已批准，命令继续执行"
    }

    func revokeWorkflowPermission() {
        let path = base.appendingPathComponent("permissions.json")
        guard let data = try? Data(contentsOf: path),
              var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              var rules = object["always_allow"] as? [String: [String: Bool]] else { return }
        rules[root]?.removeValue(forKey: "gh workflow")
        object["always_allow"] = rules
        try? JSONSerialization.data(withJSONObject: object).write(to: path)
        alwaysAllowWorkflow = false
    }

    func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "授权此目录"
        panel.message = "Gemini 只能在这个目录及其子目录中运行命令和读写文件。"
        guard panel.runModal() == .OK, let selected = panel.url else { return }
        root = selected.path
        UserDefaults.standard.set(root, forKey: "authorizedRoot")
        if isRunning { restart() }
    }

    func start() {
        guard !isRunning else { return }
        do {
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            task.arguments = [servicePath, "--root", root, "--http", "18766"]
            task.currentDirectoryURL = URL(fileURLWithPath: root)
            task.standardOutput = FileHandle.nullDevice
            task.standardError = FileHandle.nullDevice
            try task.run()
            process = task
            status = "正在启动本机协助…"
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
        status = "本机协助已停止"
    }

    func restart() { stop(); start() }
    func openLogs() { NSWorkspace.shared.open(base) }
    func openProject() { NSWorkspace.shared.open(URL(fileURLWithPath: root, isDirectory: true)) }

    func executeCommand() {
        guard let config, isRunning, !command.isEmpty, !isExecuting else { return }
        let parts = command.split(separator: " ").map(String.init)
        guard let executable = parts.first else { return }
        isExecuting = true
        commandResult = "正在执行…"
        let arguments: [String: Any] = [
            "command": executable, "args": Array(parts.dropFirst()), "cwd": root, "timeout_sec": 120,
        ]
        Task.detached {
            let result = await Self.execute(arguments: arguments, config: config)
            await MainActor.run {
                self.commandResult = result
                self.isExecuting = false
            }
        }
    }

    private nonisolated static func execute(arguments: [String: Any], config: ServiceConfig) async -> String {
        let payload: [String: Any] = [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": ["name": "run_command", "arguments": arguments],
        ]
        guard let url = URL(string: config.url), let body = try? JSONSerialization.data(withJSONObject: payload) else {
            return "命令请求格式错误"
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
        do {
            let (data, _) = try await URLSession.shared.data(for: request)
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            let result = json?["result"] as? [String: Any]
            let content = result?["content"] as? [[String: Any]]
            return content?.first?["text"] as? String ?? String(data: data, encoding: .utf8) ?? "无输出"
        } catch {
            return "命令执行失败：\(error.localizedDescription)"
        }
    }
}

struct RootView: View {
    @ObservedObject var controller: DockController

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Image(systemName: "sparkles").font(.title).foregroundStyle(.blue)
                VStack(alignment: .leading) {
                    Text("Gemini Helper").font(.title2.bold())
                    Text("Gemini 的本机命令与文件协助").font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer()
                Circle().fill(controller.isRunning ? .green : .orange).frame(width: 10, height: 10)
            }
            Text(controller.status).font(.headline)
            Text("Gemini 直接主导任务；本机工具只在被调用时执行。")
                .font(.caption).foregroundStyle(.secondary)
            Divider()
            Text("授权目录").font(.headline)
            Text(controller.root).font(.callout.monospaced()).textSelection(.enabled)
            HStack {
                Button("选择目录…") { controller.chooseDirectory() }
                Button("打开目录") { controller.openProject() }
            }
            Divider()
            if let pending = controller.pending {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Gemini 请求执行 GitHub Workflow").font(.headline).foregroundStyle(.orange)
                    Text(([pending.command] + pending.args).joined(separator: " "))
                        .font(.callout.monospaced()).textSelection(.enabled)
                    Text(pending.cwd).font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button("允许一次") { controller.decide("allow_once") }.buttonStyle(.borderedProminent)
                        Button("始终允许此项目中的 gh workflow") { controller.decide("always_allow") }
                        Button("拒绝") { controller.decide("reject") }
                    }
                }
                Divider()
            }
            HStack {
                Text("当前项目中的 gh workflow")
                Spacer()
                Text(controller.alwaysAllowWorkflow ? "已始终允许" : "每次需要批准")
                    .foregroundStyle(controller.alwaysAllowWorkflow ? .green : .secondary)
                if controller.alwaysAllowWorkflow {
                    Button("撤销授权") { controller.revokeWorkflowPermission() }
                }
            }.font(.caption)
            Divider()
            Text("手动执行一条命令").font(.headline)
            Text("用于验证本机能力；当前是空格分隔的参数，不经过 shell。")
                .font(.caption).foregroundStyle(.secondary)
            TextField("例如：pwd 或 python3 tools/test_local_command_mcp.py", text: $controller.command)
                .textFieldStyle(.roundedBorder)
            Button("执行命令") { controller.executeCommand() }
                .buttonStyle(.borderedProminent)
                .disabled(!controller.isRunning || controller.command.isEmpty || controller.isExecuting)
            if !controller.commandResult.isEmpty {
                ScrollView {
                    Text(controller.commandResult)
                        .font(.caption.monospaced())
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }.frame(maxHeight: 100)
            }
            Divider()
            HStack {
                Button("启动") { controller.start() }.disabled(controller.isRunning)
                Button("停止") { controller.stop() }.disabled(!controller.isRunning)
                Button("重启") { controller.restart() }
                Spacer()
                Button("查看日志") { controller.openLogs() }
            }
            Text("gh workflow 支持允许一次、始终允许当前项目或拒绝。其他高风险命令默认拒绝。修改工具 schema 后，请在 Gemini 中重新注册本地 MCP。")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("退出 Gemini Helper") { NSApplication.shared.terminate(nil) }
            }
        }
        .padding(20)
        .frame(width: 540)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    nonisolated override init() { super.init() }
    private var statusItem: NSStatusItem!
    private var window: NSWindow?
    private let controller = DockController()

    func applicationDidFinishLaunching(_ notification: Notification) {
        installEditMenu()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = NSImage(systemSymbolName: "terminal", accessibilityDescription: "Gemini Helper")
        statusItem.button?.toolTip = "Gemini Helper"
        statusItem.button?.image = NSImage(systemSymbolName: controller.isRunning ? "terminal.fill" : "terminal", accessibilityDescription: "Gemini Helper")
        let menu = NSMenu()
        menu.addItem(withTitle: "打开 Gemini Helper", action: #selector(openWindow), keyEquivalent: "")
        menu.addItem(NSMenuItem.separator())
        menu.addItem(withTitle: "退出 Gemini Helper", action: #selector(quit), keyEquivalent: "q")
        statusItem.menu = menu
        openWindow()
    }

    private func installEditMenu() {
        let mainMenu = NSMenu()
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = editMenu.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let editItem = NSMenuItem()
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)
        NSApplication.shared.mainMenu = mainMenu
    }

    @objc private func openWindow() {
        if window == nil {
            let view = RootView(controller: controller)
            let hosting = NSHostingController(rootView: view)
            let newWindow = NSWindow(contentViewController: hosting)
            newWindow.title = "Gemini Helper"
            newWindow.setContentSize(NSSize(width: 540, height: 570))
            newWindow.styleMask = [.titled, .closable, .miniaturizable]
            newWindow.isReleasedWhenClosed = false
            window = newWindow
        }
        window?.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    @objc private func quit() { NSApplication.shared.terminate(nil) }
}

let application = NSApplication.shared
let delegate = AppDelegate()
application.delegate = delegate
application.setActivationPolicy(.accessory)
application.run()
