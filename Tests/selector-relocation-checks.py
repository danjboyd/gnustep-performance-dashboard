#!/usr/bin/env python3
"""Compiled method names come from the native relative relocations.

    selector-relocation-checks.py OUT

Reads two traces the suite recorded and the native files they recorded:
objcwork (a position-independent executable) and method-category.so (a
shared object, recorded through method-race's category mode).  For each,
independently of the framework, it reads the ELF file: its machine, its GNU
build ID, its __objc_selectors section and the RELA relocations on each
entry's name word.  It then requires:

- the trace has a SELECTOR_IMAGE for that file (same build ID, machine and
  selector section) and at least one SELECTOR_REF to it;
- every selector entry's name word carries exactly one relocation, of the
  machine's relative type: R_X86_64_RELATIVE (8) on x86_64,
  R_AARCH64_RELATIVE (1027) on aarch64, and no REL or RELR section exists.
  An empty entry (both words zero, no relocation on either: the linker's
  terminator or padding) is counted apart and must never be referenced;
- the bundle's selector-names.bin names every reference to that image (no
  reason codes).

On the aarch64 CI job this is the native proof of the R_AARCH64_RELATIVE
path.  Exit 0 prints one line per file; any failure exits 1 with the reason.
Little endian ELF64 only, test use only.
"""
import struct
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from selector_names import read_pool, records, REC_SELECTOR_IMAGE, REC_SELECTOR_REF

MACHINES = {62: ('x86_64', 8, 'R_X86_64_RELATIVE'), 183: ('aarch64', 1027, 'R_AARCH64_RELATIVE')}
SHT_RELA, SHT_NOTE, SHT_REL, SHT_RELR = 4, 7, 9, 19


def elf(path):
    data = Path(path).read_bytes()
    if data[:4] != b'\x7fELF' or data[4] != 2 or data[5] != 1:
        raise SystemExit('%s: not a little-endian ELF64 file' % path)
    e_type, machine = struct.unpack_from('<HH', data, 16)
    shoff, = struct.unpack_from('<Q', data, 40)
    shentsize, shnum, shstrndx = struct.unpack_from('<HHH', data, 58)
    sections = [struct.unpack_from('<IIQQQQIIQQ', data, shoff + i * shentsize) for i in range(shnum)]
    names_at = sections[shstrndx][4]

    def name(s):
        start = names_at + s[0]
        return data[start:data.index(b'\0', start)].decode()

    selectors, build_id, relas, other, words = None, None, [], [], b''
    for s in sections:
        sh_name, sh_type, flags, addr, offset, size, link, info, align, entsize = s
        if name(s) == '__objc_selectors':
            selectors = (addr, size)
            words = data[offset:offset + size]
        if sh_type == SHT_NOTE:
            at = offset
            while at + 12 <= offset + size:
                namesz, descsz, kind = struct.unpack_from('<III', data, at)
                owner = data[at + 12:at + 12 + namesz]
                desc_at = at + 12 + ((namesz + 3) & ~3)
                if kind == 3 and owner == b'GNU\0':
                    build_id = data[desc_at:desc_at + descsz]
                at = desc_at + ((descsz + 3) & ~3)
        if sh_type == SHT_RELA:
            relas += [struct.unpack_from('<QQq', data, offset + i * 24) for i in range(size // 24)]
        if sh_type in (SHT_REL, SHT_RELR):
            other.append(name(s))
    return dict(type=e_type, machine=machine, selectors=selectors, build_id=build_id, relas=relas, other=other,
                words=words)


def check(trace, path):
    info = elf(path)
    label = Path(path).name
    if info['machine'] not in MACHINES:
        raise SystemExit('%s: machine %d is neither x86_64 nor aarch64' % (label, info['machine']))
    arch, want, want_name = MACHINES[info['machine']]
    if info['selectors'] is None or info['build_id'] is None:
        raise SystemExit('%s: no __objc_selectors section or GNU build ID' % label)
    if info['other']:
        raise SystemExit('%s: REL/RELR sections present: %s' % (label, ', '.join(info['other'])))
    vaddr, size = info['selectors']
    entries = size // 16
    # Relocations on each entry's name word (its first 8 bytes).
    on_names, anywhere = {}, set()
    for r_offset, r_info, addend in info['relas']:
        if vaddr <= r_offset < vaddr + size:
            anywhere.add((r_offset - vaddr) // 16)
            if (r_offset - vaddr) % 16 == 0:
                on_names.setdefault(r_offset - vaddr, []).append(r_info & 0xffffffff)
    if info['type'] != 3:
        raise SystemExit('%s: ELF type %d, expected a position-independent file (ET_DYN)' % (label, info['type']))
    empty = {e * 16 for e in range(entries)
             if e not in anywhere and info['words'][e * 16:e * 16 + 16] == bytes(16)}
    named = entries - len(empty)
    kinds = sorted({k for ks in on_names.values() for k in ks})
    if (set(on_names) | empty != {e * 16 for e in range(entries)} or any(len(ks) != 1 for ks in on_names.values())
            or kinds != [want] or named == 0):
        raise SystemExit('%s: %d selector entries (%d empty), %d relocated name words, relocation types %r '
                         '(expected one %s on every non-empty entry)'
                         % (label, entries, len(empty), len(on_names), kinds, want_name))

    pool = read_pool(trace)
    key = (info['machine'], info['build_id'])
    if key not in pool:
        raise SystemExit('%s: the trace\'s selector-names.bin has no image with build ID %s'
                         % (label, info['build_id'].hex()))
    handles, refs = set(), []
    for stream in sorted(Path(trace).glob('events-*.bin')):
        local = set()
        for kind, aux, payload in records(stream):
            if kind == REC_SELECTOR_IMAGE:
                handle, = struct.unpack_from('<Q', payload, 8)
                sel_vaddr, sel_bytes = struct.unpack_from('<QQ', payload, 32)
                machine, id_len = struct.unpack_from('<HH', payload, 48)
                if (machine, payload[56:56 + id_len]) == key:
                    if (sel_vaddr, sel_bytes) != (vaddr, size):
                        raise SystemExit('%s: SELECTOR_IMAGE section %#x+%d, file %#x+%d'
                                         % (label, sel_vaddr, sel_bytes, vaddr, size))
                    local.add(handle)
            elif kind == REC_SELECTOR_REF:
                image, offset = struct.unpack_from('<QQ', payload, 16)
                refs.append((stream, image, offset))
        handles |= {(stream, h) for h in local}
    mine = [offset for stream, image, offset in refs if (stream, image) in handles]
    if any(o - vaddr in empty for o in mine):
        raise SystemExit('%s: a reference names an empty selector entry' % label)
    if not mine:
        raise SystemExit('%s: no SELECTOR_REF to this image in %s' % (label, Path(trace).name))
    table = pool[key]
    unnamed = [o for o in mine if not isinstance(table.get(o), str)]
    if unnamed:
        raise SystemExit('%s: %d of %d references not named from the pool (reasons %r)'
                         % (label, len(unnamed), len(mine), sorted({table.get(o) for o in unnamed}, key=str)))
    return '%s (%s): %d selector entries, %d %s on their name words, %d empty; ' \
        '%d references named from the pool, 0 unresolved' % (label, arch, entries, named, want_name, len(empty), len(mine))


def main():
    out = Path(sys.argv[1])
    lines = [check(out / 'objcwork.gstrace', out / 'objcwork'),
             check(out / 'method-race-category.gstrace', out / 'method-category.so')]
    for line in lines:
        print('selector relocations:', line)
    return 0


if __name__ == '__main__':
    sys.exit(main())
