#!/usr/bin/env python3
"""Compiled method names past libobjc2's selector-table boundary.

libobjc2's sel_getName reads its entry after releasing the selector table's
lock, and the table's vector reallocates when it fills: at 131,072 entries
(65,536 reserved slots plus 65,536 registered selectors), then at each
doubling.  Up to v0.1.16 the method dump named compiled methods through
sel_getName, so docs/profiling.md bounded it at that capacity.  From v0.1.17
the agent records a compiled method's selector entry instead
(GSP_REC_SELECTOR_REF) and the recorder reads the name from the image file,
so the dump never takes the table's lock.

This check records Tests/fixtures/selector-boundary.m in its "production"
mode with Tests/fixtures/selector-window.c preloaded and armed: the fixture
registers the reallocating 131,073rd selector while being recorded, then
loads a compiled class so the next poll dumps it.  It passes when the
writer never entered the table's lock (the shim reports
"selector window: open" if it does), the recording ends cleanly, and the
trace names -[SelectorBoundaryLate selectorBoundaryLateMethod] from its
selector-names.bin pool.

The fixture's at/past modes reproduce the old fault against a pre-v0.1.17
agent; this check no longer runs them, since a current agent never opens
the window they wait for.  It needs clang, gnustep-config, nm and a libobjc
whose symbol table still names selector_list and selector_table_lock (a
stripped libobjc has neither); without them it exits 77 with the reason,
which run.sh counts as a skip.  It takes about 4 s.  The recording runs
with RLIMIT_CORE 0, so an unexpected crash is reported here rather than
left as a core.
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

sys.path.insert(0, str(Path(__file__).resolve().parent))
from selector_names import method_names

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


def record_production(work, fixture, late, shim, offsets):
    env = dict(os.environ, LD_PRELOAD=str(shim),
               SELECTOR_LIST_OFFSET=hex(offsets['list']),
               SELECTOR_LOCK_OFFSET=hex(offsets['lock']))
    trace = work / 'production.gstrace'
    result = subprocess.run([str(a) for a in (GSTRACE, 'record', '--output', trace,
                                              '--launch', fixture, 'production', late)],
                            env=env, capture_output=True, text=True, timeout=60,
                            cwd=work, preexec_fn=no_core)
    return trace, result.returncode, result.stdout + result.stderr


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
        trace, rc, text = record_production(work, fixture, late, shim, offsets)
        print('B5 boundary: production (rc %d):' % rc)
        print('\n'.join('  ' + l for l in text.splitlines()
                        if l.startswith(('selector ', 'gstrace:'))))
        for wanted in ('reallocated: size 131073, capacity 262144',
                       'selector boundary: finished'):
            if wanted not in text:
                failures.append('missing "%s"' % wanted)
        for unwanted in ('selector window: open', 'terminated by signal',
                         'the dump entered sel_getName'):
            if unwanted in text:
                failures.append('"%s"' % unwanted)
        if rc != 0:
            failures.append('gstrace record exited %d' % rc)
        if not failures:
            names, unresolved = method_names(trace)
            late_name = '-[SelectorBoundaryLate selectorBoundaryLateMethod]'
            print('  names: %d, unresolved selector references: %d' % (len(names), unresolved))
            if not any(name == late_name for imp, name in names):
                failures.append('the trace does not name %s' % late_name)
            if unresolved:
                failures.append('%d selector references unresolved' % unresolved)
    for failure in failures:
        print('FAIL:', failure)
    if failures:
        return 1
    print('B5 boundary: the method dump survives the reallocation at 131,073 selector entries without sel_getName')
    return 0


if __name__ == '__main__':
    sys.exit(main())
