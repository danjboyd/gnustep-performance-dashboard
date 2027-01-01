#!/usr/bin/env python3
"""Collect bounded minimal rethrow cases and verify the selected runtime loaded."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess

p = argparse.ArgumentParser(description=__doc__)
p.add_argument('--build', required=True, type=Path)
p.add_argument('--output', required=True, type=Path)
p.add_argument('--revision', required=True)
a = p.parse_args()
a.output.mkdir(parents=True, exist_ok=True)
windows = os.name == 'nt'
runtimes = list(a.build.rglob('*objc*.dll' if windows else 'libobjc.so.*'))
runtimes = [p for p in runtimes if p.is_file() and not p.is_symlink()]
assert len(runtimes) == 1, runtimes
runtime = runtimes[0].resolve()
metadata = {'revision': a.revision, 'platform': os.name}
for key, command in (('compiler', ['clang', '--version']),
                     ('objcFlags', ['gnustep-config', '--objc-flags']),
                     ('baseLibraries', ['gnustep-config', '--base-libs'])):
    metadata[key] = subprocess.check_output(command, text=True)
(a.output / 'metadata.json').write_text(json.dumps(metadata, indent=2) + '\n')
results = []
for mode in ('mrc', 'arc'):
    for opt in ('0', '2'):
        directory = (a.output / f'{mode}-o{opt}').resolve()
        directory.mkdir(parents=True, exist_ok=True)
        executable = directory / 'probe.exe'
        assert executable.is_file(), executable
        env = dict(os.environ)
        if windows:
            shutil.copy2(runtime, directory / runtime.name)
            expected_runtime = directory / runtime.name
        else:
            env['LD_LIBRARY_PATH'] = str(runtime.parent) + ':' + env.get('LD_LIBRARY_PATH', '')
            expected_runtime = runtime
        for case in ('control', 'bare', 'bare-object'):
            r = subprocess.run([str(executable), case], env=env, capture_output=True, text=True, timeout=15)
            text = r.stdout + r.stderr
            (directory / f'{case}.log').write_text(text)
            loaded = next((line.removeprefix('RUNTIME ') for line in text.splitlines()
                           if line.startswith('RUNTIME ')), None)
            assert loaded, text
            assert Path(loaded).resolve() == expected_runtime.resolve(), (loaded, expected_runtime)
            row = dict(mode=mode, optimization=opt, case=case, returncode=r.returncode,
                       runtimePath=loaded, revision=a.revision,
                       runtimeSha256=hashlib.sha256(runtime.read_bytes()).hexdigest())
            results.append(row)
            print(json.dumps(row), flush=True)
            (a.output / 'results.json').write_text(json.dumps(results, indent=2) + '\n')
            if r.returncode and shutil.which('gdb'):
                with (directory / f'{case}.gdb.log').open('wb') as log:
                    try:
                        subprocess.run(['gdb', '--batch', '--nx', '-ex', 'set pagination off',
                                        '-ex', 'run', '-ex', 'thread apply all bt', '--args',
                                        str(executable), case], env=env, stdout=log,
                                       stderr=subprocess.STDOUT, timeout=25)
                    except subprocess.TimeoutExpired:
                        log.write(b'\nDebugger deadline exceeded.\n')
assert len(results) == 12
assert all(r['returncode'] == 0 for r in results if r['mode'] == 'mrc' and r['case'] == 'control')
