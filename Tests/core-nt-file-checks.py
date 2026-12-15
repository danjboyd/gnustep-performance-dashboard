#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Architecture-independent NT_FILE decoding and bounded malformed inputs."""
import importlib.util
from pathlib import Path
import struct
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / '.github/scripts/core-nt-file.py'
spec = importlib.util.spec_from_file_location('core_nt_file', SCRIPT)
decoder = importlib.util.module_from_spec(spec)
spec.loader.exec_module(decoder)


def elf(bits, endian, names, *, kind=decoder.NT_FILE, count=None, terminated=True,
        extended=False):
    wide = bits == 64
    word = 'Q' if wide else 'I'
    desc = struct.pack(endian + word * 2, len(names) if count is None else count, 4096)
    for index in range(len(names)):
        desc += struct.pack(endian + word * 3, 0x1000 + index * 0x1000,
                            0x2000 + index * 0x1000, index)
    desc += b'\0'.join(name.encode() for name in names) + (b'\0' if terminated else b'')
    note = struct.pack(endian + 'III', 5, len(desc), kind) + b'CORE\0\0\0\0' + desc
    note += bytes(-len(note) % 4)
    ident = b'\x7fELF' + bytes([2 if wide else 1, 1 if endian == '<' else 2, 1]) + bytes(9)
    hformat = endian + ('16sHHIQQQIHHHHHH' if wide else '16sHHIIIIIHHHHHH')
    pformat = endian + ('IIQQQQQQ' if wide else 'IIIIIIII')
    sformat = endian + ('IIQQQQIIQQ' if wide else 'IIIIIIIIII')
    hsize, psize, ssize = map(struct.calcsize, (hformat, pformat, sformat))
    shoff = hsize + psize if extended else 0
    offset = hsize + psize + (ssize if extended else 0)
    header = struct.pack(hformat, ident, 4, 183 if wide else 40, 1, 0, hsize,
                         shoff, 0, hsize, psize, 0xFFFF if extended else 1,
                         ssize if extended else 0, 1 if extended else 0, 0)
    ph = struct.pack(pformat, 4, 0, offset, 0, 0, len(note), len(note), 4) if wide else \
         struct.pack(pformat, 4, offset, 0, 0, len(note), len(note), 0, 4)
    sh = struct.pack(sformat, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0) if extended else b''
    return header + ph + sh + note


with tempfile.TemporaryDirectory(prefix='pd-nt-file-check-') as temp:
    core = Path(temp) / 'core'
    names = ['/long path/target', '/usr/lib/library.so']
    for bits in (32, 64):
        for endian in ('<', '>'):
            for extended in (False, True):
                core.write_bytes(elf(bits, endian, names, extended=extended))
                assert decoder.mapped_names(core) == names, (bits, endian, extended)
                result = subprocess.run([sys.executable, str(SCRIPT), str(core)], capture_output=True, text=True)
                assert result.returncode == 0 and result.stdout == names[0] + '\n', result
    # A real absence is distinct from malformed/truncated/unsupported metadata.
    core.write_bytes(elf(64, '<', names, kind=1))
    result = subprocess.run([sys.executable, str(SCRIPT), str(core)], capture_output=True)
    assert result.returncode == 3, result
    malformed = [b'', b'\x7fELF' + bytes(12), elf(64, '<', names)[:-3],
                 elf(64, '<', names, count=decoder.MAX_MAPPINGS + 1),
                 elf(32, '<', names, terminated=False)]
    for data in malformed:
        core.write_bytes(data)
        result = subprocess.run([sys.executable, str(SCRIPT), str(core)], capture_output=True)
        assert result.returncode == 2 and not result.stdout, result
print('PASS core NT_FILE: ELF32/ELF64, little/big endian, extended counts, spaced paths; '
      'no-note distinct from malformed inputs')
