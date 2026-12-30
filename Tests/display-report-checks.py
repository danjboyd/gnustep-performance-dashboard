#!/usr/bin/env python3
"""Display-report CLI compatibility and gap semantics on a synthetic trace."""
import os
from pathlib import Path
import plistlib
import re
import struct
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
CLI = Path(os.environ.get("PD_TEST_GSTRACE", ROOT / "Tools/gstrace/obj/gstrace"))
START = 1_000_000_000


def record(kind, when, payload=b"", aux=0):
    size = (24 + len(payload) + 7) & ~7
    return struct.pack("<HHIQII", kind, 0, size, when, 4242, aux) + payload + bytes(size - 24 - len(payload))


def fixture(path):
    path.mkdir()
    data = struct.pack("<8sIIIIQQIIII256s", b"GSPTRACE", 1, 312, 4242, 0,
                       START, 0, 8, 1, 1000, 10000, b"/fixture/display")
    data += record(2, START, b"main\0", 1)
    for identifier, name in enumerate(["gsperf.display", "event-handling", "display-pass", "sendEvent", "displayIfNeeded"], 1):
        data += record(1, START, name.encode() + b"\0", identifier)

    def post(when, kind, identifier, category, name, message=""):
        text = message.encode()
        return record(11, when, struct.pack("<QIIII", identifier, 1, category, name, len(text)) + text + b"\0", kind)

    begin = START + 123_456_789
    cases = [(2_654_906_657, 17765, 1285, 2), (100_000_000, 77_000_000, 1_000_000, 1),
             (33_000_000, 10000, 3_000_000, 13), (50_000_000, 0, 0, 99)]
    expected = []
    for i, (duration, event, paint, event_type) in enumerate(cases):
        end = begin + duration
        data += post(begin, 1, 2*i+1, 2, 4, f"v1 type={event_type}")
        data += post(begin+event, 2, 2*i+1, 2, 4)
        data += post(end-paint, 1, 2*i+2, 3, 5)
        data += post(end, 2, 2*i+2, 3, 5)
        expected.append((begin, duration, event, paint, event_type))
        begin = end + 1_000_000
    data += record(18, begin)
    (path / "events-4242.bin").write_bytes(data)
    (path / "Info.plist").write_bytes(plistlib.dumps({"TargetPID": 4242, "Template": "Synthetic", "Instruments": []}))
    return expected


def report(path, *options):
    result = subprocess.run([str(CLI), "report", str(path), "display", *options], capture_output=True, text=True)
    assert result.returncode == 0, result.stderr
    return result.stdout


with tempfile.TemporaryDirectory(prefix="pd-display-report-") as temporary:
    path = Path(temporary) / "fixture.gstrace"
    expected = fixture(path)
    text = report(path)
    # Preserve the old key order and the event version/type prefix; only append.
    old_row = re.compile(r"^latency begin_ns=(\d+) duration_ns=(\d+) event_ns=(\d+) display_ns=(\d+) "
                         r"view_display_calls=(\d+) invalidations=(\d+) requested_area=(\S+) event=\{v1 type=(\d+)(?: name=\w+)?\}", re.M)
    rows = list(old_row.finditer(text))
    assert len(rows) == len(expected), text
    by_begin = {int(row[1]): row for row in rows}
    marked = 0
    for begin, duration, event, paint, event_type in expected:
        old = by_begin[begin]
        assert tuple(map(int, old.group(1, 2, 3, 4, 8))) == (begin, duration, event, paint, event_type), text
        line = text[old.start():].splitlines()[0]
        gap = max(0, duration-event-paint)
        mostly = gap >= 50_000_000 and 10*(event+paint) < duration
        marked += mostly
        assert f"gap_ns={gap} mostly_gap={int(mostly)} offset_ms={(begin-START)/1e6:.3f}" in line, line
    assert "event={v1 type=2 name=LeftMouseUp}" in text, text
    assert "  event=LeftMouseUp(2) gap\n" in text, text
    assert "  event=type 99 gap\n" in text, text
    assert "waiting, or other work" in text and "idle" not in text.lower(), text
    assert f"{marked} of the worst rows are mostly gap" in text, text
    limited = report(path, "--limit", "1")
    assert len(old_row.findall(limited)) == 1 and "1 of the worst rows are mostly gap" in limited, limited
    assert "offset_ms=123.457" in limited, limited
    # A selection changes included rows, never the process-relative time origin.
    filtered = report(path, "--range", "0.1-3")
    assert "offset_ms=123.457" in filtered, filtered
    print("All 3 display-report scenarios passed (whole trace, row limit, selection).")
