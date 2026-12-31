#!/usr/bin/env python3
"""Strict capture-release gate for the selected runtime, not an observation-only run."""
import argparse
from pathlib import Path

parser = argparse.ArgumentParser()
parser.add_argument("result", type=Path)
parser.add_argument("--runtime-only", action="store_true")
args = parser.parse_args()
expected = (
    {"copy-release", "escaping-no-copy", "noescape", "frame-exit-copy-release",
     "frame-exit-escaping-no-copy", "frame-exit-noescape"}
    if args.runtime_only else
    {"explicit-copy-release", "escaping-no-copy", "noescape", "frame-exit-copy-release",
     "frame-exit-escaping-no-copy", "frame-exit-noescape"}
)
observed = {}
failures = []
valid_control = False
for line in args.result.read_text().splitlines():
    if line.startswith("DIAGNOSTIC "):
        valid_control |= "valid_controls=1" in line.split()
    if not line.startswith("RESULT "):
        continue
    fields = dict(part.split("=", 1) for part in line.split()[1:])
    name = fields.get("case")
    if name in observed:
        failures.append(f"duplicate case {name}")
    observed[name] = fields
if set(observed) != expected:
    failures.append(f"cases missing={sorted(expected - set(observed))} unexpected={sorted(set(observed) - expected)}")
if not valid_control:
    failures.append("valid noescape/invocation control missing")
for name in sorted(expected & set(observed)):
    fields = observed[name]
    calls = fields.get("called" if args.runtime_only else "invoked")
    alive = fields.get("alive_after_frame_and_pool", fields.get("alive_after_pools"))
    alive_ok = alive in (None, "0") if args.runtime_only else alive == "0"
    if calls != "1" or fields.get("deallocated") != "1" or not alive_ok:
        failures.append(f"{name}: calls={calls} deallocated={fields.get('deallocated')} alive={alive if alive is not None else 'not-measured'}")
for failure in failures:
    print("FAIL pinned-runtime capture release:", failure)
if failures:
    raise SystemExit(1)
print("PASS pinned-runtime capture release: all six cases deallocated once")
