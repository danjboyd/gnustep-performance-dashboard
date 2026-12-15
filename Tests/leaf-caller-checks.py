#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""x86_64 control for AArch64 leaf callers recovered from LR (v0.1.15 A8).

Only an AArch64 agent records a frameless leaf's caller from the link
register (GSP_FRAMES_LR_CALLER, GSP_STREAM_LR_CALLER). This check rebuilds
gsp_unwind.c on x86_64 with the test-only GSP_TEST_SIGNAL_FP switch, which
selects the AArch64 signal policy (frame-pointer walks, no libunwind), and
records the default-build cburn fixture with that agent:

- signal samples walk frame pointers: cburn keeps hot_outer;hot_inner;
- the LR path is not taken: `gstrace info` reports no LR leaf callers (the
  stream has neither the capability nor a flagged sample), and no stack
  repeats a frame as an LR frame would (hot_inner;hot_inner).
"""
import os
from pathlib import Path
import shlex
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / 'Tests/out/leaf-caller'
OUT.mkdir(parents=True, exist_ok=True)
out = Path(tempfile.mkdtemp(prefix='run-', dir=OUT))
print('Artifacts:', out, flush=True)
GSTRACE = str(ROOT / 'Tools/gstrace/obj/gstrace')


def run(command, **kwargs):
    return subprocess.run(command, check=True, timeout=60, **kwargs)


# The agent's own compiler, flags and link libraries (Runtime/GNUmakefile,
# print-agent-flags), so the control differs from it only by the define.
printed = run(['make', '-s', '--no-print-directory', '-C', str(ROOT / 'Runtime'), 'print-agent-flags'],
              capture_output=True, text=True).stdout
build = dict(line.split('=', 1) for line in printed.splitlines() if '=' in line)
cc = shlex.split(build['CC'])
unwind_obj = out / 'gsp_unwind-signal-fp.o'
# CFLAGS name include/ relative to Runtime/, so compile from there.
run([*cc, *shlex.split(build['CFLAGS']), '-DGSP_TEST_SIGNAL_FP', '-c', 'gsp_unwind.c',
     '-o', str(unwind_obj)], cwd=str(ROOT / 'Runtime'))
objects = [str(p) for p in sorted((ROOT / 'Runtime/obj').glob('gsp_*.o'))
           # The public signpost API is a separate library, never part of the agent.
           if p.name not in ('gsp_signpost_api.o', 'gsp_unwind.o')]
agent = out / 'libgsperf-agent-signal-fp.so'
run([*cc, '-shared', *objects, str(unwind_obj), '-o', str(agent), *shlex.split(build['LDFLAGS'])])
target = out / 'cburn-leafdefault'
run([*cc, '-O0', '-g', str(ROOT / 'Tests/fixtures/cburn.c'), '-o', str(target), '-lpthread'])

trace = out / 'cburn-signal-fp.gstrace'
result = subprocess.run([GSTRACE, 'record', '--output', str(trace), '--instrument', 'time-profiler',
                         '--launch', str(target)],
                        env=dict(os.environ, GSP_AGENT_PATH=str(agent)),
                        capture_output=True, text=True, timeout=120)
(out / 'record.log').write_text(result.stdout + result.stderr)
assert result.returncode == 0, result.stderr
info = run([GSTRACE, 'info', str(trace)], capture_output=True, text=True).stdout
(out / 'info.txt').write_text(info)
folded = out / 'cburn.folded'
run([GSTRACE, 'export', str(trace), '--format', 'collapsed', '-o', str(folded)],
    capture_output=True)
text = folded.read_text()

failures = []
if 'hot_outer;hot_inner ' not in text:
    failures.append('frame-pointer samples lost hot_outer;hot_inner')
if 'leaf callers from LR' in info:
    failures.append('info reports LR leaf callers on x86_64: ' +
                    next(l for l in info.splitlines() if 'leaf callers from LR' in l))
if 'hot_inner;hot_inner' in text or 'hot_outer;hot_outer' in text:
    failures.append('a stack repeats a frame, as an LR frame would')
for failure in failures:
    print('FAIL:', failure)
if failures:
    raise SystemExit(1)
samples = sum(int(l.rsplit(' ', 1)[1]) for l in text.splitlines() if l.strip())
print(f'x86_64 GSP_TEST_SIGNAL_FP agent: {samples} samples, hot_outer;hot_inner kept, '
      'no LR leaf callers in info, no repeated frames')
