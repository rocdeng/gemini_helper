# Gemini Helper 交接文档（v0.4.0 纯 Swift 统一版）

## 当前架构

`Gemini Helper.app` 已完成全量纯 Swift 重写，运行时零 Python 依赖，所有模块均编译进 `/Applications/Gemini Helper.app` 并由本地固定证书 `Gemini Helper Local Code Signing` 签名：

- `app/Shared/PrivateStorage.swift`：`0700`/`0600` 私有存储、原子写入、日志轮转（5MB）、`SecRandomCopyBytes` Bearer Token、`flock` 文件锁
- `app/Server/LocalHTTPServer.swift`：纯 Swift POSIX loopback (`127.0.0.1`) HTTP/1.1 并发服务器
- `app/Command/CommandRunner.swift`：本机命令执行引擎与 `CommandMCPService`（`127.0.0.1:18766/mcp`，Bearer 鉴权，仅暴露 `host_run_command`），进程内审批队列通过回调实时触发悬浮窗
- `app/Bridge/main.swift`：独立编译的 Foundation-only 原生桥接二进制 `Contents/MacOS/GeminiHelperBridge`
- `app/Dock/GeminiAXDriver.swift`：进程内 macOS Accessibility 驱动，读取 Gemini `account_config` protobuf 与 plist Security-Scoped Bookmarks，实现零弹窗会话复用、建槽与桌面恢复、工具确认自动放行
- `app/Dock/DockOrchestrator.swift`：任务编排状态机（会话池 2h 租约、每挂载最多保留 3 个空闲槽位、`.gemini-task/<id>/result.md` `DONE` 轮询与活跃自动延期、60s 健康巡检、自动续跑、`code == 14` 新会话重派、慢响应自动重启）
- `app/Dock/DockMCPService.swift`：独立隔离的派活 HTTP MCP 服务（`127.0.0.1:18767/mcp`，仅暴露 `dispatch`/`followup`/`status`）
- `app/Dock/DockView.swift` & `app/main.swift`：macOS Liquid Glass 双标签页界面（「本机命令」|「Claude 派活」）与菜单栏状态管理

## 关键安全边界

- 端口 `18766`（`CommandMCPService`）与端口 `18767`（`DockMCPService`）物理隔离，工具集合互不交叉
- 高危命令（`rm`/`rmdir`/`shred`/`sudo`/`su`/`dd`/`diskutil`/`mkfs`/`shutdown`/`reboot`）禁止 `always_allow`
- 全新目录首次通过 Claude MCP 派活前，需在「Claude 派活」页执行一次「预建 2 槽位」

## 遗留文件说明

- `tools/local_command_mcp.py` 与 `tools/local_command_bridge.py` 暂保留在仓库历史参考，已不再打入 `.app` bundle，也不会被运行时调用。
