#!/usr/bin/env python3
"""Verify synchronous stdio progress notifications in both protocol eras."""
import json
import subprocess
import sys

binary = sys.argv[1] if len(sys.argv) > 1 else "build/progress_stdio"
requests = [
    {
        "jsonrpc": "2.0",
        "id": 1,
        "method": "tools/call",
        "params": {
            "_meta": {"progressToken": "legacy-job"},
            "name": "progress",
            "arguments": {},
        },
    },
    {
        "jsonrpc": "2.0",
        "id": 2,
        "method": "tools/call",
        "params": {
            "_meta": {
                "io.modelcontextprotocol/protocolVersion": "2026-07-28",
                "io.modelcontextprotocol/clientCapabilities": {},
                "io.modelcontextprotocol/progressToken": "modern-job",
            },
            "name": "progress",
            "arguments": {},
        },
    },
]
proc = subprocess.run(
    [binary],
    input="".join(json.dumps(request, separators=(",", ":")) + "\n" for request in requests),
    text=True,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    timeout=30,
)
if proc.returncode != 0:
    sys.exit(f"server exited {proc.returncode}: {proc.stderr}")
messages = [json.loads(line) for line in proc.stdout.splitlines() if line.strip()]
if len(messages) != 4:
    sys.exit(f"expected two progress notifications and two responses: {messages}")

for index, token in ((0, "legacy-job"), (2, "modern-job")):
    notification = messages[index]
    assert notification["method"] == "notifications/progress", notification
    assert notification["params"] == {
        "progressToken": token,
        "progress": 1,
        "total": 2,
        "message": "half",
    }, notification

legacy_response = messages[1]
assert legacy_response["id"] == 1, legacy_response
assert legacy_response["result"]["content"][0]["text"] == "done", legacy_response
assert "resultType" not in legacy_response["result"], legacy_response
modern_response = messages[3]
assert modern_response["id"] == 2, modern_response
assert modern_response["result"]["resultType"] == "complete", modern_response
assert modern_response["result"]["content"][0]["text"] == "done", modern_response

print("synchronous stdio progress test passed")
