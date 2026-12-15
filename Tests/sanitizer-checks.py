#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Sanitizer-built targets: the agent hands allocation to the sanitizer.

With AddressSanitizer or ThreadSanitizer loaded, the agent's malloc wrappers
only forward (and route each free to the heap that owns the block), the
Allocations, Leaks and Zombies instruments are off with a diagnostic and a
warning, and CPU sampling still records. A runtime the compiler cannot build
or run here is skipped, never failed.
"""
import os
from pathlib import Path
import re
import struct
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
GSTRACE = ROOT / 'Tools/gstrace/obj/gstrace'
AGENT = ROOT / 'Runtime/obj/libgsperf-agent.so'
OUT = ROOT / 'Tests/out/sanitizer'
OUT.mkdir(parents=True, exist_ok=True)
out = Path(tempfile.mkdtemp(prefix='run-', dir=OUT))
print('Artifacts:', out, flush=True)
NAMES = {'address': 'AddressSanitizer', 'thread': 'ThreadSanitizer'}
env = dict(os.environ, GSP_AGENT_PATH=str(AGENT),
           ASAN_OPTIONS='detect_leaks=0:verify_asan_link_order=0',
           TSAN_OPTIONS='report_signal_unsafe=0')


def records(trace):
    streams = list(trace.glob('events-*.bin'))
    assert len(streams) == 1, streams
    data = streams[0].read_bytes()
    assert data[:8] == b'GSPTRACE'
    offset = struct.unpack_from('<I', data, 12)[0]
    while offset + 24 <= len(data):
        kind, _, size, _, _, aux = struct.unpack_from('<HHIQII', data, offset)
        assert size >= 24 and size % 8 == 0 and offset + size <= len(data)
        yield kind, aux, data[offset + 24:offset + size]
        offset += size


ran = 0
for kind, name in NAMES.items():
    target = out / f'target-{kind}'
    built = subprocess.run(['cc', '-O1', '-g', f'-fsanitize={kind}', '-fno-omit-frame-pointer',
                            '-pthread', str(ROOT / 'Tests/fixtures/sanitizer-target.c'),
                            '-o', str(target)], capture_output=True, text=True, timeout=120)
    if built.returncode != 0:
        print(f'SKIP {name}: cannot build ({built.stderr.strip().splitlines()[-1:]})')
        continue
    plain = subprocess.run([str(target)], env=env, capture_output=True, text=True, timeout=60)
    if plain.returncode != 0:
        print(f'SKIP {name}: the sanitized target does not run here without the agent')
        continue
    trace = out / f'{kind}.gstrace'
    result = subprocess.run([str(GSTRACE), 'record', '--output', str(trace),
                             '--instrument', 'time-profiler', '--instrument', 'allocations',
                             '--instrument', 'leaks', '--launch', str(target)],
                            env=env, capture_output=True, text=True, timeout=120)
    (out / f'{kind}.log').write_text(result.stdout + result.stderr)
    assert result.returncode == 0, (name, result.returncode, result.stderr[-2000:])
    assert 'SANITIZER_TARGET_DONE' in result.stderr, (name, result.stderr[-2000:])
    warning = f'gsperf: warning: {name} runtime detected: Allocations, Leaks and Zombies are disabled'
    assert warning in result.stderr, (name, result.stderr[-2000:])
    status = re.search(r'ExitStatus\s*=\s*<\*I(-?\d+)>', (trace / 'Info.plist').read_text())
    assert status and int(status[1]) == 0, (name, status)
    cpu = allocations = diagnostics = 0
    for record_kind, aux, payload in records(trace):
        if record_kind == 5 and aux == 1:
            cpu += 1
        elif record_kind in (7, 8):
            allocations += 1
        elif record_kind == 22 and aux == 6:
            diagnostics += 1
            assert payload.rstrip(b'\0').decode().startswith(f'{name} runtime detected'), payload
    assert diagnostics == 1 and allocations == 0 and cpu > 0, (name, diagnostics, allocations, cpu)
    info = subprocess.run([str(GSTRACE), 'info', str(trace)], env=env, capture_output=True,
                          text=True, timeout=60)
    assert info.returncode == 0 and f'Warning: {name} runtime detected' in info.stdout, info.stdout
    print(f'{name}: target finished; allocation instruments off with warning and diagnostic; '
          f'{cpu} CPU samples; 0 allocation records', flush=True)
    ran += 1
assert ran >= 1, 'no sanitizer runtime could be built and run on this host'
print(f'All {ran} sanitizer runtime checks passed.')
