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
# The unguarded control rebuilds gsp_unwind.c with the test-only switch that
# ignores the allocator depth, and without the v0.1.19 real-call and
# agent-work frames, which walk allocator samples with frame pointers before
# the depth is consulted; every other object is the release build.
unguarded_obj = out / 'gsp_unwind-unguarded.o'
run([cc, '-O2', '-g', '-std=gnu11', '-fPIC', '-fvisibility=hidden', '-fno-omit-frame-pointer',
     '-D_GNU_SOURCE', '-DGSP_TEST_IGNORE_ALLOCATOR_DEPTH', '-DGSP_TEST_NO_REAL_CALL_FRAME',
     '-I' + str(ROOT / 'Runtime/include'),
     '-c', str(ROOT / 'Runtime/gsp_unwind.c'), '-o', str(unguarded_obj)])


def link_agent(name, unguarded=False):
    objects = [str(p) for p in sorted((ROOT / 'Runtime/obj').glob('gsp_*.o'))
               # The public signpost API is a separate library, never part of the agent.
               if p.name != 'gsp_signpost_api.o' and not (unguarded and p.name == 'gsp_unwind.o')]
    if unguarded:
        objects.append(str(unguarded_obj))
    run([cc, *flags, '-shared', '-fPIC', '-D_GNU_SOURCE', '-I' + str(ROOT / 'Runtime'),
         '-I' + str(ROOT / 'Runtime/include'), str(ROOT / 'Tests/fixtures/allocator-interrupt.c'),
         *objects,
         '-o', str(out / name), '-Wl,-z,nodelete',
         *['-Wl,--wrap=__libc_' + fn for fn in
           ['malloc', 'calloc', 'realloc', 'memalign', 'valloc', 'pvalloc', 'free']],
         '-Wl,--wrap=pthread_mutex_lock',
         '-ldl', '-lpthread', '-lrt'])


link_agent('agent.so')
link_agent('agent-unguarded.so', unguarded=True)
run([cc, *flags, str(ROOT / 'Tests/fixtures/allocator-interrupt-target.c'),
     '-o', str(out / 'target'), '-ldl'])
env = dict(os.environ, GSP_AGENT_PATH=str(out / 'agent.so'))

# Expected failure: without the allocator guard the controlled unwinder
# re-enters the interrupted allocator (and, with Leaks, the held live-block
# lock), and the fixture exits 89 instead of hanging.
for mode, extra in [('cpu', []), ('cpu-leaks', ['--env', 'CONTROLLED_LIVE=1',
                                                '--instrument', 'leaks'])]:
    trace = out / ('unguarded-' + mode + '.gstrace')
    command = [str(ROOT / 'Tools/gstrace/obj/gstrace'), 'record', '--output', str(trace),
               '--env', 'LD_LIBRARY_PATH=' + str(shim), '--instrument', 'time-profiler',
               *extra, '--launch', str(out / 'target')]
    result = subprocess.run(command, env=dict(env, GSP_AGENT_PATH=str(out / 'agent-unguarded.so')),
                            capture_output=True, text=True, timeout=30)
    (out / ('unguarded-' + mode + '.log')).write_text(result.stdout + result.stderr)
    assert 'target exited with status 89' in result.stderr, (mode, result.stderr)
    print(f'unguarded {mode}: fixture reached the re-entry and exited 89 (expected failure)',
          flush=True)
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
    diagnostics, samples, ended, signal_samples, flagged = [], 0, 0, 0, 0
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
                signal_samples += 1
                flagged += (flags_ & 4) != 0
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
    # Every counted fallback is also flagged on its sample (GSP_FRAMES_FP_FALLBACK).
    assert flagged == counts[0], (mode, flagged, counts)
    info = subprocess.run([str(ROOT / 'Tools/gstrace/obj/gstrace'), 'info', str(trace)],
                          capture_output=True, text=True, timeout=30)
    expected = f'allocator frame-pointer fallbacks: {flagged} of {signal_samples} signal samples'
    assert info.returncode == 0 and expected in info.stdout, (mode, expected, info.stdout)
    live = '; 2 live-lock sections sampled' if leaks else ''
    print(f'{mode}: 10 allocator boundaries sampled{live}; depth restored; fallback count={counts[0]}', flush=True)
print('All 6 allocator-interruption scenarios and 2 expected failures behaved as expected.')
