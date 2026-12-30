#!/usr/bin/env python3
"""timing-host-lock.py finds a recording outside the excluded tree only.

A stand-in for the agent (a copy of libc's libm under the agent's file
name) is preloaded into a sleeping process: found when it is outside the
excluded tree, ignored inside it, and nothing is found once it exits.
"""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
TOOL = ROOT/'Tests/timing-host-lock.py'


def others(tree):
    r = subprocess.run([sys.executable, str(TOOL), '--exclude-tree', str(tree)],
                       capture_output=True, text=True)
    return r.returncode, r.stdout


def main():
    libm = next((p for p in ('/lib/x86_64-linux-gnu/libm.so.6', '/lib/aarch64-linux-gnu/libm.so.6',
                             '/usr/lib64/libm.so.6', '/lib64/libm.so.6') if os.path.exists(p)), None)
    if not libm:
        print('skip - no libm.so.6 to stand in for the agent')
        return 0
    failures = 0
    with tempfile.TemporaryDirectory(prefix='pd-timing-lock-') as work:
        agent = Path(work)/'libgsperf-agent.so'
        shutil.copyfile(libm, agent)
        sleeper = subprocess.Popen(['sleep', '30'], env=dict(os.environ, LD_PRELOAD=str(agent)))
        try:
            for _ in range(50):
                if b'libgsperf-agent.so' in Path('/proc/%d/maps' % sleeper.pid).read_bytes():
                    break
                subprocess.run(['sleep', '0.05'])
            rc, out = others(os.getpid())
            ok = 'pid %d: agent mapped: sleep' % sleeper.pid not in out
            print('%s - a preloaded process inside the excluded tree is not reported' % ('ok' if ok else 'FAIL'))
            failures += not ok
            rc_outside, out_outside = others(sleeper.pid + 10**7)  # a tree that does not exist
            ok = rc_outside == 1 and ('pid %d: agent mapped: sleep' % sleeper.pid) in out_outside
            print('%s - a preloaded process outside the excluded tree is reported' % ('ok' if ok else 'FAIL'))
            failures += not ok
        finally:
            sleeper.kill()
            sleeper.wait()
        rc, out = others(sleeper.pid + 10**7)
        ok = ('pid %d:' % sleeper.pid) not in out
        print('%s - nothing is reported for it once it exits' % ('ok' if ok else 'FAIL'))
        failures += not ok
    return 1 if failures else 0


if __name__ == '__main__':
    sys.exit(main())
