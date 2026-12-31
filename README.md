# Gemini Helper

Gemini 的本机命令协助与任务派发工具，纯 Swift 实现的 macOS 菜单栏 App，零 Python 依赖。

提供两条物理隔离的 MCP 通道：

| 通道 | 端口 | 方向 | 工具 |
| :--- | :--- | :--- | :--- |
| **本机命令** | `127.0.0.1:18766/mcp` | Gemini App → 本机 | `host_run_command`、`host_command_result` |
| **Claude 派活** | `127.0.0.1:18767/mcp` | Claude → Gemini App | `dispatch`、`followup`、`status` |

## 本机命令通道

Gemini 沙箱能力不够时，通过 Helper 在真实用户环境执行命令（如 `git`、`gh`、需要 Keychain 凭据的操作）。

**只有破坏性命令需要人工审批**，其余命令自动执行。审批弹窗统一按高危样式显示：红色脉冲边框、「高危命令」标签，置顶并响一声提示音。只能逐次处理，不提供「始终允许」，也没有倒计时，不点就不执行（300 秒后按超时拒绝）：

- **允许一次**：只执行当前命令。
- **拒绝**：不启动命令（默认按钮）。

触发审批的条件，命中任意一条即可：

1. 命令名是 `rm`、`rmdir`、`shred`、`sudo`、`su`、`dd`、`diskutil`、`mkfs`、`shutdown`、`reboot`。
2. 参数文本中出现上述命令名，或 `unlink`、`rmtree`、`removeItem`、`rmSync`、`unlinkSync`、`os.remove`、`os.unlink`、`os.rmdir`、`find … -delete`。用于识别 `bash -c "rm -f x"`、`python3 -c "shutil.rmtree(...)"` 这类写法。

`git`、`gh` 的所有子命令（包括 `git push --force`、`git reset --hard`、`git clean`、`gh workflow run`）都自动执行。

第 2 条是文本匹配：删除语句写在脚本文件里、或用未列出的 API 删除时识别不到；普通参数里出现这些词（如提交说明 `"rm old file"`）也会触发一次审批。

旧版「始终允许」规则不再生效。

### 文件通道（实验）

Gemini 经常在某一轮拿不到 MCP 工具，需要重新 @ 连接器。文件通道绕开 MCP：让 Gemini 用自带的 `run_command` 执行项目里的脚本，Helper 在沙箱外代为执行。

```bash
bash .gemini-task/host git status
```

只对**白名单里的项目目录**开启。在主窗口顶部点「白名单」管理：

- **添加目录…**：手动选择，可多选。
- **导入 Gemini 关联文件夹**：一次加入现有项目。
- **派活时自动把目标目录加入白名单**：默认开启。派活消息里会同时告诉 Gemini 用脚本执行需要凭据或联网的命令。
- **移除**：停止监听，并删除该项目里的 `host` 脚本和请求目录。

授权根目录在同一弹窗顶部设置，改后立即生效；授权根目录没有默认值：从未设置过时，切到「Agent 派活」标签会自动弹出这个弹窗，指定之前 MCP 命令和派活自动加入都不可用（白名单里手动添加和导入的目录不受影响）。

手动添加和导入的目录加进名单即视为授权，可以在授权根目录之外，但不能是家目录或它的上级；派活自动加入仍限授权根目录内。MCP 通道的目录限制不变。按项目逐个加：加父目录不会让子项目得到脚本。名单保存在 `~/.local/share/gemini-helper/file-channel.json`。

你自己手动开的会话，需要先让 Gemini 记住使用脚本：在「白名单」弹窗里点「复制指令」，发给任意一个 Gemini 会话一次。派活任务不需要这一步。

审批规则与 MCP 通道相同。**白名单项目里的任何进程都能通过它让 Helper 执行命令**（例如依赖的安装脚本，或同一目录中受沙箱限制的其他 agent），只对信任的项目开启。命令默认 120 秒超时。

### 配置 Gemini 本地 MCP

在 Gemini App 打开「自定义 → 关联应用（连接器）→ 自定义 → 本地 MCP」：

| 字段 | 值 |
| :--- | :--- |
| 名称 | `gemini-helper` |
| 命令 | `~/.local/share/gemini-helper/gemini-helper-bridge` |

这是编译好的原生二进制，不是 Python 脚本。修改工具 schema 后需删除并重新注册连接器，新增的 `host_command_result` 才会出现在 Gemini 里。

## Claude 派活通道

让 Claude（或其他 agent）把独立任务派给 Gemini App 后台执行，不抢前台、不动鼠标键盘。

### 使用前提

1. Gemini App 已登录并支持「任务（Task）模式」。
2. 在 Gemini「设置 → 任务 → 关联的文件夹」添加项目父目录。
3. 在「系统设置 → 隐私与安全性 → 辅助功能」中允许 `/Applications/Gemini Helper.app`。
4. 在 Helper 的「Claude 派活」页为目标目录点「预建 2 槽位」。

### 注册到 Claude Code

```bash
claude mcp add --transport http -s user gemini-app http://127.0.0.1:18767/mcp
```

也可在「Claude 派活」页点「复制接入命令」。

### 日常使用

直接对 Claude 说：

```text
让 Gemini 去 /path/to/project 读取 README.md 并总结要点。
```

Claude 会调用 `dispatch`，Gemini App 在后台会话中执行，结果写入 `<项目>/.gemini-task/<任务ID>/result.md` 后返回。追问时 Claude 使用 `followup`，沿用同一 Gemini 会话。

在 Helper 的「Claude 派活」页可以查看任务书、执行状态、自动续跑次数和 `result.md` 内容。

## 构建与安装

```bash
bash app/build.sh
open '/Applications/Gemini Helper.app'
```

Release 编译、固定本机自签名（`Gemini Helper Local Code Signing`）、验证后自动安装到 `/Applications`。首次构建会在登录钥匙串创建证书，后续复用，不使用 ad-hoc。

菜单栏左键打开主窗口，右键显示菜单。主窗口打开时显示 Dock 图标，关闭后恢复菜单栏专属模式。

右键菜单提供「登录时自动启动」和「自动启动服务」两个独立选项，默认关闭。

## 服务稳定性

| 行为 | 说明 |
| :--- | :--- |
| Token 复用 | Bearer Key 以私有权限保存，服务重启后保持不变。 |
| 异常退出自恢复 | 服务意外退出时自动重启，最多连续 3 次，稳定运行 60 秒后重新计数。 |
| 连接状态 | 主界面显示 Gemini 连接状态。 |
| 日志轮转 | 日志超过 5 MB 时轮转为 `.1`，只保留一份备份。 |

Gemini 按会话缓存工具清单，服务重启或断开后旧会话不会恢复工具，需要新开会话。

## 状态与日志

```text
~/.local/share/gemini-helper/          # 本机命令通道
~/.local/share/gemini-helper/dock/     # Claude 派活通道
```

## 测试

```bash
# 纯 Swift 单元测试
xcrun swiftc -O -whole-module-optimization \
  -framework ApplicationServices -framework Cocoa -framework SwiftUI \
  -framework ServiceManagement -framework Security \
  app/Shared/PrivateStorage.swift app/Server/LocalHTTPServer.swift \
  app/Command/CommandRunner.swift app/Command/FileCommandChannel.swift app/Dock/GeminiAXDriver.swift \
  app/Dock/DockOrchestrator.swift app/Dock/DockMCPService.swift app/Dock/AgentIntegration.swift app/LockedUse/*.swift \
  tests/run_tests.swift -o /tmp/gemini-helper-tests && /tmp/gemini-helper-tests

bash app/build.sh
```

详见 `HANDOFF.md` 和 `docs/PURE_SWIFT_ARCHITECTURE.md`。
