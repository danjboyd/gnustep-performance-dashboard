#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""The packaged libc symbol table, end to end: httpish recorded and read
with gstrace on a host whose libc.so.6 is the table's build.

    libc-symbols-e2e.py --gstrace GSTRACE --httpish HTTPISH [--tables DIR] [--require]

With --tables, gstrace reads tables from DIR through GSP_LIBC_SYMBOLS (a
development tree); without it, from its own walk-up lookup (the packaged
gstrace in an extracted AppImage, with GSP_LIBC_SYMBOLS unset).

  table     gstrace info: libc.so.6 frames named from the packaged table
            (glibc <recipe version>) and none of libc's left unresolved
  names     the call tree shows __syscall_cancel_arch and start_thread and
            no ~sem_trywait+ or ~pthread_condattr_setpshared+ locator
  no table  with GSP_LIBC_SYMBOLS at an empty directory, the same trace
            keeps the locator (~sem_trywait+0x30 for __syscall_cancel_arch,
            ~pthread_condattr_setpshared+0x2d0 for start_thread, in this
            libc build) and counts libc frames as unresolved

Exits 77 when this host's libc.so.6 is not the recipe's build (the table
cannot name it), or readelf is missing; with --require (the CSD image,
whose libc the recipe pins) that is a failure instead.  No network.
"""
import argparse
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
LIBC = Path('/lib/x86_64-linux-gnu/libc.so.6')


def build_id(path):
    found = re.search(r'Build ID: ([0-9a-f]+)', subprocess.check_output(['readelf', '-n', str(path)], text=True))
    return found[1] if found else None


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--gstrace', required=True)
    parser.add_argument('--httpish', required=True)
    parser.add_argument('--tables')
    parser.add_argument('--require', action='store_true')
    args = parser.parse_args()
    skip = 1 if args.require else 77
    recipe = json.loads((ROOT / 'packaging/linux/libc-symbols.json').read_text())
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

        def read(*report, tables=True):
            env = dict(environment) if tables else dict(environment, GSP_LIBC_SYMBOLS=str(empty))
            return subprocess.run([args.gstrace, *report], env=env, capture_output=True, text=True,
                                  timeout=120).stdout

        info = read('info', str(trace))
        line = re.search(r'^\s+libc\.so\.6: (\d+) of (\d+) named from the packaged table \(glibc (\S+)\)$', info, re.M)
        unresolved = re.search(r'^\s+libc\.so\.6: (\d+) of \d+ unresolved', info, re.M)
        check('table: libc.so.6 frames named from the packaged table (glibc %s), none unresolved'
              % recipe['source']['version'],
              line is not None and int(line[1]) > 0 and line[3] == recipe['source']['version'] and unresolved is None,
              info)
        tree = read('report', str(trace), 'calltree')
        check('names: __syscall_cancel_arch and start_thread, no sem_trywait/pthread_condattr_setpshared locator',
              '__syscall_cancel_arch' in tree and 'start_thread' in tree
              and not re.search(r'~(sem_trywait|pthread_condattr_setpshared)\+0x', tree),
              '\n'.join(sorted(set(re.findall(r'~?\b\w+\+0x[0-9a-f]+', tree)))[:20]))
        bare = read('info', str(trace), tables=False)
        bare_tree = read('report', str(trace), 'calltree', tables=False)
        check('no table: ~sem_trywait+0x30 and ~pthread_condattr_setpshared+0x2d0, libc frames unresolved',
              'named from the packaged table' not in bare
              and re.search(r'^\s+libc\.so\.6: [1-9]\d* of \d+ unresolved', bare, re.M) is not None
              and '~sem_trywait+0x30' in bare_tree and '~pthread_condattr_setpshared+0x2d0' in bare_tree,
              bare + '\n'.join(sorted(set(re.findall(r'~\w+\+0x[0-9a-f]+', bare_tree)))))
    print('libc-symbols e2e checks: %d of 3 passed' % (3 - failures))
    return 1 if failures else 0


if __name__ == '__main__':
    sys.exit(main())
