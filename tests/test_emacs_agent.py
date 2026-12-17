"""Offline smoke tests for bin/emacs-agent MCP and queue fallback."""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BIN = ROOT / "bin" / "emacs-agent"


class EmacsAgentTests(unittest.TestCase):
    def test_mcp_initialize_and_tools_list(self) -> None:
        requests = [
            {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"clientInfo": {"name": "test"}}},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}},
            {"jsonrpc": "2.0", "id": 3, "method": "ping", "params": {}},
        ]
        stdin_data = "\n".join(json.dumps(req) for req in requests) + "\n"
        proc = subprocess.run(
            [sys.executable, str(BIN), "mcp"],
            input=stdin_data,
            text=True,
            capture_output=True,
            check=True,
            timeout=10,
        )
        replies = [json.loads(line) for line in proc.stdout.splitlines() if line.strip()]
        self.assertEqual([r["id"] for r in replies], [1, 2, 3])
        self.assertEqual(replies[0]["result"]["serverInfo"]["name"], "emacs")
        tool_names = {tool["name"] for tool in replies[1]["result"]["tools"]}
        self.assertTrue(
            {"emacs_open_file", "emacs_show_document", "emacs_show_diff", "emacs_get_context"}
            <= tool_names
        )
        self.assertEqual(replies[2]["result"], {})

    def test_notify_queues_when_emacs_unreachable(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            env = {
                **os.environ,
                "XDG_STATE_HOME": tmp,
                "EMACS_SOCKET_NAME": str(Path(tmp) / "no-such-socket"),
                "EMACSCLIENT": "/usr/bin/false",
            }
            proc = subprocess.run(
                [sys.executable, str(BIN), "notify", "hello from test"],
                env=env,
                text=True,
                capture_output=True,
                check=True,
                timeout=10,
            )
            self.assertIn("queued", proc.stdout.lower())
            pending = Path(tmp) / "agent-bridge" / "pending.jsonl"
            self.assertTrue(pending.is_file())
            record = json.loads(pending.read_text(encoding="utf-8").strip())
            self.assertEqual(record["action"], "notify")
            self.assertEqual(record["message"], "hello from test")


if __name__ == "__main__":
    unittest.main()
