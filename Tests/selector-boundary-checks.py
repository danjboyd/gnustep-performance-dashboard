#!/usr/bin/env python3
"""The method dump's documented bound on libobjc2's selector table, tested at
the boundary.

libobjc2's sel_getName reads its entry after releasing the selector table's
lock, and the table's vector reallocates when it fills: at 131,072 entries
(65,536 reserved slots plus 65,536 registered selectors), then at each
doubling.  docs/profiling.md says the method dump is safe while a process
stays within that bound.  This check records Tests/fixtures/selector-boundary.m
twice with Tests/fixtures/selector-window.c preloaded, which holds the
recorder's writer inside sel_getName's window while the fixture registers one
selector there:

  at    the selector fills the last entry (131,072, capacity 131,072): the
        dump must go on and the recording must end cleanly;
  past  the selector is the 131,073rd and the vector reallocates: the target
        must end with SIGSEGV right after the writer returns into
        sel_getName, and the dump must not get past it.

So the bound holds to the selector, and the failure past it is the known one,
not some other crash.  It needs clang, gnustep-config, nm and a libobjc whose
symbol table still names selector_list and selector_table_lock (a stripped
libobjc has neither); without them it exits 77 with the reason, which run.sh
counts as a skip.  The whole check took about 0.4 s locally, builds
included; the fixture waits at most 3 s for the dump to enter the window and
2 s for it to go on, and a case is retried (at most three times) only when
the recorder's poll never entered sel_getName.  The recordings run with
RLIMIT_CORE 0, so the intentional crash leaves no core for CI's crash
evidence, which is kept for real crashes only.
"""
import os
import platform
import resource
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
GSTRACE = ROOT / 'Tools/gstrace/obj/gstrace'
FIXTURES = ROOT / 'Tests/fixtures'
SYMBOLS = {'sel_getName': 'sel_getName',
           'list': '_ZN12_GLOBAL__N_113selector_listE',
           'lock': '_ZN12_GLOBAL__N_119selector_table_lockE'}


def skip(reason):
    print('B5 boundary: skipped:', reason)
    return 77


def run(argv, env=None, timeout=120):
    return subprocess.run([str(a) for a in argv], env=env, capture_output=True,
                          text=True, timeout=timeout)


def libobjc_of(binary):
    for line in run(['ldd', binary]).stdout.splitlines():
        match = re.match(r'\s*libobjc\.so\S*\s+=>\s+(\S+)', line)
        if match:
            return match.group(1)
    return None


def symbol_addresses(library):
    found = {}
    for line in run(['nm', '--defined-only', library]).stdout.splitlines():
        parts = line.split()
        if len(parts) == 3:
            for key, name in SYMBOLS.items():
                if parts[2] == name:
                    found[key] = int(parts[0], 16)
    return found


def no_core():
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))


def record_case(mode, work, fixture, late, shim, offsets):
    env = dict(os.environ, LD_PRELOAD=str(shim),
               SELECTOR_LIST_OFFSET=hex(offsets['list']),
               SELECTOR_LOCK_OFFSET=hex(offsets['lock']))
    for attempt in range(1, 4):
        trace = work / ('%s-%d.gstrace' % (mode, attempt))
        result = subprocess.run([str(a) for a in (GSTRACE, 'record', '--output', trace,
                                                  '--launch', fixture, mode, late)],
                                env=env, capture_output=True, text=True, timeout=60,
                                cwd=work, preexec_fn=no_core)
        text = result.stdout + result.stderr
        if 'the dump did not enter sel_getName' not in text:
            return attempt, text
    return attempt, text


def main():
    if platform.system() != 'Linux':
        return skip('Linux only')
    for tool in ('clang', 'gnustep-config', 'nm', 'ldd'):
        if shutil.which(tool) is None:
            return skip(tool + ' not installed')
    if not GSTRACE.is_file():
        return skip('gstrace is not built')
    with tempfile.TemporaryDirectory(prefix='pd-selector-boundary-') as tmp:
        work = Path(tmp)
        objc = shlex.split(run(['gnustep-config', '--objc-flags']).stdout)
        objc = [flag for flag in objc if flag not in ('-MMD', '-MP')]
        base = shlex.split(run(['gnustep-config', '--base-libs']).stdout)
        fixture, late, shim = work / 'selector-boundary', work / 'late.so', work / 'window.so'
        builds = [
            ['clang', *objc, '-o', fixture, FIXTURES / 'selector-boundary.m', *base, '-ldl'],
            ['clang', *objc, '-shared', '-fPIC', '-o', late,
             FIXTURES / 'selector-boundary-late.m', *base],
            ['cc', '-shared', '-fPIC', '-O1', '-o', shim, FIXTURES / 'selector-window.c', '-ldl'],
        ]
        for argv in builds:
            built = run(argv, timeout=300)
            if built.returncode != 0:
                print('FAIL: build:', ' '.join(map(str, argv[:3])), built.stderr[-600:])
                return 1
        library = libobjc_of(fixture)
        if library is None:
            return skip('the fixture does not link a libobjc')
        found = symbol_addresses(library)
        missing = [SYMBOLS[key] for key in SYMBOLS if key not in found]
        if missing:
            return skip('%s has no symbol table entry for %s (stripped)'
                        % (os.path.basename(library), ', '.join(missing)))
        offsets = {key: found[key] - found['sel_getName'] for key in ('list', 'lock')}

        failures = []
        attempts, at = record_case('at', work, fixture, late, shim, offsets)
        print('B5 boundary: at (%d attempt%s):' % (attempts, '' if attempts == 1 else 's'))
        print('\n'.join('  ' + l for l in at.splitlines() if l.startswith(('selector ', 'gstrace:'))))
        expected_at = ['selector window: open', 'size 131072, capacity 131072',
                       'selector window: closing',
                       'selector window: the dump read past the window',
                       'selector boundary: finished']
        for text in expected_at:
            if text not in at:
                failures.append('at: missing "%s"' % text)
        if 'terminated by signal' in at:
            failures.append('at: the target was killed by a signal')

        attempts, past = record_case('past', work, fixture, late, shim, offsets)
        print('B5 boundary: past (%d attempt%s):' % (attempts, '' if attempts == 1 else 's'))
        print('\n'.join('  ' + l for l in past.splitlines() if l.startswith(('selector ', 'gstrace:'))))
        expected_past = ['selector window: open', 'size 131073, capacity 262144',
                         'selector window: closing',
                         'gstrace: target terminated by signal 11']
        for text in expected_past:
            if text not in past:
                failures.append('past: missing "%s"' % text)
        # The fault must be sel_getName's read right after the window: the
        # writer never got to release the lock again, and the fixture never
        # saw the dump go on.
        for text in ('the dump read past the window', 'selector boundary: finished'):
            if text in past:
                failures.append('past: "%s" (the fault was not sel_getName\'s read)' % text)
    for failure in failures:
        print('FAIL:', failure)
    if failures:
        return 1
    print('B5 boundary: the dump survives at 131,072 entries and faults in sel_getName at 131,073')
    return 0


if __name__ == '__main__':
    sys.exit(main())
