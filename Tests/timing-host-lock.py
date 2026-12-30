#!/usr/bin/env python3
"""List recordings running on this host outside one process tree.

Timing checks are only meaningful on a quiet host: a drift check once
failed because a QA recording ran on the same host in the same minute.
The suite takes a host-wide lock (flock on PD_TIMING_LOCK, default
/tmp/gsperf-timing.lock) for its timing checks, and calls this before and
after them. A recording is a process with the recording agent
(libgsperf-agent.so) mapped, or a gstrace record, bench or attach.

Usage: timing-host-lock.py --exclude-tree PID
Prints one line per recording found and exits 1, or exits 0 if none.
"""
import argparse
import os
from pathlib import Path
import sys

AGENT = b'libgsperf-agent.so'
COMMANDS = {'record', 'bench', 'attach'}


def parents():
    table = {}
    for entry in Path('/proc').iterdir():
        if entry.name.isdigit():
            try:
                stat = (entry/'stat').read_text()
                # The command name can hold spaces and parentheses.
                table[int(entry.name)] = int(stat.rsplit(')', 1)[1].split()[1])
            except (OSError, IndexError, ValueError):
                pass
    return table


def tree(root, table):
    members, changed = {root}, True
    while changed:
        changed = False
        for pid, ppid in table.items():
            if ppid in members and pid not in members:
                members.add(pid)
                changed = True
    return members


def recording(pid):
    base = Path('/proc')/str(pid)
    try:
        argv = (base/'cmdline').read_bytes().split(b'\0')
    except OSError:
        return None
    names = [os.path.basename(a.decode(errors='replace')) for a in argv if a]
    if names and names[0] in ('gstrace', 'gstrace-bin') and len(names) > 1 and names[1] in COMMANDS:
        return ' '.join(names[:2])
    try:
        with open(base/'maps', 'rb') as maps:
            if any(AGENT in line for line in maps):
                return 'agent mapped: ' + (names[0] if names else '?')
    except OSError:
        pass
    return None


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--exclude-tree', type=int, required=True)
    args = parser.parse_args()
    table = parents()
    mine = tree(args.exclude_tree, table) | {os.getpid()}
    found = 0
    for pid in sorted(table):
        if pid in mine:
            continue
        what = recording(pid)
        if what:
            print('pid %d: %s' % (pid, what))
            found += 1
    return 1 if found else 0


if __name__ == '__main__':
    sys.exit(main())
