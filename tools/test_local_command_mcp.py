#!/usr/bin/env python3
import importlib.util
import json
import io
import os
import tempfile
import threading
import unittest.mock
import time
import unittest
from pathlib import Path

MODULE_PATH = Path(__file__).resolve().parent / "local_command_mcp.py"
SPEC = importlib.util.spec_from_file_location("local_command_mcp", MODULE_PATH)
mcp = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(mcp)
BRIDGE_SPEC = importlib.util.spec_from_file_location("local_command_bridge", MODULE_PATH.with_name("local_command_bridge.py"))
bridge = importlib.util.module_from_spec(BRIDGE_SPEC)
BRIDGE_SPEC.loader.exec_module(bridge)


class LocalCommandTests(unittest.TestCase):
    def setUp(self):
        self.home = tempfile.TemporaryDirectory(prefix="gemini-helper-home-")
        self.old_home = os.environ.get("HOME")
        os.environ["HOME"] = self.home.name
        self.tmp = tempfile.TemporaryDirectory(prefix="gemini-helper-command-test-")
        self.root = Path(self.tmp.name).resolve()
        self.runner = mcp.CommandRunner(self.root)
        self.threads = []

    def tearDown(self):
        for thread in self.threads:
            thread.join(timeout=3)
        if self.old_home is None:
            os.environ.pop("HOME", None)
        else:
            os.environ["HOME"] = self.old_home
        self.tmp.cleanup()
        self.home.cleanup()

    def approve_next(self, runner, action):
        def wait_and_decide():
            deadline = time.monotonic() + 2
            while time.monotonic() < deadline:
                try:
                    pending = json.loads(runner.pending_file.read_text(encoding="utf-8"))
                    mcp.write_private_text(runner.decision_file, json.dumps({
                        "job_id": pending["job_id"], "action": action,
                    }))
                    return
                except FileNotFoundError:
                    time.sleep(0.01)
            raise AssertionError("没有收到审批请求")

        thread = threading.Thread(target=wait_and_decide)
        thread.start()
        self.threads.append(thread)

    def run_async(self, runner, cwd=None):
        result = []
        thread = threading.Thread(target=lambda: result.append(runner.run({
            "command": "/bin/pwd", "cwd": str(cwd or self.root),
        })))
        thread.start()
        self.threads.append(thread)
        return result

    def test_only_command_tool_is_exposed(self):
        req = {"jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": {}}
        resp = mcp.handle_request(req, self.runner)
        self.assertEqual([tool["name"] for tool in resp["result"]["tools"]], ["run_command"])
        self.assertFalse(hasattr(self.runner, "read_file"))
        self.assertFalse(hasattr(self.runner, "write_file"))

    def test_approval_once_runs_real_command_without_shell(self):
        self.approve_next(self.runner, "allow_once")
        result = self.runner.run({
            "command": "/bin/echo", "args": ["hello; echo not-run"], "cwd": str(self.root),
        })
        self.assertEqual(result["stdout"].strip(), "hello; echo not-run")
        self.assertEqual(result["approval"], "once")
        self.assertFalse((self.root / "not-run").exists())

    def test_rejected_command_does_not_create_process(self):
        self.approve_next(self.runner, "reject")
        with self.assertRaisesRegex(mcp.ToolError, "拒绝"):
            self.runner.run({
                "command": "/usr/bin/touch", "args": [str(self.root / "not-created")],
                "cwd": str(self.root),
            })
        self.assertFalse((self.root / "not-created").exists())

    def test_permanent_permission_is_exact_cwd_and_program(self):
        self.approve_next(self.runner, "always_allow")
        first = self.runner.run({"command": "/bin/pwd", "cwd": str(self.root)})
        second = self.runner.run({"command": "pwd", "cwd": str(self.root)})
        resolved_pwd = second["executable"]
        self.assertTrue(Path(resolved_pwd).is_absolute())
        child = self.root / "child"
        child.mkdir()
        with self.assertRaisesRegex(mcp.ToolError, "不在已授权"):
            self.runner.run({"command": "pwd", "cwd": str(self.root.parent)})
        self.assertFalse(self.runner.is_command_allowed(child, "pwd"))
        self.assertFalse(self.runner.is_command_allowed(self.root, "echo"))
        self.assertEqual(first["approval"], "always")
        self.assertEqual(second["approval"], "remembered")

    def test_high_risk_program_never_uses_permanent_permission(self):
        self.runner.save_command_permission(self.root, "rm")
        self.assertFalse(self.runner.is_command_allowed(self.root, "rm"))
        harmless = self.root / "rm"
        harmless.write_text("#!/bin/sh\n/bin/echo harmless\n", encoding="utf-8")
        harmless.chmod(0o700)
        self.approve_next(self.runner, "always_allow")
        with self.assertRaisesRegex(mcp.ToolError, "只能逐次"):
            self.runner.run({"command": str(harmless), "cwd": str(self.root)})
        self.approve_next(self.runner, "allow_once")
        result = self.runner.run({"command": str(harmless), "cwd": str(self.root)})
        self.assertEqual(result["stdout"].strip(), "harmless")
        self.assertEqual(result["approval"], "once")
        self.approve_next(self.runner, "reject")
        with self.assertRaisesRegex(mcp.ToolError, "拒绝"):
            self.runner.run({"command": str(harmless), "cwd": str(self.root)})

    def test_old_gh_workflow_permission_does_not_bypass_approval(self):
        path = self.runner.state / "permissions.json"
        path.parent.mkdir(parents=True)
        path.write_text(json.dumps({"always_allow": {str(self.root): {"gh workflow": True}}}))
        self.assertFalse(self.runner.is_command_allowed(self.root, "gh"))
        self.approve_next(self.runner, "reject")
        with self.assertRaisesRegex(mcp.ToolError, "拒绝"):
            self.runner.run({"command": "gh", "args": ["workflow", "list"], "cwd": str(self.root)})

    def test_concurrent_approvals_match_their_own_job_ids(self):
        first = self.run_async(self.runner)
        deadline = time.monotonic() + 2
        while not self.runner.pending_file.exists() and time.monotonic() < deadline:
            time.sleep(0.01)
        pending = json.loads(self.runner.pending_file.read_text(encoding="utf-8"))
        second = self.run_async(self.runner)
        mcp.write_private_text(self.runner.decision_file, json.dumps({
            "job_id": pending["job_id"], "action": "allow_once",
        }))
        deadline = time.monotonic() + 2
        while time.monotonic() < deadline:
            try:
                second_pending = json.loads(self.runner.pending_file.read_text(encoding="utf-8"))
                if second_pending["job_id"] != pending["job_id"]:
                    break
            except FileNotFoundError:
                pass
            time.sleep(0.01)
        else:
            self.fail("第二个命令未进入审批")
        mcp.write_private_text(self.runner.decision_file, json.dumps({
            "job_id": second_pending["job_id"], "action": "allow_once",
        }))
        for thread in self.threads:
            thread.join(timeout=2)
        self.assertEqual(len(first), 1)
        self.assertEqual(len(second), 1)
        self.assertNotEqual(first[0]["job_id"], second[0]["job_id"])

    def test_request_logs_approval_duration_and_complete_result(self):
        self.approve_next(self.runner, "allow_once")
        request = {"command": "/bin/pwd", "cwd": str(self.root)}
        response = mcp.handle_request({
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": {"name": "run_command", "arguments": request},
        }, self.runner)
        self.assertFalse(response["result"]["isError"])
        log = json.loads((Path.home() / ".local/share/gemini-helper/request-log.jsonl").read_text().strip())
        self.assertGreaterEqual(log["duration_ms"], 0)
        self.assertEqual(log["request"]["arguments"], request)
        self.assertIn("approval", log["request"]["arguments"])
        self.assertEqual(log["result"], response["result"])

    def test_rejection_is_logged(self):
        self.approve_next(self.runner, "reject")
        response = mcp.handle_request({
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": {"name": "run_command", "arguments": {"command": "/bin/pwd", "cwd": str(self.root)}},
        }, self.runner)
        self.assertTrue(response["result"]["isError"])
        log = json.loads((Path.home() / ".local/share/gemini-helper/request-log.jsonl").read_text().strip())
        payload = json.loads(log["result"]["content"][0]["text"])
        self.assertIn("拒绝", payload["error"])
        self.assertEqual(payload["approval"], "rejected")
        self.assertEqual(payload["executable"], "/bin/pwd")
        self.assertEqual(payload["cwd"], str(self.root))

    def test_permanent_permission_does_not_apply_to_another_same_named_program(self):
        self.approve_next(self.runner, "always_allow")
        first = self.runner.run({"command": "/bin/pwd", "cwd": str(self.root)})
        local = self.root / "pwd"
        local.write_text("#!/bin/sh\n/bin/echo local\n", encoding="utf-8")
        local.chmod(0o700)
        self.approve_next(self.runner, "reject")
        with self.assertRaisesRegex(mcp.ToolError, "拒绝"):
            self.runner.run({"command": str(local), "cwd": str(self.root)})
        self.assertEqual(first["executable"], "/bin/pwd")

    def test_permanent_permissions_do_not_lose_another_project(self):
        other = (self.root / "other").resolve()
        other.mkdir()
        self.runner.save_command_permission(self.root.resolve(), "/bin/pwd")
        self.runner.save_command_permission(other, "/bin/echo")
        self.assertTrue(self.runner.is_command_allowed(self.root.resolve(), "/bin/pwd"))
        self.assertTrue(self.runner.is_command_allowed(other, "/bin/echo"))
        self.assertFalse(self.runner.is_command_allowed(other, "/bin/pwd"))

    def test_unknown_file_tool_is_rejected(self):
        response = mcp.handle_request({
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": {"name": "read_file", "arguments": {"path": str(self.root)}},
        }, self.runner)
        self.assertIn("未知工具", response["error"]["message"])

    def test_bridge_waits_for_approval_and_long_commands(self):
        old_stdin = bridge.sys.stdin
        old_stdout = bridge.sys.stdout
        bridge.sys.stdin = io.StringIO('{"jsonrpc":"2.0","id":1,"method":"tools/call"}\n')
        bridge.sys.stdout = io.StringIO()
        response = unittest.mock.MagicMock()
        response.read.return_value = b"{}\n"
        response.__enter__.return_value = response
        try:
            state = Path.home() / ".local/share/gemini-helper"
            state.mkdir(parents=True)
            (state / "server.json").write_text(json.dumps({"url": "http://127.0.0.1:1/mcp", "token": "test"}))
            with unittest.mock.patch.object(bridge.urllib.request, "urlopen", return_value=response) as urlopen:
                bridge.main()
            self.assertIsNone(urlopen.call_args.kwargs["timeout"])
        finally:
            bridge.sys.stdin = old_stdin
            bridge.sys.stdout = old_stdout

    def test_timeout_kills_process_group(self):
        self.runner.save_command_permission(self.root.resolve(), "/bin/sh")
        started = time.monotonic()
        result = self.runner.run({
            "command": "/bin/sh", "args": ["-c", "sleep 30 & wait"],
            "cwd": str(self.root), "timeout_sec": 1,
        })
        self.assertTrue(result["timed_out"])
        self.assertLess(time.monotonic() - started, 8)

    def test_shutdown_rejects_pending_approval(self):
        result = []
        thread = threading.Thread(target=lambda: self.capture_error(result))
        thread.start()
        self.threads.append(thread)
        deadline = time.monotonic() + 2
        while not self.runner.pending_file.exists() and time.monotonic() < deadline:
            time.sleep(0.01)
        self.runner.shutdown()
        thread.join(timeout=2)
        self.assertIn("停止", str(result))

    def capture_error(self, result):
        try:
            self.runner.run({"command": "/bin/pwd", "cwd": str(self.root)})
        except mcp.ToolError as exc:
            result.append(str(exc))


if __name__ == "__main__":
    unittest.main()
