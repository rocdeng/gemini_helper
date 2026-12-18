# gemini_helper 项目全面复核报告

> 复核范围：`/Users/dengpeng/Documents/Coding/gemini_helper`（纯 Swift 版本 `v0.4.0` 全量源码、构建脚本、测试套件与文档）  
> 复核原则：只读分析，未修改任何项目代码或文件。

---

## 一、总体评价与架构亮点

`gemini_helper` 完成从 Python + Swift 混合架构到**纯 Swift 单 App（`Gemini Helper.app`）**的演进后，整体设计方向非常务实且清晰，抓住了 macOS 上自动化与本机桥接的几个核心痛点：

1. **双通道物理隔离清晰**：
   - `127.0.0.1:18766/mcp`（`CommandMCPService`）专供 Gemini App 执行本机宿主机命令（仅暴露 `host_run_command`），采用 Bearer Token 鉴权 + 参数数组直传（无 shell 注入）+ 目录白名单 + 进程组超时回收。
   - `127.0.0.1:18767/mcp`（`DockMCPService`）专供外部 Agent（Claude Code / Codex / Kiro 等）向 Gemini.app 派发长任务（`dispatch` / `followup` / `status` / `wait_for_task`）。
2. **TCC 权限收敛到位**：将原先独立的 Python 进程收编进 `Gemini Helper.app` 进程内，使 macOS 辅助功能（Accessibility）权限只绑定单一已签名 App，大幅降低升级后权限失效的概率。
3. **非侵入式后台派发与文件系统交付协议**：通过 `.gemini-task/<task_id>/{brief.md,result.md,.alive}` 实现大文本任务书传递、心跳续期与 `DONE` 终态判定；派发时优先复用会话池并在无干扰模式下发送，配合 `AXOperationLock` 优先级锁区分交互操作与后台轮询。
4. **轻量零依赖 Bridge**：`GeminiHelperBridge` 仅依赖 Foundation，把 stdio MCP 请求透传到本地 HTTP 服务，启动快且无 Python/Node 环境漂移问题。

但结合源码逐行复核，项目在**并发状态机、AX 锁边界、本地服务安全、UI/主线程性能、模块内聚度以及文档一致性**上存在若干高优先级缺陷与可优化项，下文按维度展开。

---

## 二、整体设计与模块职责复核

### 2.1 当前模块划分与职责映射

| 文件 / 模块 | 当前承担职责 | 职责健康度 |
|---|---|---|
| `app/Shared/PrivateStorage.swift` | 私有目录 `0700`、原子写 `0600`、`flock` 文件锁、`mcp.log` 写入与 5MB 轮转 | 较清晰（存在跨进程写日志无锁竞态） |
| `app/Server/LocalHTTPServer.swift` | 基于 POSIX socket 的本地单端口 HTTP/1.1 服务 | 偏薄（缺超时与 chunked 支持） |
| `app/Bridge/main.swift` | stdio ↔ `127.0.0.1:18766/mcp` 桥接二进制 | 清晰（但重复实现了日志轮转逻辑） |
| `app/Command/CommandRunner.swift` | `host_run_command` 校验、审批、子进程组执行、权限与请求日志读写、JSON-RPC 分发 | 清晰（部分规则与 `main.swift` 重复） |
| `app/Dock/DockMCPService.swift` | `18767` 端口 MCP 路由、协议封装、同步/异步派发与 `wait_for_task` 阻塞等待 | **边界泄漏**（直接操作 `driver` 与任务落盘） |
| `app/Dock/DockOrchestrator.swift` | 会话池管理、任务生命周期、轮询续跑、恢复监控、慢响应自动重启 | 职责核心，但存在多处并发与状态机缺陷 |
| `app/Dock/GeminiAXDriver.swift` | Protobuf/Plist 解析、AX 树操作、桌面快照/文件夹菜单、会话全生命周期控制 | **过重（~112KB）**，4 类职责耦合 |
| `app/Dock/AgentIntegration.swift` | Claude/Codex/Kiro 的 `SKILL.md` 写入与 CLI MCP 注册 | 较清晰（CLI 探测与失败回滚有缺口） |
| `app/Dock/DockView.swift` | `ClaudeDockController` 状态管理 + Agent 派活页 SwiftUI 视图 | 存在主线程高频同步 I/O 与逻辑重复 |
| `app/main.swift` | 日志模型、权限读写、`DockController`（实为命令通道控制器）、UI 组件、审批弹窗、`AppDelegate` | **严重膨胀（~86.5KB）**，命名错位 |

### 2.2 结构性耦合问题

1. **`app/main.swift` 职责过载与命名错位**：
   - `main.swift` 混合了数据模型（`CommandLog`）、磁盘存储读写（重复读写 `permissions.json` 与 `highRiskCommands` 列表）、命令通道控制器、Liquid Glass 视觉组件、审批窗口、日志视图以及应用生命周期管理。
   - **命名极具迷惑性**：`main.swift` 中的 `DockController` 实际管理的是**本机命令通道（18766）**，而 `DockView.swift` 中的 `ClaudeDockController` 才管理**Agent 派活通道（18767）**。建议将前者重命名为 `CommandChannelController`，并将 `CommandLog`、权限存储、`MenuBarIconFactory`、审批窗体拆分为独立文件。
2. **`GeminiAXDriver.swift` 四合一巨石类**：
   - 混合了：(a) Gemini 配置文件（Protobuf/Plist/Security-Scoped Bookmark）解析；(b) 底层 AXUIElement 递归遍历原语；(c) 桌面窗口/菜单栏/文件夹授权菜单自动化；(d) 业务级会话编排（预建、重命名、派发、续跑、状态检测、自动放行）。
   - 同时内部多处 `PrivateStorage.logMCP` 直接硬编码 `PrivateStorage.defaultStateDir`，未通过依赖注入接收 `logDir`，不利于测试隔离。
3. **`DockMCPService` 与 `DockOrchestrator` 边界不清**：
   - `dispatch(wait: false)` 通过 `orchestrator.prepareDispatchTask` 创建任务；但 `handleFollowup(wait: false)` 却在 `DockMCPService` 内部重复实现了一套目录创建、`brief.md` 写入和 `DockTaskRecord` 构造逻辑。
   - `handleStatus` 直接穿透调用 `orchestrator.driver.convStatus(...)`（见 P0-3），破坏了 `DockOrchestrator` 对 `axLock` 的封装边界。

---

## 三、关键缺陷与逻辑 Bug（按优先级分级）

### P0：严重逻辑缺陷与并发风险（建议优先修复）

#### P0-1. `maybeAutoRestartSlowGemini()` 实际上是死代码，永远不会触发
- **位置**：`app/Dock/DockOrchestrator.swift:815`、`:1202-1210`
- **问题机制**：
  - 在 `dispatch()` 中，先将当前任务以 `status = "running"` 写入 `tasks`（`upsertTask(record)`，line 812），随后才调用 `maybeAutoRestartSlowGemini()`（line 815）。
  - 而 `maybeAutoRestartSlowGemini()` 内部检查 `let anyRunning = tasks.values.contains { $0.status == "running" }` 并执行 `guard !anyRunning`。由于当前任务刚刚被标为 `"running"`，`anyRunning` **恒为 `true`**，导致慢响应自动重启和 20 小时运行上限重启逻辑**完全失效**。
- **修复建议**：将检查改为 `tasks.values.contains { $0.taskID != currentTaskID && $0.status == "running" }`，或将 `maybeAutoRestartSlowGemini()` 移至任务注册为 `running` 之前（并在持有 `axLock` 期间执行重启，避免与其他 AX 操作冲突）。

#### P0-2. 异步派发 `dispatch(wait: false)` 前置失败会留下永久 `"running"` 僵尸任务
- **位置**：`app/Dock/DockOrchestrator.swift:669-717`（`prepareDispatchTask`）、`:749-838`（`dispatch`）
- **问题机制**：
  - `dispatch(wait: false)` 先由 `prepareDispatchTask` 创建 `status = "running"` 的记录并立即返回 `task_id`，随后在后台线程调用 `dispatch(..., existingTaskID: taskID)`。
  - 若后台执行在 `resolveMount` 失败、`ensureIdleSession` 失败（如会话全忙或自动建会话失败）或循环开头 `isCancelled(taskID)` 命中时直接 `return makeErrorOutcome(...)`，**没有将 `tasks[taskID]` 的状态更新为 `"error"` / `"stopped"`**。
  - 外部 Agent 调用 `status` 或 `wait_for_task` 将看到任务永远停留在 `"running"` 直至 600s 超时。
  - 此外，`prepareDispatchTask` 与 `dispatch` 各自独立调用 `resolveMount`，中间还夹着 `reconcilePoolWithSidebar`，理论上可能导致实际派发挂载点与预创建记录中的 `mountDir` 不一致。
- **修复建议**：当 `existingTaskID != nil` 时，所有提前错误返回分支统一通过 helper 将 `tasks[existingTaskID]` 置为 `"error"` 并写入 `finishedAt` 与错误 `message`；并直接复用预创建记录中的 `mountDir` / `briefPath` / `resultPath`。

#### P0-3. `DockMCPService.handleStatus` 绕过 `axLock` 直接操作 AX 树
- **位置**：`app/Dock/DockMCPService.swift:313`
- **问题机制**：
  - 当客户端查询一个 `"running"` 任务的 `status` 时，`handleStatus` 直接调用 `orchestrator.driver.convStatus(convID: rec.convID, allowToolConfirmation: true)`，**完全绕过 `orchestrator.axLock`**。
  - 此时后台 `pollUntilDone`、`dispatch`、`preparePool` 或 `startRecoveryMonitor` 可能正在操作 Gemini 侧边栏、切换会话或输入文本，并发 AX 操作极易造成焦点错乱、误点按钮或发送内容落到错误会话。
- **修复建议**：在 `DockOrchestrator` 上暴露受 `axLock.withLock(highPriority: false)` 保护的 `checkRunningTaskPrompt(convID:)` 方法，并将 `driver` 收敛为 `internal/private` 访问控制，禁止服务层绕过锁直接调用驱动。

#### P0-4. 并发 `dispatch()` 对会话池存在 TOCTOU 竞态，可能把两个任务派进同一个会话
- **位置**：`app/Dock/DockOrchestrator.swift:720-747`、`:825-882`
- **问题机制**：
  - 两个并发 `dispatch` 请求针对同一 `mountDir` 同时进入 `ensureIdleSession` 时，未对池做原子预占，可能同时判断无空闲槽并各自新建会话，超过 `maxIdleConvsPerMount`（3 个）上限。
  - 更严重的是：`driver.dispatch(...)` 在 `axLock.withLock` 内执行完毕并释放锁后，主逻辑才在 line 879 调用 `reserveConv(...)`。在这段锁释放窗口内，第二个并发 `dispatch` 读到的 `conv_pool.json` 仍显示该 `convID` 为 `"idle"`，从而将其作为 `preferred` 传入并向**同一个 Gemini 会话**同时派发第二个任务。
- **修复建议**：将「选择/原子预占空闲槽 → `driver.dispatch` → 绑定最终 `convID`（或失败释放）」纳入统一的池预占机制；至少应在 `axLock` 释放前（或通过 `poolLockURL` 原子状态机）把选中/新建的 `convID` 标记为 `busy`。

---

### P1：安全性、可靠性与明显功能 Bug

#### P1-1. `18767` 端口（`DockMCPService`）无任何鉴权与 Origin/Host 校验
- **位置**：`app/Dock/DockMCPService.swift`、`app/Server/LocalHTTPServer.swift`
- **风险说明**：
  - `18766` 端口启用了 Bearer Token，而 `18767` 端口完全无鉴权，也未校验 `Host`、`Origin` 或 `Content-Type`。
  - 由于浏览器允许跨站页面通过 `fetch("http://127.0.0.1:18767/mcp", { method: "POST", headers: { "Content-Type": "text/plain" }, body: JSON.stringify(...) })` 发起无需预检（Simple Request）的跨站请求，且 `DockMCPService` 不检查 `Content-Type`；结合 DNS Rebinding，**用户访问的任意恶意网页均可静默向 Gemini.app 派发任务**，而 Gemini.app 拥有已连接本地文件夹读写权限及自动放行工具/网络访问的能力，存在实质性提权风险。
- **修复建议**：
  1. 在 `LocalHTTPServer` 层面强制校验 `Host` 仅允许 `127.0.0.1:<port>` / `localhost:<port>`，拒绝带 `Origin` 头的非同源请求，并校验 `POST /mcp` 的 `Content-Type` 必须包含 `application/json`（可有效阻断浏览器 Simple POST）。
  2. 长期建议为 `18767` 增加可选或默认 Bearer Token（通过 MCP 客户端配置自动写入）。

#### P1-2. `LocalHTTPServer` 缺少 Socket 读写超时与 `Transfer-Encoding: chunked` 支持
- **位置**：`app/Server/LocalHTTPServer.swift`
- **问题机制**：
  - `readRequest()` 直接阻塞调用 `recv()`，未设置 `SO_RCVTIMEO` / `SO_SNDTIMEO`。若有慢连接或异常断连的客户端卡住，会永久占用 GCD `workerQueue` 线程；配合 `wait_for_task` 最长 600s 的同步 `Thread.sleep`，容易触发线程池耗尽（thread starvation）。
  - 仅支持 `Content-Length`，未处理 `Transfer-Encoding: chunked`，部分 HTTP/1.1 MCP 客户端在流式发送 JSON body 时会解析失败。
- **修复建议**：为 `clientFD` 设置 `SO_RCVTIMEO`（如 15s）和 `SO_SNDTIMEO`（如 30s）；补充 `chunked` 解码逻辑；将 `wait_for_task` 改为基于 `NSCondition` / `DispatchSemaphore` 的事件唤醒而非每秒轮询。

#### P1-3. `CommandRunner` 高危命令与永久授权的安全边界可被绕过
- **位置**：`app/Command/CommandRunner.swift`
- **问题机制**：
  - 高危命令黑名单仅校验 `programName`（`rm`/`sudo`/`dd` 等），而 `always_allow` 的授权键仅为 `(cwd, executable)`（不含参数）。一旦用户在某项目目录对 `python3`、`bash`、`sh`、`zsh`、`node`、`swift`、`osascript`、`env`、`find` 或 `git` 点了“此目录始终允许”，后续即可通过解释器执行任意删除或提权逻辑，完全绕过高危限制。
  - `CommandRunner` 的 `searchPaths` 缺少 `~/.local/bin`，但子进程执行环境 `PATH` 以及 `AgentIntegration` 却包含 `~/.local/bin`，导致部分用户自装 CLI 解析行为不一致。
  - `roots` 在 `main.swift` 中仅硬编码单一默认目录 `~/Documents/Coding`（或读取 `UserDefaults("authorizedRoot")`），尽管 `CommandRunner` 已支持多根目录数组，UI 却无查看或编辑入口。
- **修复建议**：对常见脚本解释器/通用执行器（`sh`/`bash`/`zsh`/`python*`/`node`/`osascript`/`env`）与高危命令一样禁用“始终允许”，仅支持单次审批；统一 `searchPaths` 加入 `~/.local/bin`；在设置或命令页提供可管理的多目录白名单。

#### P1-4. `GeminiAXDriver` 发送校验失效与自动授权匹配过宽
- **位置**：`app/Dock/GeminiAXDriver.swift:2136-2141`、`:2227`、`:930`、`:941`
- **问题机制**：
  1. `dispatch()` 默认传 `skipPostWait: true`，进入 `inputAndSendPromptBackground` 后，line 2139 执行 `_ = verifySubmitted(timeout: Self.skipPostWaitQuickVerifySec)` **直接丢弃了返回值**，随后无条件返回 `(true, backupSkipped, nil)`。即便提示词未能成功提交，上层也会误判派发成功并傻等超时。
  2. `performAllowNetworkAccess` 采用宽松子串匹配（`"允许"`、`"allow"`）并直接点击 `titles.first`，不像 `performAllowToolConfirmation` 那样要求 `titles.count == 1`，存在误点其他带“允许”文案按钮的风险。
  3. `convStatus` 内部重复创建了一次 `axApp`，且在 `allowToolConfirmation == false` 时依然会执行 `performAllowNetworkAccess`。
- **修复建议**：`skipPostWait` 路径下若 `verifySubmitted` 失败应真实返回失败或触发一次重试；收紧 `performAllowNetworkAccess` 的按钮匹配条件（结合弹窗/卡片上下文与唯一性校验）；确保 `allowToolConfirmation == false` 时不触发任何自动点击。

#### P1-5. `RootView` 重复渲染 `logWarning` 横幅 & 复制的 Bridge 命令路径不一致
- **位置**：`app/main.swift:993-1018`、`app/main.swift:902`
- **问题机制**：
  1. `app/main.swift` lines 993–1005 与 lines 1006–1018 完全复制粘贴了两遍 `if controller.activeTab == .command && !controller.logWarning.isEmpty`，日志有损坏时会叠出两条一模一样的警告条。
  2. `main.swift:902` 点击“复制命令”复制的是带双引号的 `"/Applications/Gemini Helper.app/Contents/MacOS/GeminiHelperBridge"`，而 `build.sh` 与 `README.md` 推荐的稳定无空格路径是 `~/.local/share/gemini-helper/gemini-helper-bridge`。
- **修复建议**：删除重复横幅代码；将 UI 复制的命令统一为 `~/.local/share/gemini-helper/gemini-helper-bridge`（或检测该 wrapper 存在时优先使用）。

#### P1-6. `startRecoveryMonitor()` 无超时保护且标志位未加锁
- **位置**：`app/Dock/DockOrchestrator.swift:460-510`
- **问题机制**：
  - `recoveryMonitorStarted` 未受 `dataLock` 保护。
  - 后台线程每 5 秒轮询恢复的任务，**没有任何超时上限**。若重启前某个任务已在 Gemini 中崩溃或被用户删除，既不会再写入 `DONE`，也不会触发 `convStatus` 丢失检测，该后台线程与 `"running"` 状态将永久挂起，直到 App 下次退出。
- **修复建议**：给 `recoveryMonitorStarted` 加锁；为恢复任务设置最大兜底超时（例如基于 `startedAt + maxTimeout`）或复用 `pollUntilDone` 的心跳与侧边栏存在性检查。

---

### P2：实现细节、性能与体验优化

#### P2-1. 主线程高频全量读文件与同步磁盘/Bookmark I/O
- **位置**：`app/main.swift`、`app/Dock/DockView.swift`
- **现象**：
  - `DockController` 每 **1.5 秒**在 `MainActor` 上读取并完整解析 `request-log.jsonl` 和 `mcp.log`（最大可达 5MB），即便主窗口未打开、文件 `mtime`/`size` 未变化也会重复全量读取和 JSON 反序列化。
  - `RecordRowCard` 在 SwiftUI 渲染期间直接调用 `controller.permission(...)`，每次渲染都无锁读取并解析 `permissions.json`。
  - `ClaudeDockController` 每 **3 秒**在主线程调用 `refreshEnvironment()` → `driver.check()`，反复读取 Gemini plist 并解析 Security-Scoped Bookmark；同时 `ClaudeDockWorkspaceView` 在 `ForEach(dock.tasks)` 的 body 中同步调用 `dock.readBriefText(for: task)` 读磁盘。
  - `AppDelegate` 使用 0.4 秒定时器轮询 `controller.pending`，而 `pending` 本身已是 `@Published` 属性。
- **优化建议**：
  - 日志读取改为后台队列 + `mtime`/`fileSize`（或 inode + offset 增量读取）缓存，且窗口隐藏时降频或暂停刷新；
  - 将 `permissions.json` 与任务 `brief` 摘要缓存在内存中，变更时通过文件监听/回调刷新；
  - `AppDelegate` 改用 Combine 订阅 `$pending` 替代 0.4s 轮询。

#### P2-2. 跨进程日志轮转竞态与 `flock` 返回值忽略
- **位置**：`app/Shared/PrivateStorage.swift`、`app/Bridge/main.swift`
- **问题**：
  - `Gemini Helper.app` 与 `GeminiHelperBridge` 作为两个独立进程同时向同一 `mcp.log` 追加并在超 5MB 时 `rename` 轮转到 `mcp.log.1`，但 `appendPrivateLine` 未使用文件锁，存在并发轮转丢日志风险。
  - `PrivateStorage.withFileLock` 未检查 `flock()` 返回值（例如遭遇 `EINTR` 中断时直接继续执行临界区）。
- **优化建议**：在 `withFileLock` 中循环重试 `EINTR` 并抛出非零错误；为 `mcp.log` 写入与轮转增加跨进程 `mcp.log.lock`（或按进程分离 `bridge.log`）。

#### P2-3. AX 树深度递归遍历开销大
- **位置**：`app/Dock/GeminiAXDriver.swift`
- **问题**：`axFind` / `axFindAll` 在 10s / 30s 轮询中反复全量递归遍历 depth 18–25 的 AX 树，每次属性读取都是一次跨进程 Mach IPC，容易放大 Gemini.app 的 UI 卡顿（进而触发慢响应）。
- **优化建议**：对高频查询（主窗口、侧边栏容器、底部输入框）缓存 AX 引用并在失效时回退重查；利用 `AXUIElementCopyMultipleAttributeValues` 批量读取 `AXRole`/`AXTitle`/`AXIdentifier` 减少 IPC 往返次数。

#### P2-4. `AgentIntegration` 与 MCP 协议细节不一致
- **位置**：`app/Dock/AgentIntegration.swift`、`app/Dock/DockView.swift`、`app/Command/CommandRunner.swift`、`app/Dock/DockMCPService.swift`
- **问题**：
  1. `AgentIntegration.findExecutable` 仅查固定路径，未覆盖 `nvm`/`fnm`/`volta`/`mise`/`asdf`/`bun` 或登录 shell 的 `PATH`；安装失败（如未找到 CLI）时已写入的 `SKILL.md` 未回滚也未在错误文案中说明。
  2. `DockView` 的 `copyRegisterCommand` 仅处理 `.claude` 和 `.kiro`，遗漏了 `.codex`（而 `installAgent` 支持 `.codex`）。
  3. `CommandRunner.handleJSONRPC` 硬编码响应 `protocolVersion: "2024-11-05"`，而 `DockMCPService` 会协商回显客户端传入的 `protocolVersion`。
  4. `DockMCPService.toolsSchema` 中 `wait` 参数描述仍提示“用 status 轮询结果”，与新增的 `wait_for_task` 工具及 `SKILL.md` 规范不一致。

---

## 四、文档、测试与工程卫生差距

1. **文档与实现漂移**：
   - `README.md`、`HANDOFF.md` 与 `DockView.swift` 空态文案均写 `18767` 仅暴露 `dispatch / followup / status`，遗漏了已实现的 `wait_for_task`。
   - `README.md` 仍保留旧 Python 子进程时代的“异常退出自恢复（最多连续 3 次，稳定运行 60 秒后重新计数）”描述，与当前纯 Swift 进程内实现不符。
   - `docs/PURE_SWIFT_ARCHITECTURE.md` 引用的 `app/Dock/ClaudeMCPServer.swift`（实际为 `DockMCPService.swift`）以及 `app_health.json`、`helper_metrics.jsonl`、`tool_allowances.jsonl`、`alerts.jsonl`、`tasks/*.json` 等状态文件在当前代码中均未实现（任务实际统一存于 `tasks.json`）。
2. **测试覆盖薄弱**：
   - `tests/run_tests.swift` 目前仅覆盖纯函数 helper 与基础 schema 校验，**缺乏以下关键路径的自动化测试**：
     - `DockOrchestrator` 并发派发、异步派发前置失败状态更新、`maybeAutoRestartSlowGemini` 触发条件、超时延期与自动续跑状态机（可通过注入 mock `AXDriver` 协议实现单测）；
     - `LocalHTTPServer` 异常分包、超时、超大 body、非法 Host/Origin 拦截；
     - `CommandRunner` 高危命令与解释器拦截、超时进程组 `SIGKILL` 清理。
3. **仓库残留产物**：
   - 仓库内保留了旧的 `tools/*.py` 及 `tools/__pycache__/*.pyc`，以及工作目录下的 `app/Gemini Helper.app` 编译产物，建议确认是否需要归档/移出主干或补充 `.gitignore` 规则以保持仓库整洁。

---

## 五、分阶段优化路线图建议

| 阶段 | 优先级 | 关键动作 |
|---|---|---|
| **阶段 1：止血与稳定性修复** | P0 | 1) 修复 `maybeAutoRestartSlowGemini` 死代码；<br>2) 修复异步 `dispatch` 前置失败留僵尸 `running` 任务；<br>3) `handleStatus` 经 `axLock` 串行化；<br>4) 修复并发 `dispatch` 会话池 TOCTOU 竞态；<br>5) 删除 `main.swift` 重复 `logWarning` 横幅并统一 Bridge 复制路径。 |
| **阶段 2：安全加固与服务健壮性** | P1 | 1) `LocalHTTPServer` 增加 Host/Origin/Content-Type 校验与 socket 读写超时、`chunked` 支持；<br>2) `CommandRunner` 禁止脚本解释器走 `always_allow` 并补全 `~/.local/bin`；<br>3) 修复 `skipPostWait` 忽略发送校验与 `performAllowNetworkAccess` 过宽匹配；<br>4) 为 `startRecoveryMonitor` 增加锁与兜底超时。 |
| **阶段 3：性能与可维护性重构** | P2 | 1) 拆分 `main.swift` 与 `GeminiAXDriver.swift`，修正 `DockController` 命名；<br>2) 日志与配置读取移出主线程并增加增量/缓存机制，`wait_for_task` 改条件变量唤醒；<br>3) 抽出 `GeminiDriverProtocol` 补充编排层单测；<br>4) 同步更新 `README.md`、`HANDOFF.md` 与架构文档。 |

DONE
