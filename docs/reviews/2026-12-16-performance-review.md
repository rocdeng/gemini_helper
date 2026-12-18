# Gemini Helper 性能与 CPU 占用排查报告

对 `app/` 下的核心 Swift 模块（`main.swift`、`Dock/DockView.swift`、`Dock/GeminiAXDriver.swift`、`Dock/DockOrchestrator.swift`、`Command/CommandRunner.swift`、`Server/LocalHTTPServer.swift`、`Bridge/main.swift`）做了全量只读排查。

结论上，当前最大的常驻 CPU 与主线程卡顿来源并不是业务逻辑本身，而是**多个常驻定时器在空闲/窗口隐藏时仍反复全量读盘与解析 JSON**、**SwiftUI `body` 渲染路径中同步执行磁盘 I/O 与 `realpath`**，以及 **Accessibility (AX) 弹窗扫描的重复全树遍历与逐节点重编译正则**。

以下按收益与影响程度分为 **P0（高优先）**、**P1（中优先）**、**P2（低优先/边界场景）** 三个级别给出定位与具体改法。

---

## P0：核心热点（持续空转 CPU、主线程阻塞、高频磁盘/IPC 开销）

### 1. `DockController.refresh()` 每 1.5 秒在 `@MainActor` 无条件全量读日志并重解析 JSON
- **位置**：`app/main.swift:224-280`（`refresh()`、`refreshLogs()`、`refreshConnection()`）
- **根因**：
  - `DockController.init()` 启动了 1.5 秒重复定时器，**无论主窗口是否打开、无论日志文件是否变化**，都会在 `@MainActor` 上执行：
    1. `refreshLogs()`（`app/main.swift:235`）：每次整文件读取 `request-log.jsonl`，按行拆分后对**全部历史记录**重新调用 `CommandLog.parse`——内部会对每条记录跑 `JSONSerialization.jsonObject` + `JSONSerialization.data(withJSONObject:options:[.prettyPrinted,.sortedKeys])` 格式化，再整体赋值 `@Published records` 触发 SwiftUI 全量 diff。
    2. `refreshConnection()`（`app/main.swift:265`）：每次把**整个 `mcp.log`（最大 5 MB 轮转上限）**完整读入 UTF-8 `String` 并按行分割，只为了检查末尾 200 行。（同文件的 `MCPLogController.refresh()` 已实现了 `size-mtime` 签名跳过 + `readTail(maxBytes: 256 * 1024)`，但 `DockController` 没复用这套策略。）
- **优化建议**：
  - 给 `refreshLogs()` 和 `refreshConnection()` 都加上 `(fileSize, mtime)` 签名缓存，文件未变化时直接 `return`（仅做一次 `stat`）。
  - `refreshConnection()` 改为直接读取 `mcp.log` 尾部固定字节（如 `readTail(maxBytes: 64 * 1024)`），不要整文件读 5 MB。
  - `refreshLogs()` 在文件仅追加时支持按字节偏移增量解析新行，或将解析移到后台队列，仅在结果变化时切回 `@MainActor` 更新 `records`；窗口隐藏时可进一步降频或暂停 UI 列表刷新。

### 2. SwiftUI `body` 渲染期间对每一行同步读磁盘与调用 `realpath`
- **位置**：
  - `app/main.swift:193-204, 1174`（`isPermanentlyAllowed(_:)`）
  - `app/Dock/DockView.swift:49-70, 327, 573, 588, 608-611, 682`（`filteredTasks`、`readBriefText(for:)`、`readResultText(for:)`）
- **根因**：
  - `app/main.swift:1174`：列表里每一张 `RecordRowCard` 在渲染时都调用 `controller.isPermanentlyAllowed(record)` → `permission(cwd:executable:)`，同步从磁盘读取并 JSON 解析 `permissions.json`。鼠标在列表上滑动改变 `hoveredID`，或 1.5 秒定时刷新时，都会在主线程触发 `N` 次磁盘读 + JSON 反序列化。
  - `app/Dock/DockView.swift:611, 682`：`ForEach(dock.filteredTasks)` 为每张任务卡片同步调用 `dock.readBriefText(for: task)`（`Data(contentsOf:)` 读 `brief.md`）；右侧详情区也直接在 `body` 里同步读 `brief.md` 和 `result.md`。每次鼠标 hover 切换 `hoveredTaskID` 都会重新读一遍所有可见任务的 `brief.md`。
  - `app/Dock/DockView.swift:49`：`filteredTasks` 是计算属性，内部对 `selectedFolder` 和每个任务的 `mountDir`/`dir` 调用 `GeminiAXDriver.canonicalPath`（底层为 `realpath` 系统调用），且在单次 `body` 求值中被多次调用（`573` 行 `count`、`588` 行 `isEmpty`、`608` 行 `ForEach`、`64` 行 `selectedTask`）。
- **优化建议**：
  - `DockController` 维护一份内存缓存的权限表（`[PermissionKey: Bool]`），仅在 `permissions.json` 的 `mtime/size` 变化或审批操作写入时更新，`isPermanentlyAllowed` 改为纯内存 O(1) 查询。
  - `ClaudeDockController` 缓存每个 `taskID` 对应的 `briefSummary`、完整 `briefText` 和 `resultText`（按文件 `mtime` 或任务状态变更失效，在后台队列加载），禁止在 `body` 内做同步 `Data(contentsOf:)`。
  - `filteredTasks` 改为仅在 `tasks` 或 `selectedFolder` 变化时重新计算并缓存，同时对 `canonicalPath` 结果做路径字典缓存，避免反复 `realpath`。

### 3. Accessibility (AX) 弹窗扫描的重叠轮询、双次全树遍历与逐节点重编译正则
- **位置**：
  - `app/Dock/GeminiAXDriver.swift:306, 2183, 2281-2287`（`toolConfirmationName`、`allowPendingPromptsInMainWindow`、`performAllowNetworkAccess`、`performAllowToolConfirmation`）
  - `app/Dock/DockOrchestrator.swift:472, 564, 1240`（`allowPendingPromptsInMainWindow` 的三处调用）
  - `app/Dock/DockView.swift`（`promptWatchTimer`）
- **根因**：
  - **三路并发重叠扫描**：`allowPendingPromptsInMainWindow()` 同时被 `ClaudeDockController.promptWatchTimer`（任务运行或 Gemini 在前台时每 5 秒一次，空闲每 30 秒一次）、`DockOrchestrator.pollUntilDone`（每 10 秒一次，`1240` 行）、`DockOrchestrator.startRecoveryMonitor`（每个恢复任务每 5 秒一次，`564` 行）独立驱动，彼此没有节流/去重。
  - **双次全窗口遍历（含侧边栏）**：每次调用会先执行 `performAllowNetworkAccess(mw)`，再执行 `performAllowToolConfirmation(mw)`，两者都对**整个主窗口**执行 `axFindAll(window, maxDepth: 18)`（把包含几十上百条历史会话的侧边栏 `AXOutline` 也完整扫两遍），而不是限定在 `findContentContainer(mw)` 内单次遍历。
  - **高昂的 Mach IPC 倍增**：每次 `axString(el, attr)` 都是一次同步 Mach IPC（`AXUIElementCopyAttributeValue`）跨进程发往 `Gemini.app`。两个扫描函数对匹配到的文本节点各查 3 个属性，单次扫描即可产生数百至上千次跨进程 IPC，同时推高 `Gemini Helper` 和 `Gemini.app` 双方的 CPU。
  - **逐节点重复编译正则**：`GeminiAXDriver.toolConfirmationName(_ text:)`（`306` 行）每次调用都会新创建 **2 个 `NSRegularExpression` 对象**，并在 `2281` / `2287` 行中对窗口内每个 `AXStaticText`/`AXHeading` 节点的最多 3 个属性反复调用。
  - **重复遍历正文树**：`continueConv` 路径中连续调用 `conversationMatchesMountDir` 和 `conversationBodyHasMountPath`，会紧挨着把深度 20 的正文 AX 树完整遍历两次。
- **优化建议**：
  - 将 `toolConfirmationName` 内的两个 `NSRegularExpression` 立即提升为 `private static let` 预编译常量（改动最小、立竿见影）。
  - 把 `performAllowNetworkAccess` 与 `performAllowToolConfirmation` 合并为**单次遍历**，且仅扫描 `findContentContainer(mw)`（跳过侧边栏 `AXOutline`）；对单个节点批量拉取属性（`AXUIElementCopyMultipleAttributeValues`）以减少 60%+ Mach IPC 次数。
  - 在 `DockOrchestrator` 侧给 `allowPendingPromptsInMainWindow()` 加统一节流（如距上次扫描不足 4 秒直接跳过），避免 `promptWatchTimer`、`pollUntilDone` 和 `startRecoveryMonitor` 重复叠加扫描。
  - `continueConv` 复⽤单次 `collectNonSidebarTexts` 的结果完成挂载目录校验。

### 4. `ClaudeDockController.refreshEnvironment()` 每 10 秒在主线程解析安全作用域书签与加锁读盘
- **位置**：`app/Dock/DockView.swift:94-96, 134-150`
- **根因**：
  - `ClaudeDockController` 启动了 10 秒周期的定时器，在 `@MainActor` 上调用 `refreshEnvironment()` → `orchestrator.driver.check()` → `readAuthorizedConnectedFolders()`。
  - 该链路会同步读取 `com.google.GeminiMacOS.plist`，对其中每个已授权目录调用 `URL(resolvingBookmarkData:...)`（较重的 CoreServices/Security-Scoped Bookmark 解析）和 `realpath`，同时调用 `orchestrator.allPoolSlotCounts()`（获取 `flock` 文件锁并反序列化 `conv_pool.json`）。
  - 即使窗口关闭或停留在「本机命令」页签，每 10 秒仍会执行一次。
- **优化建议**：
  - 将 `driver.check()` 与 `allPoolSlotCounts()` 全部移到后台队列执行，仅把最终结果写回 `@MainActor`；并对 `com.google.GeminiMacOS.plist` 做 `mtime/size` 缓存，plist 未变化时直接复用已解析的目录列表，无需每 10 秒重解 Bookmark。
  - 主窗口隐藏时停止或显著拉长该定时器间隔（窗口重新显示时立即触发一次刷新）。

---

## P1：中等优化项（空闲唤醒、磁盘写放大、渲染帧率浪费）

### 5. `AppDelegate` 0.4 秒永不停止的轮询定时器（阻止 macOS App Nap）
- **位置**：`app/main.swift:1825, 1899`（`updatePresentation()`）
- **根因**：
  - 使用 `Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true)` 永久以 2.5 次/秒频率唤醒主线程执行 `updatePresentation()`，每次都会重算并赋值菜单栏和状态栏标题。
  - 这种高频短周期定时器会阻止 macOS 的 Timer Coalescing 与 App Nap，导致进程即便完全空闲也持续产生 CPU 唤醒和耗电。
- **优化建议**：
  - 移除 0.4 秒轮询定时器，改为通过 Combine 订阅 `controller.$pending`、`controller.$isRunning`、`controller.$status` 以及 `dock.$tasks` 的状态变更，仅在状态真正变化时调用 `updatePresentation()`。

### 6. `DockOrchestrator.pollUntilDone` 的磁盘写放大与重复全量读 `result.md`
- **位置**：`app/Dock/DockOrchestrator.swift:1149-1280`
- **根因**：
  - 每 2 秒（`pollSleepSec = 2.0`）直接 `Data(contentsOf:)` 全量读取并 UTF-8 解码整个 `result.md`，即使文件大小和修改时间毫无变化。
  - 每 30 秒（`convStatusIntervalSec = 30.0`）当检测到 `st.inProgress == true` 时，无条件执行 `record.message = "Gemini 正在执行中…"` 并调用 `upsertTask(record)`。即便 `message` 与原先完全一致，也会触发：最多 80 条 `DockTaskRecord`（每条含最高 4KB `resultPreview`）的完整 JSON 编码、原子写 `tasks.json` 到磁盘、广播 `taskChangedCond`、切到 `@MainActor` 再次 `flock` + 解码 `conv_pool.json` 并重绘整个 `DockView`。
- **优化建议**：
  - 轮询 `result.md` 前先 `stat` 检查 `(size, mtime)`，无变化直接跳过读取与解码。
  - `upsertTask` 或 30 秒状态更新前先比较关键字段（`status`、`message` 等）是否真正发生变化，未变化时不落盘、不广播通知。

### 7. 高风险审批弹窗使用 60–120fps `TimelineView(.animation)` 持续重绘模糊边框
- **位置**：`app/main.swift:1504`
- **根因**：
  - 当 `pending.isHighRisk` 为 `true` 时，`ApprovalView` 使用 `TimelineView(.animation)` 以屏幕原生刷新率（ProMotion 机器上高达 120fps）持续重绘带模糊效果的呼吸边框，最长可持续 5 分钟（`approvalTimeoutSec = 300`），明显推高 App 与 `WindowServer` 的 CPU/GPU 占用。
- **优化建议**：
  - 改为 `TimelineView(.periodic(from: .now, by: 1.0 / 20.0))` 限频，或直接用原生 SwiftUI `withAnimation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true))` 驱动边框 `opacity`（可完全走 CoreAnimation 合成层，几乎零主线程 CPU 开销）。

---

## P2：次级与边界场景优化（大输出内存峰值、高频调用开销）

### 8. `CommandRunner.readAllFD` 无上限缓冲 stdout/stderr
- **位置**：`app/Command/CommandRunner.swift:437, 444, 482`
- **根因**：
  - `readAllFD` 会把子进程的全部输出完整读入内存 `Data`，直到进程结束后才在 `run()` 里截取 `.suffix(64_000)`。遇到大量构建日志或误打大文件时，会造成百 MB 级内存峰值以及大块 UTF-8 解码 CPU 消耗。
- **优化建议**：
  - 改为固定容量的环形/滑动尾部缓冲（例如上限 `256 KB`），超过上限时丢弃头部旧字节，既保留末尾 `64_000` 字符的完整语义，又把内存和解码开销封顶。

### 9. `CommandRunner.isCommandAllowed` 每次命令执行都加锁读盘解析 `permissions.json`
- **位置**：`app/Command/CommandRunner.swift`
- **根因**：
  - 每次 `host_run_command` 都会同步 `flock` + 读取 + JSON 解析 `permissions.json`。
- **优化建议**：
  - 增加按 `(size, mtime)` 校验的内存缓存，并在 `saveCommandPermission` 写入时主动刷新缓存。

### 10. `DockOrchestrator.loadPool()` 在主线程回调中被反复加锁读盘
- **位置**：`app/Dock/DockOrchestrator.swift:360`、`app/Dock/DockView.swift:91, 140, 149`
- **根因**：
  - `onTasksChanged` 回调和 `refreshEnvironment` 都会在 `@MainActor` 上调用 `allPoolSlotCounts()` → `loadPool()`，触发 `flock` 文件锁与 `conv_pool.json` 反序列化。
- **优化建议**：
  - 在 `DockOrchestrator` 内缓存一份内存态的 pool 字典（由 `mutatePool` 和 `reconcilePoolWithSidebar` 维护同步），`allPoolSlotCounts()` 直接读内存快照即可，无需文件锁与磁盘 I/O。

### 11. `LocalHTTPServer.readChunkedBody` 存在 $O(N^2)$ 头部搬移
- **位置**：`app/Server/LocalHTTPServer.swift:273, 302`
- **根因**：
  - 解析每个 HTTP chunk 时都调用 `raw.removeSubrange(raw.startIndex..<...)` 从 `Data` 头部删除已消费字节，chunk 较多时会反复触发整块内存前移（`memmove`）。
- **优化建议**：
  - 维护一个整型读游标 `offset`，仅在已消费字节超过阈值（如 64 KB）时做一次压缩切片。

### 12. `GeminiHelperBridge.logBridge` 逐行执行目录创建与权限设置系统调用
- **位置**：`app/Bridge/main.swift`
- **根因**：
  - 每写一条日志都会执行 `createDirectory`、`setAttributes`、`attributesOfItem`、`open`、`fchmod`、`write`、`close`。虽然当前日志频率不高，但在高频调用时属于多余系统调用（好在 `DateFormatter` 已经做了静态复用）。
- **优化建议**：
  - 初始化时建好目录与权限，仅在按需轮转或 fd 失效时重新打开。

---

## 推荐落地顺序（投入产出比最高）

1. **第一批（立竿见影降空闲 CPU 与主线程卡顿）**：
   - `DockController.refreshLogs` / `refreshConnection` 加 `mtime/size` 缓存 + `mcp.log` 改尾部读取（#1）
   - `AppDelegate` 去掉 0.4s 定时器改为 Combine 响应（#5）
   - `toolConfirmationName` 正则改 `static let` 预编译（#3a）
   - `isPermanentlyAllowed`、`briefText`、`filteredTasks` 移出 SwiftUI `body` 做内存缓存（#2）
2. **第二批（显著降低任务运行期 CPU 与磁盘/IPC 负载）**：
   - 合并并限定 AX 弹窗扫描范围到内容区 + 统一节流（#3b）
   - `refreshEnvironment` 移至后台队列并缓存 plist Bookmark（#4）
   - `pollUntilDone` 对 `result.md` 做 `stat` 跳过 + 状态未变时不落盘 `tasks.json`（#6）
   - `ApprovalView` 替换 120fps `TimelineView(.animation)`（#7）
3. **第三批（防御性与边界加固）**：
   - `readAllFD` 改为有界尾部缓冲（#8）、pool 与 permissions 内存缓存（#9/#10）、`readChunkedBody` 游标化（#11）。

DONE
