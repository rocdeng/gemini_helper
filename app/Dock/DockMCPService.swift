import AppKit
import Foundation

/// Pure-Swift Streamable HTTP MCP server for external agent → Gemini.app (127.0.0.1:18767/mcp).
/// Strictly isolated from CommandMCPService (127.0.0.1:18766/mcp) and exposes ONLY dispatch / followup / status.
final class DockMCPService: @unchecked Sendable {
    static let defaultPort: UInt16 = 18767

    static let toolsSchema: [[String: Any]] = [
        [
            "name": "dispatch",
            "description": "向本机 Gemini.app 派发后台任务（零弹窗复用已预建的会话）。默认同步等待 result.md 写入 DONE 后返回结果；设 wait=false 可立即返回 task_id，避免长任务超时，之后用 wait_for_task 阻塞等待结果（不要只查一次 status 就结束）。任务书应原样转发用户的要求，不要改写、扩写、重新组织语言或添加用户未要求的约束；只写目标、范围和边界。处理已有审查结果时直接说'按审查结果修复'即可。",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "dir": ["type": "string", "description": "项目目录绝对路径（须在 Gemini 已关联文件夹下）"],
                    "brief": ["type": "string", "description": "完整、自包含的任务书 Markdown 文本"],
                    "timeout_min": ["type": "number", "description": "基础超时分钟数，默认 15，最大 240"],
                    "wait": ["type": "boolean", "description": "是否同步等待完成，默认 true；设为 false 时立即返回 task_id，用 status 轮询结果"],
                ],
                "required": ["dir", "brief"],
            ],
            "annotations": ["readOnlyHint": false, "destructiveHint": false],
        ],
        [
            "name": "followup",
            "description": "在已有任务的原 Gemini.app 会话中继续追问，沿用上下文并返回新写入的结果文件。追问内容同样只写目标、范围和边界，不要自行补充实现方案或升级问题等级。设 wait=false 可立即返回 task_id，之后用 wait_for_task 阻塞等待结果。",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "task_id": ["type": "string", "description": "上一次 dispatch 或 followup 返回的 task_id"],
                    "brief": ["type": "string", "description": "本次追问的说明文本"],
                    "timeout_min": ["type": "number", "description": "基础超时分钟数，默认 15，最大 240"],
                    "wait": ["type": "boolean", "description": "是否同步等待完成，默认 true；设为 false 时立即返回 task_id，用 status 轮询结果"],
                ],
                "required": ["task_id", "brief"],
            ],
            "annotations": ["readOnlyHint": false, "destructiveHint": false],
        ],
        [
            "name": "status",
            "description": "查询派活通道和任务的当前快照，立即返回，不会等待。任务完成时附带 result.md 内容。要等待任务完成请调用 wait_for_task。",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "task_id": ["type": "string", "description": "可选：查询指定 task_id 的状态与结果路径"],
                    "reconcile_pool": ["type": "boolean", "description": "可选：先与 Gemini 侧边栏对账，清理已被删除的会话（可能短暂展开侧边栏）"],
                ],
            ],
            "annotations": ["readOnlyHint": true, "destructiveHint": false],
        ],
        [
            "name": "wait_for_task",
            "description": "阻塞等待任务完成，最多等待 timeout_sec 秒。任务完成或失败时返回最终状态和 result.md 内容；超时仍未完成会返回 still_running=true，此时应再次调用本工具继续等待，不要结束任务让用户手动查询。",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "task_id": ["type": "string", "description": "dispatch 或 followup 返回的 task_id"],
                    "timeout_sec": ["type": "number", "description": "本次最多等待秒数，默认 120，最大 600"],
                ],
                "required": ["task_id"],
            ],
            "annotations": ["readOnlyHint": true, "destructiveHint": false],
        ],
    ]

    let port: UInt16
    let orchestrator: DockOrchestrator
    let logDir: URL
    private var server: LocalHTTPServer?

    var isRunning: Bool { server?.isRunning == true }
    var boundPort: UInt16 { server?.boundPort ?? port }

    init(
        orchestrator: DockOrchestrator,
        port: UInt16 = DockMCPService.defaultPort,
        logDir: URL = PrivateStorage.defaultStateDir
    ) {
        self.orchestrator = orchestrator
        self.port = port
        self.logDir = logDir
    }

    func start() throws {
        let http = LocalHTTPServer(
            port: port,
            label: "com.geminihelper.dock-mcp",
            maxBodyBytes: 4 * 1024 * 1024
        ) { [weak self] req in
            guard let self else { return .empty(statusCode: 500) }
            if req.method == "GET" && req.path == "/health" {
                return .json(["ok": true, "service": "gemini-helper-dock", "port": self.boundPort])
            }
            guard req.path == "/mcp" else {
                return .empty(statusCode: 404)
            }
            if req.method == "GET" {
                return LocalHTTPResponse(statusCode: 405, headers: ["Allow": "POST, DELETE"], body: Data())
            }
            if req.method == "DELETE" {
                return .empty(statusCode: 200)
            }
            guard req.method == "POST" else {
                return LocalHTTPResponse(statusCode: 405, headers: ["Allow": "POST, DELETE"], body: Data())
            }
            guard let json = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any] else {
                return .json(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "Invalid JSON"]])
            }
            if let method = json["method"] as? String {
                PrivateStorage.logMCP(component: "dock", message: "收到 MCP 请求 method=\(method) id=\(json["id"] ?? "notify")", stateDir: self.logDir)
            }
            guard let resp = self.handleJSONRPC(json) else {
                return .empty(statusCode: 202)
            }
            return .json(resp, statusCode: 200)
        }
        try http.start()
        server = http
        PrivateStorage.logMCP(
            component: "dock",
            message: "派活 MCP 服务已启动 url=http://127.0.0.1:\(http.boundPort)/mcp",
            stateDir: logDir
        )
    }

    func stop() {
        server?.stop()
        server = nil
        PrivateStorage.logMCP(component: "dock", message: "派活 MCP 服务已停止", stateDir: logDir)
    }

    func handleJSONRPC(_ req: [String: Any]) -> [String: Any]? {
        guard let reqID = req["id"], !(reqID is NSNull) else {
            return nil
        }
        let method = req["method"] as? String ?? ""
        if method == "initialize" {
            let requestedVersion = (req["params"] as? [String: Any])?["protocolVersion"] as? String ?? "2025-03-26"
            return [
                "jsonrpc": "2.0",
                "id": reqID,
                "result": [
                    "protocolVersion": requestedVersion,
                    "capabilities": ["tools": [:]],
                    "serverInfo": ["name": "gemini-app", "version": "1.0.0"],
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
            return rpcError(id: reqID, code: -32601, message: "未知方法: \(method)")
        }
        guard let params = req["params"] as? [String: Any] else {
            return rpcError(id: reqID, code: -32602, message: "params 必须是对象")
        }
        let name = params["name"] as? String ?? ""
        let args = (params["arguments"] as? [String: Any]) ?? [:]

        switch name {
        case "dispatch":
            return ["jsonrpc": "2.0", "id": reqID, "result": handleDispatch(args)]
        case "followup":
            return ["jsonrpc": "2.0", "id": reqID, "result": handleFollowup(args)]
        case "status":
            return ["jsonrpc": "2.0", "id": reqID, "result": handleStatus(args)]
        case "wait_for_task":
            return ["jsonrpc": "2.0", "id": reqID, "result": handleWaitForTask(args)]
        default:
            return rpcError(id: reqID, code: -32601, message: "未知工具: \(name)")
        }
    }

    private func handleDispatch(_ args: [String: Any]) -> [String: Any] {
        let dir = args["dir"] as? String ?? ""
        let brief = args["brief"] as? String ?? ""
        let timeoutMin = (args["timeout_min"] as? NSNumber)?.doubleValue ?? DockOrchestrator.defaultTimeoutMin
        let shouldWait = (args["wait"] as? NSNumber)?.boolValue ?? true

        if shouldWait {
            let outcome = orchestrator.dispatch(dir: dir, brief: brief, timeoutMin: timeoutMin, allowFolderMenu: false)
            return formatOutcome(outcome)
        }

        // 异步：先创建任务记录，立即返回 task_id；后台执行，客户端用 status 轮询。
        let prepared = orchestrator.prepareDispatchTask(dir: dir, brief: brief)
        guard prepared.ok, !prepared.taskID.isEmpty else {
            return toolResult(["ok": false, "error": prepared.message], isError: true)
        }
        let taskID = prepared.taskID
        DispatchQueue.global(qos: .userInitiated).async {
            _ = self.orchestrator.dispatch(dir: dir, brief: brief, timeoutMin: timeoutMin, allowFolderMenu: false, existingTaskID: taskID)
        }
        // 直接返回刚创建的任务记录。
        if let rec = orchestrator.task(byID: taskID) {
            return toolResult([
                "ok": true,
                "task_id": rec.taskID,
                "status": rec.status,
                "dir": rec.dir,
                "mount_dir": rec.mountDir,
                "conv_id": rec.convID,
                "result_path": rec.resultPath,
                "message": rec.message,
                "wait": false,
            ], isError: false)
        }
        return toolResult(["ok": true, "task_id": taskID, "status": "running", "wait": false], isError: false)
    }

    private func handleFollowup(_ args: [String: Any]) -> [String: Any] {
        let taskID = args["task_id"] as? String ?? ""
        let brief = args["brief"] as? String ?? ""
        let timeoutMin = (args["timeout_min"] as? NSNumber)?.doubleValue ?? DockOrchestrator.defaultTimeoutMin
        let shouldWait = (args["wait"] as? NSNumber)?.boolValue ?? true

        if shouldWait {
            let outcome = orchestrator.followup(taskID: taskID, brief: brief, timeoutMin: timeoutMin)
            return formatOutcome(outcome)
        }

        // 异步：先创建追问任务记录，立即返回新 task_id；后台执行，客户端用 status 轮询。
        guard let prev = orchestrator.task(byID: taskID) else {
            return toolResult(["ok": false, "error": "未找到历史任务 \(taskID)"], isError: true)
        }
        guard !prev.convID.isEmpty else {
            return toolResult(["ok": false, "error": "历史任务 \(taskID) 未记录 conv_id，无法同会话追问"], isError: true)
        }
        let trimmedBrief = brief.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBrief.isEmpty, trimmedBrief.utf8.count <= DockOrchestrator.maxBriefBytes else {
            return toolResult(["ok": false, "error": "追问内容为空或超过 1MB"], isError: true)
        }

        let newTaskID = DockOrchestrator.generateTaskID()
        let taskDir = URL(fileURLWithPath: prev.dir, isDirectory: true)
            .appendingPathComponent(".gemini-task", isDirectory: true)
            .appendingPathComponent(newTaskID, isDirectory: true)
        let briefURL = taskDir.appendingPathComponent("brief.md")
        let resultURL = taskDir.appendingPathComponent("result.md")

        do {
            try FileManager.default.createDirectory(at: taskDir, withIntermediateDirectories: true)
            try trimmedBrief.write(to: briefURL, atomically: true, encoding: .utf8)
        } catch {
            return toolResult(["ok": false, "error": "写入追问任务书失败：\(error.localizedDescription)"], isError: true)
        }

        let record = DockTaskRecord(
            taskID: newTaskID,
            dir: prev.dir,
            mountDir: prev.mountDir,
            convID: prev.convID,
            status: "running",
            exitCode: nil,
            message: "正在向原会话追问…",
            dispatchMode: "followup",
            briefPath: briefURL.path,
            resultPath: resultURL.path,
            startedAt: Date().timeIntervalSince1970,
            updatedAt: Date().timeIntervalSince1970,
            finishedAt: nil,
            continueCount: 0,
            autoContinueTotal: 0,
            isFollowup: true,
            resultPreview: nil
        )
        orchestrator.upsertTaskForAsync(record)

        DispatchQueue.global(qos: .userInitiated).async {
            _ = self.orchestrator.followup(taskID: taskID, brief: brief, timeoutMin: timeoutMin, existingTaskID: newTaskID)
        }

        return toolResult([
            "ok": true,
            "task_id": newTaskID,
            "status": "running",
            "dir": prev.dir,
            "mount_dir": prev.mountDir,
            "conv_id": prev.convID,
            "result_path": resultURL.path,
            "message": "正在向原会话追问…",
            "wait": false,
        ], isError: false)
    }

    private func handleStatus(_ args: [String: Any]) -> [String: Any] {
        if (args["reconcile_pool"] as? NSNumber)?.boolValue == true {
            _ = orchestrator.reconcilePoolWithSidebar(openSidebar: true)
        }
        if let tid = args["task_id"] as? String, !tid.isEmpty {
            guard let rec = orchestrator.task(byID: tid) else {
                return toolResult(["ok": false, "error": "未找到任务 \(tid)"], isError: true)
            }
            var payload: [String: Any] = [
                "ok": true,
                "task_id": rec.taskID,
                "status": rec.status,
                "dir": rec.dir,
                "mount_dir": rec.mountDir,
                "conv_id": rec.convID,
                "result_path": rec.resultPath,
                "message": rec.message,
                "exit_code": rec.exitCode as Any,
            ]
            // 查询时也触发一次网络访问检查（处理可能未在"需要注意"状态的提示）
            if rec.status == "running", !rec.convID.isEmpty {
                _ = orchestrator.driver.convStatus(convID: rec.convID, allowToolConfirmation: true)
            }

            // 任务完成时附带结果内容，便于轮询的客户端直接获取，无需再读文件。
            if rec.status == "done", let data = try? Data(contentsOf: URL(fileURLWithPath: rec.resultPath)),
               let content = String(data: data, encoding: .utf8), !content.isEmpty {
                payload["result"] = content
            } else if let preview = rec.resultPreview, !preview.isEmpty {
                payload["result"] = preview
            }
            return toolResult(payload, isError: false)
        }

        let check = orchestrator.driver.check()
        let poolCounts = orchestrator.allPoolSlotCounts()
        let recent = orchestrator.listTasks().prefix(10).map { rec -> [String: Any] in
            [
                "task_id": rec.taskID,
                "status": rec.status,
                "dir": rec.dir,
                "conv_id": rec.convID,
                "message": rec.message,
                "result_path": rec.resultPath,
            ]
        }
        let payload: [String: Any] = [
            "ok": check.ok,
            "accessibility_trusted": check.trusted,
            "gemini_installed": check.geminiInstalled,
            "gemini_running": check.geminiRunning,
            "connected_folders": check.connectedFolders,
            "pool_slots": poolCounts,
            "recent_tasks": recent,
            "mcp_url": "http://127.0.0.1:\(boundPort)/mcp",
        ]
        return toolResult(payload, isError: false)
    }

    private func handleWaitForTask(_ args: [String: Any]) -> [String: Any] {
        let tid = (args["task_id"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tid.isEmpty else {
            return toolResult(["ok": false, "error": "缺少 task_id"], isError: true)
        }
        let requested = (args["timeout_sec"] as? NSNumber)?.doubleValue ?? 120
        let timeout = max(1.0, min(requested, 600.0))
        let deadline = Date().addingTimeInterval(timeout)

        while true {
            guard let rec = orchestrator.task(byID: tid) else {
                return toolResult(["ok": false, "error": "未找到任务 \(tid)"], isError: true)
            }

            var payload: [String: Any] = [
                "ok": rec.status == "done",
                "task_id": rec.taskID,
                "status": rec.status,
                "dir": rec.dir,
                "mount_dir": rec.mountDir,
                "conv_id": rec.convID,
                "result_path": rec.resultPath,
                "message": rec.message,
                "exit_code": rec.exitCode as Any,
            ]

            switch rec.status {
            case "done":
                if let data = try? Data(contentsOf: URL(fileURLWithPath: rec.resultPath)),
                   let content = String(data: data, encoding: .utf8), !content.isEmpty {
                    payload["result"] = content
                } else if let preview = rec.resultPreview {
                    payload["result"] = preview
                }
                return toolResult(payload, isError: false)
            case "error", "timeout", "stopped":
                if let preview = rec.resultPreview, !preview.isEmpty {
                    payload["result"] = preview
                }
                return toolResult(payload, isError: true)
            default:
                break
            }

            if Date() >= deadline {
                payload["ok"] = true
                payload["still_running"] = true
                payload["waited_sec"] = timeout
                payload["message"] = "任务仍在执行。请再次调用 wait_for_task 继续等待，不要结束任务让用户手动查询。"
                return toolResult(payload, isError: false)
            }
            Thread.sleep(forTimeInterval: 1.0)
        }
    }

    private func formatOutcome(_ outcome: DockDispatchOutcome) -> [String: Any] {
        let payload: [String: Any] = [
            "ok": outcome.ok,
            "code": outcome.code,
            "task_id": outcome.taskID,
            "conv_id": outcome.convID,
            "dir": outcome.dir,
            "mount_dir": outcome.mountDir,
            "result_path": outcome.resultPath,
            "elapsed_sec": (outcome.elapsedSec * 10.0).rounded() / 10.0,
            "message": outcome.message,
            "result": outcome.resultContent,
        ]
        return toolResult(payload, isError: !outcome.ok)
    }

    private func rpcError(id: Any, code: Int, message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
    }

    private func toolResult(_ payload: [String: Any], isError: Bool) -> [String: Any] {
        [
            "isError": isError,
            "content": [
                ["type": "text", "text": PrivateStorage.jsonString(from: payload)]
            ],
        ]
    }
}
