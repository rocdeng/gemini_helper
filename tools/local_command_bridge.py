#!/usr/bin/env python3
"""将 Gemini 的 stdio MCP 请求桥接到已运行的本机回环服务。"""

from __future__ import annotations

import errno
import json
import os
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

NO_PROXY_OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}))
STARTUP_RETRY_SECONDS = 10
STARTUP_RETRY_INTERVAL = 0.25
LOG_MAX_BYTES = 5_000_000


def log_bridge(message: str) -> None:
    try:
        state = Path.home() / ".local/share/gemini-helper"
        state.mkdir(parents=True, exist_ok=True)
        state.chmod(0o700)
        log_path = state / "mcp.log"
        if log_path.exists() and log_path.stat().st_size > LOG_MAX_BYTES:
            os.replace(log_path, log_path.with_name(log_path.name + ".1"))
        ts = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime())
        with log_path.open("a", encoding="utf-8") as file:
            file.write(f"[{ts}] [bridge] {message}\n")
        log_path.chmod(0o600)
    except OSError:
        pass


def load_config(state_path: Path | None = None) -> dict:
    path = state_path or (Path.home() / ".local/share/gemini-helper/server.json")
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError as exc:
        raise RuntimeError("本机协助服务尚未启动（缺少 server.json），请先在菜单栏启动 Gemini Helper 服务") from exc
    except (ValueError, OSError) as exc:
        raise RuntimeError(f"读取本机服务配置失败: {exc}") from exc
    if not isinstance(data, dict) or not data.get("url") or not data.get("token"):
        raise RuntimeError("本机服务配置无效（缺少 url 或 token）")
    return data


def _write_json_line(payload: dict) -> bool:
    try:
        sys.stdout.write(json.dumps(payload, ensure_ascii=False) + "\n")
        sys.stdout.flush()
        return True
    except BrokenPipeError:
        log_bridge(f"WARN stdout 管道已关闭 pid={os.getpid()}")
        return False


def _post_request(config: dict, raw_line: str) -> str:
    request = urllib.request.Request(
        config["url"],
        data=raw_line.encode("utf-8"),
        headers={
            "Authorization": f"Bearer {config['token']}",
            "Content-Type": "application/json",
        },
        method="POST",
    )
    with NO_PROXY_OPENER.open(request, timeout=None) as response:
        return response.read().decode("utf-8").strip()


def _is_connection_refused(exc):
    reason = getattr(exc, "reason", exc)
    return isinstance(reason, ConnectionRefusedError) or (
        isinstance(reason, OSError) and reason.errno == errno.ECONNREFUSED
    )


def _load_config_ready(deadline):
    waiting = False
    while True:
        try:
            return load_config()
        except RuntimeError:
            if time.monotonic() >= deadline:
                raise
            if not waiting:
                log_bridge("WARN 等待本机服务生成配置")
                waiting = True
            time.sleep(STARTUP_RETRY_INTERVAL)


def _post_request_ready(config, raw_line, deadline):
    waiting = False
    while True:
        try:
            return _post_request(config, raw_line)
        except urllib.error.URLError as exc:
            if not _is_connection_refused(exc) or time.monotonic() >= deadline:
                raise
            if not waiting:
                log_bridge("WARN 本机服务尚未监听，等待启动")
                waiting = True
            time.sleep(STARTUP_RETRY_INTERVAL)
            try:
                config = load_config()
            except RuntimeError:
                pass


def main():
    log_bridge(f"桥接进程启动 pid={os.getpid()}")
    for line in sys.stdin:
        if not line.strip():
            continue
        req_id = None
        has_id = False
        method = None
        try:
            parsed = json.loads(line)
            if isinstance(parsed, dict):
                method = parsed.get("method")
                if "id" in parsed and parsed["id"] is not None:
                    req_id = parsed["id"]
                    has_id = True
        except ValueError as exc:
            log_bridge(f"ERROR 请求 JSON 解析失败: {exc}")
            if not _write_json_line({
                "jsonrpc": "2.0", "id": None,
                "error": {"code": -32700, "message": f"请求 JSON 解析失败: {exc}"},
            }):
                return
            continue

        try:
            deadline = time.monotonic() + (STARTUP_RETRY_SECONDS if has_id else 0)
            config = _load_config_ready(deadline)
            try:
                body = _post_request_ready(config, line, deadline)
            except urllib.error.HTTPError as exc:
                if exc.code != 403:
                    raise
                log_bridge("WARN 收到 403，重读 server.json 后自动重试")
                refreshed = load_config()
                if refreshed.get("token") == config.get("token") and refreshed.get("url") == config.get("url"):
                    raise
                body = _post_request(refreshed, line)
            if body:
                try:
                    sys.stdout.write(body + "\n")
                    sys.stdout.flush()
                except BrokenPipeError:
                    log_bridge(f"WARN stdout 管道已关闭 pid={os.getpid()}")
                    return
        except Exception as exc:
            log_bridge(f"ERROR 转发失败 method={method} id={req_id}: {exc}")
            if not has_id:
                continue
            if not _write_json_line({
                "jsonrpc": "2.0", "id": req_id,
                "error": {"code": -32603, "message": f"本地协助服务不可用: {exc}"},
            }):
                return
    log_bridge(f"桥接已断开 pid={os.getpid()}（Gemini 已关闭连接，新开会话或重新发消息可恢复）")


if __name__ == "__main__":
    main()
