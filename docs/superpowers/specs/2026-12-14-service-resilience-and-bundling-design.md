# 服务稳定性与脚本打包设计

## 范围

五项优化：重启复用 Bearer Token、服务异常退出自恢复、MCP 断开提示、日志轮转、Python 脚本打包进 App bundle。不包含审批转发和审批等待时间配置。

## Token 复用

- `serve_http` 首次生成随机 Token，以 0600 权限保存到状态目录的 `token` 文件；后续启动读取并复用。
- `server.json` 仍写入同一 Token。文件缺失、为空或格式非法时重新生成并覆盖。
- 测试使用临时 HOME，验证两次启动 Token 一致，以及损坏文件会被替换。

## 服务自恢复

- App 记录“曾观察到服务正常运行”。该服务进程随后退出且不是用户主动停止时，自动重新启动。
- 连续自动重启最多 3 次，间隔 5 秒；服务成功运行 60 秒后重置计数。
- 用户点击“停止”、点击“重启”、或 App 退出时不触发自恢复。
- 达到上限后状态显示“服务多次退出，已停止自动重启”，用户可手动启动。

## MCP 断开提示

- 桥接进程在 stdin 关闭时向 `mcp.log` 写入“桥接已断开”；启动失败或转发失败沿用现有 ERROR 记录。
- App 在主界面顶部显示最近的连接状态：已连接、已断开、从未连接。状态来自 `mcp.log` 的桥接启动、断开和错误记录。
- 服务重启后提示“Gemini 连接可能已断开，请新开会话”。提示只是告知，不尝试让旧会话恢复工具。

## 日志轮转

- `request-log.jsonl` 和 `mcp.log` 单个文件超过 5 MB 时，改名为 `.1` 并新建空文件；只保留一份备份。
- 不删除历史文件；原 `.1` 被新的轮转替换。App 的调用记录只读取当前文件。
- 轮转在写入前检查，由服务端和桥接共同遵守同一阈值。

## 脚本打包

- `app/build.sh` 将 `tools/local_command_mcp.py` 和 `tools/local_command_bridge.py` 复制到 `Contents/Resources/scripts/`，随 App 一起签名。
- App 从 `Bundle.main.resourceURL` 定位服务脚本，不再使用开发目录的绝对路径；找不到时显示明确错误。
- Gemini 本地 MCP 连接器改为：
  `/usr/bin/python3 "/Applications/Gemini Helper.app/Contents/Resources/scripts/local_command_bridge.py"`。
- 桥接脚本自身不依赖其他模块，可从 bundle 内直接运行。

## 验证

- Python 单元测试覆盖 Token 复用、损坏 Token 替换、日志轮转阈值、桥接断开记录。
- Swift 类型检查与 App 构建通过；已安装 App 的 `Resources/scripts` 包含两个脚本且签名验证通过。
- 通过 App 内的桥接脚本完成一次真实 `initialize` 握手。
- 自恢复行为通过隔离的服务进程验证，不影响用户当前运行的服务。
