#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Threads that bypass the agent's pthread_create trampoline.

foreign-thread-target.c creates threads with libc's own pthread_create and
calls pthread_getattr_np first, so the agent sees the thread's first
allocation inside pthread_getattr_np. Registration there must not ask
pthread_getattr_np again (self-deadlock); it defers the stack bounds. The
leak scan, CPU and wall sampling run while those bounds are still unknown.
Pass --unguarded-agent with an older agent to see the expected hang.
"""
import argparse
import os
from pathlib import Path
import re
import signal
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--gstrace', type=Path, default=ROOT / 'Tools/gstrace/obj/gstrace')
parser.add_argument('--agent', type=Path, default=ROOT / 'Runtime/obj/libgsperf-agent.so')
parser.add_argument('--unguarded-agent', type=Path)
parser.add_argument('--timeout', type=float, default=20)
args = parser.parse_args()
if os.uname().sysname != 'Linux':
    raise SystemExit('Linux only.')
OUT = ROOT / 'Tests/out/foreign-thread'
OUT.mkdir(parents=True, exist_ok=True)
out = Path(tempfile.mkdtemp(prefix='run-', dir=OUT))
print('Artifacts:', out, flush=True)
subprocess.run(['cc', '-O2', '-g', '-Wall', '-Wextra', '-Werror', '-pthread',
                str(ROOT / 'Tests/fixtures/foreign-thread-target.c'), '-o', str(out / 'target'),
                '-ldl'], check=True, timeout=60)


def record(label, agent, instruments, timeout):
    trace = out / f'{label}.gstrace'
    command = [str(args.gstrace.resolve()), 'record', '--output', str(trace)]
    for instrument in instruments:
        command += ['--instrument', instrument]
    command += ['--launch', str(out / 'target')]
    process = subprocess.Popen(command, env=dict(os.environ, GSP_AGENT_PATH=str(agent.resolve())),
                               stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                               start_new_session=True)
    try:
        stdout, stderr = process.communicate(timeout=timeout)
        hung = False
    except subprocess.TimeoutExpired:
        os.killpg(process.pid, signal.SIGKILL)
        stdout, stderr = process.communicate()
        hung = True
    (out / f'{label}.log').write_text(stdout + stderr)
    return hung, process.returncode, stderr, trace


scenarios = [('alloc', ['allocations']),
             ('alloc-leaks-cpu', ['allocations', 'leaks', 'time-profiler']),
             ('alloc-wall', ['allocations', 'hangs'])]
if args.unguarded_agent:
    hung, _, stderr, _ = record('unguarded', args.unguarded_agent, ['allocations'], 5)
    assert hung and 'FOREIGN_THREADS_JOINED' not in stderr, ('unguarded agent did not hang', stderr)
    print('unguarded agent: deadlocked in pthread_getattr_np (expected failure)', flush=True)
for label, instruments in scenarios:
    hung, code, stderr, trace = record(label, args.agent, instruments, args.timeout)
    assert not hung, (label, 'deadlocked', stderr)
    assert code == 0, (label, code, stderr)
    assert 'FOREIGN_THREADS_JOINED=4' in stderr, (label, stderr)
    assert stderr.count('FOREIGN_THREAD_WORKED') == 4, (label, stderr)
    status = re.search(r'ExitStatus\s*=\s*<\*I(-?\d+)>', (trace / 'Info.plist').read_text())
    assert status and int(status[1]) == 0, (label, status)
    print(f'{label}: 4 foreign threads registered from pthread_getattr_np without deadlock', flush=True)
print(f'All {len(scenarios)} foreign-thread scenarios passed.')
