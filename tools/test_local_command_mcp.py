#!/usr/bin/env python3
import importlib.util
import os
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

MODULE_PATH = Path(__file__).resolve().parent / "local_command_mcp.py"
SPEC = importlib.util.spec_from_file_location("local_command_mcp", MODULE_PATH)
mcp = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(mcp)


class LocalCommandTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="geminidock-command-test-")
        self.root = Path(self.tmp.name).resolve()
        self.runner = mcp.CommandRunner(self.root)

    def tearDown(self):
        self.tmp.cleanup()

    def test_pwd_returns_real_stdout(self):
        result = self.runner.run({"command": "/bin/pwd", "cwd": str(self.root)})
        self.assertEqual(result["exit_code"], 0)
        self.assertEqual(result["stdout"].strip(), str(self.root))

    def test_pwd_is_the_only_default_command(self):
        result = self.runner.run({"cwd": str(self.root)})
        self.assertEqual(result["command"], "/bin/pwd")
        self.assertEqual(result["stdout"].strip(), str(self.root))

    def test_command_does_not_use_shell(self):
        result = self.runner.run({"command": "/bin/echo", "args": ["hello; echo not-run"], "cwd": str(self.root)})
        self.assertEqual(result["stdout"].strip(), "hello; echo not-run")
        self.assertFalse((self.root / "not-run").exists())

    def test_file_round_trip_and_subdirectory(self):
        child = self.root / "child"
        child.mkdir()
        path = child / "result.txt"
        self.runner.write_file(str(path), "测试内容\n")
        result = self.runner.read_file(str(path))
        self.assertEqual(result["content"], "测试内容\n")
        self.assertEqual(self.runner.resolve_cwd(str(child)), child)

    def test_rejects_paths_outside_root(self):
        with self.assertRaises(mcp.ToolError):
            self.runner.read_file("/etc/hosts")
        with self.assertRaises(mcp.ToolError):
            self.runner.write_file(str(self.root.parent / "outside.txt"), "x")
        with self.assertRaises(mcp.ToolError):
            self.runner.run({"command": "/bin/pwd", "cwd": str(self.root.parent)})

    def test_rejects_dangerous_command(self):
        with self.assertRaises(mcp.ToolError):
            self.runner.run({"command": "rm", "args": ["-rf", "."], "cwd": str(self.root)})
        self.assertTrue(self.root.exists())

    def test_timeout_kills_process_group(self):
        started = time.monotonic()
        result = self.runner.run({
            "command": "/bin/sh", "args": ["-c", "sleep 30 & wait"], "cwd": str(self.root), "timeout_sec": 1,
        })
        self.assertTrue(result["timed_out"])
        self.assertLess(time.monotonic() - started, 8)

    def test_bridge_and_tool_schema(self):
        req = {"jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": {}}
        resp = mcp.handle_request(req, self.runner)
        self.assertEqual([tool["name"] for tool in resp["result"]["tools"]], ["run_command", "read_file", "write_file"])


if __name__ == "__main__":
    unittest.main()
