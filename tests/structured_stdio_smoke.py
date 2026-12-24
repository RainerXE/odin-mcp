#!/usr/bin/env python3
"""End-to-end checks for the structured stdio example."""
import json
import subprocess
import sys

binary = sys.argv[1] if len(sys.argv) > 1 else "build/structured_stdio"
requests = [
    {"jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": {}},
    {"jsonrpc": "2.0", "id": 2, "method": "tools/call",
     "params": {"name": "analyse", "arguments": {"file": "renderer.odin"}}},
    {"jsonrpc": "2.0", "id": 3, "method": "tools/call",
     "params": {"name": "analyse", "arguments": {}}},
]
proc = subprocess.run(
    [binary],
    input="".join(json.dumps(request) + "\n" for request in requests),
    text=True,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    timeout=30,
)
if proc.returncode != 0:
    sys.exit(f"server exited {proc.returncode}: {proc.stderr}")
messages = [json.loads(line) for line in proc.stdout.splitlines() if line.strip()]
if [message.get("id") for message in messages] != [1, 2, 3]:
    sys.exit(f"unexpected responses: {messages}")

tool = messages[0]["result"]["tools"][0]
assert tool["outputSchema"]["type"] == "object"
assert tool["annotations"]["readOnlyHint"] is True
assert tool["annotations"]["destructiveHint"] is False
assert "idempotentHint" not in tool["annotations"]

result = messages[1]["result"]
assert result["isError"] is False
assert result["structuredContent"]["errors"] == 2
assert result["structuredContent"]["warnings"] == 4
assert result["structuredContent"]["diagnostics"][0] == {
    "file": "renderer.odin",
    "line": 127,
    "severity": "error",
    "message": "Type mismatch",
}
assert result["content"][0]["type"] == "text"

invalid = messages[2]["result"]
assert invalid["isError"] is True
assert invalid["structuredContent"]["error"]["kind"] == "invalid_params"
assert invalid["structuredContent"]["error"]["taxonomy"] == "validation"
assert invalid["structuredContent"]["error"]["path"] == "$.file"

print("structured stdio smoke test passed")
