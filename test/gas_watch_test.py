import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


GAS = Path(__file__).resolve().parents[1] / "bin" / "gas"


def summary(job_id, status, **fields):
    return {"result": {"structuredContent": {"job": {
        "id": job_id, "status": status, "prompt": "private-data", **fields,
    }}}}


class GasWatchTest(unittest.TestCase):
    def setUp(self):
        self.requests = []
        self.replies = []
        test = self

        class Handler(BaseHTTPRequestHandler):
            def do_POST(self):
                request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                test.requests.append(request)
                reply = test.replies.pop(0) if test.replies else None
                if reply is None:
                    self.send_error(500, "private-data")
                    return
                if isinstance(reply, float):
                    time.sleep(reply)
                    return
                if reply == "trickle":
                    self.send_response(200)
                    self.send_header("Content-Length", "50")
                    self.end_headers()
                    try:
                        for _ in range(50):
                            self.wfile.write(b" ")
                            time.sleep(0.05)
                    except (BrokenPipeError, ConnectionResetError):
                        pass
                    return
                raw = json.dumps({"jsonrpc": "2.0", "id": request["id"], **reply}).encode()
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
        self.env = {
            **os.environ,
            "GEN_AGENT_SERVER_URL": f"http://127.0.0.1:{server.server_port}/mcp",
            "GEN_AGENT_SERVER_TOKEN_FILE": os.devnull,
            "no_proxy": "*",
        }

    def command(self, args):
        return [sys.executable, "-I", str(GAS), "watch", *args]

    def watch(self, *args):
        return subprocess.run(self.command(args), env=self.env, capture_output=True,
                              text=True, timeout=5)

    def assert_polled(self, *ids):
        self.assertEqual(
            [(r["method"], r["params"]) for r in self.requests],
            [("tools/call", {"name": "job_get", "arguments": {
                "job_id": job_id, "view": "summary",
            }}) for job_id in ids],
        )

    def test_lost_is_terminal_like_failed(self):
        self.replies = [summary("abandoned", "lost")]
        result = self.watch("abandoned")
        self.assertEqual(result.returncode, 0)
        self.assertEqual(json.loads(result.stdout), {"id": "abandoned", "status": "lost"})
        self.assert_polled("abandoned")

    def test_changes_only_and_settled_jobs_are_not_polled(self):
        self.replies = [
            summary("active", "running", progress={"events": 0, "tool_calls": False}),
            summary("settled", "failed"),
            summary("active", "running", progress={"events": 0, "extra": "private-data"}),
            summary("active", "running", progress={"events": 2, "tool_calls": 1}),
            summary("active", "completed", progress={"events": 2, "tool_calls": 1}),
        ]
        result = self.watch("active", "--interval", "0.1", "settled", "active")
        self.assertEqual((result.returncode, result.stderr), (0, ""))
        self.assertEqual(result.stdout.splitlines(), [
            '{"id":"active","status":"running","events":0}',
            '{"id":"settled","status":"failed"}',
            '{"id":"active","status":"running","events":2,"tool_calls":1}',
            '{"id":"active","status":"completed","events":2,"tool_calls":1}',
        ])
        self.assert_polled("active", "settled", "active", "active", "active")

    def test_runner_without_progress(self):
        self.replies = [summary("a", "queued"), summary("a", "cancelled")]
        result = self.watch("a", "--interval", "0.1")
        self.assertEqual((result.returncode, result.stderr), (0, ""))
        self.assertEqual(result.stdout.splitlines(), [
            '{"id":"a","status":"queued"}',
            '{"id":"a","status":"cancelled"}',
        ])
        self.assert_polled("a", "a")

    def test_help_and_invalid_arguments(self):
        help_result = self.watch("--help")
        self.assertEqual(help_result.returncode, 0)
        self.assertIn("JOB_ID", help_result.stdout)
        for args in [[], [""], ["a"] * 21, ["a", "--file", "private-data"],
                     ["a", "--interval", "0"], ["a", "--interval", "nan"],
                     ["a", "--timeout", "inf"], ["a", "--timeout", "-1"],
                     ["a", "--timeout", "1e99"]]:
            with self.subTest(args=args):
                result = self.watch(*args)
                self.assertEqual(result.returncode, 2)
                self.assertNotIn("private-data", result.stderr)
        self.assert_polled()

    def test_errors_are_sanitized(self):
        cases = [
            ({"result": {"isError": True, "content": [
                {"type": "text", "text": "unknown_job: private-data"},
            ]}}, "unknown or expired"),
            ({"result": {"isError": True, "content": [
                {"type": "text", "text": "private-data"},
            ]}}, "job_get failed"),
            ({"error": {"message": "private-data"}}, "RPC failed"),
            (summary("a", "private-data"), "invalid job summary"),
            (None, "HTTP request failed"),
        ]
        for reply, diagnostic in cases:
            with self.subTest(diagnostic=diagnostic):
                self.replies.append(reply)
                result = self.watch("a")
                self.assertEqual((result.returncode, result.stdout), (1, ""))
                self.assertIn(diagnostic, result.stderr)
                self.assertNotIn("private-data", result.stderr)
                self.assertNotIn("Traceback", result.stderr)
        self.assert_polled(*(["a"] * len(cases)))

    def test_expiry_does_not_abandon_other_jobs(self):
        self.replies = [
            summary("a", "running"), summary("b", "queued"),
            {"result": {"isError": True, "content": [
                {"type": "text", "text": "unknown_job: private-data"},
            ]}},
            summary("b", "running"), summary("b", "completed"),
        ]
        result = self.watch("a", "b", "--interval", "0.1")
        self.assertEqual(result.returncode, 1)
        self.assertIn("unknown or expired (argument 1)", result.stderr)
        self.assertNotIn("private-data", result.stderr + result.stdout)
        self.assertEqual(json.loads(result.stdout.splitlines()[-1]), {"id": "b", "status": "completed"})
        self.assert_polled("a", "b", "a", "b", "b")

    def test_trickling_response_cannot_extend_deadline(self):
        self.replies = ["trickle"]
        start = time.monotonic()
        result = self.watch("a", "--timeout", "0.3")
        self.assertEqual((result.returncode, result.stdout), (124, ""))
        self.assertLess(time.monotonic() - start, 1.5)
        self.assert_polled("a")

    def test_timeout_bounds_request_and_stops_polling(self):
        self.replies = [2.0]
        start = time.monotonic()
        result = self.watch("a", "b", "--timeout", "0.2")
        self.assertEqual((result.returncode, result.stdout), (124, ""))
        self.assertEqual(result.stderr, "gas: watch timed out\n")
        self.assertLess(time.monotonic() - start, 1.5)
        self.assert_polled("a")

    def test_interrupt_after_flushed_running_snapshot(self):
        self.replies = [summary("a", "running")]
        with subprocess.Popen(self.command(["a", "--interval", "60", "--timeout", "2"]),
                              env=self.env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              text=True) as process:
            self.assertEqual(process.stdout.readline(), '{"id":"a","status":"running"}\n')
            process.send_signal(signal.SIGINT)
            self.assertEqual(process.communicate(timeout=3), ("", "gas: watch interrupted\n"))
            self.assertEqual(process.returncode, 130)
        self.assert_polled("a")


if __name__ == "__main__":
    unittest.main()
