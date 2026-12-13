#!/usr/bin/env python3
"""Gemini 的本机命令工具。没有模型调用、任务规划或外部 Agent。"""

from __future__ import annotations

import argparse
import fcntl
import json
import os
import signal
import shutil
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
    temp = path.with_name(f".{path.name}.{os.getpid()}.{threading.get_ident()}.tmp")
    try:
        with temp.open("w", encoding="utf-8") as file:
            file.write(text)
            file.flush()
            os.fsync(file.fileno())
        temp.chmod(0o600)
        os.replace(temp, path)
    finally:
        try:
            temp.unlink()
        except FileNotFoundError:
            pass


def append_private_line(path, text):
    with path.open("a", encoding="utf-8") as file:
        file.write(text)
    path.chmod(0o600)

MAX_OUTPUT = 64_000
DEFAULT_TIMEOUT = 120
MAX_TIMEOUT = 3600
HIGH_RISK_COMMANDS = {
    "rm", "rmdir", "shred", "sudo", "su", "dd", "diskutil", "mkfs", "shutdown", "reboot",
}
TOOLS = [
    {
        "name": "run_command",
        "description": "在已授权项目目录内执行本机命令，默认需要用户审批。查询当前目录时可省略 command，默认执行 pwd；其他命令必须传 command。不使用 shell，返回真实退出码、stdout 和 stderr。",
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
]


class ToolError(ValueError):
    pass


class ApprovalError(ToolError):
    def __init__(self, message, approval, executable=None, cwd=None):
        super().__init__(message)
        self.approval = approval
        self.executable = executable
        self.cwd = cwd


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
        self.approval_condition = threading.Condition()
        self.next_ticket = 0
        self.serving_ticket = 0
        self.stopping = False

    def resolve_executable(self, command):
        path = Path(command).expanduser()
        resolved = shutil.which(command, path="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin") if not path.is_absolute() else command
        if resolved is None:
            raise ToolError(f"找不到可执行程序：{command}")
        return str(Path(resolved).resolve())

    def is_command_allowed(self, cwd, executable):
        if Path(executable).name in HIGH_RISK_COMMANDS:
            return False
        ensure_private_dir(self.state)
        with (self.state / "permissions.lock").open("a+") as lock:
            fcntl.flock(lock, fcntl.LOCK_SH)
            try:
                data = json.loads((self.state / "permissions.json").read_text(encoding="utf-8"))
                return bool(data.get("always_allow", {}).get(str(cwd), {}).get(executable))
            except (FileNotFoundError, ValueError, OSError):
                return False
            finally:
                fcntl.flock(lock, fcntl.LOCK_UN)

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

    def run(self, args):
        command = args.get("command", "/bin/pwd")
        raw_args = args.get("args", [])
        if not isinstance(command, str) or not command.strip():
            raise ToolError("command 必须是非空字符串")
        if not isinstance(raw_args, list) or any(not isinstance(item, str) for item in raw_args):
            raise ToolError("args 必须是字符串数组")
        executable = Path(command).name
        executable_path = self.resolve_executable(command)
        cwd = self.resolve_cwd(args.get("cwd"))
        timeout = args.get("timeout_sec", DEFAULT_TIMEOUT)
        if isinstance(timeout, bool) or not isinstance(timeout, (int, float)) or not 1 <= timeout <= MAX_TIMEOUT:
            raise ToolError("timeout_sec 必须在 1–3600 秒之间")
        job_id = uuid.uuid4().hex[:12]
        if self.is_command_allowed(cwd, executable_path):
            approval = "remembered"
        else:
            approval = self.approve_command(command, executable_path, raw_args, cwd)
        args["approval"] = approval
        env = os.environ.copy()
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + str(Path.home() / ".local/bin") + ":/usr/bin:/bin:/usr/sbin:/sbin"
        process = subprocess.Popen(
            [executable_path] + raw_args, cwd=cwd, env=env,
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
            "executable": executable_path,
            "approval": approval, "exit_code": process.returncode, "timed_out": timed_out,
            "stdout": stdout[-MAX_OUTPUT:], "stderr": stderr[-MAX_OUTPUT:],
            "stdout_truncated": len(stdout) > MAX_OUTPUT, "stderr_truncated": len(stderr) > MAX_OUTPUT,
        }
        with self.lock:
            self.results[job_id] = payload
        return payload

    def approve_command(self, command, executable, args, cwd):
        job_id = uuid.uuid4().hex[:12]
        with self.approval_condition:
            ticket = self.next_ticket
            self.next_ticket += 1
            while ticket != self.serving_ticket and not self.stopping:
                self.approval_condition.wait(timeout=0.5)
            if self.stopping:
                self.next_ticket -= 1
                self.approval_condition.notify_all()
                raise ApprovalError("服务已停止，命令未执行", "rejected", executable=executable, cwd=str(cwd))
        ensure_private_dir(self.state)
        write_private_text(self.pending_file, json.dumps({
            "job_id": job_id, "command": command, "args": args, "cwd": str(cwd),
            "executable": executable, "can_always_allow": Path(executable).name not in HIGH_RISK_COMMANDS,
            "requested_at": time.time(),
        }, ensure_ascii=False))
        deadline = time.monotonic() + 300
        try:
            while time.monotonic() < deadline:
                if self.stopping:
                    raise ApprovalError("服务已停止，命令未执行", "rejected", executable=executable, cwd=str(cwd))
                try:
                    decision = json.loads(self.decision_file.read_text(encoding="utf-8"))
                except FileNotFoundError:
                    decision = {}
                if decision.get("job_id") == job_id:
                    action = decision.get("action")
                    if action == "allow_once":
                        return "once"
                    if action == "always_allow" and Path(executable).name not in HIGH_RISK_COMMANDS:
                        self.save_command_permission(cwd, executable)
                        return "always"
                    if action == "always_allow":
                        raise ApprovalError(f"{executable} 只能逐次批准", "rejected", executable=executable, cwd=str(cwd))
                    raise ApprovalError(f"用户拒绝了命令：{executable}", "rejected", executable=executable, cwd=str(cwd))
                time.sleep(0.1)
            raise ApprovalError(f"等待人工批准 {executable} 超时，请重试", "timeout", executable=executable, cwd=str(cwd))
        finally:
            for path in (self.pending_file, self.decision_file):
                try:
                    path.unlink()
                except OSError:
                    pass
            with self.approval_condition:
                self.serving_ticket += 1
                self.approval_condition.notify_all()

    def save_command_permission(self, cwd, executable):
        if Path(executable).name in HIGH_RISK_COMMANDS:
            return
        ensure_private_dir(self.state)
        path = self.state / "permissions.json"
        with (self.state / "permissions.lock").open("a+") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            try:
                data = json.loads(path.read_text(encoding="utf-8"))
            except (FileNotFoundError, ValueError):
                data = {}
            data.setdefault("always_allow", {}).setdefault(str(cwd), {})[executable] = True
            write_private_text(path, json.dumps(data, ensure_ascii=False, indent=2))
            fcntl.flock(lock, fcntl.LOCK_UN)

    def shutdown(self):
        self.stopping = True
        with self.approval_condition:
            self.approval_condition.notify_all()
        with self.lock:
            processes = list(self.processes.values())
        for process in processes:
            try:
                os.killpg(process.pid, signal.SIGTERM)
            except ProcessLookupError:
                pass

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


def log_request(request, result, duration_ms):
    state = Path.home() / ".local/share/gemini-helper"
    ensure_private_dir(state)
    append_private_line(state / "request-log.jsonl", json.dumps({
        "ts": time.time(), "duration_ms": duration_ms, "request": request, "result": result,
    }, ensure_ascii=False) + "\n")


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
    started = time.monotonic()
    try:
        if name == "run_command":
            result = _tool_result(runner.run(args), False)
        else:
            return _error(req_id, -32601, f"未知工具: {name}")
    except ApprovalError as exc:
        args["approval"] = exc.approval
        payload = {"error": str(exc), "approval": exc.approval}
        if exc.executable:
            payload["executable"] = exc.executable
        if exc.cwd:
            payload["cwd"] = exc.cwd
        result = _tool_result(payload, True)
    except (ToolError, OSError, subprocess.SubprocessError) as exc:
        result = _tool_result({"error": str(exc)}, True)
    log_request({"method": method, "name": name, "arguments": args}, result, round((time.monotonic() - started) * 1000))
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
    stopping = threading.Event()

    def stop_service(*_):
        if stopping.is_set():
            return
        stopping.set()
        runner.shutdown()
        threading.Thread(target=server.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, stop_service)
    signal.signal(signal.SIGINT, stop_service)
    try:
        server.serve_forever()
    finally:
        runner.shutdown()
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
    parser = argparse.ArgumentParser(description="Gemini 本机命令协助工具")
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
