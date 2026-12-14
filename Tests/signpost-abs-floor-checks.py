#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""diff --fail-above-abs on per-route signposts, with fixed interval durations.

Two synthetic traces of "Request" intervals whose messages are routes.  Every
route doubles (+100%), so --fail-above 5 alone fails them all; the absolute
floor must excuse exactly the routes whose change is under it:
  /db    2.00 ms -> 4.00 ms   +2.00 ms   fails
  /mid   1.00 ms -> 1.40 ms   +0.40 ms   under 0.5 ms: passes
  /json  0.10 ms -> 0.20 ms   +0.10 ms   passes
  /file  0.05 ms -> 0.08 ms   +0.03 ms   passes
"""
import os
from pathlib import Path
import plistlib
import struct
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
CLI = Path(sys.argv[1]) if len(sys.argv) > 1 else ROOT / 'Tools/gstrace/obj/gstrace'
OUT = ROOT / 'Tests/out/signpost-abs-floor'
OUT.mkdir(parents=True, exist_ok=True)
out = Path(tempfile.mkdtemp(prefix='run-', dir=OUT))
START = 1000000000
ROUTES = {'/db': (2.00, 4.00), '/mid': (1.00, 1.40), '/json': (0.10, 0.20), '/file': (0.05, 0.08)}
REQUESTS = 20  # per route


def record(kind, ms, payload=b'', aux=0, tid=4242):
    size = (24 + len(payload) + 7) & ~7
    return struct.pack('<HHIQII', kind, 0, size, START + round(ms * 1000000), tid, aux) + payload + bytes(size - 24 - len(payload))


def fixture(path, side, offset=0.0, db=None, jitter=False):
    path.mkdir(parents=True)
    data = struct.pack('<8sIIIIQQIIII256s', b'GSPTRACE', 1, 312, 4242, 0, START, 0, 8, 1, 1000, 10000, b'/synthetic/routes')
    data += record(2, 0, b'main\0', aux=1)
    for key, text in {1: 'Request', 2: 'server', 3: 'requests'}.items():
        data += record(1, 0, text.encode() + b'\0', aux=key)
    t, spid = 1.0, 0
    for n in range(REQUESTS):
        for route, durations in ROUTES.items():
            spid += 1
            message = route.encode()
            payload = struct.pack('<QIIII', spid, 2, 3, 1, len(message)) + message + b'\0'
            duration = db if route == '/db' and db is not None else durations[side] + offset
            if jitter:
                # One large deschedule per route is outside nearest-rank p95
                # at n=20; the other intervals vary by at most one microsecond.
                duration += 5.0 if n == REQUESTS - 1 else (n % 3 - 1) * 0.001
            data += record(11, t, payload, aux=1) + record(11, t + duration, payload, aux=2)
            t += 5.0
    data += record(18, t + 1)
    (path / 'events-4242.bin').write_bytes(data)
    (path / 'Info.plist').write_bytes(plistlib.dumps({'TargetPID': 4242, 'Instruments': ['points-of-interest']}))


def diff(*options):
    p = subprocess.run([str(CLI), 'diff', before, after, '--kind', 'signposts', '--group-by', 'message', *options],
                       capture_output=True, text=True, timeout=30)
    return p.returncode, p.stdout, p.stderr


def failed(stderr):
    return {route for route in ROUTES if 'Request / %s (' % route in stderr}


def runset(path, side, noisy=False):
    identifier = path.name
    entries = []
    for index, offset in enumerate((-0.002, -0.001, 0.0, 0.001, 0.002), 1):
        relative = '.' if index == 1 else 'runs/%d.gstrace' % index
        bundle = path if index == 1 else path / relative
        db = (1.0, 2.0, 4.0, 6.0, 7.0)[index - 1] if noisy else None
        fixture(bundle, side, offset, db)
        info = plistlib.loads((bundle / 'Info.plist').read_bytes())
        info.update(RunSetIdentifier=identifier, RunSetIndex=index, CaptureStatus='complete')
        (bundle / 'Info.plist').write_bytes(plistlib.dumps(info))
        entries.append(dict(Index=index, Path=relative, ExitCode=0, Capture='complete', Interrupted=False))
    manifest = dict(RunSetKind='org.gnustep.performance-dashboard.run-set', FormatVersion=1,
                    Identifier=identifier, Launch={'Instruments': ['points-of-interest']},
                    RequestedRuns=5, WarmupRuns=0, Runs=entries)
    (path / 'RunSet.plist').write_bytes(plistlib.dumps(manifest))


if '--route-gate' in sys.argv:
    ROUTES = {'/db': (2.0, 4.0), '/json': (0.10, 0.12), '/file': (0.05, 0.055)}
    before, after = out / 'before.gstrace', out / 'after.gstrace'
    fixture(before, 0)
    fixture(after, 1)
    options = ('--fail-above', '50')
    for label, path, expected in [('planted', after, {'/db'}),
                                   ('matched', before, set())]:
        after = path
        code, text, err = diff(*options)
        (out / (label + '.txt')).write_text(text)
        (out / (label + '.err')).write_text(err)
        assert code == bool(expected) and failed(err) == expected, (label, code, text, err)
    for side in (0, 1):
        after = out / ('jitter-%d.gstrace' % side)
        fixture(after, side, jitter=True)
        code, text, err = diff(*options)
        (out / ('jitter-%d.txt' % side)).write_text(text)
        (out / ('jitter-%d.err' % side)).write_text(err)
        expected = {'/db'} if side else set()
        assert code == bool(expected) and failed(err) == expected, (code, text, err)
    print('PASS single-trace route gates at unchanged 50%: fixed /db regression caught; '
          'matched and jitter controls, with/without planted regression. Artifacts:', out)
    sys.exit(0)


if '--run-sets' in sys.argv:
    before, after = out / 'before.gstrace', out / 'after.gstrace'
    runset(before, 0)
    runset(after, 1)
    options = ('--fail-above', '10', '--fail-above-abs', '0.5ms')
    code, text, err = diff(*options)
    (out / 'gate.txt').write_text(text)
    (out / 'gate.err').write_text(err)
    assert code == 1 and failed(err) == {'/db'}, (code, text, err)
    assert 'AND by more than 500.00' in text, text
    # Each run has a known +/-2 us offset (MAD 1 us). All routes clear
    # the noise gate; the absolute floor must excuse /mid, /json and /file.
    code, text, err = diff('--fail-above', '10')
    assert code == 1 and failed(err) == set(ROUTES), (code, text, err)
    # No planted regression: no row can fail, even with the same noise.
    after = before
    code, text, err = diff(*options)
    assert code == 0 and not failed(err), (code, text, err)
    # Same +2 ms center, but after /db has MAD 2 ms: the unchanged noise
    # gate must reject this unreliable effect despite both size thresholds.
    after = out / 'noisy.gstrace'
    runset(after, 1, noisy=True)
    code, text, err = diff(*options)
    (out / 'noise-control.txt').write_text(text)
    (out / 'noise-control.err').write_text(err)
    assert code == 0 and not failed(err), (code, text, err)
    print('PASS run-set route gates: fixed /db regression caught; sub-floor routes exempt; '
          'relative-only, matched and high-noise controls. Artifacts:', out)
    sys.exit(0)


before, after = out / 'before.gstrace', out / 'after.gstrace'
fixture(before, 0)
fixture(after, 1)

# Control: the relative gate alone fails every route.
code, text, err = diff('--fail-above', '5')
assert code == 1 and failed(err) == set(ROUTES), (code, text, err)
# With the floor, only the route whose change exceeds 0.5 ms fails.
code, text, err = diff('--fail-above', '5', '--fail-above-abs', '0.5ms')
assert code == 1 and failed(err) == {'/db'}, (code, text, err)
assert 'exceeds 5.0% and 500.00 µs' in err, err
# A floor above every change passes; one below every change fails them all.
code, text, err = diff('--fail-above', '5', '--fail-above-abs', '3ms')
assert code == 0 and not failed(err), (code, text, err)
code, text, err = diff('--fail-above', '5', '--fail-above-abs', '0.01ms')
assert code == 1 and failed(err) == set(ROUTES), (code, text, err)
print('PASS --fail-above-abs on per-route signposts: /db fails at 0.5 ms; /mid, /json and /file do not; '
      'relative-only and floor-bounds controls. Artifacts:', out)
