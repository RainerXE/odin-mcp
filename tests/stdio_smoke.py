#!/usr/bin/env python3
"""End-to-end stdio protocol smoke test for the example MCP server.

Verifies legacy initialize, notifications, fractional request ids, blank-line
tolerance, oversized message rejection, and continued processing afterwards.
"""
import json
import subprocess
import sys

binary = sys.argv[1] if len(sys.argv) > 1 else "build/example"

lines = [
    "",
    "   ",
    json.dumps({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}}),
    json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}),
    json.dumps({"jsonrpc": "2.0", "id": 3.7, "method": "ping", "params": {}}),
    json.dumps({"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}}),
    json.dumps({"jsonrpc": "2.0", "id": 3, "method": "tools/call",
                "params": {"name": "greet", "arguments": {}}}),
    "",                                  # blank line must not stop the server
    "x" * (5 * 1024 * 1024),             # exceeds default 4 MiB limit
    json.dumps({"jsonrpc": "2.0", "id": 4, "method": "ping", "params": {}}),
]

proc = subprocess.run(
    [binary],
    input=("\n".join(lines) + "\n").encode(),
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    timeout=30,
)
if proc.returncode != 0:
    sys.exit(f"server exited {proc.returncode}: {proc.stderr.decode()}")

msgs = [json.loads(line) for line in proc.stdout.decode().splitlines() if line.strip()]
ids = [m.get("id") for m in msgs]
expected_ids = [1, 3.7, 2, 3, None, 4]
if ids != expected_ids:
    sys.exit(f"unexpected response ids {ids}, expected {expected_ids}")

by_id = {m.get("id"): m for m in msgs if m.get("id") is not None}
if by_id[1]["result"]["protocolVersion"] != "2025-11-25":
    sys.exit("legacy initialize did not advertise 2025-11-25")
if "greet" not in [t["name"] for t in by_id[2]["result"]["tools"]]:
    sys.exit("tools/list missing greet")
if by_id[3]["result"].get("isError"):
    sys.exit("greet tool call failed")
too_large = next(m for m in msgs if m.get("id") is None)
if too_large["error"]["code"] != -32600:
    sys.exit(f"oversized message returned unexpected error: {too_large}")

print("stdio smoke test passed")
