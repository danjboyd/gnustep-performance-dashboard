#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""The packaged gstrace names header inlines through the packaged llvm-addr2line.

Usage: packaged-inline-checks.py [--require-host-hidden] USR
USR is an extracted package's usr directory (squashfs-root/usr), holding
runtime/bin/gstrace and runtime/bin/llvm-addr2line.

The packaged gstrace runs with no GSP_ADDR2LINE, so it chooses its tool by
its own lookup: the packaged tool, then the host candidates.  With
--require-host-hidden (CI masks every host candidate with a non-executable
file, docker run -v), each host candidate must be absent or not executable,
so the packaged tool is the only one the lookup can answer with, and the
check says so.  Without it, existing host tools are only reported.
"""
import argparse
import os
from pathlib import Path
import subprocess
import tempfile

from header_inline_fixture import header_inline_rows, header_inline_trace, host_addr2line_candidates

ROOT = Path(__file__).resolve().parents[1]


def run(command, **kwargs):
    return subprocess.run(list(map(str, command)), check=True, capture_output=True,
                          text=True, timeout=60, **kwargs).stdout


parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
parser.add_argument('--require-host-hidden', action='store_true')
parser.add_argument('usr', type=Path)
args = parser.parse_args()

bin_dir = args.usr.resolve() / 'runtime/bin'
gstrace, packaged = bin_dir / 'gstrace', bin_dir / 'llvm-addr2line'
assert (bin_dir / 'gstrace-bin').is_file() and os.access(gstrace, os.X_OK), 'no packaged gstrace in ' + str(bin_dir)
assert os.access(packaged, os.X_OK), 'packaged llvm-addr2line is not executable beside gstrace-bin: ' + str(packaged)

usable = [str(t) for t in host_addr2line_candidates() if os.access(t, os.X_OK)]
masked = [str(t) for t in host_addr2line_candidates() if t.exists() and not os.access(t, os.X_OK)]
if args.require_host_hidden:
    assert not usable, 'host addr2line candidates are still executable: ' + ', '.join(usable)

out = Path(tempfile.mkdtemp(prefix='run-', dir=ROOT / 'Tests/out' if (ROOT / 'Tests/out').is_dir() else None))
trace = header_inline_trace(out, run)
env = {k: v for k, v in os.environ.items() if k != 'GSP_ADDR2LINE'}
rows = header_inline_rows(run([gstrace, 'report', trace, 'calltree', '--lines'], env=env))
print('header inline naming through the packaged gstrace, own lookup:', flush=True)
for row in rows:
    print('  ' + row.strip(), flush=True)
if usable:
    print('host tools also executable (not hidden): ' + ', '.join(usable)
          + '; the answering tool is not proven to be the packaged one', flush=True)
else:
    print('answered by: %s (the only executable candidate; host candidates masked: %s)'
          % (packaged, ', '.join(masked) or 'none present'), flush=True)
