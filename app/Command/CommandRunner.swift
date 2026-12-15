import Darwin
import Foundation

struct PendingCommandRequest: Codable, Sendable {
    static let highRiskCommands: Set<String> = [
        "rm", "rmdir", "shred", "sudo", "su", "dd", "diskutil", "mkfs", "shutdown", "reboot",
    ]
    static let interpreterCommands: Set<String> = [
        "sh", "bash", "zsh", "dash", "fish",
        "python", "python3", "node", "ruby", "perl", "php", "swift",
        "osascript", "env", "xargs",
    ]
    static let alwaysAllowBlockedCommands: Set<String> = highRiskCommands.union(interpreterCommands)

    let job_id: String
    let command: String
    let args: [String]
    let cwd: String
    let executable: String?
    let can_always_allow: Bool?

    var fullCommand: String { ([command] + args).joined(separator: " ") }
    var program: String { executable ?? URL(fileURLWithPath: command).lastPathComponent }
    var programName: String { URL(fileURLWithPath: program).lastPathComponent }
    var canAlwaysAllow: Bool {
        if can_always_allow == false { return false }
        return !Self.alwaysAllowBlockedCommands.contains(programName)
    }
    var isHighRisk: Bool { Self.highRiskCommands.contains(programName) }
}

enum CommandToolError: Error, LocalizedError {
    case invalid(String)
    case approval(message: String, approval: String, executable: String?, cwd: String?)

    var errorDescription: String? {
        switch self {
        case .invalid(let msg): return msg
        case .approval(let msg, _, _, _): return msg
        }
    }
}

final class CommandRunner: @unchecked Sendable {
    static let maxOutputChars = 64_000
    static let defaultTimeoutSec: Double = 120
    static let maxTimeoutSec: Double = 3600
    static let approvalTimeoutSec: Double = 300
    static var searchPaths: [String] {
        [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin").path,
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin",
        ]
    }

    static let toolsSchema: [[String: Any]] = [
        [
            "name": "host_run_command",
            "description": "在宿主机的真实用户环境（不是 Gemini 沙箱）中执行本机命令，默认需要用户审批。适合 git、gh、访问 Keychain 凭据等需要本机登录态的命令；不要用 Gemini 自带的 run_command 代替。查询当前目录时可省略 command，默认执行 pwd。不使用 shell，返回真实退出码、stdout 和 stderr。",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "command": ["type": "string", "description": "可执行文件名或绝对路径，如 npm、pytest"],
                    "args": ["type": "array", "items": ["type": "string"], "description": "参数数组，每项一个参数"],
                    "cwd": ["type": "string", "description": "项目目录或其子目录的绝对路径"],
                    "timeout_sec": ["type": "number", "description": "超时秒数，默认 120，最大 3600"],
                ],
                "required": ["cwd"],
            ],
            "annotations": ["readOnlyHint": false, "destructiveHint": true],
        ]
    ]

    let roots: [URL]
    let stateDir: URL
    let approvalTimeout: TimeInterval

    /// Called on an arbitrary thread when a new command needs user approval (or nil when cleared).
    var onPendingChanged: (@Sendable (PendingCommandRequest?) -> Void)?
    /// Called after a tool call finishes and is written to request-log.jsonl.
    var onLogUpdated: (@Sendable () -> Void)?

    private let processLock = NSLock()
    private var activePGIDs: [String: pid_t] = [:]

    private let approvalSerialQueue = DispatchQueue(label: "com.geminihelper.command.approval")
    private let decisionLock = NSLock()
    private var currentJobID: String?
    private var currentDecision: String?
    private var currentSemaphore: DispatchSemaphore?
    private var stopping = false

    init(
        roots: [String],
        stateDir: URL = PrivateStorage.defaultStateDir,
        approvalTimeout: TimeInterval = CommandRunner.approvalTimeoutSec
    ) throws {
        let fm = FileManager.default
        let resolved = roots.map { raw -> URL in
            let expanded = (raw as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded).standardizedFileURL.resolvingSymlinksInPath()
        }
        guard !resolved.isEmpty else {
            throw CommandToolError.invalid("至少需要一个已存在的授权根目录")
        }
        for root in resolved {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue else {
                throw CommandToolError.invalid("至少需要一个已存在的授权根目录")
            }
        }
        self.roots = resolved
        self.stateDir = stateDir
        self.approvalTimeout = approvalTimeout
    }

    func resolveExecutable(_ command: String) throws -> String {
        let fm = FileManager.default
        let expanded = (command as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") {
            guard fm.isExecutableFile(atPath: expanded) else {
                throw CommandToolError.invalid("找不到可执行程序：\(command)")
            }
            return URL(fileURLWithPath: expanded).standardizedFileURL.resolvingSymlinksInPath().path
        }
        for dir in Self.searchPaths {
            let candidate = (dir as NSString).appendingPathComponent(command)
            if fm.isExecutableFile(atPath: candidate) {
                return URL(fileURLWithPath: candidate).standardizedFileURL.resolvingSymlinksInPath().path
            }
        }
        throw CommandToolError.invalid("找不到可执行程序：\(command)")
    }

    func resolveCwd(_ raw: Any?) throws -> URL {
        guard let str = raw as? String, !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CommandToolError.invalid("cwd 必须是项目目录内的绝对路径")
        }
        let expanded = (str as NSString).expandingTildeInPath
        let resolved = URL(fileURLWithPath: expanded).standardizedFileURL.resolvingSymlinksInPath()
        let allowed = roots.contains { root in
            if resolved.path == root.path { return true }
            let prefix = root.path.hasSuffix("/") ? root.path : (root.path + "/")
            return resolved.path.hasPrefix(prefix)
        }
        guard allowed else {
            throw CommandToolError.invalid("cwd 不在已授权目录范围内")
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDir), isDir.boolValue else {
            throw CommandToolError.invalid("cwd 不是已存在的目录")
        }
        return resolved
    }

    func isCommandAllowed(cwd: String, executable: String) -> Bool {
        let name = URL(fileURLWithPath: executable).lastPathComponent
        if PendingCommandRequest.alwaysAllowBlockedCommands.contains(name) {
            return false
        }
        let permURL = stateDir.appendingPathComponent("permissions.json")
        let lockURL = stateDir.appendingPathComponent("permissions.lock")
        return (try? PrivateStorage.withFileLock(lockURL, shared: true) {
            guard let data = try? Data(contentsOf: permURL),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rules = obj["always_allow"] as? [String: [String: Bool]] else {
                return false
            }
            return rules[cwd]?[executable] == true
        }) ?? false
    }

    func saveCommandPermission(cwd: String, executable: String) {
        let name = URL(fileURLWithPath: executable).lastPathComponent
        if PendingCommandRequest.alwaysAllowBlockedCommands.contains(name) {
            return
        }
        let permURL = stateDir.appendingPathComponent("permissions.json")
        let lockURL = stateDir.appendingPathComponent("permissions.lock")
        try? PrivateStorage.withFileLock(lockURL, shared: false) {
            var obj = (try? Data(contentsOf: permURL))
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
            var rules = obj["always_allow"] as? [String: [String: Bool]] ?? [:]
            var dirRules = rules[cwd] ?? [:]
            dirRules[executable] = true
            rules[cwd] = dirRules
            obj["always_allow"] = rules
            let data = try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])
            try PrivateStorage.writePrivateData(data, to: permURL)
        }
    }

    func submitDecision(jobID: String, action: String) -> Bool {
        decisionLock.lock()
        guard currentJobID == jobID, let sem = currentSemaphore else {
            decisionLock.unlock()
            return false
        }
        currentDecision = action
        decisionLock.unlock()
        sem.signal()
        return true
    }

    private func approveCommand(command: String, executable: String, args: [String], cwd: String) throws -> String {
        let jobID = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)).lowercased()
        let programName = URL(fileURLWithPath: executable).lastPathComponent
        let canAlways = !PendingCommandRequest.alwaysAllowBlockedCommands.contains(programName)

        return try approvalSerialQueue.sync {
            decisionLock.lock()
            if stopping {
                decisionLock.unlock()
                throw CommandToolError.approval(message: "服务已停止，命令未执行", approval: "rejected", executable: executable, cwd: cwd)
            }
            let sem = DispatchSemaphore(value: 0)
            currentJobID = jobID
            currentDecision = nil
            currentSemaphore = sem
            decisionLock.unlock()

            let pending = PendingCommandRequest(
                job_id: jobID,
                command: command,
                args: args,
                cwd: cwd,
                executable: executable,
                can_always_allow: canAlways
            )
            PrivateStorage.logMCP(component: "server", message: "等待审批 job=\(jobID) cmd=\(command) args=\(args) cwd=\(cwd)", stateDir: stateDir)
            onPendingChanged?(pending)

            defer {
                decisionLock.lock()
                currentJobID = nil
                currentDecision = nil
                currentSemaphore = nil
                decisionLock.unlock()
                onPendingChanged?(nil)
            }

            let waitResult = sem.wait(timeout: .now() + approvalTimeout)

            decisionLock.lock()
            let wasStopping = stopping
            let decision = currentDecision
            decisionLock.unlock()

            if wasStopping {
                throw CommandToolError.approval(message: "服务已停止，命令未执行", approval: "rejected", executable: executable, cwd: cwd)
            }
            if waitResult == .timedOut {
                throw CommandToolError.approval(message: "等待人工批准 \(executable) 超时，请重试", approval: "timeout", executable: executable, cwd: cwd)
            }
            guard let action = decision else {
                throw CommandToolError.approval(message: "用户拒绝了命令：\(executable)", approval: "rejected", executable: executable, cwd: cwd)
            }
            if action == "allow_once" {
                return "once"
            }
            if action == "always_allow" {
                if canAlways {
                    saveCommandPermission(cwd: cwd, executable: executable)
                    return "always"
                }
                throw CommandToolError.approval(message: "\(executable) 只能逐次批准", approval: "rejected", executable: executable, cwd: cwd)
            }
            throw CommandToolError.approval(message: "用户拒绝了命令：\(executable)", approval: "rejected", executable: executable, cwd: cwd)
        }
    }

    func run(arguments: inout [String: Any]) throws -> [String: Any] {
        let commandObj = arguments["command"] ?? "/bin/pwd"
        guard let command = commandObj as? String, !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CommandToolError.invalid("command 必须是非空字符串")
        }
        let rawArgsObj = arguments["args"] ?? []
        guard let rawArgs = rawArgsObj as? [String] else {
            throw CommandToolError.invalid("args 必须是字符串数组")
        }
        let executablePath = try resolveExecutable(command)
        let cwdURL = try resolveCwd(arguments["cwd"])

        let timeoutSec: Double
        if let t = arguments["timeout_sec"] {
            if let num = t as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() {
                timeoutSec = num.doubleValue
            } else {
                throw CommandToolError.invalid("timeout_sec 必须在 1–3600 秒之间")
            }
        } else {
            timeoutSec = Self.defaultTimeoutSec
        }
        guard timeoutSec >= 1.0 && timeoutSec <= Self.maxTimeoutSec else {
            throw CommandToolError.invalid("timeout_sec 必须在 1–3600 秒之间")
        }

        let jobID = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)).lowercased()
        let approval: String
        if isCommandAllowed(cwd: cwdURL.path, executable: executablePath) {
            approval = "remembered"
        } else {
            approval = try approveCommand(command: command, executable: executablePath, args: rawArgs, cwd: cwdURL.path)
        }
        arguments["approval"] = approval

        let execResult = try executeProcessInGroup(
            jobID: jobID,
            executablePath: executablePath,
            args: rawArgs,
            cwd: cwdURL.path,
            timeoutSec: timeoutSec
        )

        PrivateStorage.logMCP(
            component: "server",
            message: "命令完成 job=\(jobID) exit=\(execResult.exitCode) timeout=\(execResult.timedOut) approval=\(approval) cmd=\(command) cwd=\(cwdURL.path)",
            stateDir: stateDir
        )

        let stdoutTruncated = execResult.stdout.count > Self.maxOutputChars
        let stderrTruncated = execResult.stderr.count > Self.maxOutputChars
        let stdoutTail = stdoutTruncated ? String(execResult.stdout.suffix(Self.maxOutputChars)) : execResult.stdout
        let stderrTail = stderrTruncated ? String(execResult.stderr.suffix(Self.maxOutputChars)) : execResult.stderr

        return [
            "job_id": jobID,
            "command": command,
            "args": rawArgs,
            "cwd": cwdURL.path,
            "executable": executablePath,
            "approval": approval,
            "exit_code": execResult.exitCode,
            "timed_out": execResult.timedOut,
            "stdout": stdoutTail,
            "stderr": stderrTail,
            "stdout_truncated": stdoutTruncated,
            "stderr_truncated": stderrTruncated,
        ]
    }

    private struct ProcessExecResult {
        let exitCode: Int32
        let timedOut: Bool
        let stdout: String
        let stderr: String
    }

    private func executeProcessInGroup(
        jobID: String,
        executablePath: String,
        args: [String],
        cwd: String,
        timeoutSec: Double
    ) throws -> ProcessExecResult {
        var stdoutPipe: [Int32] = [0, 0]
        var stderrPipe: [Int32] = [0, 0]
        guard pipe(&stdoutPipe) == 0 else {
            throw CommandToolError.invalid("创建 stdout 管道失败")
        }
        guard pipe(&stderrPipe) == 0 else {
            close(stdoutPipe[0]); close(stdoutPipe[1])
            throw CommandToolError.invalid("创建 stderr 管道失败")
        }

        let devNull = open("/dev/null", O_RDONLY)

        var fileActions: posix_spawn_file_actions_t? = nil
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        if devNull >= 0 {
            posix_spawn_file_actions_adddup2(&fileActions, devNull, STDIN_FILENO)
            posix_spawn_file_actions_addclose(&fileActions, devNull)
        }
        posix_spawn_file_actions_adddup2(&fileActions, stdoutPipe[1], STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, stderrPipe[1], STDERR_FILENO)
        posix_spawn_file_actions_addclose(&fileActions, stdoutPipe[0])
        posix_spawn_file_actions_addclose(&fileActions, stdoutPipe[1])
        posix_spawn_file_actions_addclose(&fileActions, stderrPipe[0])
        posix_spawn_file_actions_addclose(&fileActions, stderrPipe[1])
        posix_spawn_file_actions_addchdir_np(&fileActions, cwd)

        var spawnAttrs: posix_spawnattr_t? = nil
        posix_spawnattr_init(&spawnAttrs)
        defer { posix_spawnattr_destroy(&spawnAttrs) }
        posix_spawnattr_setflags(&spawnAttrs, Int16(POSIX_SPAWN_SETPGROUP))
        posix_spawnattr_setpgroup(&spawnAttrs, 0)

        var envDict = ProcessInfo.processInfo.environment
        let localBin = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin").path
        envDict["PATH"] = "/opt/homebrew/bin:/usr/local/bin:\(localBin):/usr/bin:/bin:/usr/sbin:/sbin"
        let envStrings = envDict.map { "\($0.key)=\($0.value)" }
        let argvStrings = [executablePath] + args

        var cArgv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) } + [nil]
        var cEnvp: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) } + [nil]
        defer {
            for p in cArgv { free(p) }
            for p in cEnvp { free(p) }
        }

        var childPID: pid_t = 0
        let spawnStatus = posix_spawn(&childPID, executablePath, &fileActions, &spawnAttrs, &cArgv, &cEnvp)

        if devNull >= 0 { close(devNull) }
        close(stdoutPipe[1])
        close(stderrPipe[1])

        guard spawnStatus == 0 else {
            close(stdoutPipe[0])
            close(stderrPipe[0])
            throw CommandToolError.invalid("启动进程失败：\(String(cString: strerror(spawnStatus)))")
        }

        processLock.lock()
        activePGIDs[jobID] = childPID
        processLock.unlock()

        defer {
            processLock.lock()
            activePGIDs.removeValue(forKey: jobID)
            processLock.unlock()
        }

        let readGroup = DispatchGroup()
        var stdoutData = Data()
        var stderrData = Data()

        readGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            stdoutData = Self.readAllFD(stdoutPipe[0])
            close(stdoutPipe[0])
            readGroup.leave()
        }

        readGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            stderrData = Self.readAllFD(stderrPipe[0])
            close(stderrPipe[0])
            readGroup.leave()
        }

        let waitSem = DispatchSemaphore(value: 0)
        var exitCode: Int32 = -1
        DispatchQueue.global(qos: .userInitiated).async {
            var status: Int32 = 0
            while true {
                let res = waitpid(childPID, &status, 0)
                if res < 0 && errno == EINTR { continue }
                break
            }
            if (status & 0x7f) == 0 {
                exitCode = (status >> 8) & 0xff
            } else {
                exitCode = -(status & 0x7f)
            }
            waitSem.signal()
        }

        var timedOut = false
        if waitSem.wait(timeout: .now() + timeoutSec) == .timedOut {
            timedOut = true
            _ = killpg(childPID, SIGTERM)
            if waitSem.wait(timeout: .now() + 5.0) == .timedOut {
                _ = killpg(childPID, SIGKILL)
                waitSem.wait()
            }
        }
        readGroup.wait()

        let stdoutStr = String(data: stdoutData, encoding: .utf8) ?? String(decoding: stdoutData, as: UTF8.self)
        let stderrStr = String(data: stderrData, encoding: .utf8) ?? String(decoding: stderrData, as: UTF8.self)
        return ProcessExecResult(exitCode: exitCode, timedOut: timedOut, stdout: stdoutStr, stderr: stderrStr)
    }

    private static func readAllFD(_ fd: Int32) -> Data {
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = read(fd, &buf, buf.count)
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 { break }
            out.append(contentsOf: buf[0..<n])
        }
        return out
    }

    func shutdown() {
        decisionLock.lock()
        stopping = true
        let sem = currentSemaphore
        decisionLock.unlock()
        sem?.signal()

        processLock.lock()
        let pgids = Array(activePGIDs.values)
        processLock.unlock()
        for pgid in pgids {
            _ = killpg(pgid, SIGTERM)
        }
    }

    func handleJSONRPC(_ req: [String: Any]) -> [String: Any]? {
        guard let reqID = req["id"], !(reqID is NSNull) else {
            return nil
        }
        let paramsObj = req["params"] ?? [:]
        guard let params = paramsObj as? [String: Any] else {
            return Self.rpcError(id: reqID, code: -32602, message: "params 必须是对象")
        }
        let method = req["method"] as? String ?? ""
        if method == "initialize" {
            let requestedVersion = params["protocolVersion"] as? String ?? "2024-11-05"
            return [
                "jsonrpc": "2.0",
                "id": reqID,
                "result": [
                    "protocolVersion": requestedVersion,
                    "capabilities": ["tools": [:]],
                    "serverInfo": ["name": "gemini-helper", "version": "0.4.0"],
                ],
            ]
        }
        if method == "ping" {
            return ["jsonrpc": "2.0", "id": reqID, "result": [:]]
        }
        if method == "tools/list" {
            return ["jsonrpc": "2.0", "id": reqID, "result": ["tools": Self.toolsSchema]]
        }
        guard method == "tools/call" else {
            return Self.rpcError(id: reqID, code: -32601, message: "未知方法: \(method)")
        }
        let name = params["name"] as? String ?? ""
        let rawArgs = params["arguments"] ?? [:]
        guard var args = rawArgs as? [String: Any] else {
            return Self.rpcError(id: reqID, code: -32602, message: "arguments 必须是对象")
        }
        guard name == "host_run_command" else {
            return Self.rpcError(id: reqID, code: -32601, message: "未知工具: \(name)")
        }

        let started = CFAbsoluteTimeGetCurrent()
        let result: [String: Any]
        do {
            let payload = try run(arguments: &args)
            result = Self.toolResult(payload, isError: false)
        } catch let err as CommandToolError {
            switch err {
            case .approval(let msg, let approval, let executable, let cwd):
                args["approval"] = approval
                var payload: [String: Any] = ["error": msg, "approval": approval]
                if let executable { payload["executable"] = executable }
                if let cwd { payload["cwd"] = cwd }
                result = Self.toolResult(payload, isError: true)
            case .invalid(let msg):
                result = Self.toolResult(["error": msg], isError: true)
            }
        } catch {
            result = Self.toolResult(["error": error.localizedDescription], isError: true)
        }

        let durationMS = Int(((CFAbsoluteTimeGetCurrent() - started) * 1000.0).rounded())
        PrivateStorage.logRequest(
            request: ["method": method, "name": name, "arguments": args],
            result: result,
            durationMS: durationMS,
            stateDir: stateDir
        )
        onLogUpdated?()
        return ["jsonrpc": "2.0", "id": reqID, "result": result]
    }

    private static func rpcError(id: Any, code: Int, message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
    }

    private static func toolResult(_ payload: [String: Any], isError: Bool) -> [String: Any] {
        [
            "isError": isError,
            "content": [
                ["type": "text", "text": PrivateStorage.jsonString(from: payload)]
            ],
        ]
    }
}

final class CommandMCPService: @unchecked Sendable {
    let port: UInt16
    let runner: CommandRunner
    let stateDir: URL
    let token: String
    private var server: LocalHTTPServer?

    var isRunning: Bool { server?.isRunning == true }
    var boundPort: UInt16 { server?.boundPort ?? port }

    init(roots: [String], port: UInt16 = 18766, stateDir: URL = PrivateStorage.defaultStateDir) throws {
        self.port = port
        self.stateDir = stateDir
        self.runner = try CommandRunner(roots: roots, stateDir: stateDir)
        self.token = PrivateStorage.loadOrCreateToken(in: stateDir)
    }

    func start() throws {
        let expectedAuth = "Bearer \(token)"
        let runnerRef = runner
        let dirRef = stateDir

        let http = LocalHTTPServer(port: port, label: "com.geminihelper.command-mcp") { req in
            guard req.method == "POST", req.path == "/mcp", req.header("authorization") == expectedAuth else {
                PrivateStorage.logMCP(component: "server", message: "WARN 拒绝未授权 HTTP 请求 method=\(req.method) path=\(req.path)", stateDir: dirRef)
                return .empty(statusCode: 403)
            }
            let contentType = req.header("content-type")?.lowercased() ?? ""
            guard contentType.contains("application/json") else {
                return .empty(statusCode: 415)
            }
            guard let json = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any] else {
                PrivateStorage.logMCP(component: "server", message: "ERROR JSON 解析失败", stateDir: dirRef)
                return .json(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "Invalid JSON"]])
            }
            if let method = json["method"] as? String, method == "initialize" || method == "tools/list" {
                PrivateStorage.logMCP(component: "server", message: "收到 MCP 请求 method=\(method) id=\(json["id"] ?? "nil")", stateDir: dirRef)
            }
            guard let resp = runnerRef.handleJSONRPC(json) else {
                return .empty(statusCode: 202)
            }
            return .json(resp, statusCode: 200)
        }
        try http.start()
        self.server = http

        let actualPort = http.boundPort
        let serverInfo: [String: Any] = [
            "pid": ProcessInfo.processInfo.processIdentifier,
            "roots": runner.roots.map(\.path),
            "token": token,
            "url": "http://127.0.0.1:\(actualPort)/mcp",
            "version": "0.4.0",
        ]
        try PrivateStorage.ensurePrivateDir(stateDir)
        try PrivateStorage.writePrivateData(
            JSONSerialization.data(withJSONObject: serverInfo, options: []),
            to: stateDir.appendingPathComponent("server.json")
        )
        PrivateStorage.logMCP(
            component: "server",
            message: "本机服务已启动 pid=\(ProcessInfo.processInfo.processIdentifier) url=http://127.0.0.1:\(actualPort)/mcp roots=\(runner.roots.map(\.path))",
            stateDir: stateDir
        )
    }

    func stop() {
        PrivateStorage.logMCP(
            component: "server",
            message: "正在关闭本机服务 pid=\(ProcessInfo.processInfo.processIdentifier)",
            stateDir: stateDir
        )
        runner.shutdown()
        server?.stop()
        server = nil
        try? FileManager.default.removeItem(at: stateDir.appendingPathComponent("server.json"))
    }
}
