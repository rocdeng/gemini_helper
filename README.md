# Gemini Helper

Gemini 的本机命令与文件协助工具。

**你直接和 Gemini 对话，Gemini 自己负责分析、编码、画图和任务决策；只有沙箱能力不够时，Gemini 通过本地 MCP 请求 Gemini Helper 执行本机命令或文件操作。**

这里没有 Claude、Codex、外部 Agent 或模型 API，也没有任务规划器。

## 已验证的真实闭环

1. 在 Gemini App 的「本地 MCP」中配置桥接命令。
2. Gemini 根据自然语言任务自主发起 `run_command` 调用。
3. 本机服务执行 `/bin/pwd`，将真实 stdout 返回 Gemini。
4. Gemini 未显式被要求使用 MCP 时，也能根据“检查项目并运行测试”的任务自主调用工具。

## 当前工具

| 工具 | 说明 |
| :--- | :--- |
| `run_command` | 在授权范围内执行命令，返回退出码、stdout、stderr；不使用 shell；支持超时和输出截断 |
| `read_file` | 读取授权范围内的文本文件，最大 1 MB |
| `write_file` | 创建或覆盖授权范围内的文本文件，最大 1 MB |

`gh workflow ...` 支持菜单栏审批：允许一次、始终允许当前项目、拒绝。其他 `gh` 命令及高风险命令仍拒绝。

## 目录模型

启动服务时指定一个或多个允许访问的根目录。Gemini 每次调用传入实际 `cwd`，不需要因换项目而重启服务：

```bash
python3 tools/local_command_mcp.py \
  --root "$HOME/Projects" \
  --root "$HOME/Documents/Coding" \
  --http 18766
```

每次实际路径仍会检查是否位于这些根目录内。`gh workflow` 的“始终允许”按实际项目路径保存，不能跨项目复用。

## Gemini 本地 MCP 配置

在 Gemini App 打开：

```text
自定义 → 关联应用（连接器）→ 自定义 → 本地 MCP
```

| 字段 | 值 |
| :--- | :--- |
| 名称 | `gemini-helper` |
| 命令 | `/usr/bin/python3 /Users/dengpeng/Documents/Coding/gemini_helper/tools/local_command_bridge.py` |

首次连接后，可以直接对 Gemini 说：

```text
请检查当前项目的测试是否通过，并告诉我实际执行的命令和结果。
```

不需要显式叫它“使用 MCP”。修改工具名称或参数 schema 后，应删除并重新注册连接器，避免旧缓存。

## 菜单栏 App

```bash
bash app/build.sh
open 'app/Gemini Helper.app'
```

功能：菜单栏入口、服务状态、启动/停止/重启、授权根目录选择、手动命令执行、日志入口、GitHub Workflow 审批与撤销授权。

**当前是开发版本，App 内的服务脚本路径仍是开发目录绝对路径，尚未做正式打包、签名、自动启动或脱离源码目录运行。**

## 状态与日志

```text
~/.local/share/gemini-helper/
```

包含服务配置、审批请求、权限规则和命令日志。服务使用本机回环地址和随机 Bearer Key。

## 测试

```bash
python3 -m unittest tools/test_local_command_mcp.py
/usr/bin/python3 -m unittest tools/test_local_command_mcp.py
bash app/build.sh
```

详见 `HANDOFF.md`。
