#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Real-lock sampler/allocator deadlock reproducer, Linux x86-64.

Run from make check. The expected-hang control uses an agent rebuilt with
the test-only GSP_TEST_IGNORE_ALLOCATOR_DEPTH switch, or --unguarded-agent
PATH (for example an agent built at 5eb1027).

allocator-lock-target.c sends the sampling signal to itself while holding a
controlled allocator lock inside the real-allocator entry the agent's
interposer calls; allocating-unwinder.c mallocs while creating the signal
cursor. An unguarded agent must hang, detected by timeout: that is the
expected failure that proves the fixture still reproduces the deadlock. The
real agent must finish and report the allocator fallback diagnostic, which
`gstrace info` shows as a warning. Each recording runs in its own process
group; a hung one is killed as a group, and nothing else is touched.
"""
import argparse
import concurrent.futures
import os
from pathlib import Path
import re
import signal
import struct
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--gstrace', type=Path, default=ROOT / 'Tools/gstrace/obj/gstrace')
parser.add_argument('--agent', type=Path, default=ROOT / 'Runtime/obj/libgsperf-agent.so')
parser.add_argument('--unguarded-agent', type=Path,
                    help='agent expected to deadlock (default: rebuild with the guard ignored)')
parser.add_argument('--output', type=Path, default=ROOT / 'Tests/out/allocator-lock')
parser.add_argument('--hang-timeout', type=float, default=2.5)
args = parser.parse_args()
if os.uname().sysname != 'Linux' or os.uname().machine != 'x86_64':
    raise SystemExit('This controlled libunwind ABI fixture requires Linux x86-64.')
started = time.monotonic()
args.output.mkdir(parents=True, exist_ok=True)
out = Path(tempfile.mkdtemp(prefix='run-', dir=args.output.resolve()))
print('Artifacts:', out)
shim = out / 'shim'
shim.mkdir()

jobs = [['cc', '-shared', '-fPIC', '-O2', '-g', '-fno-omit-frame-pointer',
         '-fno-builtin-malloc', '-fno-builtin-free',
         str(ROOT / 'Tests/fixtures/allocating-unwinder.c'), '-o', str(shim / 'libunwind.so.8')],
        ['cc', '-O2', '-g', '-fno-omit-frame-pointer', '-rdynamic',
         '-fno-builtin-malloc', '-fno-builtin-free',
         str(ROOT / 'Tests/fixtures/allocator-lock-target.c'), '-o', str(out / 'target')]]
if args.unguarded_agent is None:
    # Also without the v0.1.19 real-call and agent-work frames, which walk
    # allocator samples with frame pointers before the depth is consulted.
    jobs.append(['cc', '-O2', '-g', '-std=gnu11', '-fPIC', '-fvisibility=hidden',
                 '-fno-omit-frame-pointer', '-D_GNU_SOURCE', '-DGSP_TEST_IGNORE_ALLOCATOR_DEPTH',
                 '-DGSP_TEST_NO_REAL_CALL_FRAME',
                 '-I' + str(ROOT / 'Runtime/include'), '-c', str(ROOT / 'Runtime/gsp_unwind.c'),
                 '-o', str(out / 'gsp_unwind-unguarded.o')])
with concurrent.futures.ThreadPoolExecutor(max_workers=os.cpu_count() or 4) as pool:
    for result in pool.map(lambda c: subprocess.run(c, capture_output=True, text=True), jobs):
        assert result.returncode == 0, (result.args, result.stderr)
if args.unguarded_agent is None:
    args.unguarded_agent = out / 'libgsperf-agent-unguarded.so'
    objects = [str(p) for p in sorted((ROOT / 'Runtime/obj').glob('gsp_*.o'))
               if p.name not in ('gsp_signpost_api.o', 'gsp_unwind.o')]
    subprocess.run(['cc', '-shared', '-o', str(args.unguarded_agent), *objects,
                    str(out / 'gsp_unwind-unguarded.o'), '-Wl,-soname,libgsperf-agent.so',
                    '-Wl,-z,nodelete', '-ldl', '-lpthread', '-lrt'], check=True, timeout=60)


def group_gone(pgid):
    for _ in range(100):
        try:
            os.killpg(pgid, 0)
        except ProcessLookupError:
            return True
        time.sleep(0.02)
    return False


def record(label, agent, mode, instruments, timeout):
    trace = out / f'{label}-{mode}.gstrace'
    command = [str(args.gstrace.resolve()), 'record', '--output', str(trace),
               '--sample-interval', '4ms', '--env', 'LD_LIBRARY_PATH=' + str(shim),
               '--env', 'CONTROLLED_ALLOCATOR_LOCK=' + mode]
    for instrument in instruments:
        command += ['--instrument', instrument]
    command += ['--launch', str(out / 'target')]
    env = dict(os.environ, GSP_AGENT_PATH=str(agent.resolve()))
    process = subprocess.Popen(command, env=env, text=True, start_new_session=True,
                               stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        stdout, stderr = process.communicate(timeout=timeout)
        hung = False
    except subprocess.TimeoutExpired:
        os.killpg(process.pid, signal.SIGKILL)
        stdout, stderr = process.communicate()
        hung = True
        assert group_gone(process.pid), (mode, 'hung process group survived SIGKILL')
    (out / f'{label}-{mode}.log').write_text(stdout + stderr)
    return hung, process.returncode, stderr, trace


scenarios = [('cpu', ['time-profiler']), ('wall', ['hangs', 'allocations'])]
for mode, instruments in scenarios:
    hung, _, stderr, _ = record('unguarded', args.unguarded_agent, mode, instruments,
                                args.hang_timeout)
    assert hung, (mode, 'the unguarded agent did not deadlock; the fixture proves nothing',
                  stderr)
    assert 'CONTROLLED_ALLOCATOR_LOCK_SAMPLE_RETURNED' not in stderr, mode
    print(f'{mode}: unguarded agent deadlocked inside the allocator '
          f'(expected failure, killed after {args.hang_timeout:g}s)')

for mode, instruments in scenarios:
    hung, code, stderr, trace = record('guarded', args.agent, mode, instruments, 20)
    assert not hung, (mode, 'guarded agent deadlocked')
    assert code == 0, (mode, code, stderr)
    assert 'CONTROLLED_ALLOCATOR_LOCK_SAMPLE_RETURNED' in stderr, (mode, stderr)
    assert 'CONTROLLED_REENTRANT_UNWINDER' not in stderr, mode
    info = (trace / 'Info.plist').read_text()
    status = re.search(r'ExitStatus\s*=\s*<\*I(-?\d+)>', info)
    assert status and int(status[1]) == 0, (mode, 'target did not exit normally')
    ended = allocations = 0
    sizes = set()
    diagnostics = []
    streams = list(trace.glob('events-*.bin'))
    assert len(streams) == 1, (mode, len(streams))
    with streams[0].open('rb') as stream:
        header = stream.read(16)
        assert header[:8] == b'GSPTRACE'
        stream.seek(struct.unpack_from('<I', header, 12)[0])
        while record_bytes := stream.read(24):
            assert len(record_bytes) == 24, (mode, 'short record')
            kind, _, size, _, _, aux = struct.unpack('<HHIQII', record_bytes)
            assert size >= 24 and size % 8 == 0
            payload = stream.read(size - 24)
            assert len(payload) == size - 24
            if kind == 7:
                allocations += 1
                sizes.add(struct.unpack_from('<Q', payload, 8)[0])
            elif kind == 17:
                assert struct.unpack_from('<Q', payload)[0] == 0, (mode, 'dropped events')
            elif kind == 18:
                ended += 1
            elif kind == 22:
                diagnostics.append(payload.rstrip(b'\0').decode())
    assert ended == 1, (mode, ended)
    counts = [int(m[1]) for text in diagnostics if
              (m := re.search(r'Allocator-interrupted signal frame-pointer fallbacks: (\d+)', text))]
    assert len(counts) == 1 and counts[0] >= 1, (mode, diagnostics)
    assert 7897 not in sizes, (mode, 'the unwinder allocated inside the signal handler')
    if 'allocations' in instruments:
        assert {31337, 12345} <= sizes, (mode, sorted(sizes)[:10])
    shown = subprocess.run([str(args.gstrace.resolve()), 'info', str(trace)],
                           capture_output=True, text=True, timeout=20)
    assert shown.returncode == 0, shown.stderr
    assert f'Allocator-interrupted signal frame-pointer fallbacks: {counts[0]}' in shown.stdout, \
        (mode, shown.stdout)
    print(f'{mode}: guarded agent finished; {counts[0]} allocator fallback(s); '
          f'allocations={allocations}; shown by gstrace info')

elapsed = time.monotonic() - started
cases = len(scenarios) * 2
print(f'All {cases} allocator-lock cases behaved as expected in {elapsed:.1f}s.')
