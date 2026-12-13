#!/usr/bin/env python3
"""将 Gemini 的 stdio MCP 请求桥接到已运行的本机回环服务。"""

from __future__ import annotations

import json
import sys
import urllib.request
from pathlib import Path


def main():
    state = Path.home() / ".local/share/gemini-helper/server.json"
    config = json.loads(state.read_text(encoding="utf-8"))
    for line in sys.stdin:
        if not line.strip():
            continue
        request = urllib.request.Request(
            config["url"],
            data=line.encode("utf-8"),
            headers={
                "Authorization": f"Bearer {config['token']}",
                "Content-Type": "application/json",
            },
            method="POST",
        )
        try:
            req_id = json.loads(line).get("id")
            with urllib.request.urlopen(request, timeout=None) as response:
                body = response.read().decode("utf-8").strip()
                if body:
                    sys.stdout.write(body + "\n")
                    sys.stdout.flush()
        except Exception as exc:
            sys.stdout.write(json.dumps({
                "jsonrpc": "2.0", "id": req_id,
                "error": {"code": -32603, "message": f"本地协助服务不可用: {exc}"},
            }, ensure_ascii=False) + "\n")
            sys.stdout.flush()


if __name__ == "__main__":
    main()
