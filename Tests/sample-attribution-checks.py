#!/usr/bin/env python3
"""Portable persisted attribution: synthetic CLI checks and native writer checks."""
import argparse
import json
from pathlib import Path
import shutil
import struct
import tempfile

import importlib.util
spec = importlib.util.spec_from_file_location("portability", Path(__file__).with_name("trace-portability.py"))
portability = importlib.util.module_from_spec(spec)
spec.loader.exec_module(portability)

CAP, OVERHEAD, REAL = 128, 16, 32
FLAGS_OFFSET = struct.calcsize("<8sIIIIQQI")
REC = struct.Struct("<HHIQII")


def records(data):
    offset = struct.unpack_from("<I", data, 12)[0]
    while offset + REC.size <= len(data):
        kind, flags, size, time, tid, aux = REC.unpack_from(data, offset)
        assert size >= REC.size and offset + size <= len(data), "torn fixture record"
        yield offset, kind, flags, size, aux
        offset += size


def overhead(summary):
    return sum(row["self"] for row in summary["topFunctions"]
               if row["symbol"] == "<Recording Overhead>")


def synthetic(cli):
    with tempfile.TemporaryDirectory(prefix="gsp-attribution-") as temporary:
        for cap in (0, CAP):
            for flag in (0, OVERHEAD, REAL, OVERHEAD | REAL):
                trace = Path(temporary) / f"{cap}-{flag}.gstrace"
                portability.synthetic(trace)
                stream = trace / "events-4242.bin"
                data = bytearray(stream.read_bytes())
                struct.pack_into("<I", data, FLAGS_OFFSET, cap)
                first = next(o for o, k, f, n, a in records(data) if k == 5)
                struct.pack_into("<H", data, first + 2, flag)
                stream.write_bytes(data)
                result = portability.summary(cli, trace)
                assert result["cpuSamples"] == 5
                assert overhead(result) == (2 if cap and flag == OVERHEAD else 0), result
                portability.check_exports(cli, trace)
                # Embedding names must not replace or discard sample attribution.
                portability.invoke(cli, "symbolicate", trace, "--embed")
                portability.equivalent(portability.canonical(result),
                                       portability.canonical(portability.summary(cli, trace)))
        print("All 8 synthetic sample-attribution CLI checks passed.")


def native(cli, source, require_overhead):
    expected = portability.summary(cli, source)
    weighted = 0
    streams = list(source.glob("events-*.bin"))
    assert streams
    for stream in streams:
        data = stream.read_bytes()
        assert struct.unpack_from("<I", data, FLAGS_OFFSET)[0] & CAP, "writer omitted capability"
        for o, kind, flags, size, aux in records(data):
            if flags & (OVERHEAD | REAL):
                assert kind == 5 and aux in (1, 3), "attribution on non-CPU record"
                assert flags & (OVERHEAD | REAL) != OVERHEAD | REAL
            if kind == 5 and flags & OVERHEAD:
                weighted += struct.unpack_from("<H", data, o + 24 + 6)[0] or 1
    if require_overhead:
        assert weighted > 0, "fixture never sampled recording bookkeeping"
    assert overhead(expected) >= weighted, (overhead(expected), weighted)
    with tempfile.TemporaryDirectory(prefix="gsp-agent-missing-") as temporary:
        copied = Path(temporary) / "missing-agent.gstrace"
        shutil.copytree(source, copied)
        changed = 0
        for stream in copied.glob("events-*.bin"):
            data = bytearray(stream.read_bytes())
            for o, kind, flags, size, aux in records(data):
                if kind != 4:
                    continue
                # IMAGE: three uint64s followed by its NUL-terminated path.
                begin = o + 24 + 24
                end = data.index(0, begin, o + size)
                path = bytes(data[begin:end])
                if b"gsperf-agent" not in path:
                    continue
                slash = max(path.rfind(b"/"), path.rfind(b"\\"))
                replacement = b"/" + b"z" * max(0, slash - 1) + path[slash:]
                assert len(replacement) == len(path) and not Path(replacement.decode()).exists()
                data[begin:end] = replacement
                changed += 1
            stream.write_bytes(data)
        assert changed, "recording has no agent IMAGE"
        actual = portability.summary(cli, copied)
        assert overhead(actual) == overhead(expected), (overhead(expected), overhead(actual))
        portability.check_exports(cli, copied)
    print(f"Native persisted attribution: {weighted} weighted overhead samples; "
          "identical overhead without the agent file.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--gstrace", required=True, type=Path)
    parser.add_argument("--trace", type=Path)
    parser.add_argument("--require-overhead", action="store_true")
    args = parser.parse_args()
    cli = args.gstrace.resolve()
    if args.trace:
        native(cli, args.trace.resolve(), args.require_overhead)
    else:
        synthetic(cli)

