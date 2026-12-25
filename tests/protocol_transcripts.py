#!/usr/bin/env python3
"""Run JSONL MCP transcript fixtures against the stdio example.

Each fixture line has this shape:
  {"request": {...}, "expect": {...}, "absent": ["result.ttlMs"]}

`expect` is matched recursively as a subset; arrays must have the same length.
`expect: null` denotes a notification, which must not produce a response.
`absent` contains dot-separated object paths that must not occur in the response.
Arguments after the fixture directory are passed through to the binary.
"""

import json
from pathlib import Path
import subprocess
import sys


def fail(message):
    raise SystemExit(message)


def match_subset(expected, actual, path="response"):
    if isinstance(expected, dict):
        if not isinstance(actual, dict):
            fail(f"{path}: expected an object, got {actual!r}")
        for key, value in expected.items():
            if key not in actual:
                fail(f"{path}.{key}: missing from {actual!r}")
            match_subset(value, actual[key], f"{path}.{key}")
        return
    if isinstance(expected, list):
        if not isinstance(actual, list) or len(expected) != len(actual):
            fail(f"{path}: expected array {expected!r}, got {actual!r}")
        for index, (want, got) in enumerate(zip(expected, actual)):
            match_subset(want, got, f"{path}[{index}]")
        return
    if type(expected) is not type(actual) or expected != actual:
        fail(f"{path}: expected {expected!r}, got {actual!r}")


def value_at_path(value, path):
    current = value
    for part in path.split("."):
        if not isinstance(current, dict) or part not in current:
            return False, None
        current = current[part]
    return True, current


def run_fixture(binary, fixture, binary_args=()):
    entries = []
    with fixture.open(encoding="utf-8") as handle:
        for line_number, line in enumerate(handle, 1):
            if not line.strip():
                continue
            try:
                entry = json.loads(line)
            except json.JSONDecodeError as error:
                fail(f"{fixture}:{line_number}: invalid JSON: {error}")
            if "request" not in entry or "expect" not in entry:
                fail(f"{fixture}:{line_number}: request and expect are required")
            entries.append(entry)

    input_bytes = "".join(
        json.dumps(entry["request"], separators=(",", ":")) + "\n"
        for entry in entries
    ).encode()
    proc = subprocess.run(
        [str(binary), *binary_args],
        input=input_bytes,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        timeout=30,
    )
    if proc.returncode != 0:
        fail(f"{fixture}: server exited {proc.returncode}: {proc.stderr.decode()}")

    actual = [json.loads(line) for line in proc.stdout.decode().splitlines() if line.strip()]
    expected_entries = [entry for entry in entries if entry["expect"] is not None]
    if len(actual) != len(expected_entries):
        fail(f"{fixture}: expected {len(expected_entries)} responses, got {len(actual)}: {actual!r}")

    for entry, response in zip(expected_entries, actual):
        match_subset(entry["expect"], response)
        for path in entry.get("absent", []):
            exists, value = value_at_path(response, path)
            if exists:
                fail(f"{fixture}: {path} must be absent, got {value!r}")

    print(f"protocol transcript passed: {fixture.name} ({len(entries)} requests)")


def main():
    binary = Path(sys.argv[1]) if len(sys.argv) > 1 else Path("build/example")
    fixtures = Path(sys.argv[2]) if len(sys.argv) > 2 else Path(__file__).parent / "fixtures"
    binary_args = sys.argv[3:]
    files = sorted(fixtures.glob("*.jsonl"))
    if not files:
        fail(f"no JSONL fixtures found in {fixtures}")
    for fixture in files:
        run_fixture(binary, fixture, binary_args)


if __name__ == "__main__":
    main()
