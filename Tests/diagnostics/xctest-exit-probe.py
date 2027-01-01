#!/usr/bin/env python3
"""Bound intentional failures; snapshot only owned stalled processes with GDB."""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import time

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--source', required=True, type=Path)
parser.add_argument('--root', required=True, type=Path)
args = parser.parse_args()
root = args.root.resolve()
source = args.source.resolve()
out = root / 'Tests/out/xctest-exit-probe'
out.mkdir(parents=True, exist_ok=True)
gdb = shutil.which('gdb')
assert gdb, 'GDB must be installed for bounded stall diagnostics'
environment = dict(os.environ)
environment['PATH'] = str(source / 'XCTest/obj') + os.pathsep + str(root / 'GSPerformance/obj') + os.pathsep + environment['PATH']
minimal = root / 'Tests/diagnostics/ExitProbe/PDExitProbe.xctest'
full = root / 'Tests/Unit/GSPerformanceTests.xctest'
cases = [
    ('original-minimal-pass', 'original', minimal, 0),
    ('original-minimal-fail', 'original', minimal, 1),
    ('instrumented-minimal-fail', 'instrumented', minimal, 1),
    ('original-full-fail', 'original', full, 1),
    ('instrumented-full-fail', 'instrumented', full, 1),
    ('instrumented-minimal-many', 'instrumented', minimal, 1000),
    ('instrumented-full-many', 'instrumented', full, 1000),
]
results = []
for name, runner, bundle, failures in cases:
    executable = source / f'obj/xctest-{runner}.exe'
    assert executable.is_file() and bundle.is_dir(), (executable, bundle)
    env = dict(environment, PD_EXIT_PROBE_FAILURES=str(failures))
    started = time.monotonic()
    with (out / f'{name}.log').open('wb') as log:
        process = subprocess.Popen([str(executable), str(bundle)], env=env, stdout=log, stderr=subprocess.STDOUT)
        stalled = False
        try:
            process.wait(timeout=20)
        except subprocess.TimeoutExpired:
            stalled = True
            with (out / f'{name}.gdb.log').open('wb') as stacks:
                command = [gdb, '--batch', '--nx', '-ex', 'set pagination off',
                           '-ex', 'set confirm off', '-p', str(process.pid),
                           '-ex', 'info threads', '-ex', 'thread apply all bt',
                           '-ex', 'info sharedlibrary', '-ex', 'detach', '-ex', 'quit']
                try:
                    subprocess.run(command, env=env, stdout=stacks, stderr=subprocess.STDOUT, timeout=35)
                except subprocess.TimeoutExpired:
                    stacks.write(b'\nPD_PROBE debugger exceeded its 35-second budget\n')
        finally:
            if process.poll() is None:
                process.kill()
                process.wait(timeout=10)
    text = (out / f'{name}.log').read_text(encoding='utf-8', errors='replace')
    markers = [line for line in text.splitlines() if 'PD_PROBE' in line]
    result = {'case': name, 'runner': runner, 'bundle': str(bundle),
              'intentionalFailures': failures, 'pid': process.pid,
              'stalled': stalled, 'returncode': process.returncode,
              'seconds': round(time.monotonic() - started, 3),
              'failureSummary': 'test cases FAILED' in text,
              'passSummary': 'tests PASSED' in text, 'markers': markers}
    results.append(result)
    (out / 'results.json').write_text(json.dumps(results, indent=2) + '\n')
    print(json.dumps(result), flush=True)
# This is a diagnosis job: retain all cases, including an absent reproduction.
# An unexpected exit or missing summary is evidence rather than a hidden pass.
assert results[0]['returncode'] == 0 and results[0]['passSummary'], results[0]
assert all(r['stalled'] or (r['returncode'] != 0 and r['failureSummary']) for r in results[1:]), results
