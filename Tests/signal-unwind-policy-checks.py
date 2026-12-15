#!/usr/bin/env python3
"""Signal-context samples never call libunwind on AArch64.

gsp_unwind_signal runs in the sampling signal handler. On AArch64 libunwind's
local unwinder reads memory unvalidated while it steps, and 1.6 cannot parse
pointer-authentication CFI, so a sample could fault the target (seen once in
aarch64 CI). The AArch64 build must walk frame pointers only.

1. Preprocess the policy block and gsp_unwind_signal as AArch64 and as x86_64
   with the real C preprocessor (no headers involved). The AArch64 view must
   name no libunwind entry point and must walk frame pointers; the x86_64 view
   must still name them, so the check cannot pass vacuously. Only the AArch64
   view records LR as a leaf's caller (v0.1.15 A8); neither x86_64 view does,
   including with GSP_TEST_SIGNAL_FP.
2. Where an AArch64 compile is possible (an AArch64 host, or PD_AARCH64_SYSROOT
   naming a sysroot for clang --target=aarch64-linux-gnu), compile the whole
   file and require gsp_unwind_signal's assembly to make no indirect call and
   to reference no libunwind function pointer. Otherwise that part is skipped
   and says so.
"""
import os
import platform
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / 'Runtime/gsp_unwind.c'
LIBUNWIND = re.compile(r'\bunw_(init_local2|step|get_reg|backtrace)_fn\b')


def section(text, start, end):
    i = text.index(start)
    j = text.index(end, i)
    return text[i:j + len(end)]


def preprocess(snippet, defines):
    cpp = shutil.which('clang') or shutil.which('cc')
    args = [cpp, '-E', '-P', '-x', 'c', '-undef'] + ['-D' + d for d in defines] + ['-']
    return subprocess.run(args, input=snippet, capture_output=True, text=True, check=True).stdout


def source_views():
    text = SOURCE.read_text()
    start = '#if defined(__aarch64__) || defined(GSP_TEST_SIGNAL_FP)'
    policy = section(text, start, '#endif\n') if start in text else ''
    body = section(text, 'unsigned\ngsp_unwind_signal(', '\n}\n')
    snippet = policy + body
    a64 = preprocess(snippet, ['__aarch64__=1', '__linux__=1'])
    x64 = preprocess(snippet, ['__x86_64__=1', '__linux__=1'])
    failures = []
    if LIBUNWIND.search(a64):
        failures.append('AArch64 gsp_unwind_signal still names a libunwind entry point')
    if 'walk_frame_pointers' not in a64:
        failures.append('AArch64 gsp_unwind_signal does not walk frame pointers')
    if not LIBUNWIND.search(x64):
        failures.append('x86_64 gsp_unwind_signal names no libunwind entry point: the check is vacuous')
    # A8: only AArch64 records LR as a leaf's caller; x86_64 has no LR, even
    # when GSP_TEST_SIGNAL_FP selects the AArch64 signal policy.
    x64fp = preprocess(snippet, ['__x86_64__=1', '__linux__=1', 'GSP_TEST_SIGNAL_FP=1'])
    if 'walk_frame_pointers_lr' not in a64:
        failures.append('AArch64 gsp_unwind_signal does not record LR as a leaf caller')
    for name, view in (('x86_64', x64), ('x86_64 with GSP_TEST_SIGNAL_FP', x64fp)):
        if 'walk_frame_pointers_lr' in view or '[30]' in view:
            failures.append(name + ' gsp_unwind_signal reads LR')
    if LIBUNWIND.search(x64fp) or 'walk_frame_pointers' not in x64fp:
        failures.append('x86_64 with GSP_TEST_SIGNAL_FP does not take the frame-pointer-only policy')
    return failures


def compiled_view():
    native = platform.machine() in ('aarch64', 'arm64')
    sysroot = os.environ.get('PD_AARCH64_SYSROOT')
    clang = shutil.which('clang')
    if clang is None or not (native or sysroot):
        return None, 'no AArch64 compiler target here (set PD_AARCH64_SYSROOT to check on another host)'
    with tempfile.TemporaryDirectory(prefix='pd-signal-unwind-') as tmp:
        out = Path(tmp) / 'gsp_unwind.s'
        args = [clang, '-O2', '-std=gnu11', '-fPIC', '-fvisibility=hidden', '-fno-omit-frame-pointer',
                '-D_GNU_SOURCE', '-I', str(ROOT / 'Runtime'), '-I', str(ROOT / 'Runtime/include'),
                '-S', str(SOURCE), '-o', str(out)]
        if not native:
            args[1:1] = ['--target=aarch64-linux-gnu', '--sysroot=' + sysroot]
        subprocess.run(args, check=True, capture_output=True, text=True)
        asm = out.read_text()
    match = re.search(r'^gsp_unwind_signal:[^\n]*\n(.*?)\.cfi_endproc', asm, re.S | re.M)
    if match is None:
        return ['gsp_unwind_signal not found in the AArch64 assembly'], None
    function = match.group(1)
    failures = []
    if re.search(r'^\s+blr\s', function, re.M):
        failures.append('AArch64 gsp_unwind_signal makes an indirect call')
    if LIBUNWIND.search(function):
        failures.append('AArch64 gsp_unwind_signal references a libunwind function pointer')
    return failures, None


def main():
    failures = source_views()
    compiled, skipped = compiled_view()
    failures += compiled or []
    for failure in failures:
        print('FAIL:', failure)
    if failures:
        return 1
    note = '; compiled AArch64 check passed' if skipped is None else '; compiled check skipped: ' + skipped
    print('signal-unwind policy: AArch64 samples walk frame pointers only' + note)
    return 0


if __name__ == '__main__':
    sys.exit(main())
