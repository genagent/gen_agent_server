import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


GAS = Path(__file__).resolve().parents[1] / "bin" / "gas"
TOKEN = "RUNNER-TOKEN-SECRET"
EVENT = {
    "hook_event_name": "PostToolUse",
    "tool_name": "Bash",
    "tool_input": {"command": "cat private-data"},
    "tool_response": {"stdout": "private-data"},
    "session_id": "s-1",
}
OUTPUT = {"hookSpecificOutput": {"hookEventName": "PostToolUse",
                                 "additionalContext": "Message from agent \"a\" via gen_agent_server"}}


class GasHookTest(unittest.TestCase):
    def setUp(self):
        self.requests = []
        self.headers = []
        self.replies = []
        test = self

        class Handler(BaseHTTPRequestHandler):
            def do_POST(self):
                request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                test.requests.append(request)
                test.headers.append({k.lower(): v for k, v in self.headers.items()})
                reply = test.replies.pop(0) if test.replies else None
                if reply is None:
                    self.send_error(500, "private-data")
                    return
                if isinstance(reply, float):
                    time.sleep(reply)
                    return
                raw = reply if isinstance(reply, bytes) else json.dumps(
                    {"jsonrpc": "2.0", "id": request["id"], **reply}).encode()
                self.send_response(200)
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)

            def log_message(self, *_args):
                pass

        server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        worker = threading.Thread(target=server.serve_forever, args=(0.01,), daemon=True)
        worker.start()
        self.addCleanup(server.server_close)
        self.addCleanup(worker.join)
        self.addCleanup(server.shutdown)

        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        token_file = Path(tmp.name) / "runner-token"
        token_file.write_text(TOKEN + "\n")

        self.port = server.server_port
        self.env = {
            **os.environ,
            "GEN_AGENT_SERVER_AGENT": "worker",
            "GEN_AGENT_SERVER_URL": f"http://127.0.0.1:{server.server_port}/mcp",
            "GEN_AGENT_SERVER_TOKEN_FILE": str(token_file),
            "no_proxy": "*",
        }

    def hook(self, stdin=json.dumps(EVENT), env=None):
        started = time.monotonic()
        done = subprocess.run([sys.executable, "-I", str(GAS), "hook"], input=stdin,
                              env=env or self.env, capture_output=True, text=True, timeout=10)
        return done, time.monotonic() - started

    def assert_failed_open(self, done, message):
        self.assertEqual(done.returncode, 0)
        self.assertEqual(done.stdout, "")
        self.assertEqual(done.stderr, "gas hook: " + message + "\n")
        self.assert_private(done)

    def assert_private(self, done):
        for text in (done.stdout, done.stderr):
            self.assertNotIn(TOKEN, text)
            self.assertNotIn("private-data", text)

    def test_prints_the_hook_output_as_one_json_line(self):
        self.replies.append({"result": {"structuredContent": {"ok": True, "output": OUTPUT}}})
        done, _ = self.hook()
        self.assertEqual(done.returncode, 0)
        self.assertEqual(done.stderr, "")
        self.assertEqual(done.stdout.count("\n"), 1)
        self.assertEqual(json.loads(done.stdout), OUTPUT)

        # Only the event name and tool name are sent, with the runner token.
        [request] = self.requests
        self.assertEqual(request["method"], "tools/call")
        self.assertEqual(request["params"], {"name": "hook_event", "arguments": {
            "agent": "worker",
            "event": {"hook_event_name": "PostToolUse", "tool_name": "Bash"},
        }})
        self.assertEqual(self.headers[0]["authorization"], "Bearer " + TOKEN)
        self.assertNotIn("private-data", json.dumps(request))

    def test_prints_nothing_without_output(self):
        self.replies.append({"result": {"structuredContent": {"ok": True}}})
        done, _ = self.hook()
        self.assertEqual((done.returncode, done.stdout, done.stderr), (0, "", ""))

    def test_server_down_fails_open(self):
        with socket.socket() as s:
            s.bind(("127.0.0.1", 0))
            port = s.getsockname()[1]
        env = {**self.env, "GEN_AGENT_SERVER_URL": f"http://127.0.0.1:{port}/mcp"}
        done, _ = self.hook(env=env)
        self.assert_failed_open(done, "server request failed")

    def test_http_error_fails_open(self):
        done, _ = self.hook()
        self.assert_failed_open(done, "server request failed")

    def test_timeout_fails_open_within_the_budget(self):
        self.replies.append(5.0)
        done, elapsed = self.hook()
        self.assert_failed_open(done, "timed out")
        self.assertLess(elapsed, 4.5)

    def test_invalid_stdin_fails_open_without_calling_the_server(self):
        for stdin in ("not json private-data", "[1, 2]", ""):
            with self.subTest(stdin=stdin):
                done, _ = self.hook(stdin=stdin)
                self.assert_failed_open(done, "invalid hook event on stdin")
        self.assertEqual(self.requests, [])

    def test_missing_environment_fails_open(self):
        for name in ("GEN_AGENT_SERVER_AGENT", "GEN_AGENT_SERVER_URL", "GEN_AGENT_SERVER_TOKEN_FILE"):
            with self.subTest(name=name):
                env = {k: v for k, v in self.env.items() if k != name}
                done, _ = self.hook(env=env)
                self.assert_failed_open(done, "hook environment is not set")
        self.assertEqual(self.requests, [])

    def test_unreadable_token_file_fails_open(self):
        env = {**self.env, "GEN_AGENT_SERVER_TOKEN_FILE": "/nonexistent/private-data"}
        done, _ = self.hook(env=env)
        self.assert_failed_open(done, "cannot read the token file")

    def test_tool_error_and_bad_replies_fail_open(self):
        cases = [
            ({"result": {"isError": True, "content": [{"type": "text", "text": "private-data"}]}},
             "hook_event failed"),
            ({"error": {"code": -32000, "message": "private-data"}}, "invalid server reply"),
            (b"not json private-data", "invalid server reply"),
        ]
        for reply, message in cases:
            with self.subTest(message=message):
                self.replies.append(reply)
                done, _ = self.hook()
                self.assert_failed_open(done, message)


if __name__ == "__main__":
    unittest.main()
