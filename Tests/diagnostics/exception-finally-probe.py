#!/usr/bin/env python3
"""Collect MRC/ARC throw/finally/rethrow observations without XCTest."""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--directory', required=True, type=Path)
parser.add_argument('--output', required=True, type=Path)
args = parser.parse_args()
args.output.mkdir(parents=True, exist_ok=True)
results = []
for mode in ('mrc', 'arc'):
    for optimization in ('o0', 'o2'):
        executable = (args.directory / f'finally-{mode}-{optimization}.exe').resolve()
        assert executable.is_file(), executable
        for case in ('throw', 'finally', 'nested-finally', 'raise-again', 'raise-finally',
                     'raise-nested-finally', 'rethrow-finally', 'rethrow-nested-finally'):
            name = f'{mode}-{optimization}-{case}'
            result = subprocess.run([str(executable), case], capture_output=True, text=True, timeout=20)
            text = result.stdout + result.stderr
            (args.output / f'{name}.log').write_text(text)
            payload = next((json.loads(line.removeprefix('RESULT ')) for line in result.stdout.splitlines()
                            if line.startswith('RESULT ')), None)
            row = {'mode': mode, 'optimization': optimization, 'case': case,
                   'returncode': result.returncode, 'result': payload,
                   'phases': [line for line in result.stderr.splitlines() if line.startswith('PHASE ')]}
            if result.returncode:
                debugger = shutil.which('gdb')
                if debugger:
                    with (args.output / f'{name}.gdb.log').open('wb') as log:
                        try:
                            subprocess.run([debugger, '--batch', '--nx', '-ex', 'set pagination off', '-ex', 'run',
                                            '-ex', 'thread apply all bt', '--args', str(executable), case],
                                           stdout=log, stderr=subprocess.STDOUT, timeout=30)
                        except subprocess.TimeoutExpired:
                            log.write(b'\nDebugger deadline exceeded.\n')
            results.append(row)
            (args.output / 'results.json').write_text(json.dumps(results, indent=2) + '\n')
            print(json.dumps(row), flush=True)
assert len(results) == 32, results
# Collection success is distinct from case success: ARC crashes are observations.
assert all(r['returncode'] == 0 and r['result']['caught'] == 1
           for r in results if r['case'] == 'throw' and r['mode'] == 'mrc'), results
