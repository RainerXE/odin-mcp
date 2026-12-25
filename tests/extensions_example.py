#!/usr/bin/env python3
"""Verify the in-memory and stdio MRTR, Tasks, and subscriptions example."""
import json
import subprocess
import sys

binary = sys.argv[1] if len(sys.argv) > 1 else "build/extensions"
proc = subprocess.run(
    [binary],
    text=True,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    timeout=30,
)
if proc.returncode != 0:
    sys.exit(f"extensions example exited {proc.returncode}: {proc.stderr}")
messages = [json.loads(line) for line in proc.stdout.splitlines() if line.strip()]
if len(messages) != 6:
    sys.exit(f"expected six extension messages, got {messages!r}")

initial, retry, created, polled, acknowledged, event = messages
assert initial["result"]["resultType"] == "input_required", initial
assert initial["result"]["inputRequests"]["confirm"]["method"] == "elicitation/create", initial
assert initial["result"]["requestState"] == "example-state", initial
assert retry["result"]["resultType"] == "complete", retry
assert retry["result"]["content"][0]["text"] == "confirmed", retry
assert created["result"]["resultType"] == "task", created
assert created["result"]["status"] == "working", created
assert polled["result"]["resultType"] == "complete", polled
assert polled["result"]["status"] == "completed", polled
assert polled["result"]["result"]["content"][0]["text"] == "finished", polled
assert acknowledged["method"] == "notifications/subscriptions/acknowledged", acknowledged
assert acknowledged["params"]["_meta"]["io.modelcontextprotocol/subscriptionId"] == 7, acknowledged
assert acknowledged["params"]["notifications"] == {"toolsListChanged": True}, acknowledged
assert event["method"] == "notifications/tools/list_changed", event
assert event["params"]["_meta"]["io.modelcontextprotocol/subscriptionId"] == 7, event

capabilities = {
    "elicitation": {},
    "extensions": {"io.modelcontextprotocol/tasks": {}},
}
meta = {
    "io.modelcontextprotocol/protocolVersion": "2026-07-28",
    "io.modelcontextprotocol/clientCapabilities": capabilities,
}


def params(**values):
    return {"_meta": meta, **values}


requests = [
    {"jsonrpc": "2.0", "id": 7, "method": "subscriptions/listen", "params": params(notifications={"toolsListChanged": True})},
    {"jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": params(name="emit", arguments={})},
    {"jsonrpc": "2.0", "method": "notifications/cancelled", "params": params(requestId=7)},
    {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": params(name="confirm", arguments={})},
    {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": params(
        name="confirm",
        arguments={},
        inputResponses={"confirm": {"action": "accept", "content": {}}},
        requestState="example-state",
    )},
    {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": params(name="work", arguments={})},
    {"jsonrpc": "2.0", "id": 4, "method": "tasks/get", "params": params(taskId="example-task")},
]
stdio = subprocess.run(
    [binary, "stdio"],
    input="".join(json.dumps(request, separators=(",", ":")) + "\n" for request in requests),
    text=True,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    timeout=30,
)
if stdio.returncode != 0:
    sys.exit(f"extensions stdio example exited {stdio.returncode}: {stdio.stderr}")
stdio_messages = [json.loads(line) for line in stdio.stdout.splitlines() if line.strip()]
if len(stdio_messages) != 7:
    sys.exit(f"expected seven stdio messages and no cancellation response, got {stdio_messages!r}")
# Positional unpacking pins acknowledgement -> host event -> tool response order.
stdio_ack, stdio_event, stdio_emitted, stdio_initial, stdio_retry, stdio_created, stdio_polled = stdio_messages
assert stdio_ack["method"] == "notifications/subscriptions/acknowledged", stdio_ack
assert stdio_ack["params"]["_meta"]["io.modelcontextprotocol/subscriptionId"] == 7, stdio_ack
assert stdio_event["method"] == "notifications/tools/list_changed", stdio_event
assert stdio_event["params"]["_meta"]["io.modelcontextprotocol/subscriptionId"] == 7, stdio_event
assert stdio_emitted["result"]["content"][0]["text"] == "emitted", stdio_emitted
assert stdio_initial["result"]["resultType"] == "input_required", stdio_initial
assert stdio_retry["result"]["content"][0]["text"] == "confirmed", stdio_retry
assert stdio_created["result"]["resultType"] == "task", stdio_created
assert stdio_polled["result"]["status"] == "working", stdio_polled
assert [message["id"] for message in stdio_messages if "id" in message] == [5, 1, 2, 3, 4], stdio_messages

print("extensions example test passed")
