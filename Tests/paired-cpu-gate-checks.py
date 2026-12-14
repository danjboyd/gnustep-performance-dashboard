#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Paired CPU gates with fixed sample weights and a known noise floor.

Shared per-pair drift is deliberately larger than the planted change: the
25% median regression gates only when the bench pairing is respected. Live
CPU timing/slowdown delivery is covered separately by repeat-noise-check.sh.
"""
import json
from pathlib import Path
import plistlib
import re
import struct
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
CLI = Path(sys.argv[1]) if len(sys.argv) > 1 else ROOT / 'Tools/gstrace/obj/gstrace'
parent = Path(sys.argv[2]) if len(sys.argv) > 2 else ROOT / 'Tests/out/paired-cpu-gate'
parent.mkdir(parents=True, exist_ok=True)
OUT = Path(tempfile.mkdtemp(prefix='run-', dir=parent))
START = 1000000000
BEFORE = (400, 500, 600, 700, 800)  # sample weights at 1 ms/sample


def record(kind, payload=b'', aux=0, when=START):
    size = (24 + len(payload) + 7) & ~7
    return struct.pack('<HHIQII', kind, 0, size, when, 4242, aux) + payload + bytes(size - 24 - len(payload))


def runset(path, role, weights):
    entries = []
    identifier = path.name
    for index, weight in enumerate(weights, 1):
        relative = '.' if index == 1 else 'runs/%d.gstrace' % index
        bundle = path if index == 1 else path / relative
        bundle.mkdir(parents=True)
        data = struct.pack('<8sIIIIQQIIII256s', b'GSPTRACE', 1, 312, 4242, 0,
                           START, 0, 8, 1, 1000, 10000, b'/synthetic/cpu')
        data += record(2, b'main\0', aux=1)
        data += record(5, struct.pack('<IHHQ', 1, 0, weight, 0x1000100), aux=1,
                       when=START + weight * 1000000)
        data += record(18, when=START + weight * 1000000 + 1000)
        (bundle / 'events-4242.bin').write_bytes(data)
        info = dict(TargetPID=4242, Instruments=['time-profiler'], CaptureStatus='complete',
                    RunSetIdentifier=identifier, RunSetIndex=index)
        (bundle / 'Info.plist').write_bytes(plistlib.dumps(info))
        # ABBA metadata, including the actual pair numbers used by diff.
        first = role == ('before' if index % 2 else 'after')
        entries.append(dict(Index=index, Path=relative, ExitCode=0, Capture='complete',
                            Interrupted=False, Pair=index, Sequence=2 * index - int(first)))
    manifest = dict(RunSetKind='org.gnustep.performance-dashboard.run-set', FormatVersion=1,
                    Identifier=identifier, Launch={'Instruments': ['time-profiler']},
                    RequestedRuns=5, WarmupRuns=0, Runs=entries,
                    Bench=dict(Identifier='fixed-cpu-gates', Role=role, Order='abba', Pairs=5))
    (path / 'RunSet.plist').write_bytes(plistlib.dumps(manifest))


before = OUT / 'before.gstrace'
runset(before, 'before', BEFORE)
cases = [
    ('matched', (0, 0, 0, 0, 0), 0),
    ('slow25', (150, 150, 150, 150, 150), 1),
    ('below10', (54, 54, 54, 54, 54), 0),
    ('above10', (66, 66, 66, 66, 66), 1),
    ('noisy25', (-100, 0, 150, 300, 450), 0),
]
results = []
for name, differences, expected in cases:
    after = OUT / (name + '.gstrace')
    runset(after, 'after', [a + d for a, d in zip(BEFORE, differences)])
    command = [str(CLI), 'diff', str(before), str(after), '--kind', 'cpu', '--paired', '--fail-above', '10']
    run = subprocess.run(command, capture_output=True, text=True, timeout=30)
    (OUT / (name + '.txt')).write_text(run.stdout)
    (OUT / (name + '.err')).write_text(run.stderr)
    results.append(dict(name=name, differences_ms=differences, command=command,
                        exit=run.returncode, expected=expected))
    (OUT / 'results.json').write_text(json.dumps(results, indent=2) + '\n')
    assert run.returncode == expected, (name, run.returncode, run.stdout, run.stderr)
    assert 'Paired: 5 usable pairs' in run.stderr, run.stderr
    row = next(line for line in run.stdout.splitlines() if line.endswith('(total)'))
    if name == 'slow25':
        percent = float(re.search(r'(-?[0-9.]+)%', row).group(1))
        assert 24.9 < percent < 25.1, row
    if expected:
        assert 'total median grew' in run.stderr, run.stderr
print('PASS paired CPU gates: matched, fixed 25%, below/above 10%, high-noise 25%; '
      '5 usable ABBA pairs each; product thresholds unchanged. Artifacts:', OUT)
