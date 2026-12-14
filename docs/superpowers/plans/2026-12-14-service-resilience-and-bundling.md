# 服务稳定性与脚本打包实施计划

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 让 Helper 服务重启后 Token 不变、异常退出可自恢复、Gemini 断连有提示、日志自动轮转，并把 Python 脚本打包进 App。

**Architecture:** Python 侧新增 `load_or_create_token` 与 `rotate_if_large` 两个纯函数，由 `serve_http`、`log_request`、`log_mcp` 和桥接的 `log_bridge` 调用。Swift 侧在 `DockController` 增加自恢复状态机与连接状态解析，服务脚本路径改为从 bundle 解析。

**Tech Stack:** Python 3.9 标准库、unittest、Swift / AppKit / SwiftUI、Bash。

## Global Constraints

- 不做审批转发、不做审批等待时间配置。
- 不删除用户文件；日志轮转只改名，不删除。
- 测试使用临时 HOME，不读写用户真实的 `~/.local/share/gemini-helper`。
- 不影响用户当前运行的服务；构建安装按 `app/build.sh` 既有流程。

### Task 1: Token 复用与日志轮转

**Files:**
- Modify: `tools/local_command_mcp.py`
- Modify: `tools/local_command_bridge.py`
- Test: `tools/test_local_command_mcp.py`

**Interfaces:**
- `load_or_create_token(state: Path) -> str`：读取 `state/token`，缺失或非法时生成新的 `secrets.token_urlsafe(32)` 并以 0600 写回。
- `rotate_if_large(path: Path, max_bytes: int = LOG_MAX_BYTES) -> None`：文件超过 `max_bytes` 时改名为 `path.with_suffix(path.suffix + ".1")`，覆盖旧备份。

- [ ] **Step 1: 写失败测试**

```python
def test_token_is_reused_across_service_starts(self):
    state = Path.home() / ".local/share/gemini-helper"
    first = mcp.load_or_create_token(state)
    second = mcp.load_or_create_token(state)
    self.assertEqual(first, second)
    self.assertEqual(oct((state / "token").stat().st_mode & 0o777), "0o600")

def test_corrupt_token_is_replaced(self):
    state = Path.home() / ".local/share/gemini-helper"
    state.mkdir(parents=True)
    (state / "token").write_text("not valid token")
    token = mcp.load_or_create_token(state)
    self.assertNotEqual(token, "not valid token")
    self.assertEqual(len(token), 43)

def test_log_rotates_when_too_large(self):
    path = Path.home() / "big.log"
    path.write_bytes(b"x" * 10)
    mcp.rotate_if_large(path, max_bytes=5)
    self.assertFalse(path.exists() or path.read_bytes())
    self.assertEqual(path.with_suffix(".log.1").read_bytes(), b"x" * 10)

def test_log_below_limit_is_untouched(self):
    path = Path.home() / "small.log"
    path.write_bytes(b"ok")
    mcp.rotate_if_large(path, max_bytes=5)
    self.assertEqual(path.read_bytes(), b"ok")
```

- [ ] **Step 2: 运行测试确认失败**

Run: `HOME="$(mktemp -d)" python3 -m unittest tools.test_local_command_mcp -k token -k rotates -k below_limit -v`
Expected: 四个测试均因 `AttributeError` 失败。

- [ ] **Step 3: 实现**

在 `local_command_mcp.py` 增加：

```python
LOG_MAX_BYTES = 5_000_000

def load_or_create_token(state):
    path = state / "token"
    try:
        token = path.read_text(encoding="utf-8").strip()
        if len(token) >= 32 and token.isalnum() or (len(token) >= 32 and all(c.isalnum() or c in "-_" for c in token)):
            return token
    except (FileNotFoundError, OSError, ValueError):
        pass
    import secrets
    ensure_private_dir(state)
    token = secrets.token_urlsafe(32)
    write_private_text(path, token)
    return token

def rotate_if_large(path, max_bytes=LOG_MAX_BYTES):
    try:
        if path.stat().st_size > max_bytes:
            os.replace(path, path.with_name(path.name + ".1"))
    except OSError:
        pass
```

`serve_http` 用 `token = load_or_create_token(state)` 替换 `secrets.token_urlsafe(32)`。`log_request` 在 `append_private_line` 前调用 `rotate_if_large`；`log_mcp` 同样在写入前轮转 `mcp.log`。

- [ ] **Step 4: 运行测试确认通过**

Run: `HOME="$(mktemp -d)" python3 -m unittest tools/test_local_command_mcp.py && HOME="$(mktemp -d)" /usr/bin/python3 -m unittest tools/test_local_command_mcp.py`
Expected: 全部通过。

### Task 2: 桥接断开记录

**Files:**
- Modify: `tools/local_command_bridge.py`
- Test: `tools/test_local_command_mcp.py`

**Interfaces:**
- `log_bridge` 写入前调用 `rotate_if_large` 的等价逻辑（桥接不导入服务模块，内联同一阈值 `LOG_MAX_BYTES = 5_000_000`）。
- stdin 关闭时写入 `桥接已断开 pid=<pid>`；转发失败保持 `ERROR 转发失败`。

- [ ] **Step 1: 写失败测试**

```python
def test_bridge_logs_disconnect_on_stdin_close(self):
    old_stdin, old_stdout = bridge.sys.stdin, bridge.sys.stdout
    bridge.sys.stdin = io.StringIO("")
    bridge.sys.stdout = io.StringIO()
    state = Path.home() / ".local/share/gemini-helper"
    try:
        bridge.main()
        log = (state / "mcp.log").read_text()
        self.assertIn("桥接已断开", log)
    finally:
        bridge.sys.stdin, bridge.sys.stdout = old_stdin, old_stdout
```

- [ ] **Step 2: 运行测试确认失败**

Run: `HOME="$(mktemp -d)" python3 -m unittest tools.test_local_command_mcp.LocalCommandTests.test_bridge_logs_disconnect_on_stdin_close -v`
Expected: `AssertionError: '桥接已断开' not found`。

- [ ] **Step 3: 实现**

`log_bridge` 在打开日志前按 `LOG_MAX_BYTES` 轮转；`main` 末行改为：

```python
log_bridge(f"桥接已断开 pid={os.getpid()}（Gemini 已关闭连接，新会话或重新发消息可恢复）")
```

- [ ] **Step 4: 运行测试确认通过**

Run: `HOME="$(mktemp -d)" python3 -m unittest tools.test_local_command_mcp.py`
Expected: 全部通过。

### Task 3: 服务自恢复与连接状态显示

**Files:**
- Modify: `app/main.swift`

**Interfaces:**
- `DockController.wasRunning`：曾观察到服务运行。
- `DockController.autoRestartCount`、`autoRestartWindowStart`：连续重启计数与 60 秒窗口。
- `DockController.userInitiatedStop`：用户主动停止或重启时为 true。
- `DockController.connectionStatus: ConnectionStatus`：`.never`、`.connected`、`.disconnected`，由 `mcp.log` 解析。

- [ ] **Step 1: 实现自恢复状态机**

`refresh()` 在检测到服务运行时设置 `wasRunning = true`，并在运行满 60 秒后清零 `autoRestartCount`。检测到服务从运行变为未运行且 `userInitiatedStop == false` 时，若 `autoRestartCount < 3` 则 5 秒后调用 `start()` 并递增计数；否则状态显示“服务多次退出，已停止自动重启”。

- [ ] **Step 2: 实现连接状态**

新增 `enum ConnectionStatus { case never, connected, disconnected }`。`refreshConnection()` 读取 `mcp.log` 最后 200 行，按出现顺序取最后一条桥接记录：`桥接进程启动` 为已连接，`桥接已断开` 或 `ERROR 转发失败` 为已断开。主界面顶部状态行右侧显示对应文字。

- [ ] **Step 3: 类型检查与构建**

Run: `xcrun swiftc -typecheck app/main.swift && bash app/build.sh`
Expected: 无错误，输出 `已安装`。

### Task 4: 脚本打包与文档

**Files:**
- Modify: `app/build.sh`
- Modify: `app/main.swift`
- Modify: `README.md`
- Modify: `HANDOFF.md`

- [ ] **Step 1: 构建时复制脚本**

在签名前增加：

```bash
mkdir -p "$APP/Contents/Resources/scripts"
cp "$ROOT/../tools/local_command_mcp.py" "$ROOT/../tools/local_command_bridge.py" "$APP/Contents/Resources/scripts/"
```

- [ ] **Step 2: App 从 bundle 解析脚本路径**

```swift
private let servicePath: String? = Bundle.main.resourceURL?
    .appendingPathComponent("scripts/local_command_mcp.py").path
```

`start()` 中 `guard let servicePath` 失败时设置 `status = "找不到服务脚本，请重新安装 App"`。

- [ ] **Step 3: 验证打包与桥接**

Run: `ls "/Applications/Gemini Helper.app/Contents/Resources/scripts" && codesign --verify --deep --strict "/Applications/Gemini Helper.app" && printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' | /usr/bin/python3 "/Applications/Gemini Helper.app/Contents/Resources/scripts/local_command_bridge.py"`
Expected: 列出两个脚本，签名验证通过，返回 `initialize` 的 `result`。

- [ ] **Step 4: 更新文档**

README 的 MCP 配置命令改为 App 内桥接路径，说明脚本已随 App 打包、Token 重启复用、自恢复上限、日志轮转阈值与连接状态提示。HANDOFF 更新对应状态行并移除“服务脚本指向开发目录”的限制说明。
