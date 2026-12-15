#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Read NT_FILE names without depending on readelf's compiled ELF class.

Print the first absolute mapped filename, preserving spaces (the collector's
existing first-mapping assumption). Exit 3 means no NT_FILE note; exit 2 means
invalid/unsupported metadata. Read only bounded headers/notes, never PT_LOAD
memory from what may be a very large sparse core. Stdlib only.
"""
import os
from pathlib import Path
import struct
import sys

MAX_NOTE_BYTES = 16 * 1024 * 1024
MAX_MAPPINGS = 100000
MAX_HEADERS = 65536
NT_FILE = 0x46494C45


class NoNTFile(ValueError):
    pass


def mapped_names(path):
    with Path(path).open('rb') as stream:
        size = os.fstat(stream.fileno()).st_size

        def read(offset, length):
            if offset < 0 or length < 0 or offset > size or length > size - offset:
                raise ValueError('ELF metadata extends beyond core')
            stream.seek(offset)
            data = stream.read(length)
            if len(data) != length:
                raise ValueError('short ELF metadata read')
            return data

        ident = read(0, 16)
        if ident[:4] != b'\x7fELF' or ident[4] not in (1, 2) or ident[5] not in (1, 2) or ident[6] != 1:
            raise ValueError('unsupported ELF identification')
        wide = ident[4] == 2
        endian = '<' if ident[5] == 1 else '>'
        header_format = endian + ('16sHHIQQQIHHHHHH' if wide else '16sHHIIIIIHHHHHH')
        header = struct.unpack(header_format, read(0, struct.calcsize(header_format)))
        if header[1] != 4 or header[3] != 1:
            raise ValueError('not an ELF core')
        phoff, shoff, phsize, phcount, shsize = header[5], header[6], header[9], header[10], header[11]
        phformat = endian + ('IIQQQQQQ' if wide else 'IIIIIIII')
        required = struct.calcsize(phformat)
        if phsize < required or phsize > 4096:
            raise ValueError('unsupported program header size')
        if phcount == 0xFFFF:  # PN_XNUM: sh_info of section header zero
            section_format = endian + ('IIQQQQIIQQ' if wide else 'IIIIIIIIII')
            if not shoff or shsize < struct.calcsize(section_format):
                raise ValueError('missing extended program header count')
            phcount = struct.unpack(section_format, read(shoff, struct.calcsize(section_format)))[7]
        if phcount > MAX_HEADERS or phoff > size or phcount * phsize > size - phoff:
            raise ValueError('invalid program header table')
        width = 8 if wide else 4
        note_bytes = 0
        for index in range(phcount):
            ph = struct.unpack(phformat, read(phoff + index * phsize, required))
            if ph[0] != 4:  # PT_NOTE
                continue
            offset, length = (ph[2], ph[5]) if wide else (ph[1], ph[4])
            note_bytes += length
            if note_bytes > MAX_NOTE_BYTES:
                raise ValueError('PT_NOTE metadata exceeds limit')
            notes = read(offset, length)
            at = 0
            while at < len(notes):
                if len(notes) - at < 12:
                    if any(notes[at:]):
                        raise ValueError('truncated ELF note header')
                    break
                namesz, descsz, kind = struct.unpack_from(endian + 'III', notes, at)
                name_at = at + 12
                desc_at = (name_at + namesz + 3) & ~3
                end = desc_at + descsz
                if name_at + namesz > len(notes) or end > len(notes):
                    raise ValueError('truncated ELF note')
                at = (end + 3) & ~3
                if kind != NT_FILE or notes[name_at:name_at + namesz].rstrip(b'\0') != b'CORE':
                    continue
                desc = notes[desc_at:end]
                if len(desc) < 2 * width:
                    raise ValueError('truncated NT_FILE header')
                count, page_size = struct.unpack_from(endian + ('QQ' if wide else 'II'), desc)
                names_at = (2 + 3 * count) * width
                if count > MAX_MAPPINGS or not page_size or names_at > len(desc):
                    raise ValueError('invalid NT_FILE mapping table')
                mapping_format = endian + ('QQQ' if wide else 'III')
                for mapping in range(count):
                    start, stop, file_offset = struct.unpack_from(mapping_format, desc, (2 + 3 * mapping) * width)
                    if stop <= start:
                        raise ValueError('invalid NT_FILE mapping range')
                names = desc[names_at:].split(b'\0', count)
                if len(names) != count + 1:
                    raise ValueError('unterminated NT_FILE names')
                return [os.fsdecode(name) for name in names[:count]]
    raise NoNTFile('core carries no NT_FILE note')


def main():
    if len(sys.argv) != 2:
        print('usage: core-nt-file.py CORE', file=sys.stderr)
        return 2
    try:
        names = mapped_names(sys.argv[1])
        first = next((name for name in names if name.startswith('/')), None)
        if first is None:
            raise ValueError('NT_FILE has no absolute mapping names')
        print(first)
        return 0
    except NoNTFile as error:
        print(error, file=sys.stderr)
        return 3
    except (OSError, ValueError, struct.error) as error:
        print('NT_FILE decode failed:', error, file=sys.stderr)
        return 2


if __name__ == '__main__':
    sys.exit(main())
