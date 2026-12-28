#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""The target's stderr under gstrace: a dedicated reader keeps a chatty target
from stalling, the failure tail is kept, and --inherit-stderr passes the
terminal through. Linux launch mode only."""
import os
from pathlib import Path
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
CLI = ROOT / 'Tools/gstrace/obj/gstrace'
OUT = ROOT / 'Tests/out/stderr-capture'
OUT.mkdir(parents=True, exist_ok=True)
out = Path(tempfile.mkdtemp(prefix='run-', dir=OUT))
target = out / 'stderr-flood'
subprocess.run(['cc', '-O2', str(ROOT / 'Tests/fixtures/stderr-flood.c'), '-o', str(target)],
               check=True, timeout=60)


def elapsed(text):
    m = re.search(r'STDERR_FLOOD_NS=(\d+)', text)
    assert m, text[-2000:]
    return int(m[1]) / 1e9


def baseline():
    # The same shape without gstrace: a reader drains the pipe into /dev/null.
    p = subprocess.run(['bash', '-c', f'"{target}" 50 2> >(cat >/dev/null)'],
                       capture_output=True, text=True, timeout=120)
    assert p.returncode == 0, p
    return elapsed(p.stdout)


# Every recording here passes --min-free 0: these checks are about stderr,
# and a nearly full disk on the test host must not fail them through
# gstrace's free-space floor (its default stays as it is for users).
def recorded(n, sink_path=os.devnull, mib=50, env=None):
    trace = out / f'flood-{n}.gstrace'
    with open(sink_path, 'wb') as sink:
        p = subprocess.run([str(CLI), 'record', '--min-free', '0', '--output', str(trace),
                            '--launch', str(target), str(mib)],
                           stdout=subprocess.PIPE, stderr=sink, text=True, timeout=120,
                           env=env)
    assert p.returncode == 0, (p.returncode, p.stdout[-2000:])
    return elapsed(p.stdout)


# Timing uses /dev/null sinks on both sides, so disk writeback is not measured.
base = min(baseline() for _ in range(5))
best = min(recorded(i) for i in range(5))
limit = base * 1.2 + 0.025   # +20%, plus 25 ms of scheduler slack on tiny totals
assert best <= limit, (f'50 MiB stderr took {best:.3f}s under gstrace, '
                       f'baseline {base:.3f}s, limit {limit:.3f}s')
print(f'50 MiB stderr: {best:.4f}s under gstrace vs {base:.4f}s with a plain pipe reader '
      f'(limit {limit:.4f}s; the former 50 ms poll allowed about 5 MiB/s)', flush=True)
# Untimed: every byte reaches gstrace's own stderr.
teed = out / 'teed.stderr'
recorded('tee', teed)
assert teed.stat().st_size >= 50 * 1024 * 1024, teed.stat().st_size
print('all 50 MiB teed to gstrace stderr', flush=True)

# With free space reported below the default floor (an LD_PRELOAD on gstrace
# alone, not a full filesystem): without --min-free 0 recording refuses to
# start, so the simulation is in effect; with it, capture works as above.
lowfree = out / 'low-free-space.so'
subprocess.run(['cc', '-shared', '-fPIC', str(ROOT / 'Tests/fixtures/low-free-space.c'),
                '-o', str(lowfree), '-ldl'], check=True, timeout=60)
lowenv = dict(os.environ, LD_PRELOAD=str(lowfree))
refused = out / 'flood-floor.gstrace'
p = subprocess.run([str(CLI), 'record', '--output', str(refused), '--launch', str(target), '1'],
                   capture_output=True, text=True, timeout=120, env=lowenv)
assert p.returncode == 1, (p.returncode, p.stdout[-2000:], p.stderr[-2000:])
assert 'is below recording floor' in p.stderr, p.stderr[-2000:]
assert 'STDERR_FLOOD_NS' not in p.stdout, p.stdout[-2000:]
assert not refused.exists(), refused
lowteed = out / 'low-free.stderr'
recorded('low-free', lowteed, mib=4, env=lowenv)
assert lowteed.stat().st_size >= 4 * 1024 * 1024, lowteed.stat().st_size
print('free space below the default floor: refused without --min-free 0; '
      'with it, all 4 MiB teed', flush=True)

# --inherit-stderr hands over gstrace's own stderr: the target sees a TTY when
# gstrace has one. Use a pty to prove isatty(2) is true only with the flag.
probe = out / 'isatty-probe'
(out / 'isatty.c').write_text('#include <stdio.h>\n#include <unistd.h>\n'
    'int main(void){printf("ISATTY2=%d\\n",isatty(2));return 0;}\n')
subprocess.run(['cc', str(out / 'isatty.c'), '-o', str(probe)], check=True, timeout=60)
results = {}
for label, extra in [('captured', []), ('inherited', ['--inherit-stderr'])]:
    script = (f'"{CLI}" record --min-free 0 --output "{out}/tty-{label}.gstrace" {" ".join(extra)} '
              f'--launch "{probe}"')
    p = subprocess.run(['script', '-qec', script, '/dev/null'], capture_output=True,
                       text=True, timeout=120)
    m = re.search(r'ISATTY2=(\d)', p.stdout)
    assert m, (label, p.stdout[-2000:], p.stderr[-2000:])
    results[label] = int(m[1])
assert results == {'captured': 0, 'inherited': 1}, results
print('isatty(2): 0 when captured (a pipe), 1 with --inherit-stderr on a terminal', flush=True)
print('All stderr capture checks passed.')
