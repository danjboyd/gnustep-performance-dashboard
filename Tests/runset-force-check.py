#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""A run set re-recorded with --force must keep nothing of the set it replaced.

    runset-force-check.py <set.gstrace> <first-record.log> <second-record.log> <runs> <env-name>

The second recording (with --force, <runs> runs, <env-name> in its
environment) must have replaced the first: RunSet.plist asks for <runs> runs
and lists that many, there are no other run bundles, every run carries the
set's identifier and <env-name>, and every run's target PID is one the second
recording launched, never one from the first.  Exits 0 when all hold.
"""
import glob
import plistlib
import re
import sys

bundle, first_log, second_log, runs, env_name = sys.argv[1:6]
runs = int(runs)
problems = []

def launched(log):
    return set(re.findall(r'\(pid (\d+)\) into ', open(log).read()))

old, new = launched(first_log), launched(second_log)
with open(bundle + '/RunSet.plist', 'rb') as f:
    runset = plistlib.load(f)
infos = [bundle + '/Info.plist'] + sorted(glob.glob(bundle + '/runs/*/Info.plist'))
if runset.get('RequestedRuns') != runs or len(runset.get('Runs', [])) != runs:
    problems.append('RunSet.plist: %r runs requested, %d listed, want %d'
                    % (runset.get('RequestedRuns'), len(runset.get('Runs', [])), runs))
if len(infos) != runs:
    problems.append('%d run bundles, want %d: %s' % (len(infos), runs, infos))
for path in infos:
    text = open(path).read()
    pid = re.search(r'TargetPID = <\*I(\d+)>', text)
    if runset.get('Identifier', '?') not in text:
        problems.append('%s: not from set %s' % (path, runset.get('Identifier')))
    if env_name not in text:
        problems.append('%s: recorded without %s' % (path, env_name))
    if pid is None or pid.group(1) in old or pid.group(1) not in new:
        problems.append('%s: target pid %s is not from the --force recording'
                        % (path, pid.group(1) if pid else None))
for p in problems:
    print(p)
sys.exit(1 if problems else 0)
