#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Deliver deterministic CPU/wall samples inside malloc-family boundaries.

The test-only agent wraps its libc allocator calls. A controlled libunwind
allocates on entry; if the interrupted allocator is re-entered the fixture
exits immediately. No real allocator lock is deliberately left held.
In leaks modes a sample also lands while the live-block mutex is held from
gsp_alloc_tag and from the leak scan's gsp_live_lock section; re-locking it
from the signal unwinder exits 89.
"""
import os
from pathlib import Path
import re
import struct
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / 'Tests/out/allocator-interrupt'
OUT.mkdir(parents=True, exist_ok=True)
out = Path(tempfile.mkdtemp(prefix='run-', dir=OUT))
print('Artifacts:', out, flush=True)

def run(command, **kwargs):
    return subprocess.run(command, check=True, timeout=30, **kwargs)

cc = os.environ.get('CC', 'cc')
flags = ['-O2', '-g', '-fno-omit-frame-pointer', '-fno-builtin', '-Wall', '-Wextra', '-Werror']
shim = out / 'shim'
shim.mkdir()
run([cc, *flags, '-shared', '-fPIC', str(ROOT / 'Tests/fixtures/allocating-unwinder.c'),
     '-o', str(shim / 'libunwind.so.8')])
run([cc, *flags, '-shared', '-fPIC', '-D_GNU_SOURCE', '-I' + str(ROOT / 'Runtime'),
     '-I' + str(ROOT / 'Runtime/include'), str(ROOT / 'Tests/fixtures/allocator-interrupt.c'),
     *[str(p) for p in sorted((ROOT / 'Runtime/obj').glob('gsp_*.o'))
       if p.name != 'gsp_signpost_api.o'],
     # The public signpost API is a separate library, never part of the agent.
     '-o', str(out / 'agent.so'), '-Wl,-z,nodelete',
     *['-Wl,--wrap=__libc_' + name for name in
       ['malloc', 'calloc', 'realloc', 'memalign', 'valloc', 'pvalloc', 'free']],
     '-Wl,--wrap=pthread_mutex_lock',
     '-ldl', '-lpthread', '-lrt'])
run([cc, *flags, str(ROOT / 'Tests/fixtures/allocator-interrupt-target.c'),
     '-o', str(out / 'target'), '-ldl'])
env = dict(os.environ, GSP_AGENT_PATH=str(out / 'agent.so'))
for mode, instruments in [('cpu', ['time-profiler']), ('cpu-alloc', ['time-profiler', 'allocations']),
                           ('wall', ['hangs']), ('wall-alloc', ['hangs', 'allocations']),
                           ('cpu-leaks', ['time-profiler', 'leaks']),
                           ('wall-leaks', ['hangs', 'leaks'])]:
    leaks = mode.endswith('-leaks')
    trace = out / (mode + '.gstrace')
    command = [str(ROOT / 'Tools/gstrace/obj/gstrace'), 'record', '--output', str(trace),
               '--env', 'LD_LIBRARY_PATH=' + str(shim)]
    if mode.startswith('wall'):
        command += ['--env', 'CONTROLLED_WALL=1']
    if leaks:
        command += ['--env', 'CONTROLLED_LIVE=1']
    for instrument in instruments:
        command += ['--instrument', instrument]
    command += ['--launch', str(out / 'target')]
    result = subprocess.run(command, env=env, capture_output=True, text=True, timeout=30)
    (out / (mode + '.log')).write_text(result.stdout + result.stderr)
    assert result.returncode == 0, (mode, result.stderr)
    assert 'CONTROLLED_ALLOCATOR_SAMPLES=10' in result.stderr, (mode, result.stderr)
    if leaks:
        assert 'CONTROLLED_LIVE_SAMPLES=2' in result.stderr, (mode, result.stderr)
    status = re.search(r'ExitStatus\s*=\s*<\*I(-?\d+)>', (trace / 'Info.plist').read_text())
    assert status and int(status[1]) == 0, (mode, status)
    diagnostics, samples, ended = [], 0, 0
    streams = list(trace.glob('events-*.bin'))
    assert len(streams) == 1
    with streams[0].open('rb') as stream:
        header = stream.read(16)
        assert header[:8] == b'GSPTRACE'
        stream.seek(struct.unpack_from('<I', header, 12)[0])
        while record := stream.read(24):
            kind, flags_, size, timestamp, tid, aux = struct.unpack('<HHIQII', record)
            assert size >= 24 and size % 8 == 0
            payload = stream.read(size - 24)
            assert len(payload) == size - 24
            if kind == 5:
                samples += aux == (2 if mode.startswith('wall') else 1)
            elif kind == 17:
                assert struct.unpack_from('<Q', payload)[0] == 0, (mode, 'dropped events')
            elif kind == 18:
                ended += 1
            elif kind == 22:
                diagnostics.append(payload.rstrip(b'\0').decode())
    counts = [int(m[1]) for text in diagnostics if
              (m := re.search(r'Allocator-interrupted signal frame-pointer fallbacks: (\d+)', text))]
    assert len(counts) == 1 and counts[0] >= (12 if leaks else 10), (mode, diagnostics)
    assert samples >= 20 and ended == 1, (mode, samples, ended)
    live = '; 2 live-lock sections sampled' if leaks else ''
    print(f'{mode}: 10 allocator boundaries sampled{live}; depth restored; fallback count={counts[0]}', flush=True)
print('All 6 allocator-interruption scenarios passed.')
