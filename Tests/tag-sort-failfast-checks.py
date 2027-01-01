#!/usr/bin/env python3
"""Inject one mismatch into the real high-cardinality test; require one issue
and normal buffer cleanup, setting restoration and bundle teardown."""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--output', required=True, type=Path)
args = parser.parse_args()
root = Path(__file__).resolve().parents[1]
args.output.mkdir(parents=True, exist_ok=True)
runner = shutil.which('xctest')
assert runner, 'xctest not found'
env = dict(os.environ, PD_TEST_TAG_SORT_MISMATCH='1')
command = [runner, '-XCTest', 'GSPerformanceTests/testTagSortPreservesStableTimeOrderAndLegacyKeys',
           str(root / 'Tests/Unit/GSPerformanceTests.xctest')]
result = subprocess.run(command, env=env, capture_output=True, text=True,
                        encoding='utf-8', errors='replace', timeout=30)
text = result.stdout + result.stderr
(args.output / 'injected-mismatch.log').write_text(text)
issues = [line for line in text.splitlines() if 'Assertion FAILED at' in line]
paths = [Path(line.split('PD_TAG_SORT_PROBE bundle=', 1)[1]) for line in text.splitlines()
         if 'PD_TAG_SORT_PROBE bundle=' in line]
receipt = {'returncode': result.returncode, 'issues': len(issues),
           'buffersReleased': 'PD_TAG_SORT_PROBE buffers released' in text,
           'interruptionHandled': 'PD_TAG_SORT_PROBE recorded interruption handled' in text,
           'settingRestored': 'PD_TAG_SORT_PROBE continueAfterFailure restored=1' in text,
           'bundlePaths': [str(p) for p in paths],
           'bundlesRemoved': bool(paths) and all(not p.exists() for p in paths),
           'failedRunSummary': 'test cases FAILED' in text}
(args.output / 'receipt.json').write_text(json.dumps(receipt, indent=2) + '\n')
if receipt['returncode'] != 1 or not receipt['failedRunSummary']:
    debugger = shutil.which('gdb')
    if debugger:
        with (args.output / 'unexpected-exit.gdb.log').open('wb') as log:
            try:
                subprocess.run([debugger, '--batch', '--nx', '-ex', 'set pagination off',
                                '-ex', 'run', '-ex', 'thread apply all bt', '--args', *command],
                               env=env, stdout=log, stderr=subprocess.STDOUT, timeout=30)
            except subprocess.TimeoutExpired:
                log.write(b'\nDiagnostic debugger exceeded30 seconds.\n')
assert receipt['returncode'] == 1 and receipt['issues'] == 1, receipt
assert all(receipt[k] for k in ('buffersReleased', 'interruptionHandled', 'settingRestored', 'bundlesRemoved', 'failedRunSummary')), receipt
print('PASS tag-sort fail-fast: exactly one issue; buffers freed, setting restored and normal teardown completed.')
