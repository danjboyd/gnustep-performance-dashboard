#!/usr/bin/env python3
"""Standalone x86 remote-AS metadata/stack fault and loader lifetime checks.

Run through scripts/with-private-home.py. This is a native libc-only test;
no recording signals, privilege helper, target SDK or libunwind headers.
"""
import errno
import os
from pathlib import Path
import platform
import shlex
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]


def main():
    if platform.system() != 'Linux' or platform.machine() != 'x86_64':
        print('SKIP remote blocked unwinder: x86_64 Linux prototype only')
        return
    with tempfile.TemporaryDirectory(prefix='pd-remote-unwind-') as temporary:
        work = Path(temporary)
        dummy = work / 'epoch.c'
        dummy.write_text('int pd_epoch_fixture(void) { return 1; }\n')
        library = work / 'epoch.so'
        cc = shlex.split(os.environ.get('CC', 'cc'))
        expressions = work / 'expression.so'
        subprocess.run(cc + ['-shared', '-nostdlib', '-fPIC', '-Wl,--eh-frame-hdr',
            str(ROOT / 'Tests/fixtures/blocked-expression.S'), '-o', str(expressions)], check=True)
        subprocess.run(cc + ['-shared', '-fPIC', str(dummy), '-o', str(library)], check=True)
        for frame_pointer in ('-fomit-frame-pointer', '-fno-omit-frame-pointer'):
            exe = work / 'probe'
            subprocess.run(cc + ['-O2', '-g', '-Wall', '-Wextra', '-Werror', '-D_GNU_SOURCE',
                '-DGSP_REMOTE_TEST', frame_pointer, '-fno-optimize-sibling-calls', '-rdynamic',
                '-I' + str(ROOT / 'Runtime'), str(ROOT / 'Tests/fixtures/blocked-unwind.c'),
                str(ROOT / 'Runtime/gsp_remote_unwind.c'), '-ldl', '-pthread', '-o', str(exe)], check=True)
            result = subprocess.run([str(exe), str(library), str(expressions)], text=True, capture_output=True, timeout=15)
            print(frame_pointer + ':\n' + result.stdout, end='')
            if result.returncode:
                raise RuntimeError(f'Unwind fixture failed ({result.returncode}): {result.stderr}')
        for fault, reason in ((1, 'search-api-missing'), (2, 'abi-probe-no-read'),
                              (3, 'abi-layout'), (4, 'startup-walk')):
            result = subprocess.run([str(exe), str(library), str(expressions)], text=True,
                capture_output=True, timeout=15, env=dict(os.environ, PD_TEST_REMOTE_INIT_FAULT=str(fault)))
            assert result.returncode == 2 and f'errno={errno.ENOSYS} reason={reason}' in result.stdout, result
            print('PASS init refuses: ' + reason)
        legacy = os.environ.get('PD_TEST_LEGACY_UNWIND_DIR')
        if legacy:
            result = subprocess.run([str(exe), str(library), str(expressions)], text=True,
                capture_output=True, timeout=15, env=dict(os.environ,
                    LD_LIBRARY_PATH=legacy + ':' + os.environ.get('LD_LIBRARY_PATH', '')))
            assert result.returncode == 2 and 'reason=abi-layout' in result.stdout, result
            print('PASS real legacy libunwind ABI rejected before live walk')
        print('PASS both frame-pointer modes: ten frames, metadata and cached DWARF-expression EFAULT/recovery, loader epochs and invalid stack bounds')


if __name__ == '__main__':
    main()
