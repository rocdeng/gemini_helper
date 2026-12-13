# 本机工具验证记录

本目录的工具已经独立迁移到 `gemini_helper`。

使用方式以仓库根目录的 [`README.md`](../README.md) 为准；开发背景、已验证结论和下一步工作见 [`HANDOFF.md`](../HANDOFF.md)。

当前启动参数为可重复指定的 `--root`，不是旧验证阶段的 `--cwd`：

```bash
python3 tools/local_command_mcp.py \
  --root "$HOME/Projects" \
  --root "$HOME/Documents/Coding" \
  --http 18766
```

Gemini 本地 MCP 桥接命令：

```bash
/usr/bin/python3 /Users/dengpeng/Documents/Coding/gemini_helper/tools/local_command_bridge.py
```

本目录的测试：

```bash
python3 -m unittest tools/test_local_command_mcp.py
```

已验证 Gemini 自主调用本机 `pwd` 和项目测试命令；`gh workflow` 的真实审批仍需在新工程中验证，不应据此直接发版。
