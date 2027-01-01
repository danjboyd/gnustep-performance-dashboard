#!/usr/bin/env python3
"""Linux comparison for the owned, bounded bulk-failure cleanup probe."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import resource
import shutil
import signal
import subprocess
import time

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--output', required=True, type=Path)
args = parser.parse_args()
assert os.name == 'posix'
root = Path(__file__).resolve().parents[2]
out = args.output.resolve()
out.mkdir(parents=True, exist_ok=True)
runner = shutil.which('xctest')
assert runner
minimal = root / 'Tests/diagnostics/ExitProbe/PDExitProbe.xctest'
full = root / 'Tests/Unit/GSPerformanceTests.xctest'
results = []
metadata = {'platform': platform.platform(), 'runner': runner,
            'sdkBuilderSha256': hashlib.sha256((root / '.github/scripts/install-gnustep.sh').read_bytes()).hexdigest()}
(out / 'metadata.json').write_text(json.dumps(metadata, indent=2) + '\n')
for name, bundle, count in [('minimal-1k', minimal, 1000), ('minimal-10k', minimal, 10000),
                            ('minimal-50k', minimal, 50000), ('minimal-250k', minimal, 250000),
                            ('full-250k', full, 250000)]:
    assert bundle.is_dir(), bundle
    before = resource.getrusage(resource.RUSAGE_CHILDREN)
    started = time.monotonic()
    stalled = False
    cpu_deadline = None
    with (out / f'{name}.log').open('wb') as log:
        process = subprocess.Popen([runner, str(bundle)], start_new_session=True,
                                   env=dict(os.environ, PD_EXIT_PROBE_FAILURES=str(count)),
                                   stdout=log, stderr=subprocess.STDOUT)
        try:
            process.wait(timeout=90)
        except subprocess.TimeoutExpired:
            stalled = True
            try:
                fields = Path(f'/proc/{process.pid}/stat').read_text().rsplit(')', 1)[1].split()
                cpu_deadline = (int(fields[11]) + int(fields[12])) / os.sysconf('SC_CLK_TCK')
            except (FileNotFoundError, ProcessLookupError):
                pass
            with (out / f'{name}.gdb.log').open('wb') as stacks:
                try:
                    subprocess.run(['gdb', '--batch', '--nx', '-ex', 'set pagination off',
                                    '-p', str(process.pid), '-ex', 'thread apply all bt', '-ex', 'detach'],
                                   stdout=stacks, stderr=subprocess.STDOUT, timeout=30)
                except subprocess.TimeoutExpired:
                    stacks.write(b'\nDebugger deadline exceeded.\n')
        finally:
            if process.poll() is None:
                os.killpg(process.pid, signal.SIGKILL)
                process.wait(timeout=10)
    after = resource.getrusage(resource.RUSAGE_CHILDREN)
    text = (out / f'{name}.log').read_text(errors='replace')
    result = {'case': name, 'failures': count, 'stalled': stalled, 'returncode': process.returncode,
              'seconds': round(time.monotonic() - started, 3), 'cpuSecondsAtDeadline': cpu_deadline,
              'collectedChildCpuSeconds': round(after.ru_utime + after.ru_stime - before.ru_utime - before.ru_stime, 6),
              'fixtureLoopCompleted': 'PD_PROBE fixture loop completed' in text,
              'failureSummary': 'test cases FAILED' in text}
    results.append(result)
    (out / 'results.json').write_text(json.dumps(results, indent=2) + '\n')
    print(json.dumps(result), flush=True)
assert all(r['stalled'] or (r['returncode'] == 1 and r['failureSummary']) for r in results), results
