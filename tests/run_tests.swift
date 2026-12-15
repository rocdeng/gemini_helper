import Foundation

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
            expect((res["approval"] as? String) == "once", "approval recorded as once")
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
            expect(names == ["host_run_command"], "command channel must expose ONLY host_run_command, got \(names)")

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
            let aliasBytes = Array("user_12345".utf8)
            let pb = Data([0x22, UInt8(aliasBytes.count)] + aliasBytes)
            expect(GeminiAXDriver.parseActiveUserAlias(from: pb) == "user_12345", "protobuf field 4 parsed")
            expect(GeminiAXDriver.parseActiveUserAlias(from: Data([0x22, 0x05, 0x41])) == nil, "truncated protobuf rejected")

            expect(!GeminiAXDriver.isAllowedMountRoot("/"), "root / rejected")
            expect(!GeminiAXDriver.isAllowedMountRoot("/Users"), "/Users rejected")
            expect(GeminiAXDriver.isAllowedMountRoot("/Users/alice/Coding"), "normal dir allowed")

            let best = GeminiAXDriver.findBestConnectedRoot(
                targetCanonical: "/Users/alice/Coding/myproj/sub",
                roots: ["/Users/alice/Coding", "/Users/alice/Coding/myproj"]
            )
            expect(best == "/Users/alice/Coding/myproj", "longest prefix root wins")

            let both = ["/Users/alice/Coding/ID7", "/Users/alice/Coding/ID7/app"]
            let target = "/Users/alice/Coding/ID7/app"
            expect(
                GeminiAXDriver.findBestMountRoot(
                    targetCanonical: target, roots: both, idleSlotMounts: ["/Users/alice/Coding/ID7"]
                ) == "/Users/alice/Coding/ID7",
                "mount with idle slots wins over longer prefix"
            )
            expect(
                GeminiAXDriver.findBestMountRoot(
                    targetCanonical: target, roots: both, idleSlotMounts: []
                ) == "/Users/alice/Coding/ID7/app",
                "falls back to longest prefix when no mount has slots"
            )
            expect(
                GeminiAXDriver.findBestMountRoot(
                    targetCanonical: target, roots: both, idleSlotMounts: ["/Users/alice/Other"]
                ) == "/Users/alice/Coding/ID7/app",
                "idle slots on an unrelated mount are ignored"
            )

            let steps = GeminiAXDriver.computeDesktopRestoreSteps(geminiPrevState: "minimized", hasPrevNonGeminiApp: true, hasPrevFocus: true)
            expect(steps == ["minimize_gemini", "reactivate_prev_app", "restore_prev_focus"], "restore steps match")

            expect(GeminiAXDriver.toolConfirmationName("要运行“run_command”吗？") == "run_command", "Chinese tool confirm matched")
            expect(GeminiAXDriver.toolConfirmationName("Do you want to run \"git_status\"?") == "git_status", "English tool confirm matched")
            expect(GeminiAXDriver.isAllowConfirmationButton(id: "tab_stop_允许", title: "", desc: ""), "allow button id matched")
            expect(GeminiAXDriver.isAllowConfirmationButton(id: "", title: "Allow, always", desc: ""), "allow button title matched")
            expect(GeminiAXDriver.isRenameMenuItem(title: "重命名", desc: ""), "Chinese rename menu matched")
            expect(GeminiAXDriver.isRenameMenuItem(title: "Rename", desc: ""), "English rename menu matched")
            expect(GeminiAXDriver.isRenameConfirmButton(id: "tab_stop_确认", title: "", desc: "", enabled: true), "confirm button id matched")
            expect(GeminiAXDriver.isRenameConfirmButton(id: "", title: "保存", desc: "", enabled: true), "confirm button title matched")
            expect(!GeminiAXDriver.isRenameConfirmButton(id: "", title: "保存", desc: "", enabled: false), "disabled confirm rejected")

            expect(GeminiAXDriver.isNetworkAccessPrompt("我需要运行一个需要网络访问权限的命令。这可能包括访问互联网以下载或共享数据。"), "network access prompt matched")
            expect(GeminiAXDriver.isNetworkAllowButton(title: "允许", desc: ""), "network allow button matched")
            expect(GeminiAXDriver.isNetworkAllowButton(title: "", desc: "Allow"), "English allow button matched")
            expect(!GeminiAXDriver.isNetworkAllowButton(title: "拒绝", desc: ""), "reject button not matched")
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

            expect(DockOrchestrator.nextSessionTitle(mountDir: "/x/ID7", existingTitles: []) == "[GH] ID7", "first title")
            expect(DockOrchestrator.nextSessionTitle(mountDir: "/x/ID7", existingTitles: ["[GH] ID7"]) == "[GH] ID7 #2", "second title")
            expect(DockOrchestrator.nextSessionTitle(mountDir: "/x/ID7", existingTitles: ["[GH] ID7", "[GH] ID7 #2"]) == "[GH] ID7 #3", "third title")
            expect(DockOrchestrator.nextSessionTitle(mountDir: "/x/ID7", existingTitles: ["[GH] ID7", "[GH] ID7 #3"]) == "[GH] ID7 #2", "fills gap")
        }

        runTest("DockMCPService JSON-RPC tool isolation (dispatch / followup / status ONLY)") {
            let tmp = try makeTempDir("gh-dock-http")
            defer { try? FileManager.default.removeItem(at: tmp) }
            let orch = DockOrchestrator(stateDir: tmp.appendingPathComponent("dock"), logDir: tmp)
            let svc = DockMCPService(orchestrator: orch, port: 0, logDir: tmp)

            let listResp = svc.handleJSONRPC(["jsonrpc": "2.0", "id": 1, "method": "tools/list"])
            let tools = ((listResp?["result"] as? [String: Any])?["tools"] as? [[String: Any]]) ?? []
            let names = tools.compactMap { $0["name"] as? String }
            expect(names == ["dispatch", "followup", "status", "wait_for_task"], "dock channel must expose dispatch/followup/status/wait_for_task, got \(names)")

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

        print("\nSummary: \(passedTests) passed, \(failedTests) failed")
        exit(failedTests == 0 ? 0 : 1)
    }
}
