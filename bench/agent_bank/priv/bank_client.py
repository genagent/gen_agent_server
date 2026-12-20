"""agent_bank client: the agents' `bank` MCP server and their hook command.

    python3 -I bank_client.py mcp           MCP server on stdio
    python3 -I bank_client.py hook EVENT    hook command: payload on stdin

The bank socket and the caller's token come from AGENT_BANK_SOCK and
AGENT_BANK_TOKEN. Without them the hook mode prints nothing and exits 0, so a
CLI run outside the bank carries on. Each request is one JSON line; the bank
answers with one JSON line.
"""

import json
import os
import socket
import sys

TOOLS = [
    ("agent_prompt", "Send a prompt to another agent. Returns a prompt id at once. "
     "With reply_to_me true, the other agent's reply comes back to you later as a new prompt; "
     "do not wait for it.",
     {"to": {"type": "string"}, "text": {"type": "string"}, "reply_to_me": {"type": "boolean"}},
     ["to", "text"]),
    ("agent_wait", "Wait up to timeout_ms (at most 30000) for a prompt you sent to finish.",
     {"prompt_id": {"type": "string"}, "timeout_ms": {"type": "integer"}}, ["prompt_id"]),
    ("agent_status", "Status of one agent.", {"name": {"type": "string"}}, ["name"]),
    ("agent_list", "List the agents in the bank.", {}, []),
    ("agent_create", "Create an agent.",
     {"name": {"type": "string"}, "provider": {"type": "string"}, "backend": {"type": "string"},
      "model": {"type": "string"}, "effort": {"type": "string"}, "cwd": {"type": "string"}},
     ["name", "provider", "backend", "cwd"]),
    ("agent_set", "Change an agent's model or effort from its next turn.",
     {"name": {"type": "string"}, "model": {"type": "string"}, "effort": {"type": "string"}},
     ["name"]),
    ("agent_stop", "Stop an agent.", {"name": {"type": "string"}}, ["name"]),
]


def call(op, args, timeout=40):
    path = os.environ.get("AGENT_BANK_SOCK")
    token = os.environ.get("AGENT_BANK_TOKEN")
    if not path or not token:
        return None
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(timeout)
    try:
        s.connect(path)
        s.sendall((json.dumps({"token": token, "op": op, "args": args}) + "\n").encode())
        buf = b""
        while not buf.endswith(b"\n"):
            chunk = s.recv(65536)
            if not chunk:
                break
            buf += chunk
        return json.loads(buf.decode()) if buf.strip() else None
    finally:
        s.close()


def hook(event):
    payload = sys.stdin.read()
    try:
        data = json.loads(payload) if payload.strip() else {}
    except ValueError:
        data = {}
    # A PermissionRequest waits for the bank's answer for up to 10 minutes.
    reply = call("hook", {"event": event, "payload": data}, timeout=610)
    if reply and reply.get("output"):
        sys.stdout.write(reply["output"])


def send(msg):
    sys.stdout.write(json.dumps(msg) + "\n")
    sys.stdout.flush()


def mcp():
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except ValueError:
            continue
        mid = msg.get("id")
        method = msg.get("method")
        if mid is None:
            continue
        if method == "initialize":
            version = (msg.get("params") or {}).get("protocolVersion", "2025-06-18")
            send({"jsonrpc": "2.0", "id": mid, "result": {
                "protocolVersion": version,
                "capabilities": {"tools": {}},
                "serverInfo": {"name": "bank", "version": "0.1.0"}}})
        elif method == "tools/list":
            tools = [{"name": n, "description": d,
                      "inputSchema": {"type": "object", "properties": p, "required": r}}
                     for (n, d, p, r) in TOOLS]
            send({"jsonrpc": "2.0", "id": mid, "result": {"tools": tools}})
        elif method == "tools/call":
            params = msg.get("params") or {}
            name = params.get("name")
            try:
                if name not in {t[0] for t in TOOLS}:
                    reply = {"error": "unknown tool %s" % name}
                else:
                    reply = call(name, params.get("arguments") or {})
            except OSError as e:
                reply = {"error": "bank unreachable: %s" % e}
            reply = reply or {"error": "no reply"}
            send({"jsonrpc": "2.0", "id": mid, "result": {
                "content": [{"type": "text", "text": json.dumps(reply)}],
                "isError": "error" in reply}})
        elif method == "ping":
            send({"jsonrpc": "2.0", "id": mid, "result": {}})
        else:
            send({"jsonrpc": "2.0", "id": mid,
                  "error": {"code": -32601, "message": "method not found"}})


if __name__ == "__main__":
    if len(sys.argv) >= 3 and sys.argv[1] == "hook":
        hook(sys.argv[2])
    elif len(sys.argv) >= 2 and sys.argv[1] == "mcp":
        mcp()
    else:
        sys.exit("usage: bank_client.py mcp | hook EVENT")
