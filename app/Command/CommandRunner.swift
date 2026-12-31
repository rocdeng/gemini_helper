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
    var isHighRisk: Bool { can_always_allow == false || Self.highRiskCommands.contains(programName) }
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

/// 一次 host_run_command 调用解析后的参数，审批与执行前使用。
struct PreparedCommand {
    let jobID: String
    let command: String
    let args: [String]
    let executablePath: String
    let cwd: String
    let timeoutSec: Double
}

/// 工具调用的结果。isError 为 true 时 payload 含 error 字段。
struct CommandOutcome {
    let payload: [String: Any]
    let isError: Bool
}

/// 单次命令任务。审批与执行在后台完成，调用方只等待有限时间，超时则返回 pending 由 Gemini 轮询。
final class CommandJob: @unchecked Sendable {
    let id: String
    private let cond = NSCondition()
    private var state = "queued"
    private var outcome: CommandOutcome?
    private var finishedAt: Date?

    init(id: String) {
        self.id = id
    }

    var currentState: String {
        cond.lock()
        defer { cond.unlock() }
        return state
    }

    func setState(_ newState: String) {
        cond.lock()
        defer { cond.unlock() }
        if outcome == nil {
            state = newState
        }
    }

    func complete(_ result: CommandOutcome) {
        cond.lock()
        defer { cond.unlock() }
        outcome = result
        state = "done"
        finishedAt = Date()
        cond.broadcast()
    }

    func isExpired(before cutoff: Date) -> Bool {
        cond.lock()
        defer { cond.unlock() }
        guard let finishedAt else { return false }
        return finishedAt < cutoff
    }

    /// 等待结果直到 deadline。仍未完成时返回 nil。
    func wait(until deadline: Date) -> CommandOutcome? {
        cond.lock()
        defer { cond.unlock() }
        while outcome == nil {
            if !cond.wait(until: deadline) { break }
        }
        return outcome
    }
}

final class CommandRunner: @unchecked Sendable {
    static let maxOutputChars = 64_000
    static let defaultTimeoutSec: Double = 120
    static let maxTimeoutSec: Double = 3600
    static let approvalTimeoutSec: Double = 300
    /// 单次 host_run_command 或 host_command_result 调用最多阻塞的秒数。Gemini 对 MCP 工具调用有约 20 秒上限，必须留出余量。
    static let inlineWaitSec: Double = 12
    /// 已完成任务的保留时长，超过后可被轮询查询到的结果会被清理。
    static let jobRetentionSec: TimeInterval = 1800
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
            "description": "在宿主机的真实用户环境（不是 Gemini 沙箱）中执行本机命令。删除文件、提权、磁盘操作这类破坏性命令需要用户审批，其余命令自动执行。适合 git、gh、访问 Keychain 凭据等需要本机登录态的命令；不要用 Gemini 自带的 run_command 代替。查询当前目录时可省略 command，默认执行 pwd。不使用 shell，返回真实退出码、stdout 和 stderr。调用后最多等待约 12 秒，若返回 status=pending，必须接着调用 host_command_result 并传入 job_id，直到 status=done。",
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
        ],
        [
            "name": "host_command_result",
            "description": "查询 host_run_command 返回的 job_id 的执行结果。status=pending 时隔一会儿再次调用；status=done 时返回退出码、stdout 和 stderr。",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "job_id": ["type": "string", "description": "host_run_command 返回的 job_id"],
                    "wait_sec": ["type": "number", "description": "本次最多等待秒数，默认 10，最大 12"],
                ],
                "required": ["job_id"],
            ],
            "annotations": ["readOnlyHint": true, "destructiveHint": false],
        ],
    ]

    private let rootsLock = NSLock()
    private var storedRoots: [URL]
    /// 授权根目录。可在运行中通过 updateRoots 修改。
    var roots: [URL] { rootsLock.withLock { storedRoots } }
    let stateDir: URL
    let approvalTimeout: TimeInterval
    /// 单次工具调用最多阻塞的秒数，超过后返回 pending。测试中可调小。
    let inlineWait: TimeInterval

    /// Called on an arbitrary thread when a new command needs user approval (or nil when cleared).
    var onPendingChanged: (@Sendable (PendingCommandRequest?) -> Void)?
    /// Called after a tool call finishes and is written to request-log.jsonl.
    var onLogUpdated: (@Sendable () -> Void)?

    private let processLock = NSLock()
    private var activePGIDs: [String: pid_t] = [:]
    private let permissionCacheLock = NSLock()
    private var permissionCache: (signature: String, rules: [String: [String: Bool]])?

    private let approvalSerialQueue = DispatchQueue(label: "com.geminihelper.command.approval")
    private let decisionLock = NSLock()
    private var currentJobID: String?
    private var currentDecision: String?
    private var currentSemaphore: DispatchSemaphore?
    private var stopping = false
    private let jobsLock = NSLock()
    private var jobs: [String: CommandJob] = [:]

    init(
        roots: [String],
        stateDir: URL = PrivateStorage.defaultStateDir,
        approvalTimeout: TimeInterval = CommandRunner.approvalTimeoutSec,
        inlineWait: TimeInterval = CommandRunner.inlineWaitSec
    ) throws {
        self.storedRoots = try Self.validatedRoots(roots)
        self.stateDir = stateDir
        self.approvalTimeout = approvalTimeout
        self.inlineWait = inlineWait
    }

    private static func validatedRoots(_ roots: [String]) throws -> [URL] {
        let resolved = roots.map { raw -> URL in
            let expanded = (raw as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded).standardizedFileURL.resolvingSymlinksInPath()
        }
        for root in resolved {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue else {
                throw CommandToolError.invalid("至少需要一个已存在的授权根目录")
            }
        }
        return resolved
    }

    /// roots 可以为空（用户尚未指定），此时只有文件通道白名单里的目录可用。
    func updateRoots(_ roots: [String]) throws {
        let resolved = try Self.validatedRoots(roots)
        rootsLock.withLock { storedRoots = resolved }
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

    /// extraRoots 供文件通道使用：白名单目录本身即授权，不扩大 MCP 通道的范围。
    func resolveCwd(_ raw: Any?, extraRoots: [URL] = []) throws -> URL {
        guard let str = raw as? String, !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CommandToolError.invalid("cwd 必须是项目目录内的绝对路径")
        }
        let expanded = (str as NSString).expandingTildeInPath
        let resolved = URL(fileURLWithPath: expanded).standardizedFileURL.resolvingSymlinksInPath()
        let candidates = roots + extraRoots
        guard !candidates.isEmpty else {
            throw CommandToolError.invalid("尚未指定授权根目录，请在 Gemini Helper 的「白名单」里设置")
        }
        let allowed = candidates.contains { root in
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

    private func permissionsSignature(_ url: URL) -> String {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return "missing" }
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(size)-\(mtime)"
    }

    func isCommandAllowed(cwd: String, executable: String) -> Bool {
        let name = URL(fileURLWithPath: executable).lastPathComponent
        if PendingCommandRequest.alwaysAllowBlockedCommands.contains(name) {
            return false
        }
        let permURL = stateDir.appendingPathComponent("permissions.json")
        let signature = permissionsSignature(permURL)
        permissionCacheLock.lock()
        if let cached = permissionCache, cached.signature == signature {
            let allowed = cached.rules[cwd]?[executable] == true
            permissionCacheLock.unlock()
            return allowed
        }
        permissionCacheLock.unlock()
        let lockURL = stateDir.appendingPathComponent("permissions.lock")
        let readRules: () throws -> [String: [String: Bool]] = {
            guard let data = try? Data(contentsOf: permURL),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rules = obj["always_allow"] as? [String: [String: Bool]] else {
                return [String: [String: Bool]]()
            }
            return rules
        }
        let rules: [String: [String: Bool]] = (try? PrivateStorage.withFileLock(lockURL, shared: true, body: readRules)) ?? [:]
        permissionCacheLock.lock()
        permissionCache = (signature, rules)
        permissionCacheLock.unlock()
        return rules[cwd]?[executable] == true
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
        permissionCacheLock.lock()
        permissionCache = nil
        permissionCacheLock.unlock()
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

    private func approveCommand(jobID: String, command: String, executable: String, args: [String], cwd: String) throws -> String {
        let canAlways = false  // 需要审批的都是破坏性命令，不提供「始终允许」，每次逐个确认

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

    /// 解析并校验参数，不执行命令。
    func prepare(arguments: [String: Any], extraRoots: [URL] = []) throws -> PreparedCommand {
        let commandObj = arguments["command"] ?? "/bin/pwd"
        guard let command = commandObj as? String, !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CommandToolError.invalid("command 必须是非空字符串")
        }
        let rawArgsObj = arguments["args"] ?? []
        guard let rawArgs = rawArgsObj as? [String] else {
            throw CommandToolError.invalid("args 必须是字符串数组")
        }
        let executablePath = try resolveExecutable(command)
        let cwdURL = try resolveCwd(arguments["cwd"], extraRoots: extraRoots)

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
        return PreparedCommand(
            jobID: jobID,
            command: command,
            args: rawArgs,
            executablePath: executablePath,
            cwd: cwdURL.path,
            timeoutSec: timeoutSec
        )
    }

    /// 破坏性命令（L4）判定：只有删除文件、磁盘操作、提权这类命令需要人工审批，其余命令自动执行。
    /// 判定基于命令名和参数文本，是启发式规则：解释器内部用未列出的 API 删除文件时无法识别，文件访问范围仍受授权目录限制。
    static func isDestructive(executablePath: String, args: [String]) -> Bool {
        let name = URL(fileURLWithPath: executablePath).lastPathComponent
        if PendingCommandRequest.highRiskCommands.contains(name) { return true }
        // shell、解释器参数中的删除语句，如 bash -c "rm -f x"、python3 -c "shutil.rmtree(...)"
        let text = ([name] + args).joined(separator: " ")
        return text.range(of: destructiveTextPattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static let destructiveTextPattern = #"(^|[^\w-])(rm|rmdir|shred|sudo|su|dd|diskutil|mkfs|shutdown|reboot|unlink|rmtree|removeItem|rmSync|unlinkSync)(?![\w-])|os\.(remove|unlink|rmdir)\b|find\b.*-delete"#

    /// 同步审批并执行，供后台线程调用。进度通过 job 状态暴露，结果以 CommandOutcome 返回，不抛出。
    private func execute(_ p: PreparedCommand, job: CommandJob) -> CommandOutcome {
        do {
            let approval: String
            if Self.isDestructive(executablePath: p.executablePath, args: p.args) {
                job.setState("awaiting_approval")
                approval = try approveCommand(
                    jobID: p.jobID,
                    command: p.command,
                    executable: p.executablePath,
                    args: p.args,
                    cwd: p.cwd
                )
            } else {
                approval = "auto"
            }
            job.setState("running")

            let execResult = try executeProcessInGroup(
                jobID: p.jobID,
                executablePath: p.executablePath,
                args: p.args,
                cwd: p.cwd,
                timeoutSec: p.timeoutSec
            )

            PrivateStorage.logMCP(
                component: "server",
                message: "命令完成 job=\(p.jobID) exit=\(execResult.exitCode) timeout=\(execResult.timedOut) approval=\(approval) cmd=\(p.command) cwd=\(p.cwd)",
                stateDir: stateDir
            )

            let stdoutTruncated = execResult.stdout.count > Self.maxOutputChars
            let stderrTruncated = execResult.stderr.count > Self.maxOutputChars
            let stdoutTail = stdoutTruncated ? String(execResult.stdout.suffix(Self.maxOutputChars)) : execResult.stdout
            let stderrTail = stderrTruncated ? String(execResult.stderr.suffix(Self.maxOutputChars)) : execResult.stderr

            return CommandOutcome(payload: [
                "job_id": p.jobID,
                "status": "done",
                "command": p.command,
                "args": p.args,
                "cwd": p.cwd,
                "executable": p.executablePath,
                "approval": approval,
                "exit_code": execResult.exitCode,
                "timed_out": execResult.timedOut,
                "stdout": stdoutTail,
                "stderr": stderrTail,
                "stdout_truncated": stdoutTruncated,
                "stderr_truncated": stderrTruncated,
            ], isError: false)
        } catch let CommandToolError.approval(msg, approval, executable, cwd) {
            var payload: [String: Any] = ["job_id": p.jobID, "status": "done", "error": msg, "approval": approval]
            if let executable { payload["executable"] = executable }
            if let cwd { payload["cwd"] = cwd }
            return CommandOutcome(payload: payload, isError: true)
        } catch {
            return CommandOutcome(
                payload: ["job_id": p.jobID, "status": "done", "error": error.localizedDescription],
                isError: true
            )
        }
    }

    /// 供文件通道调用：阻塞到命令结束（含人工审批），并写入请求日志。
    func runFromFileChannel(arguments: [String: Any], project: URL) -> CommandOutcome {
        let started = CFAbsoluteTimeGetCurrent()
        let outcome: CommandOutcome
        do {
            let prepared = try prepare(arguments: arguments, extraRoots: [project])
            outcome = execute(prepared, job: CommandJob(id: prepared.jobID))
        } catch {
            outcome = CommandOutcome(payload: ["error": error.localizedDescription], isError: true)
        }
        PrivateStorage.logRequest(
            request: ["method": "tools/call", "name": "file_channel", "arguments": arguments],
            result: Self.toolResult(outcome.payload, isError: outcome.isError),
            durationMS: Int(((CFAbsoluteTimeGetCurrent() - started) * 1000.0).rounded()),
            stateDir: stateDir
        )
        onLogUpdated?()
        return outcome
    }

    /// 登记任务并在后台开始审批与执行。
    private func startJob(_ p: PreparedCommand) -> CommandJob {
        let job = CommandJob(id: p.jobID)
        jobsLock.lock()
        let cutoff = Date().addingTimeInterval(-Self.jobRetentionSec)
        jobs = jobs.filter { !$0.value.isExpired(before: cutoff) }
        jobs[p.jobID] = job
        jobsLock.unlock()
        DispatchQueue.global(qos: .userInitiated).async {
            job.complete(self.execute(p, job: job))
        }
        return job
    }

    private func findJob(_ id: String) -> CommandJob? {
        jobsLock.lock()
        defer { jobsLock.unlock() }
        return jobs[id]
    }

    /// 等待至多 seconds 秒。未完成则返回 pending，由 Gemini 随后调用 host_command_result 轮询。
    private func awaitOutcome(_ job: CommandJob, seconds: TimeInterval) -> CommandOutcome {
        if let done = job.wait(until: Date().addingTimeInterval(seconds)) {
            return done
        }
        let state = job.currentState
        let hint = state == "awaiting_approval" ? "正在等待用户在 Gemini Helper 中批准" : "命令正在执行"
        return CommandOutcome(payload: [
            "job_id": job.id,
            "status": "pending",
            "state": state,
            "message": "\(hint)。请调用 host_command_result，参数 job_id=\(job.id)，直到 status 变为 done。",
        ], isError: false)
    }

    /// host_run_command：启动任务，最多等待 inlineWait 秒。
    private func startCommand(arguments: [String: Any]) throws -> CommandOutcome {
        let prepared = try prepare(arguments: arguments)
        let job = startJob(prepared)
        return awaitOutcome(job, seconds: inlineWait)
    }

    /// host_command_result：轮询任务结果，单次等待不超过 inlineWait 秒。
    private func commandResult(arguments: [String: Any]) throws -> CommandOutcome {
        guard let jobID = arguments["job_id"] as? String, !jobID.isEmpty else {
            throw CommandToolError.invalid("job_id 必须是非空字符串")
        }
        guard let job = findJob(jobID) else {
            throw CommandToolError.invalid("未找到 job_id=\(jobID)，任务可能已超过保留时间")
        }
        let requested = (arguments["wait_sec"] as? NSNumber)?.doubleValue ?? 10
        return awaitOutcome(job, seconds: min(max(requested, 0), inlineWait))
    }

    /// 同步执行并阻塞到命令结束，不设等待上限。供测试与内部调用。
    func run(arguments: inout [String: Any]) throws -> [String: Any] {
        let prepared = try prepare(arguments: arguments)
        let job = startJob(prepared)
        guard let outcome = job.wait(until: .distantFuture) else {
            throw CommandToolError.invalid("命令未返回结果")
        }
        if outcome.isError {
            throw CommandToolError.invalid(outcome.payload["error"] as? String ?? "命令失败")
        }
        return outcome.payload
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
        for pfd in stdoutPipe + stderrPipe {
            _ = fcntl(pfd, F_SETFD, FD_CLOEXEC)
        }

        let devNull = open("/dev/null", O_RDONLY)
        if devNull >= 0 { _ = fcntl(devNull, F_SETFD, FD_CLOEXEC) }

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
        posix_spawnattr_setflags(&spawnAttrs, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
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
        let maxBytes = 256 * 1024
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
            if out.count > maxBytes * 2 {
                out = Data(out.suffix(maxBytes))
            }
        }
        if out.count > maxBytes { out = Data(out.suffix(maxBytes)) }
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
        guard let argsObject = rawArgs as? [String: Any] else {
            return Self.rpcError(id: reqID, code: -32602, message: "arguments 必须是对象")
        }
        let args = argsObject
        guard name == "host_run_command" || name == "host_command_result" else {
            return Self.rpcError(id: reqID, code: -32601, message: "未知工具: \(name)")
        }

        let started = CFAbsoluteTimeGetCurrent()
        let outcome: CommandOutcome
        do {
            if name == "host_command_result" {
                outcome = try commandResult(arguments: args)
            } else {
                outcome = try startCommand(arguments: args)
            }
        } catch let err as CommandToolError {
            outcome = CommandOutcome(payload: ["error": err.errorDescription ?? ""], isError: true)
        } catch {
            outcome = CommandOutcome(payload: ["error": error.localizedDescription], isError: true)
        }
        let result = Self.toolResult(outcome.payload, isError: outcome.isError)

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
            // Streamable HTTP 客户端会尝试 GET /mcp 打开 SSE 流，本服务不提供，按规范返回 405 而不是 403
            if req.path == "/mcp", req.method != "POST", req.header("authorization") == expectedAuth {
                return LocalHTTPResponse(statusCode: 405, headers: ["Allow": "POST"], body: Data())
            }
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
                // 记录 User-Agent，用来区分请求来自 stdio Bridge 还是 Gemini 直连 HTTP
                let agent = req.header("user-agent") ?? "-"
                PrivateStorage.logMCP(component: "server", message: "收到 MCP 请求 method=\(method) id=\(json["id"] ?? "nil") ua=\(agent)", stateDir: dirRef)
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
