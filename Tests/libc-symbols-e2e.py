#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""The packaged libc symbol table, end to end: httpish recorded and read
with gstrace on a host whose libc.so.6 is the table's build.

    libc-symbols-e2e.py --gstrace GSTRACE --httpish HTTPISH [--tables DIR]
                        [--recipe RECIPE] [--require] [--keep-trace PATH]

With --tables, gstrace reads tables from DIR through GSP_LIBC_SYMBOLS (a
development tree); without it, from its own walk-up lookup (the packaged
gstrace in an extracted AppImage, with GSP_LIBC_SYMBOLS unset).

  table     gstrace info: libc.so.6 frames named from the packaged table
            (glibc <recipe version>), and every libc frame left unresolved
            is one no symbol can name: its unwind entry (FDE) overlaps no
            FUNC range of the table or of libc's .dynsym (a leaf sample in
            .plt or .plt.got on x86_64, say), or, having no FDE, it lies in
            an executable .plt, .plt.got, .plt.sec or .iplt section and in
            no FUNC range (GNU ld writes no FDE for aarch64 PLT stubs)
  names     the call tree shows __syscall_cancel_arch and start_thread and
            no ~sem_trywait+ or ~pthread_condattr_setpshared+ locator
  no table  with GSP_LIBC_SYMBOLS at an empty directory, the same trace
            keeps the locator and counts libc frames as unresolved.  The
            locator is the nearest preceding .dynsym export, computed from
            the table and this libc: ~sem_trywait+0x30 for
            __syscall_cancel_arch and ~pthread_condattr_setpshared+0x2d0 for
            start_thread in the x86_64 build e907bd20...

--recipe (default packaging/linux/libc-symbols.json, the x86_64 recipe the
review record names) selects the build: libc-symbols-arm64.json is the
CI-pinned aarch64 recipe.  libc.so.6 is read from this machine's multiarch
directory.

--keep-trace copies the httpish trace, recorded under this libc, to PATH
(replacing it) once the record succeeds: Tests/libc-e2e.sh's walk-up checks
read it, since a trace recorded under another libc build has no table.

Exits 77 when this host's libc.so.6 is not the recipe's build (the table
cannot name it), or readelf is missing; with --require (the CSD image,
whose libc the recipe pins) that is a failure instead.  No network.
"""
import argparse
import json
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
LIBC = Path('/lib') / {'aarch64': 'aarch64-linux-gnu'}.get(platform.machine(), 'x86_64-linux-gnu') / 'libc.so.6'
NAMED = ('__syscall_cancel_arch', 'start_thread')   # the "names" pair, by role


def build_id(path):
    found = re.search(r'Build ID: ([0-9a-f]+)', subprocess.check_output(['readelf', '-n', str(path)], text=True))
    return found[1] if found else None


def table_path(args, build):
    """The table gstrace reads: --tables, or its own walk-up lookup."""
    if args.tables:
        directories = [Path(args.tables).resolve()]
    else:
        directory = Path(shutil.which(args.gstrace) or args.gstrace).resolve().parent
        directories = []
        for _ in range(3):
            directory = directory.parent
            directories += [directory / 'share/gsperformance/libc-symbols',
                            directory / 'runtime/share/gsperformance/libc-symbols']
    for directory in directories:
        if (directory / (build + '.tsv')).is_file():
            return directory / (build + '.tsv')
    return None


def func_ranges(table):
    """[start, end) of every sized FUNC the table or libc's .dynsym holds."""
    ranges = []
    for row in table.read_text().splitlines():
        fields = row.split()
        if row.startswith('#') or len(fields) < 3:
            continue
        start, size = int(fields[0], 16), int(fields[1], 16)
        if size:
            ranges.append((start, start + size))
    exports = {}
    for row in subprocess.check_output(['readelf', '--dyn-syms', '-W', str(LIBC)], text=True).splitlines():
        fields = row.split()
        if len(fields) >= 8 and fields[3] in ('FUNC', 'IFUNC') and fields[6] != 'UND':
            start, size = int(fields[1], 16), int(fields[2], 0)
            exports.setdefault(fields[7].split('@')[0], start)
            if size:
                ranges.append((start, start + size))
    return ranges, exports


def locators(table):
    """The no-table locator of each NAMED function: ~<nearest preceding
    .dynsym export>+0x<distance>, as the symbolicator writes it."""
    starts = {}
    for row in table.read_text().splitlines():
        fields = row.split()
        if not row.startswith('#') and len(fields) >= 3:
            for name in fields[2].split('|'):
                starts.setdefault(name, int(fields[0], 16))
    _, exports = func_ranges(table)
    found = {}
    for name in NAMED:
        if name not in starts:
            return None
        before = [(start, export) for export, start in exports.items() if start <= starts[name]]
        if not before:
            return None
        start, export = max(before)
        found[name] = '~%s+0x%x' % (export, starts[name] - start)
    return found


def fde_ranges():
    """pc_begin -> pc_end of every FDE in libc's .eh_frame."""
    dump = subprocess.check_output(['readelf', '--debug-dump=frames', str(LIBC)], text=True)
    return {int(b, 16): int(e, 16) for b, e in re.findall(r'FDE cie=\w+ pc=([0-9a-f]+)\.\.([0-9a-f]+)', dump)}


PLT_SECTIONS = ('.plt', '.plt.got', '.plt.sec', '.iplt')
SECTION_ROW = re.compile(r'^\s*\[\s*\d+\]\s+(\S+)\s+\S+\s+([0-9a-f]+)\s+[0-9a-f]+\s+([0-9a-f]+)\s+[0-9a-f]+\s+'
                         r'([A-Za-z]*)\s*\d+\s+\d+\s+\d+\s*$')


def plt_sections(readelf_sections):
    """[start, end) and name of each executable PLT section in the output of
    readelf -SW: the stubs a linker writes, which carry no function symbol."""
    found = []
    for row in readelf_sections.splitlines():
        match = SECTION_ROW.match(row)
        if match and match[1] in PLT_SECTIONS and 'X' in match[4]:
            start, size = int(match[2], 16), int(match[3], 16)
            if size:
                found.append((start, start + size, match[1]))
    return found


def classify(labels, ranges, exports, fdes, plts):
    """Each unresolved libc label (~export+0xN or libc.so.6+0xN, naming the
    start of the frame's FDE, or the frame's own address when it has none)
    and whether it is provably unnameable: its FDE overlaps no FUNC range,
    or, with no FDE, it lies in an executable PLT section and inside no FUNC
    range.  GNU ld writes FDEs for x86_64 PLTs but none for aarch64's, so a
    leaf sample in an aarch64 PLT stub has no FDE.  Any other label with no
    FDE is not provably unnameable.  Returns (ok, detail)."""
    rows, ok = [], bool(labels)
    for label in sorted(labels):
        tilde, name, offset = label
        start = (exports.get(name, -1) + offset) if tilde else (offset if name == 'libc.so.6' else -1)
        end = fdes.get(start)
        if end is not None:
            good = not any(s < end and start < e for s, e in ranges)
            row = 'FDE %#x..%#x, %s' % (start, end, 'outside every FUNC range' if good else 'NOT provably unnameable')
        else:
            plt = next((p for p in plts if p[0] <= start < p[1]), None)
            good = plt is not None and not any(s <= start < e for s, e in ranges)
            if plt is None:
                row = 'FDE not found, NOT provably unnameable'
            elif good:
                row = ('FDE not found, in %s %#x..%#x (linker PLT stubs: no symbol, and no FDE on aarch64), '
                       'outside every FUNC range' % (plt[2], plt[0], plt[1]))
            else:
                row = 'FDE not found, in %s %#x..%#x but inside a FUNC range, NOT provably unnameable' % (
                    plt[2], plt[0], plt[1])
        ok = ok and good
        rows.append('%s%s+0x%x: %s' % (tilde, name, offset, row))
    return ok, '\n'.join(rows)


def unnameable(labels, table):
    """classify() with this libc's FUNC ranges, FDEs and PLT sections."""
    ranges, exports = func_ranges(table)
    sections = subprocess.check_output(['readelf', '-SW', str(LIBC)], text=True)
    return classify(labels, ranges, exports, fde_ranges(), plt_sections(sections))


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--gstrace', required=True)
    parser.add_argument('--httpish', required=True)
    parser.add_argument('--tables')
    parser.add_argument('--recipe', default=str(ROOT / 'packaging/linux/libc-symbols.json'))
    parser.add_argument('--require', action='store_true')
    parser.add_argument('--keep-trace')
    args = parser.parse_args()
    skip = 1 if args.require else 77
    recipe = json.loads(Path(args.recipe).read_text())
    if not shutil.which('readelf') or not LIBC.is_file():
        print('libc-symbols e2e skipped: needs readelf and ' + str(LIBC))
        return skip
    if build_id(LIBC) != recipe['buildId']:
        print('libc-symbols e2e skipped: this libc.so.6 is build %s, the table is for %s'
              % (build_id(LIBC), recipe['buildId']))
        return skip
    failures = 0

    def check(name, ok, detail=''):
        nonlocal failures
        print(('PASS ' if ok else 'FAIL ') + name + ('' if ok else ': ' + detail))
        failures += 0 if ok else 1

    with tempfile.TemporaryDirectory(prefix='pd-libc-symbols-e2e-') as temp:
        temp = Path(temp)
        trace = temp / 'httpish.gstrace'
        empty = temp / 'no-tables'
        empty.mkdir()
        environment = dict(os.environ)
        environment.pop('GSP_LIBC_SYMBOLS', None)
        if args.tables:
            environment['GSP_LIBC_SYMBOLS'] = str(Path(args.tables).resolve())
        record = subprocess.run([args.gstrace, 'record', '--output', str(trace), '--wall-threads', 'blocked',
                                 '--thread-states', '--instrument', 'time-profiler', '--launch', args.httpish,
                                 '0.5', '8', '8'], env=environment, capture_output=True, text=True, timeout=120)
        if record.returncode != 0:
            print(record.stdout + record.stderr)
            check('httpish recorded', False, 'rc=%d' % record.returncode)
            return 1
        if args.keep_trace:
            kept = Path(args.keep_trace)
            if kept.is_dir():
                shutil.rmtree(kept)
            elif kept.exists():
                kept.unlink()
            (shutil.copytree if trace.is_dir() else shutil.copy2)(trace, kept)

        def read(*report, tables=True):
            env = dict(environment) if tables else dict(environment, GSP_LIBC_SYMBOLS=str(empty))
            return subprocess.run([args.gstrace, *report], env=env, capture_output=True, text=True,
                                  timeout=120).stdout

        info = read('info', str(trace))
        line = re.search(r'^\s+libc\.so\.6: (\d+) of (\d+) named from the packaged table \(glibc (\S+)\)$', info, re.M)
        unresolved = re.search(r'^\s+libc\.so\.6: (\d+) of \d+ unresolved', info, re.M)
        tree = read('report', str(trace), 'calltree')
        table = table_path(args, recipe['buildId'])
        located = locators(table) if table else None
        if located is None:
            check('locators: %s and %s in the table, each after a .dynsym export' % NAMED, False,
                  'table %s' % (table or 'not found'))
            return 1
        exports = [located[name][1:].split('+')[0] for name in NAMED]
        residue, detail = True, ''
        if unresolved is not None:
            labels = set()
            for kind in ('cpu', 'wall'):
                text = tree if kind == 'cpu' else read('report', str(trace), 'calltree', '--kind', kind)
                for tilde, name, offset in re.findall(r'(~?)([\w.]+)\+0x([0-9a-f]+)  \(libc\.so\.6\)', text):
                    labels.add((tilde, name, int(offset, 16)))
            residue, detail = unnameable(labels, table)
            print('unresolved libc frames (%s), by FDE:\n%s' % (unresolved[1], detail))
        check('table: libc.so.6 frames named from the packaged table (glibc %s), and any left unresolved '
              'lie outside every FUNC range' % recipe['source']['version'],
              line is not None and int(line[1]) > 0 and line[3] == recipe['source']['version'] and residue,
              info + detail)
        check('names: %s and %s, no %s/%s locator' % (*NAMED, *exports),
              all(name in tree for name in NAMED)
              and not re.search(r'~(%s)\+0x' % '|'.join(map(re.escape, exports)), tree),
              '\n'.join(sorted(set(re.findall(r'~?\b\w+\+0x[0-9a-f]+', tree)))[:20]))
        bare = read('info', str(trace), tables=False)
        bare_tree = read('report', str(trace), 'calltree', tables=False)
        check('no table: %s and %s, libc frames unresolved' % tuple(located[name] for name in NAMED),
              'named from the packaged table' not in bare
              and re.search(r'^\s+libc\.so\.6: [1-9]\d* of \d+ unresolved', bare, re.M) is not None
              and all(located[name] in bare_tree for name in NAMED),
              bare + '\n'.join(sorted(set(re.findall(r'~\w+\+0x[0-9a-f]+', bare_tree)))))
    print('libc-symbols e2e checks: %d of 3 passed' % (3 - failures))
    return 1 if failures else 0


if __name__ == '__main__':
    sys.exit(main())
