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
cases = []
for name, runner, bundle, failures in [
    ('original-minimal-pass', 'original', minimal, 0),
    ('original-minimal-fail', 'original', minimal, 1),
    ('instrumented-minimal-fail', 'instrumented', minimal, 1),
    ('original-full-fail', 'original', full, 1),
    ('instrumented-full-fail', 'instrumented', full, 1),
    ('instrumented-minimal-many', 'instrumented', minimal, 1000),
    ('instrumented-full-many', 'instrumented', full, 1000),
    ('instrumented-minimal-bulk', 'instrumented', minimal, 250000),
    ('instrumented-full-bulk', 'instrumented', full, 250000),
]:
    executable = source / f'obj/xctest-{runner}.exe'
    assert executable.is_file()
    cases.append((name, runner, bundle, failures, [str(executable), str(bundle)]))
installed, bash, make = (shutil.which(name) for name in ('xctest', 'bash', 'make'))
assert installed and bash and make, (installed, bash, make)
cases.extend([
    ('installed-minimal-pass', 'installed', minimal, 0, [installed, str(minimal)]),
    ('installed-minimal-fail', 'installed', minimal, 1, [installed, str(minimal)]),
    ('shell-installed-minimal-fail', 'shell', minimal, 1,
     [bash, '--noprofile', '--norc', '-c', 'xctest "$PD_EXIT_PROBE_BUNDLE"']),
    ('make-minimal-fail', 'make', minimal, 1, [make, '-C', str(minimal.parent), 'check']),
    ('make-full-fail', 'make', full, 1, [make, '-C', str(root / 'Tests/Unit'), 'check']),
])
results = []
for name, runner, bundle, failures, command in cases:
    assert bundle.is_dir(), bundle
    env = dict(environment, PD_EXIT_PROBE_FAILURES=str(failures), PD_EXIT_PROBE_BUNDLE=str(bundle))
    started = time.monotonic()
    with (out / f'{name}.log').open('wb') as log:
        process = subprocess.Popen(command, env=env, stdout=log, stderr=subprocess.STDOUT)
        stalled = False
        try:
            process.wait(timeout=90 if failures > 1000 else 20)
        except subprocess.TimeoutExpired:
            stalled = True
            # Query only this owned root and its descendants, never unrelated jobs.
            inventory = (f'$queue = [System.Collections.Generic.Queue[int]]::new(); $queue.Enqueue({process.pid}); '
                         '$rows = @(); while ($queue.Count -gt 0) { $id = $queue.Dequeue(); '
                         '$rows += Get-CimInstance Win32_Process -Filter "ProcessId = $id" | '
                         'Select-Object ProcessId,ParentProcessId,Name,CommandLine; '
                         '$children = @(Get-CimInstance Win32_Process -Filter "ParentProcessId = $id"); '
                         'foreach ($child in $children) { $queue.Enqueue([int]$child.ProcessId) } }; '
                         '$rows | ConvertTo-Json -Depth 4')
            try:
                tree = subprocess.run(['powershell.exe', '-NoProfile', '-Command', inventory],
                                      capture_output=True, timeout=25)
                (out / f'{name}.process-tree.json').write_bytes(tree.stdout)
            except subprocess.TimeoutExpired:
                (out / f'{name}.process-tree.error').write_text('Owned-process query exceeded 25 seconds.\n')
            with (out / f'{name}.gdb.log').open('wb') as stacks:
                gdb_command = [gdb, '--batch', '--nx', '-ex', 'set pagination off',
                           '-ex', 'set confirm off', '-p', str(process.pid),
                           '-ex', 'info threads', '-ex', 'thread apply all bt',
                           '-ex', 'info sharedlibrary', '-ex', 'detach', '-ex', 'quit']
                try:
                    subprocess.run(gdb_command, env=env, stdout=stacks, stderr=subprocess.STDOUT, timeout=35)
                except subprocess.TimeoutExpired:
                    stacks.write(b'\nPD_PROBE debugger exceeded its 35-second budget\n')
        finally:
            if process.poll() is None:
                try:
                    killed = subprocess.run(['taskkill.exe', '/PID', str(process.pid), '/T', '/F'],
                                            capture_output=True, timeout=10)
                    (out / f'{name}.cleanup.log').write_bytes(killed.stdout + killed.stderr)
                except subprocess.TimeoutExpired:
                    pass
                if process.poll() is None:
                    process.kill()
                process.wait(timeout=10)
    text = (out / f'{name}.log').read_text(encoding='utf-8', errors='replace')
    markers = [line for line in text.splitlines() if 'PD_PROBE' in line]
    result = {'case': name, 'runner': runner, 'bundle': str(bundle),
              'intentionalFailures': failures, 'command': command, 'pid': process.pid,
              'stalled': stalled, 'returncode': process.returncode,
              'seconds': round(time.monotonic() - started, 3),
              'failureSummary': 'test cases FAILED' in text,
              'passSummary': 'tests PASSED' in text, 'markers': markers}
    results.append(result)
    (out / 'results.json').write_text(json.dumps(results, indent=2) + '\n')
    print(json.dumps(result), flush=True)
# This is a diagnosis job: retain all cases, including an absent reproduction.
# An unexpected exit or missing summary is evidence rather than a hidden pass.
assert all(r['returncode'] == 0 and r['passSummary'] for r in results if not r['intentionalFailures']), results
assert all(r['stalled'] or (r['returncode'] != 0 and r['failureSummary'])
           for r in results if r['intentionalFailures']), results
