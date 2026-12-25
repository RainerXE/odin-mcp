#!/usr/bin/env python3
"""Exercise host-worker cancellation and progress through split stdio."""
import json
import select
import subprocess
import sys

binary = sys.argv[1] if len(sys.argv) > 1 else "build/async_cancel"
proc = subprocess.Popen(
    [binary],
    stdin=subprocess.PIPE,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    text=True,
    bufsize=1,
)


def send(message):
    proc.stdin.write(json.dumps(message, separators=(",", ":")) + "\n")
    proc.stdin.flush()


def send_raw(raw):
    proc.stdin.write(raw + "\n")
    proc.stdin.flush()


def receive(timeout=5):
    ready, _, _ = select.select([proc.stdout], [], [], timeout)
    if not ready:
        raise TimeoutError("timed out waiting for async example output")
    line = proc.stdout.readline()
    if not line:
        raise EOFError("async example closed stdout: " + proc.stderr.read())
    return json.loads(line)


try:
    send_raw("{")
    invalid = receive()
    assert invalid["error"]["code"] == -32700, invalid

    send_raw("x" * (5 * 1024 * 1024))
    oversized = receive()
    assert oversized["error"]["code"] == -32600, oversized

    send({
        "jsonrpc": "2.0",
        "id": 42,
        "method": "tools/call",
        "params": {
            "_meta": {"progressToken": "job-1"},
            "name": "work",
            "arguments": {},
        },
    })
    started = receive()
    assert started["method"] == "notifications/progress", started
    assert started["params"] == {
        "progressToken": "job-1",
        "progress": 0,
        "total": 1,
        "message": "started",
    }, started

    send({
        "jsonrpc": "2.0",
        "method": "notifications/cancelled",
        "params": {"requestId": 42},
    })
    cancelled = receive()
    assert cancelled["method"] == "notifications/progress", cancelled
    assert cancelled["params"] == {
        "progressToken": "job-1",
        "progress": 1,
        "total": 1,
        "message": "cancelled",
    }, cancelled

    proc.stdin.close()
    assert proc.wait(timeout=5) == 0, proc.stderr.read()
    remaining = proc.stdout.read()
    assert remaining == "", f"cancelled request produced a final response: {remaining}"
    print("async stdio cancellation and progress test passed")
finally:
    if proc.poll() is None:
        proc.kill()
        proc.wait()
