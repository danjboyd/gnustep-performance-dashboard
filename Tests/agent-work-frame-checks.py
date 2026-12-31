#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""The agent's own unwinding is not charged to the target as libunwind time.

With Allocations on, the allocation hook walks each stack with libunwind
(gsp_unwind_here). A CPU sample that lands in that call is walked with frame
pointers, and libunwind has none, so before v0.1.19 the walk went straight
from libunwind to the target's frames: readers showed the hook's work as a
libunwind leaf under the allocating function. The agent now puts an address
inside gsp_unwind_here at frame 1 of such a sample, and readers show it as
recording overhead, like the rest of the agent's own work.

This check records the allocstorm fixture with time-profiler + allocations
twice: with the release agent, where libunwind must stay at or below 0.5% self,
and with a control agent rebuilt with the test-only
GSP_TEST_NO_AGENT_WORK_FRAME and GSP_TEST_NO_REAL_CALL_FRAME switches, where it
must be above 0.5%, so the fixture still reaches the case. x86_64 only: the AArch64 agent does not call
libunwind for allocation stacks.

The case needs a libunwind without frame pointers, as Debian builds it. Where
libunwind keeps them (Ubuntu 24.04 builds with frame pointers), the frame
walk reaches the agent's own gsp_unwind_here frame with or without the marker,
and readers count those samples as recording overhead, so even the control's
table has no libunwind row. Only then, when
no control row is in libunwind at all and the loaded libunwind's
_ULx86_64_step sets up a frame pointer, does the check skip, saying why; the
release agent is still checked. A control without libunwind rows on a
libunwind without frame pointers still fails.
"""
import ctypes
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / 'Tests/out/agent-work-frame'
OUT.mkdir(parents=True, exist_ok=True)
out = Path(tempfile.mkdtemp(prefix='run-', dir=OUT))
print('Artifacts:', out, flush=True)
GSTRACE = str(ROOT / 'Tools/gstrace/obj/gstrace')
LIMIT = 0.5


def run(command, **kwargs):
    return subprocess.run(command, check=True, timeout=120, **kwargs)


# The agent's own compiler, flags and link libraries, so the control differs
# from the release agent only by the define.
printed = run(['make', '-s', '--no-print-directory', '-C', str(ROOT / 'Runtime'), 'print-agent-flags'],
              capture_output=True, text=True).stdout
build = dict(line.split('=', 1) for line in printed.splitlines() if '=' in line)
cc = shlex.split(build['CC'])
unwind_obj = out / 'gsp_unwind-no-work-frame.o'
# Without the v0.1.19 real-call and agent-work markers too: the agent-work
# marker would otherwise mark these samples as the agent's own work.
run([*cc, *shlex.split(build['CFLAGS']), '-DGSP_TEST_NO_AGENT_WORK_FRAME',
     '-DGSP_TEST_NO_REAL_CALL_FRAME', '-c', 'gsp_unwind.c',
     '-o', str(unwind_obj)], cwd=str(ROOT / 'Runtime'))
objects = [str(p) for p in sorted((ROOT / 'Runtime/obj').glob('gsp_*.o'))
           if p.name not in ('gsp_signpost_api.o', 'gsp_unwind.o')]
control = out / 'libgsperf-agent-no-work-frame.so'
run([*cc, '-shared', *objects, str(unwind_obj), '-o', str(control), *shlex.split(build['LDFLAGS'])])
target = out / 'allocstorm'
run([*cc, '-O2', '-g', '-fno-omit-frame-pointer', str(ROOT / 'Tests/fixtures/allocstorm.c'),
     '-o', str(target)])


def libunwind_self(name, agent):
    trace = out / (name + '.gstrace')
    env = dict(os.environ)
    if agent:
        env['GSP_AGENT_PATH'] = str(agent)
    result = subprocess.run([GSTRACE, 'record', '--output', str(trace), '--instrument', 'time-profiler',
                             '--instrument', 'allocations', '--launch', str(target), '400000'],
                            env=env, capture_output=True, text=True, timeout=120)
    (out / (name + '.log')).write_text(result.stdout + result.stderr)
    assert result.returncode == 0, result.stderr
    top = run([GSTRACE, 'report', str(trace), 'top', '--limit', '1000'],
              capture_output=True, text=True).stdout
    (out / (name + '-top.txt')).write_text(top)
    total = sum(float(m[1]) for m in re.finditer(r'^\s*[\d.]+ ms\s+([\d.]+)%.*\(libunwind[^)]*\)\s*$',
                                                 top, re.M))
    shutil.rmtree(trace)   # large; the top table and log stay
    return total


def loaded_libunwind():
    """The file the agent's dlopen("libunwind.so.8") gets on this host."""
    ctypes.CDLL('libunwind.so.8')
    for line in Path('/proc/self/maps').read_text().splitlines():
        path = line.split()[-1]
        if '/libunwind.so.8' in path:
            return path
    return None


def keeps_frame_pointer(library):
    """Whether _ULx86_64_step starts with push %rbp; mov %rsp,%rbp."""
    symbols = subprocess.run(['objdump', '-T', library], capture_output=True, text=True).stdout
    address = next((line.split()[0] for line in symbols.splitlines()
                    if line.split()[-1:] == ['_ULx86_64_step']), None)
    if address is None:
        return None
    start = int(address, 16)
    code = subprocess.run(['objdump', '-d', '--no-show-raw-insn', '--start-address=%d' % start,
                           '--stop-address=%d' % (start + 16), library],
                          capture_output=True, text=True).stdout
    instructions = [line.split('\t', 1)[1].split() for line in code.splitlines()
                    if re.match(r'^\s+[0-9a-f]+:\t', line)]
    return instructions[:2] == [['push', '%rbp'], ['mov', '%rsp,%rbp']]


fixed = libunwind_self('release', None)
unfixed = libunwind_self('control', control)
print(f'libunwind self: release agent {fixed:.1f}%, control without the work frame {unfixed:.1f}%')
failures = []
if fixed > LIMIT:
    failures.append(f'release agent charges {fixed:.1f}% to libunwind (limit {LIMIT}%)')
control_rows = re.search(r'\(libunwind[^)]*\)\s*$', (out / 'control-top.txt').read_text(), re.M)
library = loaded_libunwind() if not control_rows else None
if unfixed <= LIMIT and not control_rows and library and keeps_frame_pointer(library):
    print(f'skip - control: not reached on this host: the control has no libunwind row, because '
          f'{library} keeps frame pointers, so the frame walk reaches the agent\'s own frame without the '
          f'marker; the release agent was checked')
elif unfixed <= LIMIT:
    failures.append(f'control agent shows only {unfixed:.1f}% libunwind: the fixture no longer '
                    'reaches the agent-unwind case')
for failure in failures:
    print('FAIL:', failure)
if failures:
    raise SystemExit(1)
