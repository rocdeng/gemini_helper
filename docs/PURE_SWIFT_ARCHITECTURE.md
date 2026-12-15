# Gemini Helper 纯 Swift 统一双通道架构实现方案

## 1. 目标与范围

将 `Gemini Helper.app` 全面重写为**零 Python 依赖的纯 Swift 原生 macOS 菜单栏应用**，同时承载两条物理隔离的双向能力：

1. **本机命令通道（Gemini.app → 本机）**：保留现有 `host_run_command` 工具的全部安全语义、FIFO 审批队列、永久授权、日志与连接状态检测，从 `local_command_mcp.py` + `local_command_bridge.py` 全面迁移为进程内 Swift 服务（`127.0.0.1:18766/mcp`）+ 原生 Swift stdio 桥接二进制（`GeminiHelperBridge`）。
2. **Claude 派活通道（Claude Code → Gemini.app）**：将原 `geminidock` 的核心链路（`ax_helper.swift` + `gemini-app-run` 核心状态机 + `mcp_server.py`）全部以纯 Swift 进程内实现，监听独立回环 HTTP MCP 端口（`127.0.0.1:18767/mcp`），使 macOS TCC 辅助功能权限彻底收口到已固定签名的 `/Applications/Gemini Helper.app`。

## 2. 核心隔离原则

- **端口与工具严格隔离**：`18766` 仅暴露 `host_run_command`（Bearer Token 鉴权）；`18767` 仅暴露 `dispatch` / `followup` / `status`。Gemini.app 绝不会看到派活工具，杜绝套娃。
- **TCC 权限收口**：`GeminiAXDriver` 在 `GeminiHelper` 主进程内运行，Claude 通过 HTTP 调用，全机仅需给 `/Applications/Gemini Helper.app` 授予一次辅助功能权限。
- **零 Python 运行时依赖**：App Bundle 内不再打包任何 `.py` 文件。

## 3. 模块划分

| 模块路径 | 职责 |
| :--- | :--- |
| `app/Shared/PrivateStorage.swift` | `0700`/`0600` 私有读写、原子替换、5MB 日志轮转、Bearer Token 管理、文件锁 |
| `app/Server/LocalHTTPServer.swift` | 纯 Swift POSIX 回环 HTTP/1.1 服务（`127.0.0.1`、并发连接、优雅关闭） |
| `app/Command/CommandRunner.swift` | 纯 Swift `host_run_command` 引擎、多根目录校验、高危命令拦截、永久授权、进程组超时强杀、FIFO 审批与 MCP 路由 |
| `app/Bridge/main.swift` | 纯 Foundation 原生 stdio → HTTP 桥接二进制 `GeminiHelperBridge`（冷启动 <15ms，10s 启动重试与 403 令牌刷新） |
| `app/Dock/GeminiAXDriver.swift` | 进程内 AX 驱动（多账号 `account_config` protobuf 解析、plist 书签、零弹窗侧边栏复用、菜单建槽与桌面恢复、备份提示跳过、工具确认自动放行、续跑、停止） |
| `app/Dock/DockOrchestrator.swift` | 纯 Swift 编排器（高/低优先级调度锁、`conv_pool.json` + 2 小时保留期、`.gemini-task/<id>/` 交接、`result.md` 末行 `DONE` 轮询、活跃自动延时、自动续跑、需要注意超时、慢响应自动重启） |
| `app/Dock/ClaudeMCPServer.swift` | `127.0.0.1:18767/mcp` Streamable HTTP JSON-RPC 2.0 服务（`dispatch` / `followup` / `status`） |
| `app/Dock/DockView.swift` | Liquid Glass 风格的「Claude 派活」主视图（通道启停、辅助功能检测、预建槽位、一键配置 Claude MCP + Skill、任务列表与 `result.md` 预览） |
| `app/main.swift` | 统一入口：菜单栏、主窗口顶部「本机命令 / Claude 派活」切换、审批弹窗、MCP 实时日志窗 |
| `app/build.sh` | 编译 `GeminiHelper` + `GeminiHelperBridge`、打包 `SKILL.md`、固定本机自签名并安装到 `/Applications/Gemini Helper.app` |
| `tests/run_tests.swift` | 纯 Swift 单元测试，覆盖 `CommandRunner`、`LocalHTTPServer`、`GeminiAXDriver`、`DockOrchestrator` 与 `ClaudeMCPServer` |

## 4. 状态与配置文件

- 本机命令通道：`~/.local/share/gemini-helper/`（`server.json`、`token`、`permissions.json`、`request-log.jsonl`、`mcp.log`）
- Claude 派活通道：`~/.local/share/gemini-helper/dock/`（`conv_pool.json`、`tasks/*.json`、`app_health.json`、`helper_metrics.jsonl`、`tool_allowances.jsonl`、`alerts.jsonl`）

## 5. 验证清单

1. `xcrun swiftc -typecheck` 检查主 App 与 Bridge 全部 Swift 文件。
2. 编译并运行 `tests/run_tests.swift` 全部纯 Swift 单元测试。
3. 执行 `bash app/build.sh` 完成 Release 构建、固定本机签名验证（`codesign --verify --deep --strict`）并安装到 `/Applications/Gemini Helper.app`。
