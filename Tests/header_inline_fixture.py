# SPDX-License-Identifier: GPL-3.0-or-later
"""Synthetic trace helpers and the header-inline fixture, shared by
source-line-checks.py and packaged-inline-checks.py."""
import os
from pathlib import Path
import plistlib
import re
import struct
import subprocess

ROOT = Path(__file__).resolve().parents[1]

def record(kind, payload=b'', aux=0, time=1000000000):
    size = (24 + len(payload) + 7) & ~7
    return struct.pack('<HHIQII', kind, 0, size, time, 4242, aux) + payload + bytes(size-24-len(payload))

def frames(addresses, weight=0):
    return struct.pack('<IHH', len(addresses), 0, weight) + struct.pack('<'+'Q'*len(addresses), *addresses)

def trace(path, image, addresses, repeats=1, caller=None):
    path.mkdir()
    data = struct.pack('<8sIIIIQQIIII256s', b'GSPTRACE', 1, 312, 4242, 0,
                       1000000000, 0, 8, 1, 1000, 10000, str(image).encode())
    data += record(4, struct.pack('<QQQ', 0, 0x400000, 0x800000) + os.fsencode(image)+b'\0')
    for i, pc in enumerate(addresses, 1):
        data += record(6, frames([pc] + ([caller] if caller else [])), i)
        data += record(7, struct.pack('<QQIIQ', i*0x10000, 40 if i == 1 else 60, i, 0, 0))
    for n in range(repeats):
        for i, pc in enumerate(addresses):
            data += record(5, frames([pc] + ([caller] if caller else []), 3 if i == 0 else 7), 1, 1000000000+n*1000+i*1000000)
    data += record(18, time=1100000000)
    (path/'events-4242.bin').write_bytes(data)
    (path/'Info.plist').write_bytes(plistlib.dumps({'TargetPID':4242,'Instruments':['time-profiler','allocations']}))

# objdump -d rows of a function: the return address of its first direct call
# to target, which is the address of the next instruction.  x86 calls with
# call (callq in older objdump), aarch64 with bl.
CALL_MNEMONICS = {'call', 'callq', 'bl'}
def return_after_call(body, target):
    rows = [(re.match(r'\s*([0-9a-f]+):\s+(\S+)', row), row) for row in body]
    rows = [(int(m.group(1), 16), m.group(2), row) for m, row in rows if m]
    calls = [i for i, (_, mnemonic, row) in enumerate(rows)
             if mnemonic in CALL_MNEMONICS and row.rstrip().endswith('<%s>' % target)]
    assert calls and calls[0] + 1 < len(rows), ('no call to %s' % target, body)
    return rows[calls[0] + 1][0]


# The host tools gstrace's Linux lookup tries after the packaged one
# (GSPSymbolicator addr2linePathForExecutable), as shell globs.  CI masks
# exactly these (csd-review-host.sh); csd-ci-checks keeps the three in step.
HOST_ADDR2LINE_PATTERNS = ('/usr/bin/llvm-addr2line', '/usr/bin/llvm-addr2line-*',
                           '/usr/lib/llvm-*/bin/llvm-addr2line', '/usr/bin/addr2line')


def host_addr2line_candidates():
    """The existing or possible host candidates, in lookup-pattern order."""
    found = []
    for pattern in HOST_ADDR2LINE_PATTERNS:
        found += sorted(Path('/').glob(pattern[1:])) if '*' in pattern else [Path(pattern)]
    return found


def header_inline_trace(out, run):
    """Build the header-inline fixture (layout_flex inlined into layout_node,
    child_style from style.h inlined into it) with clang's DWARF 5 and a
    one-sample trace of its storage call; returns the trace path."""
    image = out / 'header-inline'
    run(['/usr/bin/clang', '-O2', '-gdwarf-5', '-no-pie', ROOT / 'Tests/fixtures/header-inline/layout.c',
         ROOT / 'Tests/fixtures/header-inline/storage.c', '-o', image])
    names = {row.split()[-1]: int(row.split()[0], 16) for row in run(['nm', '--defined-only', image]).splitlines()
             if len(row.split()) >= 3}
    body = run(['objdump', '-d', '--no-show-raw-insn', image]).split('<layout_node>:', 1)[1].split('\n\n', 1)[0].splitlines()
    path = out / 'header-inline.gstrace'
    trace(path, image, [names['style_storage']], caller=return_after_call(body, 'style_storage'))
    return path


def header_inline_rows(text):
    """Assert the inline chain a correct llvm-addr2line gives; return its rows."""
    rows = [row for row in text.splitlines() if '[inline]' in row]
    assert len(rows) == 2 and 'layout_flex [inline]' in rows[0] and 'layout.c:6' in rows[0], text
    assert 'child_style [inline]' in rows[1] and 'style.h:12' in rows[1], text
    return rows
