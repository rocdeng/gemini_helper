import AppKit
import Foundation

// MARK: - Models

struct DockTaskRecord: Codable, Identifiable, Sendable {
    var id: String { taskID }
    let taskID: String
    var dir: String
    var mountDir: String
    var convID: String
    var status: String // "running" | "done" | "error" | "timeout" | "stopped"
    var exitCode: Int?
    var message: String
    var dispatchMode: String
    var briefPath: String
    var resultPath: String
    var startedAt: TimeInterval
    var updatedAt: TimeInterval
    var finishedAt: TimeInterval?
    var continueCount: Int
    var autoContinueTotal: Int
    var isFollowup: Bool
    var resultPreview: String?
}

struct DockDispatchOutcome: Sendable {
    var ok: Bool
    var code: Int
    var taskID: String
    var convID: String
    var dir: String
    var mountDir: String
    var resultPath: String
    var resultContent: String
    var message: String
    var elapsedSec: Double
}

struct DockPreparePoolOutcome: Sendable {
    var ok: Bool
    var mountDir: String
    var createdConvIDs: [String]
    var totalSlots: Int
    var message: String
}

struct ConvPoolSlot: Codable, Sendable {
    var convID: String
    var state: String // "idle" | "busy"
    var taskID: String?
    var reservedUntil: TimeInterval
    var lastUsedAt: TimeInterval
    var createdAt: TimeInterval
    var title: String? = nil
}

struct ConvPoolStore: Codable, Sendable {
    var version: Int = 1
    var mounts: [String: [ConvPoolSlot]] = [:]
}

// MARK: - Priority Dispatch Lock

/// Coordinates in-process AX operations so foreground/interactive actions don't collide with background polling.
final class AXOperationLock: @unchecked Sendable {
    private let cond = NSCondition()
    private var busy = false
    private var waitingHigh = 0

    func withLock<T>(highPriority: Bool = false, _ body: () -> T) -> T {
        cond.lock()
        if highPriority {
            waitingHigh += 1
            while busy {
                cond.wait()
            }
            waitingHigh -= 1
        } else {
            while busy || waitingHigh > 0 {
                cond.wait()
            }
        }
        busy = true
        cond.unlock()

        defer {
            cond.lock()
            busy = false
            cond.broadcast()
            cond.unlock()
        }
        return body()
    }
}

// MARK: - Orchestrator

/// Pure-Swift orchestration engine for Claude → Gemini.app tasks.
final class DockOrchestrator: @unchecked Sendable {
    static let reserveSeconds: TimeInterval = 7200
    static let maxIdleConvsPerMount = 3
    static let defaultTimeoutMin: Double = 15.0
    static let maxTimeoutMin: Double = 240.0
    static let maxBriefBytes = 1_000_000
    static let maxResultChars = 64_000
    static let maxContinueCount = 2
    static let maxTotalContinueCount = 12
    static let needsAttentionFailSec: TimeInterval = 300.0
    static let extendActiveWindowSec: TimeInterval = 600.0
    static let extendStepSec: TimeInterval = 1800.0
    static let maxTimeoutMultiplier: Double = 3.0
    static let convStatusIntervalSec: TimeInterval = 30.0
    static let promptCheckIntervalSec: TimeInterval = 10.0
    static let pollSleepSec: TimeInterval = 2.0
    static let slowConvStatusWindow = 5
    static let slowConvStatusMedianSec: Double = 15.0
    static let appMaxUptimeSec: TimeInterval = 72000.0
    static let appRestartCooldownSec: TimeInterval = 1800.0
    static let maybeSentCooldownSec: TimeInterval = 120.0
    static let followupBusyWaitSec: TimeInterval = 60.0
    static let followupBusyPollSec: TimeInterval = 3.0

    let driver: GeminiAXDriver
    let lockedUse: LockedUseManager
    let stateDir: URL
    let logDir: URL

    var onTasksChanged: (@Sendable ([DockTaskRecord]) -> Void)?
    /// 派活前为项目开启文件通道；返回 true 时在任务消息里告诉 Gemini 使用 host 脚本。
    var prepareFileChannel: (@Sendable (String) -> Bool)?

    private let axLock = AXOperationLock()
    private let dataLock = NSLock()
    private let taskChangedCond = NSCondition()
    private var taskChangeGeneration: UInt64 = 0
    private var tasks: [String: DockTaskRecord] = [:]
    private var cancelledTasks: Set<String> = []
    private var convStatusLatencies: [Double] = []
    private var lastAutoRestartAt: TimeInterval = 0

    init(
        driver: GeminiAXDriver = GeminiAXDriver(),
        stateDir: URL = PrivateStorage.defaultDockStateDir,
        logDir: URL = PrivateStorage.defaultStateDir
    ) {
        self.driver = driver
        self.stateDir = stateDir
        self.logDir = logDir
        self.lockedUse = LockedUseManager(stateDir: logDir)
        _ = try? PrivateStorage.ensurePrivateDir(stateDir)
        loadTasksFromDisk()
        lockedUse.hasRunningTasks = { [weak self] in
            self?.hasAnyRunningTask() ?? false
        }
    }

    func hasAnyRunningTask() -> Bool {
        dataLock.lock()
        defer { dataLock.unlock() }
        return tasks.values.contains { $0.status == "running" }
    }

    // MARK: - Public Pure Helpers (Unit-Testable)

    static func generateTaskID(now: Date = Date()) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        f.locale = Locale(identifier: "en_US_POSIX")
        let suffix = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(6)).lowercased()
        return "\(f.string(from: now))-\(suffix)"
    }

    static func cleanPool(_ raw: ConvPoolStore, now: TimeInterval) -> ConvPoolStore {
        var cleaned = raw
        for (mount, slots) in cleaned.mounts {
            let updated = slots.map { slot -> ConvPoolSlot in
                var s = slot
                if s.state == "busy" && s.reservedUntil < now {
                    s.state = "idle"
                    s.taskID = nil
                }
                return s
            }
            cleaned.mounts[mount] = Self.pruneIdleSlots(updated)
        }
        return cleaned
    }

    static func fileSignature(_ url: URL) -> String {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return "missing" }
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(size)-\(mtime)"
    }

    static func resultHasDoneMarker(_ content: String) -> Bool {
        let lines = content.components(separatedBy: .newlines)
        for line in lines.reversed() {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            return trimmed == "DONE"
        }
        return false
    }

    static func trimResultContent(_ content: String, maxChars: Int = maxResultChars) -> String {
        if content.count <= maxChars { return content }
        let suffix = String(content.suffix(maxChars))
        return "...(前文已截断，仅保留末尾 \(maxChars) 字符)...\n\(suffix)"
    }

    static func buildDispatchPrompt(
        taskID: String,
        targetDir: String,
        mountDir: String,
        briefPath: String,
        resultPath: String,
        alivePath: String,
        hostScript: String? = nil
    ) -> String {
        let relBrief = relativePath(briefPath, from: mountDir)
        let relResult = relativePath(resultPath, from: mountDir)
        let relAlive = relativePath(alivePath, from: mountDir)
        return """
        [gapp-task \(taskID)] 项目工作目录是 \(targetDir)（挂载根目录 \(mountDir)）。
        请立即读取任务书文件：\(relBrief)（绝对路径 \(briefPath)），严格按任务书完成全部工作。
        执行要求：
        1. 如需较长时间操作，可定期更新心跳文件 \(relAlive) 表示仍在推进。
        2. 完成后，将完整中文交付结果写入：\(relResult)（绝对路径 \(resultPath)），并在文件最后一行单独写上 DONE（无前后标点或代码块）。
        3. 若遇到无法继续的阻塞，也请在结果文件中写明原因并在最后一行写 DONE。\(hostScriptHint(hostScript, prefix: "4. "))
        """
    }

    static func buildFollowupPrompt(
        taskID: String,
        targetDir: String,
        mountDir: String,
        briefPath: String,
        resultPath: String,
        hostScript: String? = nil
    ) -> String {
        let relBrief = relativePath(briefPath, from: mountDir)
        let relResult = relativePath(resultPath, from: mountDir)
        return """
        [gapp-followup \(taskID)] 请在当前项目工作目录 \(targetDir)（挂载根目录 \(mountDir)）中继续处理追问。
        请立即读取追问说明：\(relBrief)（绝对路径 \(briefPath)）。
        完成后将本次追问的完整结果写入：\(relResult)（绝对路径 \(resultPath)），并在最后一行单独写上 DONE。\(hostScriptHint(hostScript, prefix: ""))
        """
    }

    static func hostScriptHint(_ script: String?, prefix: String) -> String {
        guard let script else { return "" }
        let quoted = "'" + script.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return "\n\(prefix)需要本机凭据或联网时（如 git push/pull/fetch、gh、下载），用自带的 run_command 执行 `bash \(quoted) <命令> <参数>`，不要申请联网权限；管道和重定向写在这条命令外面。"
    }

    /// 项目的 host 脚本路径；文件通道不可用时为 nil。
    private func hostScriptPath(for dir: String) -> String? {
        prepareFileChannel?(dir) == true ? dir + "/.gemini-task/host" : nil
    }

    static func buildContinuePrompt(resultPath: String, mountDir: String) -> String {
        let relResult = relativePath(resultPath, from: mountDir)
        return "请继续完成当前任务。如果全部工作已完成，请立刻将完整结果写入 \(relResult)（绝对路径 \(resultPath)），并确保文件最后一行单独写上 DONE。"
    }

    static func relativePath(_ full: String, from root: String) -> String {
        let r = root.hasSuffix("/") ? root : (root + "/")
        if full.hasPrefix(r) {
            return String(full.dropFirst(r.count))
        }
        return full
    }

    /// 删除侧边栏中已不存在的会话记录，返回清理后的池和移除数量。
    /// 自动会话题名：[GH] 目录名，同名递增为 #2、#3。
    static func nextSessionTitle(mountDir: String, existingTitles: [String]) -> String {
        let base = URL(fileURLWithPath: mountDir).lastPathComponent
        let prefix = "[GH] \(base.isEmpty ? "目录" : base)"
        var used = Set<Int>()
        for title in existingTitles {
            if title == prefix {
                used.insert(1)
            } else if title.hasPrefix(prefix + " #"), let n = Int(title.dropFirst((prefix + " #").count)) {
                used.insert(n)
            }
        }
        var index = 1
        while used.contains(index) { index += 1 }
        return index == 1 ? prefix : "\(prefix) #\(index)"
    }

    static func pruneMissingSlots(
        _ store: ConvPoolStore,
        existingConvIDs: Set<String>
    ) -> (store: ConvPoolStore, removed: Int) {
        var cleaned = store
        var removed = 0
        var mounts: [String: [ConvPoolSlot]] = [:]
        for (mount, slots) in store.mounts {
            let kept = slots.filter { existingConvIDs.contains($0.convID) }
            removed += slots.count - kept.count
            if !kept.isEmpty { mounts[mount] = kept }
        }
        cleaned.mounts = mounts
        return (cleaned, removed)
    }

    /// 与 Gemini 侧边栏对账：清理用户已删除的会话。无法读取侧边栏时不做任何修改。
    @discardableResult
    func reconcilePoolWithSidebar(openSidebar: Bool = false) -> Int {
        let existing = axLock.withLock(highPriority: false) {
            driver.existingSidebarConversationIDs(openSidebar: openSidebar)
        }
        guard let existing else { return 0 }
        var removed = 0
        try? PrivateStorage.withFileLock(poolLockURL, shared: false) {
            var store: ConvPoolStore
            if let data = try? Data(contentsOf: poolURL),
               let decoded = try? JSONDecoder().decode(ConvPoolStore.self, from: data) {
                store = decoded
            } else {
                store = ConvPoolStore()
            }
            let result = Self.pruneMissingSlots(store, existingConvIDs: existing)
            removed = result.removed
            if removed > 0, let data = try? JSONEncoder().encode(result.store) {
                try? PrivateStorage.writePrivateData(data, to: poolURL)
            }
        }
        if removed > 0 {
            dataLock.lock()
            poolCache = nil
            dataLock.unlock()
            PrivateStorage.logMCP(component: "dock", message: "会话池对账：移除 \(removed) 个已被删除的会话", stateDir: logDir)
        }
        return removed
    }

    static func pruneIdleSlots(_ slots: [ConvPoolSlot], maxIdle: Int = maxIdleConvsPerMount) -> [ConvPoolSlot] {
        let busy = slots.filter { $0.state == "busy" }
        let idle = slots.filter { $0.state != "busy" }
            .sorted { $0.lastUsedAt > $1.lastUsedAt }
        return busy + Array(idle.prefix(maxIdle))
    }

    /// MAYBE_SENT 防重发判定：只有明确未发送（maybeSent == false）时才允许 code == 14 换会话重派。
    static func shouldRetryDispatchWithNewConv(code: Int, maybeSent: Bool, attempt: Int) -> Bool {
        code == 14 && !maybeSent && attempt == 0
    }

    /// 追问发送时若会话仍在收尾（inProgress 且未发送），允许等待空闲后重试。
    static func shouldWaitForFollowupSend(_ res: AXDriverResult) -> Bool {
        res.ok && !res.continued && res.inProgress && !res.maybeSent
    }

    /// 常驻确认框监控扫描间隔：有派活任务运行时 5 秒，无任务时（含 Gemini 在前台）30 秒。
    static func promptWatchInterval(activeTaskCount: Int) -> TimeInterval {
        activeTaskCount > 0 ? 5.0 : 30.0
    }

    /// 自动重启前草稿与前台保护判定：返回跳过原因，返回 nil 表示允许重启。
    static func shouldSkipAutoRestart(isFrontmost: Bool, unsentDraft: String?) -> String? {
        if isFrontmost {
            return "Gemini.app 正处在前台"
        }
        if let draft = unsentDraft, GeminiAXDriver.isNonEmptyDraft(draft) {
            return "输入框存在未发送草稿"
        }
        return nil
    }

    /// 原子槽位占用检查（CAS）：若会话已被其他未过期任务占用则拒绝抢占。
    static func tryReserveSlot(
        in store: inout ConvPoolStore,
        mountDir: String,
        convID: String,
        taskID: String,
        now: TimeInterval,
        duration: TimeInterval = reserveSeconds
    ) -> (acquired: Bool, holderTaskID: String?) {
        var slots = store.mounts[mountDir] ?? []
        if let idx = slots.firstIndex(where: { $0.convID == convID }) {
            let slot = slots[idx]
            if slot.state == "busy", slot.reservedUntil >= now, let holder = slot.taskID, holder != taskID {
                return (false, holder)
            }
            slots[idx].state = "busy"
            slots[idx].taskID = taskID
            slots[idx].reservedUntil = now + duration
            slots[idx].lastUsedAt = now
        } else {
            slots.append(ConvPoolSlot(
                convID: convID,
                state: "busy",
                taskID: taskID,
                reservedUntil: now + duration,
                lastUsedAt: now,
                createdAt: now
            ))
        }
        store.mounts[mountDir] = slots
        return (true, taskID)
    }

    // MARK: - Pool Management

    private var poolURL: URL { stateDir.appendingPathComponent("conv_pool.json") }
    private var poolLockURL: URL { stateDir.appendingPathComponent("conv_pool.lock") }
    private var tasksURL: URL { stateDir.appendingPathComponent("tasks.json") }

    func loadPool() -> ConvPoolStore {
        let now = Date().timeIntervalSince1970
        let signature = Self.fileSignature(poolURL)
        dataLock.lock()
        if let cached = poolCache, cached.signature == signature {
            let store = Self.cleanPool(cached.store, now: now)
            dataLock.unlock()
            return store
        }
        dataLock.unlock()
        let raw: ConvPoolStore = (try? PrivateStorage.withFileLock(poolLockURL, shared: true) {
            guard let data = try? Data(contentsOf: poolURL),
                  let store = try? JSONDecoder().decode(ConvPoolStore.self, from: data) else {
                return ConvPoolStore()
            }
            return store
        }) ?? ConvPoolStore()

        let cleaned = Self.cleanPool(raw, now: now)
        dataLock.lock()
        poolCache = (signature, cleaned)
        dataLock.unlock()
        return cleaned
    }

    private func mutatePool(_ transform: (inout ConvPoolStore) -> Void) {
        let now = Date().timeIntervalSince1970
        try? PrivateStorage.withFileLock(poolLockURL, shared: false) {
            var store: ConvPoolStore
            if let data = try? Data(contentsOf: poolURL),
               let decoded = try? JSONDecoder().decode(ConvPoolStore.self, from: data) {
                store = decoded
            } else {
                store = ConvPoolStore()
            }
            for (mount, slots) in store.mounts {
                store.mounts[mount] = slots.map { slot in
                    var s = slot
                    if s.state == "busy" && s.reservedUntil < now {
                        s.state = "idle"
                        s.taskID = nil
                    }
                    return s
                }
            }
            transform(&store)
            for (mount, slots) in store.mounts {
                store.mounts[mount] = Self.pruneIdleSlots(slots)
            }
            if let data = try? JSONEncoder().encode(store) {
                try? PrivateStorage.writePrivateData(data, to: poolURL)
            }
        }
        dataLock.lock()
        poolCache = nil
        dataLock.unlock()
    }

    func poolSlotCount(for mountDir: String) -> Int {
        let canon = GeminiAXDriver.canonicalPath(mountDir)
        let pool = loadPool()
        return pool.mounts[canon]?.count ?? 0
    }

    func allPoolSlotCounts() -> [String: Int] {
        let pool = loadPool()
        var out: [String: Int] = [:]
        for (mount, slots) in pool.mounts {
            out[mount] = slots.count
        }
        return out
    }

    /// 当前至少有一个空闲会话的挂载目录，用于派发时优先选择。
    private func idleSlotMounts() -> Set<String> {
        var result = Set<String>()
        for (mount, slots) in loadPool().mounts where slots.contains(where: { $0.state != "busy" }) {
            result.insert(mount)
        }
        return result
    }

    @discardableResult
    private func reserveConv(
        mountDir: String,
        convID: String,
        taskID: String,
        duration: TimeInterval = reserveSeconds
    ) -> (acquired: Bool, holderTaskID: String?) {
        let now = Date().timeIntervalSince1970
        var outcome: (acquired: Bool, holderTaskID: String?) = (false, nil)
        mutatePool { store in
            outcome = Self.tryReserveSlot(
                in: &store,
                mountDir: mountDir,
                convID: convID,
                taskID: taskID,
                now: now,
                duration: duration
            )
        }
        return outcome
    }

    private func releaseConv(mountDir: String, convID: String, taskID: String) {
        let now = Date().timeIntervalSince1970
        mutatePool { store in
            var slots = store.mounts[mountDir] ?? []
            if let idx = slots.firstIndex(where: { $0.convID == convID }) {
                if slots[idx].taskID == nil || slots[idx].taskID == taskID {
                    slots[idx].state = "idle"
                    slots[idx].taskID = nil
                    slots[idx].reservedUntil = 0
                    slots[idx].lastUsedAt = now
                }
            }
            store.mounts[mountDir] = slots
        }
    }

    // MARK: - Task Records Persistence

    func listTasks() -> [DockTaskRecord] {
        dataLock.lock()
        let values = Array(tasks.values).sorted { $0.startedAt > $1.startedAt }
        dataLock.unlock()
        return values
    }

    func task(byID taskID: String) -> DockTaskRecord? {
        dataLock.lock()
        let rec = tasks[taskID]
        dataLock.unlock()
        return rec
    }

    private func upsertTask(_ record: DockTaskRecord) {
        dataLock.lock()
        tasks[record.taskID] = record
        let sorted = Array(tasks.values).sorted { $0.startedAt > $1.startedAt }
        let trimmed = Array(sorted.prefix(80))
        tasks = Dictionary(uniqueKeysWithValues: trimmed.map { ($0.taskID, $0) })
        dataLock.unlock()

        if let data = try? JSONEncoder().encode(trimmed) {
            try? PrivateStorage.writePrivateData(data, to: tasksURL)
        }
        taskChangedCond.lock()
        taskChangeGeneration &+= 1
        taskChangedCond.broadcast()
        taskChangedCond.unlock()
        onTasksChanged?(trimmed)
    }

    /// 等待任意任务状态变化或到达超时时间，避免 wait_for_task 忙等。
    func waitForTaskChange(since generation: UInt64, until deadline: Date) -> UInt64 {
        taskChangedCond.lock()
        defer { taskChangedCond.unlock() }
        while taskChangeGeneration == generation && Date() < deadline {
            if !taskChangedCond.wait(until: deadline) {
                break
            }
        }
        return taskChangeGeneration
    }

    func currentTaskChangeGeneration() -> UInt64 {
        taskChangedCond.lock()
        defer { taskChangedCond.unlock() }
        return taskChangeGeneration
    }

    /// 统一节流的提示扫描：无变化时 1.5 秒内只真正遍历一次 AX。
    func scanPromptsThrottled(minInterval: TimeInterval = 1.5) -> String? {
        dataLock.lock()
        let now = Date().timeIntervalSince1970
        if now - lastPromptScanAt < minInterval {
            dataLock.unlock()
            return nil
        }
        lastPromptScanAt = now
        dataLock.unlock()
        return axLock.withLock(highPriority: false) {
            driver.allowPendingPromptsInMainWindow()
        }
    }

    /// 常驻监控：只检查当前 Gemini 窗口的提示，不滚动侧边栏、不切换会话。
    func allowPendingPromptsFromWatcher() -> String? {
        scanPromptsThrottled()
    }

    /// 供 MCP status 端点安全触发一次受 axLock 保护的会话状态与提示检查。
    @discardableResult
    func checkRunningTaskStatus(convID: String) -> AXDriverResult {
        axLock.withLock(highPriority: false) {
            driver.convStatus(convID: convID, allowToolConfirmation: true)
        }
    }

    /// 供异步派发/追问预先写入任务记录。
    func upsertTaskForAsync(_ record: DockTaskRecord) {
        upsertTask(record)
    }

    private func loadTasksFromDisk() {
        guard let data = try? Data(contentsOf: tasksURL),
              let decoded = try? JSONDecoder().decode([DockTaskRecord].self, from: data) else { return }
        dataLock.lock()
        for item in decoded {
            tasks[item.taskID] = item
        }
        dataLock.unlock()
    }

    private var recoveryMonitorStarted = false
    private var lastPromptScanAt: TimeInterval = 0
    private var poolCache: (signature: String, store: ConvPoolStore)?

    /// App/服务重启后，接管仍处于 running 的已加载任务，继续检查结果并自动放行提示。
    func startRecoveryMonitor() {
        dataLock.lock()
        if recoveryMonitorStarted {
            dataLock.unlock()
            return
        }
        recoveryMonitorStarted = true
        dataLock.unlock()

        let recovered = listTasks().filter { $0.status == "running" }.map(\.taskID)
        guard !recovered.isEmpty else { return }
        PrivateStorage.logMCP(component: "dock", message: "[操作] 恢复监控 \(recovered.count) 个运行中任务", stateDir: logDir)
        let maxRecoveryAgeSec = Self.maxTimeoutMin * 60.0
        Thread.detachNewThread { [weak self] in
            var remaining = Set(recovered)
            while !remaining.isEmpty {
                guard let self else { return }
                let now = Date().timeIntervalSince1970
                for taskID in remaining {
                    guard let rec = self.task(byID: taskID) else {
                        remaining.remove(taskID)
                        continue
                    }
                    if rec.status != "running" {
                        remaining.remove(taskID)
                        continue
                    }
                    if let data = try? Data(contentsOf: URL(fileURLWithPath: rec.resultPath)),
                       let content = String(data: data, encoding: .utf8),
                       Self.resultHasDoneMarker(content) {
                        var updated = rec
                        updated.status = "done"
                        updated.exitCode = 0
                        updated.message = "任务已完成（恢复监控）"
                        updated.updatedAt = now
                        updated.finishedAt = now
                        updated.resultPreview = String(Self.trimResultContent(content).prefix(4000))
                        self.upsertTask(updated)
                        if !rec.convID.isEmpty, !rec.mountDir.isEmpty {
                            self.releaseConv(mountDir: rec.mountDir, convID: rec.convID, taskID: taskID)
                        }
                        PrivateStorage.logMCP(component: "dock", message: "[操作] 恢复监控确认任务完成 task=\(taskID)", stateDir: self.logDir)
                        remaining.remove(taskID)
                        continue
                    }
                    if now - rec.startedAt >= maxRecoveryAgeSec {
                        var updated = rec
                        updated.status = "timeout"
                        updated.exitCode = 124
                        updated.message = "恢复监控超时（未检测到 DONE）"
                        updated.updatedAt = now
                        updated.finishedAt = now
                        self.upsertTask(updated)
                        if !rec.convID.isEmpty, !rec.mountDir.isEmpty {
                            self.releaseConv(mountDir: rec.mountDir, convID: rec.convID, taskID: taskID)
                        }
                        PrivateStorage.logMCP(component: "dock", message: "WARN 恢复监控任务超时 task=\(taskID)", stateDir: self.logDir)
                        remaining.remove(taskID)
                        continue
                    }
                    // 统一节流的提示扫描，避免重复遍历 AX
                    _ = self.scanPromptsThrottled()
                }
                Thread.sleep(forTimeInterval: 5.0)
            }
        }
    }

    // MARK: - Prepare Pool

    func preparePool(dir: String, count: Int = 2) -> DockPreparePoolOutcome {
        let safeCount = max(1, min(count, Self.maxIdleConvsPerMount))
        _ = lockedUse.ensureUnlockedIfNeeded()
        _ = reconcilePoolWithSidebar(openSidebar: true)
        let resolved = driver.resolveMount(targetDir: dir)
        // 未连接时允许继续：preparePoolSlot 会通过纯 AX 的「添加新文件夹…」自动授权
        let mountDir = resolved.mountDir.isEmpty ? GeminiAXDriver.canonicalPath(dir) : resolved.mountDir
        var created: [String] = []
        var lastError = ""
        PrivateStorage.logMCP(component: "dock", message: "开始预建会话 mount=\(mountDir) count=\(safeCount)", stateDir: logDir)

        for i in 0..<safeCount {
            let existingTitles = loadPool().mounts[mountDir]?.compactMap(\.title) ?? []
            let title = Self.nextSessionTitle(mountDir: mountDir, existingTitles: existingTitles)
            let res = axLock.withLock(highPriority: true) {
                driver.preparePoolSlot(targetDir: mountDir, title: title)
            }
            if res.ok {
                if !res.convID.isEmpty {
                    created.append(res.convID)
                    let now = Date().timeIntervalSince1970
                    mutatePool { store in
                        var slots = store.mounts[mountDir] ?? []
                        if !slots.contains(where: { $0.convID == res.convID }) {
                            slots.append(ConvPoolSlot(
                                convID: res.convID,
                                state: "idle",
                                taskID: nil,
                                reservedUntil: 0,
                                lastUsedAt: now,
                                createdAt: now,
                                title: title
                            ))
                        }
                        store.mounts[mountDir] = slots
                    }
                }
                PrivateStorage.logMCP(component: "dock", message: "预建会话 \(i + 1)/\(safeCount) 成功 conv=\(res.convID)", stateDir: logDir)
            } else {
                lastError = res.error
                PrivateStorage.logMCP(component: "dock", message: "ERROR 预建会话 \(i + 1)/\(safeCount) 失败 code=\(res.code) \(res.error)", stateDir: logDir)
                break
            }
            if i + 1 < safeCount {
                Thread.sleep(forTimeInterval: 1.0)
            }
        }

        let total = poolSlotCount(for: mountDir)
        if created.isEmpty && !lastError.isEmpty {
            return DockPreparePoolOutcome(ok: false, mountDir: mountDir, createdConvIDs: [], totalSlots: total, message: lastError)
        }
        return DockPreparePoolOutcome(
            ok: true,
            mountDir: mountDir,
            createdConvIDs: created,
            totalSlots: total,
            message: "已为 \(mountDir) 预建 \(created.count) 个会话（当前可复用会话共 \(total) 个）"
        )
    }

    // MARK: - Stop Task

    func stopTask(taskID: String) -> (ok: Bool, message: String) {
        dataLock.lock()
        cancelledTasks.insert(taskID)
        let rec = tasks[taskID]
        dataLock.unlock()

        guard var record = rec else {
            return (false, "未找到任务 \(taskID)")
        }
        if !record.convID.isEmpty {
            let stopRes = axLock.withLock(highPriority: true) {
                driver.stopConv(convID: record.convID)
            }
            PrivateStorage.logMCP(component: "dock", message: "停止任务 \(taskID) conv=\(record.convID) ok=\(stopRes.ok) \(stopRes.message)", stateDir: logDir)
            if !record.mountDir.isEmpty {
                releaseConv(mountDir: record.mountDir, convID: record.convID, taskID: taskID)
            }
        }
        let now = Date().timeIntervalSince1970
        record.status = "stopped"
        record.exitCode = 130
        record.message = "已手动停止"
        record.updatedAt = now
        record.finishedAt = now
        upsertTask(record)
        return (true, "已停止任务 \(taskID)")
    }

    private func isCancelled(_ taskID: String) -> Bool {
        dataLock.lock()
        let flag = cancelledTasks.contains(taskID)
        dataLock.unlock()
        return flag
    }

    // MARK: - Dispatch & Followup

    /// 创建任务记录并写入任务书，但不执行。供异步派发先拿到 task_id。
    func prepareDispatchTask(dir: String, brief: String) -> (ok: Bool, taskID: String, message: String) {
        let trimmedDir = dir.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedDir.isEmpty else {
            return (false, "", "缺少 dir 参数")
        }
        let canonDir = GeminiAXDriver.canonicalPath(trimmedDir)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: canonDir, isDirectory: &isDir), isDir.boolValue else {
            return (false, "", "目录不存在：\(canonDir)")
        }
        let trimmedBrief = brief.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBrief.isEmpty else {
            return (false, "", "brief 不能为空")
        }
        guard trimmedBrief.utf8.count <= Self.maxBriefBytes else {
            return (false, "", "brief 超过 1MB 限制")
        }
        let resolvedMount = driver.resolveMount(targetDir: canonDir, idleSlotMounts: idleSlotMounts())
        // 未连接目录先按自身目录记录，真正派发时会自动通过纯 AX 添加并授权
        let mountDir = resolvedMount.mountDir.isEmpty ? canonDir : resolvedMount.mountDir

        let taskID = Self.generateTaskID()
        let taskDir = URL(fileURLWithPath: canonDir, isDirectory: true)
            .appendingPathComponent(".gemini-task", isDirectory: true)
            .appendingPathComponent(taskID, isDirectory: true)
        let briefURL = taskDir.appendingPathComponent("brief.md")
        let resultURL = taskDir.appendingPathComponent("result.md")

        do {
            try FileManager.default.createDirectory(at: taskDir, withIntermediateDirectories: true)
            try trimmedBrief.write(to: briefURL, atomically: true, encoding: .utf8)
        } catch {
            return (false, "", "写入任务书失败：\(error.localizedDescription)")
        }

        let record = DockTaskRecord(
            taskID: taskID,
            dir: canonDir,
            mountDir: mountDir,
            convID: "",
            status: "running",
            exitCode: nil,
            message: "正在派发到 Gemini.app…",
            dispatchMode: "",
            briefPath: briefURL.path,
            resultPath: resultURL.path,
            startedAt: Date().timeIntervalSince1970,
            updatedAt: Date().timeIntervalSince1970,
            finishedAt: nil,
            continueCount: 0,
            autoContinueTotal: 0,
            isFollowup: false,
            resultPreview: nil
        )
        upsertTask(record)
        PrivateStorage.logMCP(component: "dock", message: "异步派发任务 task=\(taskID) dir=\(canonDir) mount=\(mountDir)", stateDir: logDir)
        return (true, taskID, "已创建任务，正在派发")
    }

    /// 创建追问任务记录并写入追问书，但不执行。供异步追问先拿到 task_id。
    func prepareFollowupTask(taskID prevTaskID: String, brief: String) -> (ok: Bool, record: DockTaskRecord?, message: String) {
        guard let prev = task(byID: prevTaskID) else {
            return (false, nil, "未找到历史任务 \(prevTaskID)")
        }
        guard !prev.convID.isEmpty else {
            return (false, nil, "历史任务 \(prevTaskID) 未记录 conv_id，无法同会话追问")
        }
        let trimmedBrief = brief.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBrief.isEmpty, trimmedBrief.utf8.count <= Self.maxBriefBytes else {
            return (false, nil, "追问内容为空或超过 1MB")
        }

        let newTaskID = Self.generateTaskID()
        let taskDir = URL(fileURLWithPath: prev.dir, isDirectory: true)
            .appendingPathComponent(".gemini-task", isDirectory: true)
            .appendingPathComponent(newTaskID, isDirectory: true)
        let briefURL = taskDir.appendingPathComponent("brief.md")
        let resultURL = taskDir.appendingPathComponent("result.md")

        do {
            try FileManager.default.createDirectory(at: taskDir, withIntermediateDirectories: true)
            try trimmedBrief.write(to: briefURL, atomically: true, encoding: .utf8)
        } catch {
            return (false, nil, "写入追问任务书失败：\(error.localizedDescription)")
        }

        let now = Date().timeIntervalSince1970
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
            startedAt: now,
            updatedAt: now,
            finishedAt: nil,
            continueCount: 0,
            autoContinueTotal: 0,
            isFollowup: true,
            resultPreview: nil
        )
        upsertTask(record)
        return (true, record, "正在向原会话追问…")
    }

    private func failExistingTaskIfNeeded(taskID: String?, code: Int, message: String, status: String = "error") {
        guard let taskID, var rec = task(byID: taskID) else { return }
        let now = Date().timeIntervalSince1970
        rec.status = status
        rec.exitCode = code
        rec.message = message
        rec.updatedAt = now
        rec.finishedAt = now
        upsertTask(rec)
    }

    /// 派发前保证该挂载目录至少有一个空闲会话；没有则在 axLock 下原子检查并自动建 1 个。
    private func ensureIdleSession(mountDir: String) -> AXDriverResult {
        axLock.withLock(highPriority: true) {
            let slots = loadPool().mounts[mountDir] ?? []
            if slots.contains(where: { $0.state != "busy" }) {
                return AXDriverResult(ok: true, code: 0, message: "已有空闲会话", mountDir: mountDir)
            }
            guard slots.count < Self.maxIdleConvsPerMount else {
                return AXDriverResult(ok: false, code: 13, error: "挂载 \(mountDir) 的会话都在忙碌，等待空闲会话")
            }
            let existingTitles = slots.compactMap(\.title)
            let title = Self.nextSessionTitle(mountDir: mountDir, existingTitles: existingTitles)
            PrivateStorage.logMCP(component: "dock", message: "[操作] 没有空闲会话，准备新建 \(title)", stateDir: logDir)
            let res = driver.preparePoolSlot(targetDir: mountDir, title: title)
            if !res.ok {
                let reason = res.error.isEmpty ? res.message : res.error
                PrivateStorage.logMCP(component: "dock", message: "ERROR 自动建会话失败：\(reason)", stateDir: logDir)
                return AXDriverResult(ok: false, code: res.code, error: "自动建会话失败：\(reason)")
            }
            if !res.convID.isEmpty {
                let now = Date().timeIntervalSince1970
                mutatePool { store in
                    var list = store.mounts[mountDir] ?? []
                    if !list.contains(where: { $0.convID == res.convID }) {
                        list.append(ConvPoolSlot(convID: res.convID, state: "idle", taskID: nil, reservedUntil: 0, lastUsedAt: now, createdAt: now, title: title))
                    }
                    store.mounts[mountDir] = list
                }
            }
            return res
        }
    }

    func dispatch(
        dir: String,
        brief: String,
        timeoutMin: Double = defaultTimeoutMin,
        allowFolderMenu: Bool = false,
        existingTaskID: String? = nil,
        forceNewConv: Bool = false
    ) -> DockDispatchOutcome {
        let started = Date()
        let trimmedDir = dir.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedDir.isEmpty else {
            failExistingTaskIfNeeded(taskID: existingTaskID, code: 2, message: "缺少 dir 参数")
            return makeErrorOutcome(code: 2, taskID: existingTaskID ?? "", convID: "", dir: dir, mountDir: "", resultPath: "", message: "缺少 dir 参数", started: started)
        }
        let canonDir = GeminiAXDriver.canonicalPath(trimmedDir)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: canonDir, isDirectory: &isDir), isDir.boolValue else {
            let msg = "目录不存在：\(canonDir)"
            failExistingTaskIfNeeded(taskID: existingTaskID, code: 2, message: msg)
            return makeErrorOutcome(code: 2, taskID: existingTaskID ?? "", convID: "", dir: canonDir, mountDir: "", resultPath: "", message: msg, started: started)
        }
        let trimmedBrief = brief.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBrief.isEmpty else {
            failExistingTaskIfNeeded(taskID: existingTaskID, code: 2, message: "brief 不能为空")
            return makeErrorOutcome(code: 2, taskID: existingTaskID ?? "", convID: "", dir: canonDir, mountDir: "", resultPath: "", message: "brief 不能为空", started: started)
        }
        guard trimmedBrief.utf8.count <= Self.maxBriefBytes else {
            failExistingTaskIfNeeded(taskID: existingTaskID, code: 2, message: "brief 超过 1MB 限制")
            return makeErrorOutcome(code: 2, taskID: existingTaskID ?? "", convID: "", dir: canonDir, mountDir: "", resultPath: "", message: "brief 超过 1MB 限制", started: started)
        }
        let clampedTimeoutMin = max(1.0, min(timeoutMin, Self.maxTimeoutMin))

        let existingRecord = existingTaskID.flatMap { task(byID: $0) }
        let mountDir: String
        if let preMount = existingRecord?.mountDir, !preMount.isEmpty {
            mountDir = preMount
        } else {
            let resolvedMount = driver.resolveMount(targetDir: canonDir, idleSlotMounts: idleSlotMounts())
            if !resolvedMount.mountDir.isEmpty {
                mountDir = resolvedMount.mountDir
            } else {
                // 未连接目录：后续 ensureIdleSession -> preparePoolSlot 会自动通过纯 AX 添加并授权该文件夹
                mountDir = canonDir
            }
        }
        // 派发前先对账，清理用户已删除的旧会话，避免把陈旧记录当成可用会话
        _ = lockedUse.ensureUnlockedIfNeeded()
        _ = reconcilePoolWithSidebar(openSidebar: true)
        if !forceNewConv {
            let ensured = ensureIdleSession(mountDir: mountDir)
            guard ensured.ok else {
                failExistingTaskIfNeeded(taskID: existingTaskID, code: ensured.code, message: ensured.error)
                return makeErrorOutcome(code: ensured.code, taskID: existingTaskID ?? "", convID: "", dir: canonDir, mountDir: mountDir, resultPath: existingRecord?.resultPath ?? "", message: ensured.error, started: started)
            }
        }

        // 如果已有预创建任务（异步派发），复用其 taskID 和目录；否则新建。
        let taskID = existingTaskID ?? Self.generateTaskID()
        let taskDir = URL(fileURLWithPath: canonDir, isDirectory: true)
            .appendingPathComponent(".gemini-task", isDirectory: true)
            .appendingPathComponent(taskID, isDirectory: true)
        let briefURL = taskDir.appendingPathComponent("brief.md")
        let resultURL = taskDir.appendingPathComponent("result.md")
        let aliveURL = taskDir.appendingPathComponent(".alive")

        if existingTaskID == nil {
            do {
                try FileManager.default.createDirectory(at: taskDir, withIntermediateDirectories: true)
                try trimmedBrief.write(to: briefURL, atomically: true, encoding: .utf8)
            } catch {
                return makeErrorOutcome(code: 2, taskID: taskID, convID: "", dir: canonDir, mountDir: mountDir, resultPath: resultURL.path, message: "写入任务书失败：\(error.localizedDescription)", started: started)
            }
        }

        let prompt = Self.buildDispatchPrompt(
            taskID: taskID,
            targetDir: canonDir,
            mountDir: mountDir,
            briefPath: briefURL.path,
            resultPath: resultURL.path,
            alivePath: aliveURL.path,
            hostScript: hostScriptPath(for: canonDir)
        )

        var record: DockTaskRecord
        if let existing = task(byID: taskID) {
            record = existing
        } else {
            record = DockTaskRecord(
                taskID: taskID,
                dir: canonDir,
                mountDir: mountDir,
                convID: "",
                status: "running",
                exitCode: nil,
                message: "正在派发到 Gemini.app…",
                dispatchMode: "",
                briefPath: briefURL.path,
                resultPath: resultURL.path,
                startedAt: started.timeIntervalSince1970,
                updatedAt: started.timeIntervalSince1970,
                finishedAt: nil,
                continueCount: 0,
                autoContinueTotal: 0,
                isFollowup: false,
                resultPreview: nil
            )
        }
        // 自动重启只在没有其他运行中任务时进行（异步模式下当前 taskID 尚未发给 Gemini，应排除自身）
        maybeAutoRestartSlowGemini(excludingTaskID: taskID)
        upsertTask(record)
        PrivateStorage.logMCP(component: "dock", message: "派发任务 task=\(taskID) dir=\(canonDir) mount=\(mountDir)", stateDir: logDir)

        // Try dispatch (with pool-busy wait & code == 14 new-conv retry)
        var effectiveAllowMenu = forceNewConv || allowFolderMenu
            || ProcessInfo.processInfo.environment["GEMINI_APP_RUN_ALLOW_FOLDER_MENU"] == "1"
        var dispatchRes = AXDriverResult(ok: false, code: 13, error: "未执行派发")
        let waitSlotDeadline = Date().addingTimeInterval(min(300.0, clampedTimeoutMin * 60.0 * 0.4))

        for attempt in 0..<3 {
            if isCancelled(taskID) {
                failExistingTaskIfNeeded(taskID: taskID, code: 130, message: "任务已取消", status: "stopped")
                return makeErrorOutcome(code: 130, taskID: taskID, convID: "", dir: canonDir, mountDir: mountDir, resultPath: resultURL.path, message: "任务已取消", started: started)
            }

            // 在同一把 axLock 内读取池、派发并立即预占 convID，避免并发派发命中同一会话
            dispatchRes = axLock.withLock(highPriority: true) {
                let pool = loadPool()
                let mountSlots = pool.mounts[mountDir] ?? []
                let preferred = mountSlots.filter { $0.state != "busy" }
                    .sorted { $0.lastUsedAt > $1.lastUsedAt }
                    .map(\.convID)
                let excluded = Set(mountSlots.filter { $0.state == "busy" }.map(\.convID))

                let res = driver.dispatch(
                    targetDir: canonDir,
                    mountDir: mountDir,
                    prompt: prompt,
                    preferredConvIds: preferred,
                    excludedConvIds: excluded,
                    allowFolderMenu: effectiveAllowMenu,
                    skipPostWait: true,
                    forceNewConv: forceNewConv
                )
                if res.ok, !res.convID.isEmpty {
                    _ = reserveConv(mountDir: mountDir, convID: res.convID, taskID: taskID)
                } else if res.maybeSent, !res.convID.isEmpty {
                    _ = reserveConv(mountDir: mountDir, convID: res.convID, taskID: taskID, duration: Self.maybeSentCooldownSec)
                }
                return res
            }

            if dispatchRes.ok {
                break
            }
            if dispatchRes.maybeSent {
                PrivateStorage.logMCP(component: "dock", message: "WARN MAYBE_SENT task=\(taskID) conv=\(dispatchRes.convID) 禁止重派并短暂保护槽位", stateDir: logDir)
                break
            }
            if Self.shouldRetryDispatchWithNewConv(code: dispatchRes.code, maybeSent: dispatchRes.maybeSent, attempt: attempt) {
                // 仅在明确未发出(maybeSent == false)时才允许新建会话重派
                PrivateStorage.logMCP(component: "dock", message: "WARN task=\(taskID) 发送失败(code=14)，尝试新建会话重派", stateDir: logDir)
                effectiveAllowMenu = true
                continue
            }
            if dispatchRes.code == 13 && !dispatchRes.poolAllBusy && !dispatchRes.maybeSent && attempt == 0 {
                // 池中旧会话找不到/不匹配时，自动新建一个挂载目录的会话重派
                PrivateStorage.logMCP(component: "dock", message: "WARN task=\(taskID) 未找到可复用会话(code=13)，尝试新建会话重派", stateDir: logDir)
                effectiveAllowMenu = true
                continue
            }
            if dispatchRes.code == 13 && dispatchRes.poolAllBusy && Date() < waitSlotDeadline {
                PrivateStorage.logMCP(component: "dock", message: "会话全忙 task=\(taskID)，等待空闲会话…", stateDir: logDir)
                record.message = "所有会话都在忙碌，等待空闲会话…"
                record.updatedAt = Date().timeIntervalSince1970
                upsertTask(record)
                Thread.sleep(forTimeInterval: 5.0)
                continue
            }
            break
        }

        guard dispatchRes.ok else {
            let now = Date().timeIntervalSince1970
            record.status = "error"
            record.exitCode = dispatchRes.code
            record.message = dispatchRes.error
            record.updatedAt = now
            record.finishedAt = now
            upsertTask(record)
            PrivateStorage.logMCP(component: "dock", message: "ERROR 派发失败 task=\(taskID) code=\(dispatchRes.code) \(dispatchRes.error)", stateDir: logDir)
            return makeErrorOutcome(code: dispatchRes.code, taskID: taskID, convID: dispatchRes.convID, dir: canonDir, mountDir: mountDir, resultPath: resultURL.path, message: dispatchRes.error, started: started)
        }

        let convID = dispatchRes.convID
        record.convID = convID
        record.dispatchMode = dispatchRes.dispatchMode
        record.message = "已派发至 Gemini，等待执行结果…"
        record.updatedAt = Date().timeIntervalSince1970
        upsertTask(record)

        defer {
            if !convID.isEmpty {
                releaseConv(mountDir: mountDir, convID: convID, taskID: taskID)
            }
        }

        return pollUntilDone(
            record: &record,
            resultURL: resultURL,
            aliveURL: aliveURL,
            baseTimeoutSec: clampedTimeoutMin * 60.0,
            started: started
        )
    }

    func followup(
        taskID prevTaskID: String,
        brief: String,
        timeoutMin: Double = defaultTimeoutMin,
        existingTaskID: String? = nil
    ) -> DockDispatchOutcome {
        let started = Date()
        guard let prev = task(byID: prevTaskID) else {
            return makeErrorOutcome(code: 2, taskID: prevTaskID, convID: "", dir: "", mountDir: "", resultPath: "", message: "未找到历史任务 \(prevTaskID)", started: started)
        }
        guard !prev.convID.isEmpty else {
            return makeErrorOutcome(code: 18, taskID: prevTaskID, convID: "", dir: prev.dir, mountDir: prev.mountDir, resultPath: "", message: "历史任务 \(prevTaskID) 未记录 conv_id，无法同会话追问", started: started)
        }
        let trimmedBrief = brief.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBrief.isEmpty, trimmedBrief.utf8.count <= Self.maxBriefBytes else {
            return makeErrorOutcome(code: 2, taskID: prevTaskID, convID: prev.convID, dir: prev.dir, mountDir: prev.mountDir, resultPath: "", message: "追问内容为空或超过 1MB", started: started)
        }

        let newTaskID = existingTaskID ?? Self.generateTaskID()
        let taskDir = URL(fileURLWithPath: prev.dir, isDirectory: true)
            .appendingPathComponent(".gemini-task", isDirectory: true)
            .appendingPathComponent(newTaskID, isDirectory: true)
        let briefURL = taskDir.appendingPathComponent("brief.md")
        let resultURL = taskDir.appendingPathComponent("result.md")
        let aliveURL = taskDir.appendingPathComponent(".alive")

        if existingTaskID == nil {
            do {
                try FileManager.default.createDirectory(at: taskDir, withIntermediateDirectories: true)
                try trimmedBrief.write(to: briefURL, atomically: true, encoding: .utf8)
            } catch {
                return makeErrorOutcome(code: 2, taskID: newTaskID, convID: prev.convID, dir: prev.dir, mountDir: prev.mountDir, resultPath: resultURL.path, message: "写入追问任务书失败：\(error.localizedDescription)", started: started)
            }
        }

        let prompt = Self.buildFollowupPrompt(
            taskID: newTaskID,
            targetDir: prev.dir,
            mountDir: prev.mountDir,
            briefPath: briefURL.path,
            resultPath: resultURL.path,
            hostScript: hostScriptPath(for: prev.dir)
        )

        var record: DockTaskRecord
        if let existing = task(byID: newTaskID) {
            record = existing
        } else {
            record = DockTaskRecord(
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
                startedAt: started.timeIntervalSince1970,
                updatedAt: started.timeIntervalSince1970,
                finishedAt: nil,
                continueCount: 0,
                autoContinueTotal: 0,
                isFollowup: true,
                resultPreview: nil
            )
        }
        upsertTask(record)

        // 槽位预占与发送必须在同一把 axLock 内，避免与并发 dispatch 的「选槽→发送→预占」交错
        _ = lockedUse.ensureUnlockedIfNeeded()
        var reservationAcquired = false
        var reservationHolder: String?
        var keepMaybeSentCooldown = false
        defer {
            if reservationAcquired && !keepMaybeSentCooldown {
                releaseConv(mountDir: prev.mountDir, convID: prev.convID, taskID: newTaskID)
            }
        }

        var sendRes = axLock.withLock(highPriority: true) {
            let reservation = reserveConv(mountDir: prev.mountDir, convID: prev.convID, taskID: newTaskID)
            reservationAcquired = reservation.acquired
            guard reservation.acquired else {
                reservationHolder = reservation.holderTaskID
                return AXDriverResult(ok: false, code: 13, error: "", convID: prev.convID)
            }
            return driver.continueConv(convID: prev.convID, mountDir: prev.mountDir, prompt: prompt)
        }
        guard reservationAcquired else {
            let holder = reservationHolder ?? "其他任务"
            let errMsg = "会话 \(prev.convID) 正在被任务 \(holder) 占用，请等待其完成后再追问"
            let now = Date().timeIntervalSince1970
            record.status = "error"
            record.exitCode = 13
            record.message = errMsg
            record.updatedAt = now
            record.finishedAt = now
            upsertTask(record)
            PrivateStorage.logMCP(component: "dock", message: "WARN 追问被互斥拦截 task=\(newTaskID) conv=\(prev.convID) holder=\(holder)", stateDir: logDir)
            return makeErrorOutcome(code: 13, taskID: newTaskID, convID: prev.convID, dir: prev.dir, mountDir: prev.mountDir, resultPath: resultURL.path, message: errMsg, started: started)
        }

        // 若原会话刚写完 DONE 还在收尾聊天回复，保留槽位并最多等待 60 秒待其空闲后再发
        var waitedForBusy = false
        if Self.shouldWaitForFollowupSend(sendRes) {
            let waitStart = Date()
            let waitDeadline = waitStart.addingTimeInterval(Self.followupBusyWaitSec)
            waitedForBusy = true
            record.message = "原会话仍在收尾中，等待空闲后发送追问…"
            record.updatedAt = waitStart.timeIntervalSince1970
            upsertTask(record)
            PrivateStorage.logMCP(component: "dock", message: "追问目标会话仍在进行中，最多等待 \(Int(Self.followupBusyWaitSec)) 秒 task=\(newTaskID) conv=\(prev.convID)", stateDir: logDir)

            while Self.shouldWaitForFollowupSend(sendRes) && Date() < waitDeadline {
                if isCancelled(newTaskID) {
                    failExistingTaskIfNeeded(taskID: newTaskID, code: 130, message: "任务已被用户停止", status: "stopped")
                    return makeErrorOutcome(code: 130, taskID: newTaskID, convID: prev.convID, dir: prev.dir, mountDir: prev.mountDir, resultPath: resultURL.path, message: "任务已被用户停止", started: started)
                }
                let sleepSec = min(Self.followupBusyPollSec, max(0.1, waitDeadline.timeIntervalSinceNow))
                Thread.sleep(forTimeInterval: sleepSec)
                if isCancelled(newTaskID) {
                    failExistingTaskIfNeeded(taskID: newTaskID, code: 130, message: "任务已被用户停止", status: "stopped")
                    return makeErrorOutcome(code: 130, taskID: newTaskID, convID: prev.convID, dir: prev.dir, mountDir: prev.mountDir, resultPath: resultURL.path, message: "任务已被用户停止", started: started)
                }
                sendRes = axLock.withLock(highPriority: true) {
                    driver.continueConv(convID: prev.convID, mountDir: prev.mountDir, prompt: prompt)
                }
            }
            if sendRes.ok && sendRes.continued {
                let waitedSec = Int(Date().timeIntervalSince(waitStart))
                PrivateStorage.logMCP(component: "dock", message: "追问等待 \(waitedSec)s 后会话空闲，已发出 task=\(newTaskID) conv=\(prev.convID)", stateDir: logDir)
            }
        }

        guard sendRes.ok && sendRes.continued else {
            if sendRes.maybeSent {
                keepMaybeSentCooldown = true
                _ = reserveConv(mountDir: prev.mountDir, convID: prev.convID, taskID: newTaskID, duration: Self.maybeSentCooldownSec)
                PrivateStorage.logMCP(component: "dock", message: "WARN MAYBE_SENT followup task=\(newTaskID) conv=\(prev.convID) 短暂保护槽位", stateDir: logDir)
            }
            let errCode = sendRes.ok ? 18 : sendRes.code
            let baseErrMsg = sendRes.error.isEmpty ? sendRes.message : sendRes.error
            let errMsg = (waitedForBusy && Self.shouldWaitForFollowupSend(sendRes))
                ? "等待 \(Int(Self.followupBusyWaitSec)) 秒后会话仍在进行中：\(baseErrMsg)"
                : baseErrMsg
            let now = Date().timeIntervalSince1970
            record.status = "error"
            record.exitCode = errCode
            record.message = errMsg
            record.updatedAt = now
            record.finishedAt = now
            upsertTask(record)
            return makeErrorOutcome(code: errCode, taskID: newTaskID, convID: prev.convID, dir: prev.dir, mountDir: prev.mountDir, resultPath: resultURL.path, message: errMsg, started: started)
        }

        record.message = "已发送追问，等待执行结果…"
        record.updatedAt = Date().timeIntervalSince1970
        upsertTask(record)

        let clampedTimeoutMin = max(1.0, min(timeoutMin, Self.maxTimeoutMin))
        return pollUntilDone(
            record: &record,
            resultURL: resultURL,
            aliveURL: aliveURL,
            baseTimeoutSec: clampedTimeoutMin * 60.0,
            started: started
        )
    }

    // MARK: - Polling, Auto-Continue & Health Monitoring

    private func pollUntilDone(
        record: inout DockTaskRecord,
        resultURL: URL,
        aliveURL: URL,
        baseTimeoutSec: TimeInterval,
        started: Date
    ) -> DockDispatchOutcome {
        let maxDeadline = started.addingTimeInterval(baseTimeoutSec * Self.maxTimeoutMultiplier)
        var deadline = started.addingTimeInterval(baseTimeoutSec)
        // 首次提示检查约 3 秒后；完整会话检查约 10 秒后
        var lastStatusCheck = Date().addingTimeInterval(-(Self.convStatusIntervalSec - 10.0))
        var lastPromptCheck = Date().addingTimeInterval(-(Self.promptCheckIntervalSec - 3.0))
        var lastActivityAt = started
        var lastResultSize: Int64 = -1
        var lastResultSignature: String?
        var lastAliveMtime: TimeInterval = 0
        var needsAttentionSince: Date? = nil
        var noProgressContinues = 0
        var totalContinues = 0

        while true {
            if isCancelled(record.taskID) {
                return makeErrorOutcome(code: 130, taskID: record.taskID, convID: record.convID, dir: record.dir, mountDir: record.mountDir, resultPath: resultURL.path, message: "任务已被用户停止", started: started)
            }

            // 1. Check result.md for DONE（只有文件变化时才读取）
            let resultSignature = Self.fileSignature(resultURL)
            if resultSignature != lastResultSignature {
                lastResultSignature = resultSignature
            if resultSignature != "missing",
               let data = try? Data(contentsOf: resultURL),
               let content = String(data: data, encoding: .utf8) {
                let sz = Int64(data.count)
                if sz != lastResultSize {
                    lastResultSize = sz
                    lastActivityAt = Date()
                    noProgressContinues = 0
                }
                if Self.resultHasDoneMarker(content) {
                    let trimmed = Self.trimResultContent(content)
                    let now = Date().timeIntervalSince1970
                    record.status = "done"
                    record.exitCode = 0
                    record.message = "任务已完成"
                    record.updatedAt = now
                    record.finishedAt = now
                    record.resultPreview = String(trimmed.prefix(4000))
                    upsertTask(record)
                    PrivateStorage.logMCP(component: "dock", message: "任务完成 task=\(record.taskID) elapsed=\(Int(Date().timeIntervalSince(started)))s", stateDir: logDir)
                    return DockDispatchOutcome(
                        ok: true,
                        code: 0,
                        taskID: record.taskID,
                        convID: record.convID,
                        dir: record.dir,
                        mountDir: record.mountDir,
                        resultPath: resultURL.path,
                        resultContent: trimmed,
                        message: "任务已完成",
                        elapsedSec: Date().timeIntervalSince(started)
                    )
                }
            }
            }

            // 2. Check .alive heartbeat
            if let attrs = try? FileManager.default.attributesOfItem(atPath: aliveURL.path),
               let mdate = attrs[.modificationDate] as? Date,
               mdate.timeIntervalSince1970 > lastAliveMtime {
                lastAliveMtime = mdate.timeIntervalSince1970
                lastActivityAt = Date()
                noProgressContinues = 0
            }

            // 3. Timeout check (with active extension)
            let nowDate = Date()
            if nowDate >= deadline {
                if nowDate.timeIntervalSince(lastActivityAt) <= Self.extendActiveWindowSec && deadline < maxDeadline {
                    deadline = min(maxDeadline, deadline.addingTimeInterval(Self.extendStepSec))
                    PrivateStorage.logMCP(component: "dock", message: "任务活跃自动延期 task=\(record.taskID)", stateDir: logDir)
                } else {
                    let now = nowDate.timeIntervalSince1970
                    record.status = "timeout"
                    record.exitCode = 124
                    record.message = "等待结果超时（未检测到 DONE）"
                    record.updatedAt = now
                    record.finishedAt = now
                    upsertTask(record)
                    PrivateStorage.logMCP(component: "dock", message: "WARN 任务超时 task=\(record.taskID)", stateDir: logDir)
                    return makeErrorOutcome(code: 124, taskID: record.taskID, convID: record.convID, dir: record.dir, mountDir: record.mountDir, resultPath: resultURL.path, message: "等待结果超时（未检测到 DONE）", started: started)
                }
            }

            // 4a. 频繁但轻量的提示检查：只看当前窗口，不滚动侧边栏
            if nowDate.timeIntervalSince(lastPromptCheck) >= Self.promptCheckIntervalSec {
                lastPromptCheck = nowDate
                if let allowedTool = scanPromptsThrottled() {
                    PrivateStorage.logMCP(component: "dock", message: "[操作] 自动允许工具确认 tool=\(allowedTool) task=\(record.taskID)", stateDir: logDir)
                    lastActivityAt = Date()
                    needsAttentionSince = nil
                }
            }

            // 4b. 定期完整会话状态检查（可能滚动侧边栏）
            if !record.convID.isEmpty && nowDate.timeIntervalSince(lastStatusCheck) >= Self.convStatusIntervalSec {
                lastStatusCheck = nowDate
                let t0 = CFAbsoluteTimeGetCurrent()
                let st = axLock.withLock(highPriority: false) {
                    driver.convStatus(convID: record.convID, allowToolConfirmation: true)
                }
                let latency = CFAbsoluteTimeGetCurrent() - t0
                recordConvStatusLatency(latency)

                if let allowedTool = st.toolAllowed {
                    PrivateStorage.logMCP(component: "dock", message: "[操作] 自动允许工具确认 tool=\(allowedTool) task=\(record.taskID)", stateDir: logDir)
                    lastActivityAt = Date()
                    needsAttentionSince = nil
                } else if !st.ok && st.code == 10 {
                    let now = Date().timeIntervalSince1970
                    record.status = "error"
                    record.exitCode = 10
                    record.message = st.error
                    record.updatedAt = now
                    record.finishedAt = now
                    upsertTask(record)
                    return makeErrorOutcome(code: 10, taskID: record.taskID, convID: record.convID, dir: record.dir, mountDir: record.mountDir, resultPath: resultURL.path, message: st.error, started: started)
                } else if st.ok && !st.convFound && st.geminiRunning {
                    let now = Date().timeIntervalSince1970
                    record.status = "error"
                    record.exitCode = 19
                    record.message = "会话在侧边栏中丢失（conv=\(record.convID)）"
                    record.updatedAt = now
                    record.finishedAt = now
                    upsertTask(record)
                    return makeErrorOutcome(code: 19, taskID: record.taskID, convID: record.convID, dir: record.dir, mountDir: record.mountDir, resultPath: resultURL.path, message: record.message, started: started)
                } else if st.needsAttention {
                    if needsAttentionSince == nil { needsAttentionSince = Date() }
                    record.message = "会话需要注意（等待 Gemini.app 确认）…"
                    record.updatedAt = Date().timeIntervalSince1970
                    upsertTask(record)
                    if let since = needsAttentionSince, Date().timeIntervalSince(since) >= Self.needsAttentionFailSec {
                        let now = Date().timeIntervalSince1970
                        record.status = "error"
                        record.exitCode = 17
                        record.message = "会话长时间处于「需要注意」状态超过 5 分钟"
                        record.updatedAt = now
                        record.finishedAt = now
                        upsertTask(record)
                        return makeErrorOutcome(code: 17, taskID: record.taskID, convID: record.convID, dir: record.dir, mountDir: record.mountDir, resultPath: resultURL.path, message: record.message, started: started)
                    }
                } else if st.inProgress {
                    needsAttentionSince = nil
                    lastActivityAt = Date()
                    if record.message != "Gemini 正在执行中…" {
                        record.message = "Gemini 正在执行中…"
                        record.updatedAt = Date().timeIntervalSince1970
                        upsertTask(record)
                    }
                } else {
                    // Conversation stopped without writing DONE -> auto-continue
                    needsAttentionSince = nil
                    if noProgressContinues >= Self.maxContinueCount || totalContinues >= Self.maxTotalContinueCount {
                        let now = Date().timeIntervalSince1970
                        record.status = "error"
                        record.exitCode = 16
                        record.message = "会话停止且未写入 DONE，自动续跑次数已用尽"
                        record.updatedAt = now
                        record.finishedAt = now
                        upsertTask(record)
                        return makeErrorOutcome(code: 16, taskID: record.taskID, convID: record.convID, dir: record.dir, mountDir: record.mountDir, resultPath: resultURL.path, message: record.message, started: started)
                    }
                    let contPrompt = Self.buildContinuePrompt(resultPath: resultURL.path, mountDir: record.mountDir)
                    let contRes = axLock.withLock(highPriority: false) {
                        driver.continueConv(convID: record.convID, mountDir: record.mountDir, prompt: contPrompt)
                    }
                    if contRes.continued {
                        noProgressContinues += 1
                        totalContinues += 1
                        record.continueCount = noProgressContinues
                        record.autoContinueTotal = totalContinues
                        record.message = "已自动续跑（第 \(totalContinues) 次），等待结果…"
                        record.updatedAt = Date().timeIntervalSince1970
                        upsertTask(record)
                        PrivateStorage.logMCP(component: "dock", message: "自动续跑 task=\(record.taskID) count=\(totalContinues)", stateDir: logDir)
                    }
                }
            }

            Thread.sleep(forTimeInterval: Self.pollSleepSec)
        }
    }

    private func recordConvStatusLatency(_ sec: Double) {
        dataLock.lock()
        convStatusLatencies.append(sec)
        if convStatusLatencies.count > Self.slowConvStatusWindow {
            convStatusLatencies.removeFirst(convStatusLatencies.count - Self.slowConvStatusWindow)
        }
        dataLock.unlock()
    }

    /// 判断除当前任务外是否没有其他运行中任务，用于慢响应/超长运行自动重启判定。
    func hasOtherRunningTasks(excludingTaskID: String?) -> Bool {
        dataLock.lock()
        defer { dataLock.unlock() }
        return tasks.values.contains { $0.taskID != excludingTaskID && $0.status == "running" }
    }

    private func maybeAutoRestartSlowGemini(excludingTaskID: String?) {
        let now = Date().timeIntervalSince1970
        dataLock.lock()
        let recent = convStatusLatencies
        let lastRestart = lastAutoRestartAt
        let anyOtherRunning = tasks.values.contains { $0.taskID != excludingTaskID && $0.status == "running" }
        dataLock.unlock()

        // 有其他任务在跑时绝不能重启 Gemini，否则会打断任务
        guard !anyOtherRunning, now - lastRestart >= Self.appRestartCooldownSec else { return }

        var shouldRestart = false
        if recent.count >= Self.slowConvStatusWindow {
            let sorted = recent.sorted()
            let median = sorted[sorted.count / 2]
            if median >= Self.slowConvStatusMedianSec {
                shouldRestart = true
            }
        }
        if !shouldRestart,
           let app = NSRunningApplication.runningApplications(withBundleIdentifier: GeminiAXDriver.geminiBundleID).first,
           let launchDate = app.launchDate,
           Date().timeIntervalSince(launchDate) >= Self.appMaxUptimeSec {
            shouldRestart = true
        }
        guard shouldRestart else { return }

        axLock.withLock(highPriority: true) {
            let isFrontmost = driver.isGeminiFrontmost()
            let draft = driver.currentWindowUnsentDraft()
            if let skipReason = Self.shouldSkipAutoRestart(isFrontmost: isFrontmost, unsentDraft: draft) {
                if let draft, GeminiAXDriver.isNonEmptyDraft(draft) {
                    let backupURL = stateDir.appendingPathComponent("draft-backup-\(Int(now)).txt")
                    try? PrivateStorage.writePrivateText(draft, to: backupURL)
                    PrivateStorage.logMCP(component: "dock", message: "跳过自动重启（\(skipReason)，已备份草稿到 \(backupURL.lastPathComponent)）", stateDir: logDir)
                } else {
                    PrivateStorage.logMCP(component: "dock", message: "跳过自动重启（\(skipReason)）", stateDir: logDir)
                }
                return
            }

            dataLock.lock()
            lastAutoRestartAt = now
            convStatusLatencies.removeAll()
            dataLock.unlock()

            PrivateStorage.logMCP(component: "dock", message: "检测到 Gemini.app 响应变慢或连续运行超 20 小时，后台自动重启", stateDir: logDir)
            if let app = NSRunningApplication.runningApplications(withBundleIdentifier: GeminiAXDriver.geminiBundleID).first {
                app.terminate()
                let waitUntil = Date().addingTimeInterval(6.0)
                while !app.isTerminated && Date() < waitUntil {
                    Thread.sleep(forTimeInterval: 0.2)
                }
            }
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            proc.arguments = ["-g", "-j", "-a", GeminiAXDriver.geminiAppPath]
            try? proc.run()
            proc.waitUntilExit()
            Thread.sleep(forTimeInterval: 1.5)
        }
    }

    private func makeErrorOutcome(
        code: Int,
        taskID: String,
        convID: String,
        dir: String,
        mountDir: String,
        resultPath: String,
        message: String,
        started: Date
    ) -> DockDispatchOutcome {
        DockDispatchOutcome(
            ok: false,
            code: code,
            taskID: taskID,
            convID: convID,
            dir: dir,
            mountDir: mountDir,
            resultPath: resultPath,
            resultContent: "",
            message: message,
            elapsedSec: Date().timeIntervalSince(started)
        )
    }
}
