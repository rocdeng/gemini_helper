#!/usr/bin/env python3
"""Gemini 的本机命令和文件工具。没有模型调用、任务规划或外部 Agent。"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import signal
import subprocess
import sys
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent.parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

def ensure_private_dir(path):
    path.mkdir(parents=True, exist_ok=True)
    path.chmod(0o700)


def write_private_text(path, text):
    path.write_text(text, encoding="utf-8")
    path.chmod(0o600)


def append_private_line(path, text):
    with path.open("a", encoding="utf-8") as file:
        file.write(text)
    path.chmod(0o600)

MAX_OUTPUT = 64_000
MAX_FILE_BYTES = 1_000_000
MAX_WRITE_BYTES = 1_000_000
DEFAULT_TIMEOUT = 120
MAX_TIMEOUT = 3600
BLOCKED_COMMANDS = {
    "rm", "rmdir", "shred", "mkfs", "diskutil", "dd", "sudo", "su", "osascript",
    "chmod", "chown", "launchctl", "kill", "killall", "pkill", "shutdown", "reboot",
    "ssh", "scp", "sftp", "git", "brew", "mas", "defaults", "security",
}
TOOLS = [
    {
        "name": "run_command",
        "description": "在已授权项目目录内执行本机命令。查询当前目录时可省略 command，默认执行 pwd；其他命令必须传 command。不使用 shell，返回真实退出码、stdout 和 stderr。",
        "inputSchema": {
            "type": "object",
            "properties": {
                "command": {"type": "string", "description": "可执行文件名或绝对路径，如 npm、pytest"},
                "args": {"type": "array", "items": {"type": "string"}, "description": "参数数组，每项一个参数"},
                "cwd": {"type": "string", "description": "项目目录或其子目录的绝对路径"},
                "timeout_sec": {"type": "number", "description": "超时秒数，默认 120，最大 3600"},
            },
            "required": ["command", "cwd"],
        },
        "annotations": {"readOnlyHint": False, "destructiveHint": True},
    },
    {
        "name": "read_file",
        "description": "读取已授权项目目录内的文本文件，最大 1 MB。",
        "inputSchema": {
            "type": "object",
            "properties": {"path": {"type": "string", "description": "文件的绝对路径"}},
            "required": ["path"],
        },
        "annotations": {"readOnlyHint": True, "destructiveHint": False},
    },
    {
        "name": "write_file",
        "description": "在已授权项目目录内创建或覆盖文本文件，最大 1 MB。",
        "inputSchema": {
            "type": "object",
            "properties": {
                "path": {"type": "string", "description": "文件的绝对路径"},
                "content": {"type": "string", "description": "完整文件内容"},
            },
            "required": ["path", "content"],
        },
        "annotations": {"readOnlyHint": False, "destructiveHint": True},
    },
]


class ToolError(ValueError):
    pass


class CommandRunner:
    def __init__(self, roots):
        if isinstance(roots, (str, Path)):
            roots = [roots]
        self.roots = [Path(root).expanduser().resolve() for root in roots]
        if not self.roots or any(not root.is_dir() for root in self.roots):
            raise ToolError("至少需要一个已存在的授权根目录")
        self.state = Path.home() / ".local/share/gemini-helper"
        self.pending_file = self.state / "pending-command.json"
        self.decision_file = self.state / "command-decision.json"
        self.results = {}
        self.processes = {}
        self.lock = threading.Lock()

    def is_gh_workflow_allowed(self, root):
        path = self.state / "permissions.json"
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
            rules = data.get("always_allow", {})
            return bool(rules.get(str(root), {}).get("gh workflow"))
        except (FileNotFoundError, ValueError, OSError):
            return False

    def _inside_root(self, raw, label):
        if not isinstance(raw, str) or not raw.strip():
            raise ToolError(f"{label} 必须是项目目录内的绝对路径")
        path = Path(raw).expanduser().resolve()
        if not any(path == root or root in path.parents for root in self.roots):
            raise ToolError(f"{label} 不在已授权目录范围内")
        return path

    def resolve_cwd(self, raw):
        path = self._inside_root(raw, "cwd")
        if not path.is_dir():
            raise ToolError("cwd 不是已存在的目录")
        return path

    def read_file(self, raw):
        path = self._inside_root(raw, "path")
        if not path.is_file():
            raise ToolError("文件不存在或不是普通文件")
        if path.stat().st_size > MAX_FILE_BYTES:
            raise ToolError("文件超过 1 MB，请使用命令分段读取")
        return {"path": str(path), "content": path.read_text(encoding="utf-8")}

    def write_file(self, raw, content):
        path = self._inside_root(raw, "path")
        if not isinstance(content, str):
            raise ToolError("content 必须是字符串")
        if len(content.encode("utf-8")) > MAX_WRITE_BYTES:
            raise ToolError("文件内容超过 1 MB")
        if not path.parent.is_dir():
            raise ToolError("目标目录不存在，请先创建目录")
        path.write_text(content, encoding="utf-8")
        return {"path": str(path), "bytes_written": len(content.encode("utf-8"))}

    def run(self, args):
        command = args.get("command", "/bin/pwd")
        raw_args = args.get("args", [])
        if not isinstance(command, str) or not command.strip():
            raise ToolError("command 必须是非空字符串")
        if not isinstance(raw_args, list) or any(not isinstance(item, str) for item in raw_args):
            raise ToolError("args 必须是字符串数组")
        executable = Path(command).name
        if executable in BLOCKED_COMMANDS:
            raise ToolError(f"此验证版本不允许执行 {executable}；高风险命令需要后续审批")
        cwd = self.resolve_cwd(args.get("cwd"))
        if executable == "gh" and (not raw_args or raw_args[0] != "workflow"):
            raise ToolError("gh 只允许 workflow 子命令")
        if executable == "gh" and not self.is_gh_workflow_allowed(cwd):
            self.approve_gh_workflow(command, raw_args, cwd)
        timeout = args.get("timeout_sec", DEFAULT_TIMEOUT)
        if isinstance(timeout, bool) or not isinstance(timeout, (int, float)) or not 1 <= timeout <= MAX_TIMEOUT:
            raise ToolError("timeout_sec 必须在 1–3600 秒之间")
        job_id = uuid.uuid4().hex[:12]
        env = os.environ.copy()
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + str(Path.home() / ".local/bin") + ":/usr/bin:/bin:/usr/sbin:/sbin"
        process = subprocess.Popen(
            [command] + raw_args, cwd=cwd, env=env,
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True, start_new_session=True,
        )
        with self.lock:
            self.processes[job_id] = process
        timed_out = False
        try:
            stdout, stderr = process.communicate(timeout=timeout)
        except subprocess.TimeoutExpired:
            timed_out = True
            os.killpg(process.pid, signal.SIGTERM)
            try:
                stdout, stderr = process.communicate(timeout=5)
            except subprocess.TimeoutExpired:
                os.killpg(process.pid, signal.SIGKILL)
                stdout, stderr = process.communicate()
        finally:
            with self.lock:
                self.processes.pop(job_id, None)
        payload = {
            "job_id": job_id, "command": command, "args": raw_args, "cwd": str(cwd),
            "exit_code": process.returncode, "timed_out": timed_out,
            "stdout": stdout[-MAX_OUTPUT:], "stderr": stderr[-MAX_OUTPUT:],
            "stdout_truncated": len(stdout) > MAX_OUTPUT, "stderr_truncated": len(stderr) > MAX_OUTPUT,
        }
        with self.lock:
            self.results[job_id] = payload
        return payload

    def approve_gh_workflow(self, command, args, cwd):
        ensure_private_dir(self.state)
        job_id = uuid.uuid4().hex[:12]
        write_private_text(self.pending_file, json.dumps({
            "job_id": job_id, "command": command, "args": args, "cwd": str(cwd),
            "scope": "gh workflow", "requested_at": time.time(),
        }, ensure_ascii=False))
        deadline = time.monotonic() + 300
        try:
            while time.monotonic() < deadline:
                try:
                    decision = json.loads(self.decision_file.read_text(encoding="utf-8"))
                    if decision.get("job_id") == job_id:
                        action = decision.get("action")
                        if action == "allow_once":
                            return
                        if action == "always_allow":
                            self.save_gh_workflow_permission(cwd)
                            return
                        raise ToolError("用户拒绝了本次 gh workflow 命令")
                except FileNotFoundError:
                    pass
                time.sleep(0.5)
            raise ToolError("等待人工批准 gh workflow 超时，请重试")
        finally:
            for path in (self.pending_file, self.decision_file):
                try:
                    path.unlink()
                except OSError:
                    pass

    def save_gh_workflow_permission(self, root):
        path = self.state / "permissions.json"
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
        except (FileNotFoundError, ValueError):
            data = {}
        data.setdefault("always_allow", {}).setdefault(str(root), {})["gh workflow"] = True
        write_private_text(path, json.dumps(data, ensure_ascii=False, indent=2))

    def cancel(self, job_id):
        with self.lock:
            process = self.processes.get(job_id)
        if process is None:
            return False
        os.killpg(process.pid, signal.SIGTERM)
        return True


def _error(req_id, code, message):
    return {"jsonrpc": "2.0", "id": req_id, "error": {"code": code, "message": message}}


def _tool_result(payload, is_error=False):
    return {"isError": is_error, "content": [{"type": "text", "text": json.dumps(payload, ensure_ascii=False)}]}


def log_request(request, result):
    state = Path.home() / ".local/share/gemini-helper"
    ensure_private_dir(state)
    append_private_line(state / "request-log.jsonl", json.dumps({"ts": time.time(), "request": request, "result": result}, ensure_ascii=False) + "\n")


def handle_request(req, runner):
    if not isinstance(req, dict):
        raise ValueError("请求必须是对象")
    req_id = req.get("id")
    if req_id is None:
        return None
    params = req.get("params") or {}
    if not isinstance(params, dict):
        return _error(req_id, -32602, "params 必须是对象")
    method = req.get("method")
    if method == "initialize":
        return {"jsonrpc": "2.0", "id": req_id, "result": {
            "protocolVersion": "2024-11-05", "capabilities": {"tools": {}},
            "serverInfo": {"name": "gemini-helper", "version": "0.3.0"},
        }}
    if method == "ping":
        return {"jsonrpc": "2.0", "id": req_id, "result": {}}
    if method == "tools/list":
        return {"jsonrpc": "2.0", "id": req_id, "result": {"tools": TOOLS}}
    if method != "tools/call":
        return _error(req_id, -32601, f"未知方法: {method}")
    name = params.get("name")
    args = params.get("arguments") or {}
    if not isinstance(args, dict):
        return _error(req_id, -32602, "arguments 必须是对象")
    try:
        if name == "run_command":
            result = _tool_result(runner.run(args), False)
        elif name == "read_file":
            result = _tool_result(runner.read_file(args.get("path")))
        elif name == "write_file":
            result = _tool_result(runner.write_file(args.get("path"), args.get("content")))
        else:
            return _error(req_id, -32601, f"未知工具: {name}")
    except (ToolError, OSError, subprocess.SubprocessError) as exc:
        result = _tool_result({"error": str(exc)}, True)
    log_request({"method": method, "name": name, "arguments": args}, result)
    return {"jsonrpc": "2.0", "id": req_id, "result": result}


class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        if self.path != "/mcp" or self.headers.get("Authorization") != f"Bearer {self.server.token}":
            self.send_error(403)
            return
        try:
            req = json.loads(self.rfile.read(int(self.headers.get("Content-Length", "0"))))
            resp = handle_request(req, self.server.runner)
        except (ValueError, UnicodeDecodeError) as exc:
            resp = _error(None, -32700, str(exc))
        except Exception as exc:
            resp = _error(None, -32603, str(exc))
        if resp is None:
            self.send_response(202)
            self.end_headers()
            return
        data = (json.dumps(resp, ensure_ascii=False) + "\n").encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *_):
        pass


def serve_http(runner, port):
    import secrets

    token = secrets.token_urlsafe(32)
    server = ThreadingHTTPServer(("127.0.0.1", port), Handler)
    server.runner = runner
    server.token = token
    state = Path.home() / ".local/share/gemini-helper"
    ensure_private_dir(state)
    write_private_text(state / "server.json", json.dumps({
        "pid": os.getpid(), "roots": [str(root) for root in runner.roots], "token": token,
        "url": f"http://127.0.0.1:{port}/mcp", "version": "0.3.0",
    }, ensure_ascii=False))
    print(f"本机服务已启动：http://127.0.0.1:{port}/mcp；授权范围：{runner.roots}", file=sys.stderr, flush=True)
    try:
        server.serve_forever()
    finally:
        server.server_close()


def serve_stdio(runner):
    for line in sys.stdin:
        try:
            resp = handle_request(json.loads(line), runner)
        except json.JSONDecodeError as exc:
            resp = _error(None, -32700, str(exc))
        except Exception as exc:
            resp = _error(None, -32603, str(exc))
        if resp is not None:
            sys.stdout.write(json.dumps(resp, ensure_ascii=False) + "\n")
            sys.stdout.flush()


def main():
    parser = argparse.ArgumentParser(description="Gemini 本机命令和文件协助工具")
    parser.add_argument("--root", action="append", required=True, help="允许操作的根目录，可重复指定")
    parser.add_argument("--http", type=int, metavar="PORT", help="监听 127.0.0.1 的指定端口；否则使用 stdio")
    args = parser.parse_args()
    runner = CommandRunner(args.root)
    if args.http is None:
        serve_stdio(runner)
    else:
        serve_http(runner, args.http)


if __name__ == "__main__":
    main()
