import Foundation

/// 测试中跨线程传递 job_id 的小工具。
final class TestBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?

    func set(_ newValue: String?) {
        lock.lock()
        defer { lock.unlock() }
        value = newValue
    }

    func get() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

@main
struct TestRunner {
    nonisolated(unsafe) static var passedTests = 0
    nonisolated(unsafe) static var failedTests = 0

    static func expect(_ condition: Bool, _ message: String, file: String = #file, line: Int = #line) {
        if condition {
            passedTests += 1
        } else {
            failedTests += 1
            fputs("FAIL [\(URL(fileURLWithPath: file).lastPathComponent):\(line)] \(message)\n", stderr)
        }
    }

    static func runTest(_ name: String, _ body: () throws -> Void) {
        let beforeFail = failedTests
        do {
            try body()
        } catch {
            failedTests += 1
            fputs("FAIL [\(name)] threw error: \(error)\n", stderr)
        }
        if failedTests == beforeFail {
            print("PASS \(name)")
        }
    }

    static func toolPayload(_ resp: [String: Any]?) -> [String: Any] {
        let result = resp?["result"] as? [String: Any]
        let text = ((result?["content"] as? [[String: Any]])?.first?["text"] as? String) ?? "{}"
        return (try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]) ?? [:]
    }

    static func httpPostJSON(url: URL, body: [String: Any], headers: [String: String] = [:]) throws -> (Int, Data) {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        let session = URLSession(configuration: config)
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let sem = DispatchSemaphore(value: 0)
        var outStatus = 0
        var outData = Data()
        var outErr: Error?
        session.dataTask(with: req) { data, resp, err in
            outStatus = (resp as? HTTPURLResponse)?.statusCode ?? 0
            outData = data ?? Data()
            outErr = err
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 10)
        session.invalidateAndCancel()
        if let err = outErr { throw err }
        return (outStatus, outData)
    }

    static func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func main() {
        runTest("PrivateStorage permissions & token reuse") {
            let tmp = try makeTempDir("gh-storage")
            defer { try? FileManager.default.removeItem(at: tmp) }

            let sub = tmp.appendingPathComponent("priv", isDirectory: true)
            _ = try PrivateStorage.ensurePrivateDir(sub)
            let dirAttrs = try FileManager.default.attributesOfItem(atPath: sub.path)
            let dirMode = (dirAttrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
            expect(dirMode == 0o700, "private dir should be 0700, got \(String(dirMode, radix: 8))")

            let file = sub.appendingPathComponent("secret.txt")
            try PrivateStorage.writePrivateText("hello-swift", to: file)
            let fileAttrs = try FileManager.default.attributesOfItem(atPath: file.path)
            let fileMode = (fileAttrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
            expect(fileMode == 0o600, "private file should be 0600, got \(String(fileMode, radix: 8))")
            expect((try String(contentsOf: file, encoding: .utf8)) == "hello-swift", "content matches")

            let t1 = PrivateStorage.loadOrCreateToken(in: sub)
            let t2 = PrivateStorage.loadOrCreateToken(in: sub)
            expect(t1.count >= 32, "token length >= 32")
            expect(t1 == t2, "token persisted and reused")
        }

        runTest("CommandRunner multi-root, high-risk guard & real execution") {
            let tmp = try makeTempDir("gh-cmd")
            defer { try? FileManager.default.removeItem(at: tmp) }
            let rootA = tmp.appendingPathComponent("projectA", isDirectory: true)
            let outside = tmp.appendingPathComponent("outside", isDirectory: true)
            let stateDir = tmp.appendingPathComponent("state", isDirectory: true)
            try FileManager.default.createDirectory(at: rootA, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)

            let runner = try CommandRunner(roots: [rootA.path], stateDir: stateDir, approvalTimeout: 5)

            let okCwd = try runner.resolveCwd(rootA.path)
            expect(okCwd.path == rootA.resolvingSymlinksInPath().path, "inside root allowed")

            var rejectedOutside = false
            do {
                _ = try runner.resolveCwd(outside.path)
            } catch {
                rejectedOutside = true
            }
            expect(rejectedOutside, "outside root must be rejected")

            runner.saveCommandPermission(cwd: okCwd.path, executable: "/bin/rm")
            expect(!runner.isCommandAllowed(cwd: okCwd.path, executable: "/bin/rm"), "rm must never be always_allow")

            runner.onPendingChanged = { pending in
                guard let pending else { return }
                DispatchQueue.global().async {
                    _ = runner.submitDecision(jobID: pending.job_id, action: "allow_once")
                }
            }
            var args: [String: Any] = [
                "command": "/bin/echo",
                "args": ["pure-swift-ok"],
                "cwd": rootA.path,
            ]
            let res = try runner.run(arguments: &args)
            expect((res["exit_code"] as? Int32) == 0, "echo exit code 0")
            expect((res["stdout"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) == "pure-swift-ok", "echo stdout matches")
            expect((res["approval"] as? String) == "auto", "non-destructive echo is executed automatically")
        }

        runTest("CommandMCPService JSON-RPC tool isolation & HTTP Bearer auth") {
            let tmp = try makeTempDir("gh-cmd-http")
            defer { try? FileManager.default.removeItem(at: tmp) }
            let rootDir = tmp.appendingPathComponent("repo", isDirectory: true)
            let stateDir = tmp.appendingPathComponent("state", isDirectory: true)
            try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)

            let svc = try CommandMCPService(roots: [rootDir.path], port: 0, stateDir: stateDir)

            // Direct JSON-RPC isolation verification (works in offline sandbox too)
            let listResp = svc.runner.handleJSONRPC(["jsonrpc": "2.0", "id": 1, "method": "tools/list"])
            let tools = ((listResp?["result"] as? [String: Any])?["tools"] as? [[String: Any]]) ?? []
            let names = tools.compactMap { $0["name"] as? String }
            expect(names == ["host_run_command", "host_command_result"], "command channel must expose ONLY host_run_command and host_command_result, got \(names)")

            let unknownResp = svc.runner.handleJSONRPC([
                "jsonrpc": "2.0", "id": 2, "method": "tools/call",
                "params": ["name": "dispatch", "arguments": ["dir": rootDir.path, "brief": "hi"]],
            ])
            expect(unknownResp?["error"] != nil, "dispatch must be rejected on command channel")

            // Optional live loopback HTTP test when environment allows local socket bind
            do {
                try svc.start()
                defer { svc.stop() }
                let url = URL(string: "http://127.0.0.1:\(svc.boundPort)/mcp")!
                let (statusNoAuth, _) = try httpPostJSON(url: url, body: ["jsonrpc": "2.0", "id": 1, "method": "tools/list"])
                expect(statusNoAuth == 403, "missing bearer token must return 403, got \(statusNoAuth)")
                let (statusAuth, _) = try httpPostJSON(
                    url: url,
                    body: ["jsonrpc": "2.0", "id": 2, "method": "tools/list"],
                    headers: ["Authorization": "Bearer \(svc.token)"]
                )
                expect(statusAuth == 200, "valid bearer token must return 200, got \(statusAuth)")
            } catch let err as NSError where err.domain == NSPOSIXErrorDomain && err.code == Int(EPERM) {
                print("NOTE skipping live socket bind in sandbox (EPERM)")
            }
        }

        runTest("GeminiAXDriver protobuf, mount matching & UI matchers") {
            expect(GeminiAXDriver.isHelperMentionCandidate(desc: "gemini_helper, gemini_helper, 关联的应用"), "connector mention candidate matches")
            expect(GeminiAXDriver.isHelperMentionCandidate(desc: "Gemini_Helper, x, Connected apps"), "connector mention match is case-insensitive")
            expect(!GeminiAXDriver.isHelperMentionCandidate(desc: "gemini_helper_old, x, 关联的应用"), "different connector name is not matched")
            expect(!GeminiAXDriver.isHelperMentionCandidate(desc: "[GH] gemini_helper"), "sidebar conversation title is not a mention candidate")
            let aliasBytes = Array("user_12345".utf8)
            let pb = Data([0x22, UInt8(aliasBytes.count)] + aliasBytes)
            expect(GeminiAXDriver.parseActiveUserAlias(from: pb) == "user_12345", "protobuf field 4 parsed")
            expect(GeminiAXDriver.parseActiveUserAlias(from: Data([0x22, 0x05, 0x41])) == nil, "truncated protobuf rejected")

            expect(!GeminiAXDriver.isAllowedMountRoot("/"), "root / rejected")
            expect(!GeminiAXDriver.isAllowedMountRoot("/Users"), "/Users rejected")
            expect(GeminiAXDriver.isAllowedMountRoot("/Users/example/Projects"), "normal dir allowed")

            let best = GeminiAXDriver.findBestConnectedRoot(
                targetCanonical: "/Users/example/Projects/myproj/sub",
                roots: ["/Users/example/Projects", "/Users/example/Projects/myproj"]
            )
            expect(best == "/Users/example/Projects/myproj", "longest prefix root wins")

            let both = ["/Users/example/Projects/DemoProject", "/Users/example/Projects/DemoProject/app"]
            let target = "/Users/example/Projects/DemoProject/app"
            expect(
                GeminiAXDriver.findBestMountRoot(
                    targetCanonical: target, roots: both, idleSlotMounts: ["/Users/example/Projects/DemoProject"]
                ) == "/Users/example/Projects/DemoProject",
                "mount with idle slots wins over longer prefix"
            )
            expect(
                GeminiAXDriver.findBestMountRoot(
                    targetCanonical: target, roots: both, idleSlotMounts: []
                ) == "/Users/example/Projects/DemoProject/app",
                "falls back to longest prefix when no mount has slots"
            )
            expect(
                GeminiAXDriver.findBestMountRoot(
                    targetCanonical: target, roots: both, idleSlotMounts: ["/Users/example/Other"]
                ) == "/Users/example/Projects/DemoProject/app",
                "idle slots on an unrelated mount are ignored"
            )

            let steps = GeminiAXDriver.computeDesktopRestoreSteps(geminiPrevState: "minimized", hasPrevNonGeminiApp: true, hasPrevFocus: true)
            expect(steps == ["minimize_gemini", "reactivate_prev_app", "restore_prev_focus"], "restore steps match")

            expect(GeminiAXDriver.toolConfirmationName("要运行“run_command”吗？") == "run_command", "Chinese tool confirm matched")
            expect(GeminiAXDriver.toolConfirmationName("Do you want to run \"git_status\"?") == "git_status", "English tool confirm matched")
            expect(GeminiAXDriver.toolConfirmationName("要允许 Gemini 共享信息来完成任务吗？") == GeminiAXDriver.shareInfoToolMarker, "Chinese share-info confirm matched")
            expect(GeminiAXDriver.toolConfirmationName("Let Gemini share info to complete your task?") == GeminiAXDriver.shareInfoToolMarker, "English share-info confirm matched")
            expect(GeminiAXDriver.extractShareInfoToolName(from: ["• 工具：Host run command", "• Args: []"]) == "Host run command", "share-info tool name extracted")
            expect(GeminiAXDriver.extractShareInfoToolName(from: ["• Tool: Host run command"]) == "Host run command", "English share-info tool name extracted")
            expect(GeminiAXDriver.extractShareInfoToolName(from: ["• Command: gh", "• Cwd: /tmp"]) == nil, "missing tool name returns nil")
            expect(GeminiAXDriver.isAllowConfirmationButton(id: "tab_stop_允许", title: "", desc: ""), "allow button id matched")
            expect(GeminiAXDriver.isAllowConfirmationButton(id: "", title: "Allow, always", desc: ""), "allow button title matched")
            expect(GeminiAXDriver.isAllowConfirmationButton(id: "", title: "允许 ⌘↩", desc: ""), "allow button with shortcut matched")
            expect(!GeminiAXDriver.isAllowConfirmationButton(id: "", title: "不允许 Esc", desc: ""), "deny button rejected")
            expect(GeminiAXDriver.isRenameMenuItem(title: "重命名", desc: ""), "Chinese rename menu matched")
            expect(GeminiAXDriver.isRenameMenuItem(title: "Rename", desc: ""), "English rename menu matched")
            expect(GeminiAXDriver.isRenameConfirmButton(id: "tab_stop_确认", title: "", desc: "", enabled: true), "confirm button id matched")
            expect(GeminiAXDriver.isRenameConfirmButton(id: "", title: "保存", desc: "", enabled: true), "confirm button title matched")
            expect(!GeminiAXDriver.isRenameConfirmButton(id: "", title: "保存", desc: "", enabled: false), "disabled confirm rejected")

            expect(GeminiAXDriver.isNetworkAccessPrompt("我需要运行一个需要网络访问权限的命令。这可能包括访问互联网以下载或共享数据。"), "network access prompt matched")
            expect(GeminiAXDriver.isNetworkAllowButton(title: "允许", desc: ""), "network allow button matched")
            expect(GeminiAXDriver.isNetworkAllowButton(title: "", desc: "Allow"), "English allow button matched")
            expect(!GeminiAXDriver.isNetworkAllowButton(title: "拒绝", desc: ""), "reject button not matched")
            expect(GeminiAXDriver.isRemoteNetworkAccessPrompt("Let Gemini run this task on a remote computer with network access?"), "remote network prompt matched")
            expect(GeminiAXDriver.isRemoteNetworkAccessPrompt("要让 Gemini 在可联网的远程计算机上运行此任务吗？"), "Chinese remote network prompt matched")
            expect(!GeminiAXDriver.isRemoteNetworkAccessPrompt("正常的聊天消息"), "normal message is not remote network prompt")
            expect(GeminiAXDriver.isAllowInChatButton(title: "在此对话中允许", desc: ""), "allow-in-chat Chinese button matched")
            expect(GeminiAXDriver.isAllowInChatButton(title: "", desc: "Allow in this chat"), "allow-in-chat English button matched")
            expect(!GeminiAXDriver.isAllowInChatButton(title: "允许一次", desc: ""), "allow-once button must not match allow-in-chat")
            expect(!GeminiAXDriver.isAllowInChatButton(title: "不允许", desc: ""), "deny button must not match allow-in-chat")
            expect(GeminiAXDriver.isMatchingConversationContextMenu(menuId: "sidebar.conversation.c1", hasRenameItem: true, frameWidth: 100, targetConvId: "sidebar.conversation.c1", inTargetCell: true), "target cell menu matched")
            expect(!GeminiAXDriver.isMatchingConversationContextMenu(menuId: "sidebar.conversation.c2", hasRenameItem: true, frameWidth: 100, targetConvId: "sidebar.conversation.c1", inTargetCell: true), "other cell menu rejected")
        }

        runTest("DockOrchestrator DONE marker, truncation & pool pruning") {
            expect(DockOrchestrator.resultHasDoneMarker("报告完成\nDONE\n\n"), "DONE on last non-empty line")
            expect(!DockOrchestrator.resultHasDoneMarker("报告完成\nDONE.\n"), "DONE with punctuation rejected")
            expect(!DockOrchestrator.resultHasDoneMarker("进行中..."), "missing DONE rejected")

            let longText = String(repeating: "a", count: 200)
            let trimmed = DockOrchestrator.trimResultContent(longText, maxChars: 50)
            expect(trimmed.contains("前文已截断") && trimmed.hasSuffix(String(repeating: "a", count: 50)), "result tail trimmed")

            let slots = [
                ConvPoolSlot(convID: "busy1", state: "busy", taskID: "t1", reservedUntil: 9999, lastUsedAt: 1, createdAt: 1),
                ConvPoolSlot(convID: "idle1", state: "idle", taskID: nil, reservedUntil: 0, lastUsedAt: 10, createdAt: 1),
                ConvPoolSlot(convID: "idle2", state: "idle", taskID: nil, reservedUntil: 0, lastUsedAt: 30, createdAt: 1),
                ConvPoolSlot(convID: "idle3", state: "idle", taskID: nil, reservedUntil: 0, lastUsedAt: 20, createdAt: 1),
                ConvPoolSlot(convID: "idle4", state: "idle", taskID: nil, reservedUntil: 0, lastUsedAt: 40, createdAt: 1),
            ]
            let pruned = DockOrchestrator.pruneIdleSlots(slots, maxIdle: 3)
            let ids = pruned.map(\.convID)
            expect(ids == ["busy1", "idle4", "idle2", "idle3"], "keeps busy + 3 newest idle, got \(ids)")

            var store = ConvPoolStore()
            store.mounts["/proj"] = [
                ConvPoolSlot(convID: "c1", state: "idle", taskID: nil, reservedUntil: 0, lastUsedAt: 1, createdAt: 1),
                ConvPoolSlot(convID: "c2", state: "idle", taskID: nil, reservedUntil: 0, lastUsedAt: 2, createdAt: 2),
            ]
            let reconciled = DockOrchestrator.pruneMissingSlots(store, existingConvIDs: ["c2"])
            expect(reconciled.removed == 1, "removes deleted conversation from pool")
            expect(reconciled.store.mounts["/proj"]?.map(\.convID) == ["c2"], "keeps existing conversation")

            let allGone = DockOrchestrator.pruneMissingSlots(store, existingConvIDs: [])
            expect(allGone.removed == 2, "removes all slots when none exist")
            expect(allGone.store.mounts["/proj"] == nil, "drops empty mount entry")

            expect(DockOrchestrator.nextSessionTitle(mountDir: "/x/DemoProject", existingTitles: []) == "[GH] DemoProject", "first title")
            expect(DockOrchestrator.nextSessionTitle(mountDir: "/x/DemoProject", existingTitles: ["[GH] DemoProject"]) == "[GH] DemoProject #2", "second title")
            expect(DockOrchestrator.nextSessionTitle(mountDir: "/x/DemoProject", existingTitles: ["[GH] DemoProject", "[GH] DemoProject #2"]) == "[GH] DemoProject #3", "third title")
            expect(DockOrchestrator.nextSessionTitle(mountDir: "/x/DemoProject", existingTitles: ["[GH] DemoProject", "[GH] DemoProject #3"]) == "[GH] DemoProject #2", "fills gap")
        }

        runTest("DockMCPService JSON-RPC tool isolation (dispatch / followup / status ONLY)") {
            let tmp = try makeTempDir("gh-dock-http")
            defer { try? FileManager.default.removeItem(at: tmp) }
            let orch = DockOrchestrator(stateDir: tmp.appendingPathComponent("dock"), logDir: tmp)
            let svc = DockMCPService(orchestrator: orch, port: 0, logDir: tmp)

            let listResp = svc.handleJSONRPC(["jsonrpc": "2.0", "id": 1, "method": "tools/list"])
            let tools = ((listResp?["result"] as? [String: Any])?["tools"] as? [[String: Any]]) ?? []
            let names = tools.compactMap { $0["name"] as? String }
            expect(names == ["dispatch", "dispatch_new", "followup", "status", "wait_for_task"], "dock channel must expose dispatch/dispatch_new/followup/status/wait_for_task, got \(names)")

            let rejectResp = svc.handleJSONRPC([
                "jsonrpc": "2.0", "id": 2, "method": "tools/call",
                "params": ["name": "host_run_command", "arguments": ["command": "pwd", "cwd": tmp.path]],
            ])
            expect(rejectResp?["error"] != nil, "host_run_command must be rejected on dock channel")

            do {
                try svc.start()
                defer { svc.stop() }
                let url = URL(string: "http://127.0.0.1:\(svc.boundPort)/mcp")!
                let (status, _) = try httpPostJSON(url: url, body: ["jsonrpc": "2.0", "id": 1, "method": "tools/list"])
                expect(status == 200, "dock tools/list over HTTP returns 200")
            } catch let err as NSError where err.domain == NSPOSIXErrorDomain && err.code == Int(EPERM) {
                print("NOTE skipping live socket bind in sandbox (EPERM)")
            }
        }

        runTest("DockMCPService wait_for_task blocks for done and reports still running") {
            let tmp = try makeTempDir("gh-dock-wait")
            defer { try? FileManager.default.removeItem(at: tmp) }
            let orch = DockOrchestrator(stateDir: tmp.appendingPathComponent("dock"), logDir: tmp)
            let svc = DockMCPService(orchestrator: orch, port: 0, logDir: tmp)

            let doneDir = tmp.appendingPathComponent("done-task", isDirectory: true)
            try FileManager.default.createDirectory(at: doneDir, withIntermediateDirectories: true)
            let doneResult = doneDir.appendingPathComponent("result.md")
            try "完成报告\nDONE\n".write(to: doneResult, atomically: true, encoding: .utf8)
            let now = Date().timeIntervalSince1970
            orch.upsertTaskForAsync(DockTaskRecord(
                taskID: "done-task", dir: tmp.path, mountDir: tmp.path, convID: "c1",
                status: "done", exitCode: 0, message: "任务已完成", dispatchMode: "",
                briefPath: tmp.appendingPathComponent("brief.md").path,
                resultPath: doneResult.path,
                startedAt: now, updatedAt: now, finishedAt: now,
                continueCount: 0, autoContinueTotal: 0, isFollowup: false, resultPreview: nil
            ))

            let doneResp = svc.handleJSONRPC([
                "jsonrpc": "2.0", "id": 1, "method": "tools/call",
                "params": ["name": "wait_for_task", "arguments": ["task_id": "done-task"]],
            ])
            let doneText = ((doneResp?["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first?["text"] as? String ?? ""
            expect(doneText.contains("完成报告"), "wait_for_task returns result content")
            expect(doneText.contains("\"status\":\"done\"") || doneText.contains("\"status\": \"done\""), "done status included")

            orch.upsertTaskForAsync(DockTaskRecord(
                taskID: "run-task", dir: tmp.path, mountDir: tmp.path, convID: "c2",
                status: "running", exitCode: nil, message: "执行中", dispatchMode: "",
                briefPath: tmp.appendingPathComponent("brief.md").path,
                resultPath: tmp.appendingPathComponent("missing-result.md").path,
                startedAt: now, updatedAt: now, finishedAt: nil,
                continueCount: 0, autoContinueTotal: 0, isFollowup: false, resultPreview: nil
            ))
            let started = Date()
            let runResp = svc.handleJSONRPC([
                "jsonrpc": "2.0", "id": 2, "method": "tools/call",
                "params": ["name": "wait_for_task", "arguments": ["task_id": "run-task", "timeout_sec": 1]],
            ])
            let elapsed = Date().timeIntervalSince(started)
            let runText = ((runResp?["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first?["text"] as? String ?? ""
            expect(runText.contains("\"still_running\":true") || runText.contains("\"still_running\": true"), "running task reports still_running")
            expect(elapsed >= 0.9 && elapsed < 4, "wait_for_task respects timeout, elapsed=\(elapsed)")
        }

        runTest("Security & lifecycle regression checks") {
            // 1. Loopback Host validation
            expect(LocalHTTPServer.isAllowedLoopbackHost("127.0.0.1:18766"), "127.0.0.1 with port allowed")
            expect(LocalHTTPServer.isAllowedLoopbackHost("localhost:18767"), "localhost with port allowed")
            expect(LocalHTTPServer.isAllowedLoopbackHost("[::1]:18767"), "IPv6 loopback allowed")
            expect(!LocalHTTPServer.isAllowedLoopbackHost("192.168.1.10:18767"), "LAN IP rejected")
            expect(!LocalHTTPServer.isAllowedLoopbackHost("not-localhost:18767"), "non-loopback host rejected")
            expect(!LocalHTTPServer.isAllowedLoopbackHost(""), "empty host rejected")

            // 2. Interpreter commands blocked from always_allow
            let tmp = try makeTempDir("gh-sec-reg")
            defer { try? FileManager.default.removeItem(at: tmp) }
            let rootDir = tmp.appendingPathComponent("proj", isDirectory: true)
            let stateDir = tmp.appendingPathComponent("state", isDirectory: true)
            try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
            let runner = try CommandRunner(roots: [rootDir.path], stateDir: stateDir, approvalTimeout: 5)
            let okCwd = try runner.resolveCwd(rootDir.path)

            runner.saveCommandPermission(cwd: okCwd.path, executable: "/bin/sh")
            expect(!runner.isCommandAllowed(cwd: okCwd.path, executable: "/bin/sh"), "sh must never be always_allow")
            runner.saveCommandPermission(cwd: okCwd.path, executable: "/usr/bin/python3")
            expect(!runner.isCommandAllowed(cwd: okCwd.path, executable: "/usr/bin/python3"), "python3 must never be always_allow")

            let pyReq = PendingCommandRequest(job_id: "j1", command: "python3", args: ["-c", "print(1)"], cwd: okCwd.path, executable: "/usr/bin/python3", can_always_allow: true)
            expect(!pyReq.canAlwaysAllow, "python3 canAlwaysAllow must be false")
            expect(!pyReq.isHighRisk, "python3 isHighRisk should stay false")

            // 3. initialize protocolVersion negotiation
            let initCustom = runner.handleJSONRPC([
                "jsonrpc": "2.0", "id": 10, "method": "initialize",
                "params": ["protocolVersion": "2025-03-26"],
            ])
            expect((initCustom?["result"] as? [String: Any])?["protocolVersion"] as? String == "2025-03-26", "initialize echoes client protocolVersion")
            let initDefault = runner.handleJSONRPC([
                "jsonrpc": "2.0", "id": 11, "method": "initialize",
            ])
            expect((initDefault?["result"] as? [String: Any])?["protocolVersion"] as? String == "2024-11-05", "initialize falls back to 2024-11-05")

            // 4. hasOtherRunningTasks excludes current task
            let orch = DockOrchestrator(stateDir: tmp.appendingPathComponent("dock"), logDir: tmp)
            let now = Date().timeIntervalSince1970
            orch.upsertTaskForAsync(DockTaskRecord(
                taskID: "self-task", dir: rootDir.path, mountDir: rootDir.path, convID: "c-self",
                status: "running", exitCode: nil, message: "running", dispatchMode: "",
                briefPath: tmp.appendingPathComponent("b1.md").path,
                resultPath: tmp.appendingPathComponent("r1.md").path,
                startedAt: now, updatedAt: now, finishedAt: nil,
                continueCount: 0, autoContinueTotal: 0, isFollowup: false, resultPreview: nil
            ))
            expect(!orch.hasOtherRunningTasks(excludingTaskID: "self-task"), "single running task should not count as another running task")
            expect(orch.hasOtherRunningTasks(excludingTaskID: "other-task"), "another running task should be detected")

            // 5. Condition wakeup on task update
            let genBefore = orch.currentTaskChangeGeneration()
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) {
                orch.upsertTaskForAsync(DockTaskRecord(
                    taskID: "self-task", dir: rootDir.path, mountDir: rootDir.path, convID: "c-self",
                    status: "done", exitCode: 0, message: "done", dispatchMode: "",
                    briefPath: tmp.appendingPathComponent("b1.md").path,
                    resultPath: tmp.appendingPathComponent("r1.md").path,
                    startedAt: now, updatedAt: now + 1, finishedAt: now + 1,
                    continueCount: 0, autoContinueTotal: 0, isFollowup: false, resultPreview: nil
                ))
            }
            let waitStart = Date()
            let genAfter = orch.waitForTaskChange(since: genBefore, until: Date().addingTimeInterval(2.0))
            let waitElapsed = Date().timeIntervalSince(waitStart)
            expect(genAfter > genBefore, "task change generation incremented")
            expect(waitElapsed < 1.0, "waitForTaskChange woke up promptly on broadcast, elapsed=\(waitElapsed)")
        }

        runTest("CommandRunner read-only whitelist and async job polling") {
            expect(CommandRunner.isDestructive(executablePath: "/bin/rm", args: ["-rf", "x"]), "rm is destructive")
            expect(CommandRunner.isDestructive(executablePath: "/bin/bash", args: ["-c", "rm -f /tmp/x"]), "rm inside bash -c is destructive")
            expect(CommandRunner.isDestructive(executablePath: "/usr/bin/python3", args: ["-c", "import shutil; shutil.rmtree('x')"]), "rmtree inside python -c is destructive")
            expect(CommandRunner.isDestructive(executablePath: "/usr/bin/find", args: [".", "-name", "*.tmp", "-delete"]), "find -delete is destructive")
            expect(CommandRunner.isDestructive(executablePath: "/bin/dd", args: ["if=/dev/zero", "of=x"]), "dd is destructive")
            expect(CommandRunner.isDestructive(executablePath: "/usr/bin/sudo", args: ["ls"]), "sudo is destructive")
            expect(!CommandRunner.isDestructive(executablePath: "/usr/bin/git", args: ["reset", "--hard"]), "git reset --hard is auto")
            expect(!CommandRunner.isDestructive(executablePath: "/usr/bin/git", args: ["clean", "-fd"]), "git clean is auto")
            expect(!CommandRunner.isDestructive(executablePath: "/usr/bin/git", args: ["push", "--force", "origin", "main"]), "git push --force is auto")
            expect(!CommandRunner.isDestructive(executablePath: "/usr/bin/git", args: ["stash", "drop"]), "git stash drop is auto")
            expect(!CommandRunner.isDestructive(executablePath: "/opt/homebrew/bin/gh", args: ["api", "-X", "DELETE", "repos/a/b"]), "gh api DELETE is auto")
            expect(!CommandRunner.isDestructive(executablePath: "/opt/homebrew/bin/gh", args: ["workflow", "run", "release.yml", "-f", "dry_run=false"]), "workflow run is auto")
            expect(!CommandRunner.isDestructive(executablePath: "/usr/bin/git", args: ["status"]), "git status is auto")
            expect(!CommandRunner.isDestructive(executablePath: "/usr/bin/python3", args: ["-c", "print(1)"]), "python -c print is auto")
            expect(!CommandRunner.isDestructive(executablePath: "/opt/homebrew/bin/deno", args: ["run", "--allow-all", "/tmp/x.mjs"]), "deno run is auto (not destructive)")
            expect(!CommandRunner.isDestructive(executablePath: "/bin/pwd", args: []), "pwd is auto")

            let tmp = try makeTempDir("gh-async")
            defer { try? FileManager.default.removeItem(at: tmp) }
            let rootDir = tmp.appendingPathComponent("proj", isDirectory: true)
            let stateDir = tmp.appendingPathComponent("state", isDirectory: true)
            try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
            let runner = try CommandRunner(roots: [rootDir.path], stateDir: stateDir, approvalTimeout: 30, inlineWait: 0.5)

            // 非破坏性命令：不弹审批，直接返回结果
            let quick = Self.toolPayload(runner.handleJSONRPC([
                "jsonrpc": "2.0", "id": 1, "method": "tools/call",
                "params": ["name": "host_run_command", "arguments": ["cwd": rootDir.path]],
            ]))
            expect((quick["status"] as? String) == "done", "non-destructive pwd finishes inside the inline wait, got \(quick)")
            expect((quick["approval"] as? String) == "auto", "non-destructive pwd records approval=auto")

            // 破坏性命令：不等人工批准，立即返回 pending；批准后用 host_command_result 取结果
            let victim = rootDir.appendingPathComponent("victim.txt")
            try "x".write(to: victim, atomically: true, encoding: .utf8)
            let box = TestBox()
            runner.onPendingChanged = { pending in
                // 审批弹窗靠 isHighRisk 决定红框、高危标签和是否倒计时，破坏性命令必须为 true
                if let pending { box.set(pending.isHighRisk && !pending.canAlwaysAllow ? pending.job_id : "not-high-risk") }
            }
            let started = Date()
            let first = Self.toolPayload(runner.handleJSONRPC([
                "jsonrpc": "2.0", "id": 2, "method": "tools/call",
                "params": ["name": "host_run_command", "arguments": ["command": "/bin/rm", "args": ["-f", "victim.txt"], "cwd": rootDir.path]],
            ]))
            let elapsed = Date().timeIntervalSince(started)
            expect((first["status"] as? String) == "pending", "destructive command returns pending, got \(first)")
            expect(elapsed < 3, "pending response returns inside the inline wait, elapsed=\(elapsed)")
            let jobID = first["job_id"] as? String ?? ""
            expect(!jobID.isEmpty, "pending response carries job_id")
            expect(FileManager.default.fileExists(atPath: victim.path), "file must not be removed before approval")

            for _ in 0..<300 where box.get() == nil {
                usleep(10_000)
            }
            expect(box.get() == jobID, "approval request uses the same job_id and is high-risk without always-allow, got \(box.get() ?? "nil")")
            _ = runner.submitDecision(jobID: jobID, action: "allow_once")

            let second = Self.toolPayload(runner.handleJSONRPC([
                "jsonrpc": "2.0", "id": 3, "method": "tools/call",
                "params": ["name": "host_command_result", "arguments": ["job_id": jobID, "wait_sec": 5]],
            ]))
            expect((second["status"] as? String) == "done", "host_command_result reports done after approval, got \(second)")
            expect((second["exit_code"] as? Int32) == 0, "rm exits 0 after approval")
            expect((second["approval"] as? String) == "once", "approval once is recorded")
            expect(!FileManager.default.fileExists(atPath: victim.path), "file is removed after approval")

            let unknownJob = Self.toolPayload(runner.handleJSONRPC([
                "jsonrpc": "2.0", "id": 4, "method": "tools/call",
                "params": ["name": "host_command_result", "arguments": ["job_id": "does-not-exist"]],
            ]))
            expect(unknownJob["error"] != nil, "unknown job_id returns an error")
        }

        runTest("P0 hardening: MAYBE_SENT, draft protection & atomic slot reservation") {
            // 1. MAYBE_SENT 禁止自动重试新会话，且 code==14 仅首轮未疑似发送时重试
            expect(
                DockOrchestrator.shouldRetryDispatchWithNewConv(code: 14, maybeSent: false, attempt: 0),
                "code 14 on attempt 0 without maybeSent should retry"
            )
            expect(
                !DockOrchestrator.shouldRetryDispatchWithNewConv(code: 14, maybeSent: true, attempt: 0),
                "maybeSent must never retry with a new conversation"
            )
            expect(
                !DockOrchestrator.shouldRetryDispatchWithNewConv(code: 14, maybeSent: false, attempt: 1),
                "attempt >= 1 must not retry again"
            )
            expect(
                !DockOrchestrator.shouldRetryDispatchWithNewConv(code: 13, maybeSent: false, attempt: 0),
                "non-14 error code should not trigger new-conv retry"
            )

            // 2. 草稿检测与自动重启保护
            expect(!GeminiAXDriver.isNonEmptyDraft(""), "empty string is not a draft")
            expect(!GeminiAXDriver.isNonEmptyDraft("   \n\t  "), "whitespace-only string is not a draft")
            expect(GeminiAXDriver.isNonEmptyDraft("帮我查一下这个报错"), "non-empty text is detected as draft")

            expect(
                DockOrchestrator.shouldSkipAutoRestart(isFrontmost: true, unsentDraft: nil) != nil,
                "frontmost Gemini must skip auto-restart"
            )
            expect(
                DockOrchestrator.shouldSkipAutoRestart(isFrontmost: false, unsentDraft: "未发送的草稿") != nil,
                "non-empty unsent draft must skip auto-restart"
            )
            expect(
                DockOrchestrator.shouldSkipAutoRestart(isFrontmost: false, unsentDraft: "   \n ") == nil,
                "whitespace-only draft in background allows auto-restart"
            )
            expect(
                DockOrchestrator.shouldSkipAutoRestart(isFrontmost: false, unsentDraft: nil) == nil,
                "background without draft allows auto-restart"
            )

            // 3. 原子槽位占用检查（并发 followup 互斥）
            var store = ConvPoolStore()
            let t0: TimeInterval = 1000
            let r1 = DockOrchestrator.tryReserveSlot(in: &store, mountDir: "/proj", convID: "c1", taskID: "task-A", now: t0, duration: 60)
            expect(r1.acquired && r1.holderTaskID == "task-A", "new convID is appended and reserved by task-A")

            let r2 = DockOrchestrator.tryReserveSlot(in: &store, mountDir: "/proj", convID: "c1", taskID: "task-B", now: t0 + 10, duration: 60)
            expect(!r2.acquired && r2.holderTaskID == "task-A", "concurrent task-B rejected while task-A lease is active")

            let rSame = DockOrchestrator.tryReserveSlot(in: &store, mountDir: "/proj", convID: "c1", taskID: "task-A", now: t0 + 20, duration: 60)
            expect(rSame.acquired && rSame.holderTaskID == "task-A", "same task-A can renew its own reservation")

            let rExpired = DockOrchestrator.tryReserveSlot(in: &store, mountDir: "/proj", convID: "c1", taskID: "task-B", now: t0 + 100, duration: 60)
            expect(rExpired.acquired && rExpired.holderTaskID == "task-B", "expired busy slot can be reclaimed by task-B")
            expect(store.mounts["/proj"]?.first?.taskID == "task-B", "slot holder updated to task-B after reclaim")
        }

        runTest("FileCommandChannel script round trip, approval and limits") {
            let tmp = try makeTempDir("gh-file")
            defer { try? FileManager.default.removeItem(at: tmp) }
            let rootDir = tmp.appendingPathComponent("root", isDirectory: true)
            let projectDir = rootDir.appendingPathComponent("proj", isDirectory: true)
            let outsideDir = tmp.appendingPathComponent("outside", isDirectory: true)
            let stateDir = tmp.appendingPathComponent("state", isDirectory: true)
            try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
            let runner = try CommandRunner(roots: [rootDir.path], stateDir: stateDir, approvalTimeout: 20)
            let empty = FileChannelManager(stateDir: stateDir)
            empty.attach(runner: runner)
            expect(empty.snapshot().entries.isEmpty, "no config means empty whitelist")
            empty.detach()

            // 早期的纯字符串格式仍可读取
            try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: ["projects": [projectDir.path]])
                .write(to: stateDir.appendingPathComponent(FileChannelManager.configName))
            let manager = FileChannelManager(stateDir: stateDir)
            manager.attach(runner: runner)
            defer { manager.detach() }
            expect(manager.snapshot().activePaths.count == 1, "legacy entry is active, got \(manager.snapshot().activePaths)")

            let other = rootDir.appendingPathComponent("other", isDirectory: true)
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
            let script = other.appendingPathComponent(".gemini-task/host").path
            manager.setAutoAddOnDispatch(false)
            expect(!manager.prepareForDispatch(other.path), "auto add disabled keeps new project out")
            expect(!FileManager.default.fileExists(atPath: script), "no script when not whitelisted")
            manager.setAutoAddOnDispatch(true)
            expect(manager.prepareForDispatch(other.path), "auto add enables the project on dispatch")
            expect(FileManager.default.isExecutableFile(atPath: script), "script is written and executable")
            let reloaded = FileChannelManager(stateDir: stateDir).snapshot()
            expect(reloaded.entries.contains { $0.path.hasSuffix("/other") && $0.source == .dispatch }, "dispatch source persisted, got \(reloaded.entries)")
            expect(!manager.prepareForDispatch("/usr/bin"), "directory outside roots is refused")

            manager.remove(manager.snapshot().entries.first { $0.path.hasSuffix("/other") }!.path)
            expect(!FileManager.default.fileExists(atPath: script), "removing from whitelist deletes the script")
            expect(!manager.snapshot().entries.contains { $0.path.hasSuffix("/other") }, "entry removed")

            // 根目录之外：派活不会自动加入，手动添加后即授权
            expect(!manager.prepareForDispatch(outsideDir.path), "outside roots is never auto added")
            expect(try manager.add(outsideDir.path, source: .manual), "manual add outside roots is allowed")
            expect(manager.prepareForDispatch(outsideDir.path), "whitelisted outside directory works for dispatch")
            let outsideRun = Process()
            outsideRun.executableURL = URL(fileURLWithPath: "/bin/bash")
            outsideRun.arguments = [outsideDir.appendingPathComponent(".gemini-task/host").path, "pwd"]
            outsideRun.currentDirectoryURL = outsideDir
            let outsidePipe = Pipe()
            outsideRun.standardOutput = outsidePipe
            try outsideRun.run()
            outsideRun.waitUntilExit()
            let outsideOutput = String(decoding: outsidePipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            expect(outsideRun.terminationStatus == 0 && outsideOutput.trimmingCharacters(in: .newlines).hasSuffix("/outside"), "script runs in the whitelisted outside directory, got \(outsideOutput)")
            expect((try? runner.resolveCwd(outsideDir.path)) == nil, "MCP channel scope is unchanged")
            expect((try? runner.updateRoots([tmp.appendingPathComponent("missing").path])) == nil, "missing root is refused")
            expect((try? runner.resolveCwd(projectDir.path)) != nil, "old root stays after a refused update")
            try runner.updateRoots([outsideDir.path])
            expect((try? runner.resolveCwd(outsideDir.path)) != nil, "new root applies immediately")
            expect((try? runner.resolveCwd(projectDir.path)) == nil, "old root no longer applies")
            try runner.updateRoots([])
            expect((try? runner.resolveCwd(rootDir.path)) == nil, "no root means MCP commands are refused")
            expect((try? CommandRunner(roots: [], stateDir: stateDir)) != nil, "service can start before a root is chosen")
            try runner.updateRoots([rootDir.path])
            expect((try? FileChannelManager.directoryPath(tmp.path, home: projectDir)) == nil, "ancestor of home is refused")
            expect((try? FileChannelManager.directoryPath(projectDir.path, home: projectDir)) == nil, "home itself is refused")

            expect(DockOrchestrator.hostScriptHint(nil, prefix: "4. ").isEmpty, "no hint without a channel")
            expect(DockOrchestrator.hostScriptHint("/a b/it's/host", prefix: "").contains("'/a b/it'\\''s/host'"), "script path is shell quoted")

            func host(_ args: [String], cwd: URL) throws -> (Int32, String, String) {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/bin/bash")
                proc.arguments = [projectDir.appendingPathComponent(".gemini-task/host").path] + args
                proc.currentDirectoryURL = cwd
                let out = Pipe(), err = Pipe()
                proc.standardOutput = out
                proc.standardError = err
                try proc.run()
                proc.waitUntilExit()
                return (proc.terminationStatus,
                        String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
                        String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
            }

            let echo = try host(["echo", "a b", "", "中文\n第二行", "$(x)"], cwd: projectDir)
            expect(echo.0 == 0 && echo.1 == "a b  中文\n第二行 $(x)\n", "arguments survive unchanged, got \(echo)")

            let outside = try host(["pwd"], cwd: tmp)
            expect(outside.1.trimmingCharacters(in: .newlines).hasSuffix("/proj"), "cwd outside the project falls back to the project, got \(outside)")

            let fail = try host(["ls", "does-not-exist"], cwd: projectDir)
            expect(fail.0 != 0 && !fail.2.isEmpty, "exit code and stderr are passed through, got \(fail)")

            runner.onPendingChanged = { pending in
                if let pending { _ = runner.submitDecision(jobID: pending.job_id, action: "reject") }
            }
            let victim = projectDir.appendingPathComponent("victim.txt")
            try "x".write(to: victim, atomically: true, encoding: .utf8)
            let rejected = try host(["rm", "victim.txt"], cwd: projectDir)
            expect(rejected.0 == 126, "rejected destructive command exits 126, got \(rejected)")
            expect(FileManager.default.fileExists(atPath: victim.path), "rejected rm keeps the file")

            expect(FileCommandChannel.parseRequest(Data("a".utf8)) == nil, "unterminated request rejected")
            expect(!FileCommandChannel.isValidID("../x"), "path-like id rejected")
        }

        runTest("Followup busy-wait & prompt watcher interval policy") {
            let busySidebar = AXDriverResult(ok: true, code: 0, message: "会话仍在进行中，跳过续跑", convFound: true, inProgress: true, sidebarBusy: true, continued: false)
            expect(DockOrchestrator.shouldWaitForFollowupSend(busySidebar), "sidebar busy should trigger followup wait")

            let busyStopBtn = AXDriverResult(ok: true, code: 0, message: "正文检测到 stop_button，会话仍在进行中", convFound: true, inProgress: true, hasStopButton: true, continued: false)
            expect(DockOrchestrator.shouldWaitForFollowupSend(busyStopBtn), "stop_button busy should trigger followup wait")

            let sentOk = AXDriverResult(ok: true, code: 0, message: "已发送", convFound: true, inProgress: true, continued: true)
            expect(!DockOrchestrator.shouldWaitForFollowupSend(sentOk), "already continued must not wait")

            let failedErr = AXDriverResult(ok: false, code: 14, error: "发送失败", inProgress: true, continued: false)
            expect(!DockOrchestrator.shouldWaitForFollowupSend(failedErr), "error result must not wait")

            let maybeSentRes = AXDriverResult(ok: true, code: 0, message: "疑似已发", inProgress: true, continued: false, maybeSent: true)
            expect(!DockOrchestrator.shouldWaitForFollowupSend(maybeSentRes), "maybeSent must never retry/wait")

            let needsAttn = AXDriverResult(ok: true, code: 0, message: "需要注意", convFound: true, inProgress: false, needsAttention: true, continued: false)
            expect(!DockOrchestrator.shouldWaitForFollowupSend(needsAttn), "needsAttention without inProgress must not wait")

            expect(DockOrchestrator.followupBusyWaitSec == 60.0, "followup busy wait cap should be 60s")
            expect(DockOrchestrator.promptWatchInterval(activeTaskCount: 0) == 30.0, "idle prompt watcher interval should be 30s")
            expect(DockOrchestrator.promptWatchInterval(activeTaskCount: 1) == 5.0, "active prompt watcher interval should be 5s")
            expect(DockOrchestrator.promptWatchInterval(activeTaskCount: 3) == 5.0, "multiple active tasks prompt watcher interval should be 5s")
        }

        runTest("AgentIntegration Alma onboarding & MCP config merge") {
            expect(AgentIntegrationTarget.allCases.contains(.alma), "Alma target registered")
            expect(AgentIntegrationTarget.alma.title == "Alma", "Alma title")

            let existing: [String: Any] = [
                "mcpServers": ["computer-use": ["command": "/Applications/Alma.app/x", "args": ["y"]]],
                "other": true,
            ]
            let merged = AgentIntegration.mergingRemoteMCPServer(existing, name: "gemini-app", url: "http://127.0.0.1:18767/mcp")
            let servers = merged["mcpServers"] as? [String: Any]
            expect((servers?["computer-use"] as? [String: Any])?["command"] as? String == "/Applications/Alma.app/x", "existing MCP server preserved")
            expect((servers?["gemini-app"] as? [String: Any])?["url"] as? String == "http://127.0.0.1:18767/mcp", "gemini-app url written")
            expect(merged["other"] as? Bool == true, "unrelated root keys preserved")

            let empty = AgentIntegration.mergingRemoteMCPServer([:], name: "gemini-app", url: "u")
            expect((empty["mcpServers"] as? [String: Any])?["gemini-app"] != nil, "creates mcpServers when missing")
        }

        print("\nSummary: \(passedTests) passed, \(failedTests) failed")
        exit(failedTests == 0 ? 0 : 1)
    }
}
