# Gemini Helper 精简菜单栏与统一命令审批实施计划

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 只保留 run_command、本机服务管理、调用摘要及详细日志，对所有命令提供按实际 cwd 和程序名的审批。

**Architecture:** Python 服务端先校验请求，再查询永久授权或串行等待人工审批，最后执行命令并统一写日志。SwiftUI 主窗口读取 JSONL 展示记录，独立 NSWindow 处理待审批命令；启动沿用现有根目录配置。

**Tech Stack:** Python 3.9+ 标准库、unittest、Swift / SwiftUI / AppKit。

## Global Constraints

- 遵循 `docs/superpowers/specs/2026-12-13-minimal-menu-bar-helper-design.md`。
- 不构建 App、不操作运行中的服务、不修改真实日志或权限。
- 测试使用临时 HOME 和临时授权目录。
- 保留 run_command 参数结构、目录校验、非 shell 执行、超时和输出限制。
- 高风险程序：`rm`、`rmdir`、`shred`、`sudo`、`su`、`dd`、`diskutil`、`mkfs`、`shutdown`、`reboot` 只能允许一次。
- 永久授权严格匹配实际 cwd 与解析后的可执行文件绝对路径；旧 `gh workflow` 权限不迁移。

### Task 1: 统一审批与 run_command 日志

**Files:**
- Modify: `tools/local_command_mcp.py`
- Modify: `tools/local_command_bridge.py`
- Test: `tools/test_local_command_mcp.py`

**Interfaces:**
- `CommandRunner.run(args) -> dict`：在返回字段中增加 `approval`（`once`、`always`、`remembered`），拒绝或错误经 MCP `isError` 返回。
- `CommandRunner.approve_command(command, executable, args, cwd) -> str`：串行审批，返回审批类型；高风险程序不能永久允许。
- `CommandRunner.is_command_allowed(cwd, executable) -> bool`：精确匹配 cwd 与程序名。
- `log_request(request, result)`：日志包含 `ts`、`duration_ms`、`request`、`result`；请求含 `approval` 时保留。

- [ ] **Step 1: 写失败测试，隔离 HOME 并替换原文件工具与危险命令测试**

```python
def setUp(self):
    self.home = tempfile.TemporaryDirectory(prefix="gemini-helper-home-")
    self.old_home = os.environ.get("HOME")
    os.environ["HOME"] = self.home.name
    self.tmp = tempfile.TemporaryDirectory(prefix="gemini-helper-command-test-")
    self.root = Path(self.tmp.name).resolve()
    self.runner = mcp.CommandRunner(self.root)


def tearDown(self):
    if self.old_home is None:
        os.environ.pop("HOME", None)
    else:
        os.environ["HOME"] = self.old_home
    self.tmp.cleanup()
    self.home.cleanup()


def approve(runner, action):
    def wait_and_decide():
        deadline = time.monotonic() + 2
        while time.monotonic() < deadline:
            try:
                pending = json.loads(runner.pending_file.read_text(encoding="utf-8"))
                mcp.write_private_text(runner.decision_file, json.dumps({
                    "job_id": pending["job_id"], "action": action,
                }))
                return
            except FileNotFoundError:
                time.sleep(0.01)
        raise AssertionError("没有收到审批请求")
    thread = threading.Thread(target=wait_and_decide)
    thread.start()
    return thread
```

覆盖仅一个工具、拒绝不创建进程、单次允许、永久允许与另一 cwd 隔离、高风险程序拒绝永久规则、旧 `gh workflow` 权限不生效、两个并发请求按各自 job_id 审批、`handle_request` 的成功和拒绝日志含耗时与审批类型。

- [ ] **Step 2: 运行测试并确认因新审批等待或缺少行为而失败**

Run: `python3 -m unittest tools/test_local_command_mcp.py -v`
Expected: 新审批/工具数量测试失败。

- [ ] **Step 3: 最小实现**

从 `TOOLS` 移除文件工具，删除 `read_file`、`write_file` 及分发分支。将原 `approve_gh_workflow` 改为通用 `approve_command`，以 `threading.Condition` 管理 FIFO ticket 和单 pending 文件；仅当前 ticket 读取自己的 decision，完成后推进队列并清理。`save_command_permission` 写 `always_allow[cwd][executable]`，高风险程序始终跳过永久查询且 App 不显示永久选项。`run` 先生成 job_id 并调用审批，再创建进程；日志记录从请求入口开始的耗时和包含审批方式的最终结果。仅捕获既有 `ToolError`、OS 和 subprocess 错误。

- [ ] **Step 4: 验证两个 Python 运行时**

Run: `python3 -m unittest tools/test_local_command_mcp.py -v && /usr/bin/python3 -m unittest tools/test_local_command_mcp.py -v`
Expected: 全部通过，无真实 `~/.local/share/gemini-helper` 写入。

### Task 2: 精简 SwiftUI 与独立审批窗口

**Files:**
- Modify: `app/main.swift`

**Interfaces:**
- `CommandLog`：解析 JSONL 的时间、命令、参数、cwd、审批、退出码、stdout、stderr、错误。
- `DockController`：服务启动/停止/重启、记录刷新、审批、精确规则撤销；删除手动执行与目录编辑。
- `RootView`：状态、服务按钮、记录列表、选中详情、复制详情。
- `AppDelegate`：状态图标、主窗口及自动置前审批窗口。

- [ ] **Step 1: 替换 UI 状态与展示**

`@Published var records: [CommandLog]` 和 `@Published var selectedID: String?` 驱动列表。每次定时刷新读取配置、pending 和日志。选中的日志展示原始 `request` 与 `result` 的 pretty-printed JSON，保留可读的错误与输出；顶部只显示状态、根目录和服务按钮。永久授权检查精确使用选中记录 cwd 和程序名；高风险程序不显示永久允许。

- [ ] **Step 2: 实现审批展示与授权**

AppDelegate 观察到 pending.job_id 变化时创建/更新独立窗口并 `makeKeyAndOrderFront`、`activate`。按钮调用 `decide("allow_once")`、`decide("always_allow")`、`decide("reject")`，写回匹配 job_id 后关闭。审批记录通过 request 的 `approval` 字段展示，不从显示文案推断。

- [ ] **Step 3: 类型检查**

Run: `xcrun swiftc -typecheck app/main.swift`
Expected: 退出码 0，无编译错误。

### Task 3: 文档与最终验证

**Files:**
- Modify: `README.md`
- Modify: `HANDOFF.md`

- [ ] **Step 1: 更新文档**

工具表只保留 `run_command`；菜单栏功能只列服务、记录、详情和自动审批。说明永久授权的 cwd 边界、高风险例外、旧权限不迁移、日志隐私和审批队列。将文件读写、单文件审批、仅 gh workflow 等旧状态标为已变更；真实 Gemini 审批仍未验证。

- [ ] **Step 2: 运行全部验证并检查改动**

Run: `python3 -m unittest tools/test_local_command_mcp.py && /usr/bin/python3 -m unittest tools/test_local_command_mcp.py && xcrun swiftc -typecheck app/main.swift && git diff --check && git status --short`
Expected: 测试通过，typecheck 无输出，diff 检查无错误，仅有本任务文件及已有 `.serena/` 未跟踪目录。

- [ ] **Step 3: 代码审查和交付**

核对所有 diff 均可追溯至需求；不构建 App，不声称完成真实 Gemini 验证。报告修改、实际测试输出及未验证项。
