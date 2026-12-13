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
# The whole hook runs within 3 s; allow for interpreter startup and scheduling.
BUDGET = 3.0
ALLOWANCE = 0.6


def ok(output=None):
    content = {"ok": True}
    if output is not None:
        content["output"] = output
    return {"result": {"structuredContent": content}}


def serve(test, record, replies=None):
    """A loopback HTTP server that records requests and answers from `replies`."""

    class Handler(BaseHTTPRequestHandler):
        def handle_any(self):
            length = int(self.headers.get("Content-Length") or 0)
            body = self.rfile.read(length) if length else b""
            record.append({"path": self.path, "body": body.decode(errors="replace"),
                           "headers": {k.lower(): v for k, v in self.headers.items()}})
            reply = replies.pop(0) if replies else None
            if reply is None:
                self.send_error(500, "private-data")
                return
            if isinstance(reply, float):
                time.sleep(reply)
                return
            if isinstance(reply, tuple) and reply[0] == "redirect":
                self.send_response(302)
                self.send_header("Location", reply[1])
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            request_id = json.loads(body)["id"] if body else 1
            raw = reply if isinstance(reply, bytes) else json.dumps(
                {"jsonrpc": "2.0", "id": request_id, **reply}).encode()
            self.send_response(200)
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

        do_POST = do_GET = do_CONNECT = handle_any

        def log_message(self, *_args):
            pass

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    worker = threading.Thread(target=server.serve_forever, args=(0.01,), daemon=True)
    worker.start()
    test.addCleanup(server.server_close)
    test.addCleanup(worker.join)
    test.addCleanup(server.shutdown)
    return server


def full_pipe():
    """A pipe whose buffer is full, with a blocking write end: writes to it block."""
    r, w = os.pipe()
    os.set_blocking(w, False)
    try:
        while True:
            os.write(w, b"x" * 65536)
    except BlockingIOError:
        pass
    os.set_blocking(w, True)
    return r, w


class GasHookTest(unittest.TestCase):
    def setUp(self):
        self.requests = []
        self.replies = []
        server = serve(self, self.requests, self.replies)

        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        token_file = Path(tmp.name) / "runner-token"
        token_file.write_text(TOKEN + "\n")

        self.url = f"http://127.0.0.1:{server.server_port}/mcp"
        self.flags = {
            "--agent": "worker",
            "--generation": "gen-1",
            "--url": self.url,
            "--token-file": str(token_file),
        }
        # The wiring comes from flags only. These variables name another
        # server, as a user's Claude settings env can: gas hook must ignore them.
        self.env = {
            **os.environ,
            "GEN_AGENT_SERVER_AGENT": "other",
            "GEN_AGENT_SERVER_URL": "http://127.0.0.1:1/mcp",
            "GEN_AGENT_SERVER_TOKEN_FILE": "/nonexistent/other-token",
            "no_proxy": "*",
        }

    def args(self, **flags):
        return [x for flag, value in {**self.flags, **flags}.items()
                if value is not None for x in (flag, value)]

    def command(self, args):
        return [sys.executable, "-I", str(GAS), "hook", *args]

    def hook(self, stdin=json.dumps(EVENT), args=None, env=None, **flags):
        args = self.args(**flags) if args is None else args
        started = time.monotonic()
        done = subprocess.run(self.command(args), input=stdin, env=env or self.env,
                              capture_output=True, text=True, timeout=10)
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
            self.assertNotIn("Traceback", text)

    def assert_within_budget(self, elapsed):
        self.assertLess(elapsed, BUDGET + ALLOWANCE)

    def test_prints_the_hook_output_as_one_json_line(self):
        self.replies.append(ok(OUTPUT))
        done, _ = self.hook()
        self.assertEqual(done.returncode, 0)
        self.assertEqual(done.stderr, "")
        self.assertEqual(done.stdout.count("\n"), 1)
        self.assertEqual(json.loads(done.stdout), OUTPUT)

        # Only the event name and tool name are sent, with the generation and
        # the runner token.
        [request] = self.requests
        body = json.loads(request["body"])
        self.assertEqual(body["method"], "tools/call")
        self.assertEqual(body["params"], {"name": "hook_event", "arguments": {
            "agent": "worker",
            "generation": "gen-1",
            "event": {"hook_event_name": "PostToolUse", "tool_name": "Bash"},
        }})
        self.assertEqual(request["headers"]["authorization"], "Bearer " + TOKEN)
        self.assertNotIn("private-data", request["body"])

    def test_accepts_flag_equals_value(self):
        self.replies.append(ok(OUTPUT))
        args = ["--%s=%s" % (flag[2:], value) for flag, value in self.flags.items()]
        done, _ = self.hook(args=args)
        self.assertEqual((done.returncode, done.stderr), (0, ""))
        self.assertEqual(json.loads(done.stdout), OUTPUT)

    def test_prints_nothing_without_output(self):
        self.replies.append(ok())
        done, _ = self.hook()
        self.assertEqual((done.returncode, done.stdout, done.stderr), (0, "", ""))

    def test_ignores_proxy_settings(self):
        proxied = []
        proxy = serve(self, proxied, [ok(OUTPUT)])
        proxy_url = f"http://127.0.0.1:{proxy.server_port}"
        env = {k: v for k, v in self.env.items() if k.lower() != "no_proxy"}
        env.update(http_proxy=proxy_url, HTTP_PROXY=proxy_url, all_proxy=proxy_url,
                   ALL_PROXY=proxy_url)
        self.replies.append(ok(OUTPUT))
        done, _ = self.hook(env=env)
        self.assertEqual((done.returncode, done.stderr), (0, ""))
        self.assertEqual(json.loads(done.stdout), OUTPUT)
        self.assertEqual(len(self.requests), 1)
        self.assertEqual(proxied, [])

    def test_ssl_and_other_environment_settings_do_not_matter(self):
        # No HTTPS handler is set up for an http:// URL, so SSL settings that would
        # fail or block its setup are never read.
        env = {**self.env, "SSLKEYLOGFILE": "/dev/null/nope", "SSL_CERT_FILE": "/proc/self/fd/0",
               "SSL_CERT_DIR": "/dev/null/nope", "HOME": "", "TMPDIR": "/dev/null/nope"}
        self.replies.append(ok(OUTPUT))
        done, elapsed = self.hook(env=env)
        self.assertEqual((done.returncode, done.stderr), (0, ""))
        self.assertEqual(json.loads(done.stdout), OUTPUT)
        self.assert_within_budget(elapsed)

        # With stdin blocked as well, the deadline still holds.
        r, w = os.pipe()
        self.addCleanup(os.close, w)
        started = time.monotonic()
        with open(r, "rb") as stdin:
            done = subprocess.run(self.command(self.args()), stdin=stdin, env=env,
                                  capture_output=True, text=True, timeout=10)
        self.assert_within_budget(time.monotonic() - started)
        self.assert_failed_open(done, "timed out")

    def test_only_http_urls_are_used(self):
        for url in ("https://127.0.0.1:1/mcp", "file:///etc/passwd", "ftp://127.0.0.1/x",
                    "http://[::1/mcp"):
            with self.subTest(url=url):
                done, elapsed = self.hook(**{"--url": url})
                self.assert_failed_open(done, "invalid hook arguments")
                self.assert_within_budget(elapsed)
        self.assertEqual(self.requests, [])

    def test_refuses_redirects(self):
        elsewhere = []
        other = serve(self, elsewhere, [ok(OUTPUT)])
        self.replies.append(("redirect", f"http://127.0.0.1:{other.server_port}/mcp"))
        done, _ = self.hook()
        self.assert_failed_open(done, "server request failed")
        self.assertEqual(elsewhere, [])

    def test_server_down_fails_open(self):
        with socket.socket() as s:
            s.bind(("127.0.0.1", 0))
            port = s.getsockname()[1]
        done, _ = self.hook(**{"--url": f"http://127.0.0.1:{port}/mcp"})
        self.assert_failed_open(done, "server request failed")

    def test_http_error_fails_open(self):
        done, _ = self.hook()
        self.assert_failed_open(done, "server request failed")

    def test_slow_server_times_out_within_the_budget(self):
        self.replies.append(5.0)
        done, elapsed = self.hook()
        self.assert_failed_open(done, "timed out")
        self.assertGreater(elapsed, 2.5)
        self.assert_within_budget(elapsed)

    def test_blocked_stdin_times_out_within_the_budget(self):
        r, w = os.pipe()
        self.addCleanup(os.close, w)
        started = time.monotonic()
        with open(r, "rb") as stdin:
            done = subprocess.run(self.command(self.args()), stdin=stdin, env=self.env,
                                  capture_output=True, text=True, timeout=10)
        self.assert_within_budget(time.monotonic() - started)
        self.assert_failed_open(done, "timed out")
        self.assertEqual(self.requests, [])

    def run_with(self, stdout, stderr, reply):
        """Run with the given descriptors for stdout and stderr; returns (code, elapsed)."""
        self.replies.append(reply)
        started = time.monotonic()
        proc = subprocess.Popen(self.command(self.args()), stdin=subprocess.PIPE,
                                stdout=stdout, stderr=stderr, env=self.env)
        proc.stdin.write(json.dumps(EVENT).encode())
        proc.stdin.close()
        code = proc.wait(timeout=10)
        return code, time.monotonic() - started

    def test_blocked_stdout_exits_within_the_budget(self):
        # A large context cannot fit the already full pipe.
        big = {"hookSpecificOutput": {"hookEventName": "PostToolUse",
                                      "additionalContext": "m" * 200_000}}
        r, w = full_pipe()
        self.addCleanup(os.close, r)
        err_r, err_w = os.pipe()
        try:
            code, elapsed = self.run_with(w, err_w, ok(big))
        finally:
            os.close(w)
            os.close(err_w)
        with open(err_r, "rb") as err:
            stderr = err.read().decode()
        self.assertEqual(code, 0)
        self.assert_within_budget(elapsed)
        self.assertEqual(stderr, "gas hook: timed out\n")

    def test_blocked_stderr_exits_within_the_budget(self):
        r, w = full_pipe()
        self.addCleanup(os.close, r)
        try:
            # The 500 reply makes the hook report on the blocked stderr.
            code, elapsed = self.run_with(subprocess.DEVNULL, w, None)
        finally:
            os.close(w)
        self.assertEqual(code, 0)
        self.assert_within_budget(elapsed)

    def test_closed_descriptors_exit_0_silently(self):
        cases = [
            # (shell redirections, reply, expected stderr or None if closed)
            (">&-", ok(OUTPUT), ""),
            (">&- 2>&-", ok(OUTPUT), None),
            (">&- 2>&-", None, None),
            ("2>&-", ok(OUTPUT), None),
        ]
        for redirections, reply, expected in cases:
            with self.subTest(redirections=redirections, reply=reply is not None):
                self.replies.append(reply)
                script = 'exec "$@" ' + redirections
                done = subprocess.run(["sh", "-c", script, "sh", *self.command(self.args())],
                                      input=json.dumps(EVENT), env=self.env,
                                      capture_output=True, text=True, timeout=10)
                self.assertEqual(done.returncode, 0)
                if expected is not None:
                    self.assertEqual(done.stderr, expected)
                if redirections == "2>&-":
                    self.assertEqual(json.loads(done.stdout), OUTPUT)
                self.assert_private(done)
        self.assertEqual(len(self.requests), len(cases))

    def test_closed_stdin_fails_open(self):
        done = subprocess.run(["sh", "-c", 'exec "$@" <&-', "sh", *self.command(self.args())],
                              env=self.env, capture_output=True, text=True, timeout=10)
        self.assert_failed_open(done, "invalid hook event on stdin")

    def test_invalid_stdin_fails_open_without_calling_the_server(self):
        for stdin in ("not json private-data", "[1, 2]", ""):
            with self.subTest(stdin=stdin):
                done, _ = self.hook(stdin=stdin)
                self.assert_failed_open(done, "invalid hook event on stdin")
        self.assertEqual(self.requests, [])

    def test_missing_flags_fail_open_even_with_the_environment_set(self):
        for flag in self.flags:
            for value in (None, ""):
                with self.subTest(flag=flag, value=value):
                    done, _ = self.hook(**{flag: value})
                    self.assert_failed_open(
                        done,
                        "hook arguments are missing (--agent, --generation, --url, --token-file)")
        self.assertEqual(self.requests, [])

    def test_invalid_flags_fail_open(self):
        base = self.args()
        cases = [
            base + ["--extra", "private-data"],
            base + ["--agent", "x"],
            base[:-1],
            ["private-data"],
        ]
        for args in cases:
            with self.subTest(args=args):
                done, _ = self.hook(args=args)
                self.assert_failed_open(done, "invalid hook arguments")
        self.assertEqual(self.requests, [])

    def test_unreadable_token_file_fails_open(self):
        done, _ = self.hook(**{"--token-file": "/nonexistent/private-data"})
        self.assert_failed_open(done, "cannot read the token file")

    def test_tool_error_and_bad_replies_fail_open(self):
        private = {"private": "private-data"}
        stop_output = {"hookSpecificOutput": {"hookEventName": "Stop",
                                              "additionalContext": "private-data"}}
        cases = [
            ({"result": {"isError": True, "content": [{"type": "text", "text": "private-data"}]}},
             "hook_event failed"),
            ({"error": {"code": -32000, "message": "private-data"}}, "invalid server reply"),
            (b"not json private-data", "invalid server reply"),
            # A JSON-RPC 2.0 response to this request, with no error ...
            ({**ok(OUTPUT), "error": {"code": -32000, "message": "x"}}, "invalid server reply"),
            (json.dumps({"jsonrpc": "2.0", "id": 2, **ok(OUTPUT)}).encode(),
             "invalid server reply"),
            (json.dumps({"jsonrpc": "2.0", "id": True, **ok(OUTPUT)}).encode(),
             "invalid server reply"),
            (json.dumps({"jsonrpc": "2.0", "id": "1", **ok(OUTPUT)}).encode(),
             "invalid server reply"),
            (json.dumps({"id": 1, **ok(OUTPUT)}).encode(), "invalid server reply"),
            (json.dumps({"jsonrpc": "1.0", "id": 1, **ok(OUTPUT)}).encode(),
             "invalid server reply"),
            (json.dumps([{"jsonrpc": "2.0", "id": 1, **ok(OUTPUT)}]).encode(),
             "invalid server reply"),
            # The envelope must be a successful reply ...
            ({"result": {"structuredContent": {"ok": False, "output": OUTPUT}}},
             "invalid server reply"),
            ({"result": {"structuredContent": "private-data"}}, "invalid server reply"),
            # ... and the output exactly a hook output for this event.
            (ok(private), "invalid server reply"),
            (ok({**OUTPUT, **private}), "invalid server reply"),
            (ok(stop_output), "invalid server reply"),
            (ok({"hookSpecificOutput": {"hookEventName": "PostToolUse"}}),
             "invalid server reply"),
        ]
        for reply, message in cases:
            with self.subTest(reply=reply):
                self.replies.append(reply)
                done, _ = self.hook()
                self.assert_failed_open(done, message)

    def test_output_for_a_non_context_event_is_refused(self):
        self.replies.append(ok(OUTPUT))
        event = {**EVENT, "hook_event_name": "Stop"}
        done, _ = self.hook(stdin=json.dumps(event))
        self.assert_failed_open(done, "invalid server reply")


if __name__ == "__main__":
    unittest.main()
