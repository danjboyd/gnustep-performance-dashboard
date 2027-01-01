#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""The libc symbol table e2e's proof that an unresolved libc frame is one no
symbol can name (Tests/libc-symbols-e2e.py, classify and plt_sections), on
synthetic sections, FDEs and FUNC ranges: no libc, trace or readelf needed.

1. An address in .plt with no FDE and no FUNC range passes, and says so.
2. An address in .text with no FDE still fails.
3. An address in .plt that a FUNC range covers fails.
4. An FDE that overlaps no FUNC range passes as before (x86_64 .plt, whose
   FDE the linker writes).
5. The real failure, from aarch64 CI on Debian's arm64 libc6
   2.41-12+deb13u6 (build de434b6abb901313cb1b989f26ef77a4e48eb2a6):
   libc.so.6+0x21958, a leaf sample inside malloc@plt, which has no FDE,
   passes with the "in .plt" detail, read from that libc's section table.
6. Only executable PLT sections count: a .plt without the X flag, or another
   executable section, does not.
"""
import importlib.util
from pathlib import Path
import sys

spec = importlib.util.spec_from_file_location('libc_symbols_e2e', Path(__file__).with_name('libc-symbols-e2e.py'))
e2e = importlib.util.module_from_spec(spec)
spec.loader.exec_module(e2e)

failures = 0


def check(name, ok, detail=''):
    global failures
    print(('PASS ' if ok else 'FAIL ') + name + ('' if ok else ': ' + detail))
    failures += 0 if ok else 1


PLT = [(0x1000, 0x1100, '.plt')]
TEXT_FUNC = [(0x1200, 0x1300)]
label = lambda offset: ('', 'libc.so.6', offset)

ok, detail = e2e.classify({label(0x1048)}, TEXT_FUNC, {}, {}, PLT)
check('.plt address, no FDE, no FUNC range: provably unnameable', ok and 'in .plt 0x1000..0x1100' in detail, detail)

ok, detail = e2e.classify({label(0x1240)}, [], {}, {}, PLT)
check('.text address, no FDE: not provably unnameable', not ok and 'NOT provably unnameable' in detail, detail)

ok, detail = e2e.classify({label(0x1048)}, [(0x1040, 0x1050)], {}, {}, PLT)
check('.plt address inside a FUNC range: not provably unnameable',
      not ok and 'inside a FUNC range, NOT provably unnameable' in detail, detail)

ok, detail = e2e.classify({label(0x28000)}, [(0x29b40, 0x29bdc)], {}, {0x28000: 0x283d0}, [])
check('FDE outside every FUNC range: provably unnameable, as before',
      ok and detail == 'libc.so.6+0x28000: FDE 0x28000..0x283d0, outside every FUNC range', detail)

ok, detail = e2e.classify({label(0x28000)}, [(0x28100, 0x28200)], {}, {0x28000: 0x283d0}, [])
check('FDE overlapping a FUNC range: not provably unnameable, as before', not ok, detail)

# readelf -SW of the arm64 libc.so.6 (build de434b6a...), sections 0-16.
ARM64_SECTIONS = '''\
There are 61 section headers, starting at offset 0x1a2248:

Section Headers:
  [Nr] Name              Type            Address          Off    Size   ES Flg Lk Inf Al
  [ 0]                   NULL            0000000000000000 000000 000000 00      0   0  0
  [ 1] .note.gnu.property NOTE            0000000000000318 000318 000020 00   A  0   0  8
  [ 2] .note.gnu.build-id NOTE            0000000000000338 000338 000024 00   A  0   0  4
  [ 3] .gnu.hash         GNU_HASH        0000000000000360 000360 004780 00   A  4   0  8
  [ 4] .dynsym           DYNSYM          0000000000004ae0 004ae0 012060 18   A  5   3  8
  [ 5] .dynstr           STRTAB          0000000000016b40 016b40 0086ee 00   A  0   0  1
  [ 6] .gnu.version      VERSYM          000000000001f22e 01f22e 001808 02   A  4   0  2
  [ 7] .gnu.version_d    VERDEF          0000000000020a38 020a38 000324 00   A  5  23  8
  [ 8] .gnu.version_r    VERNEED         0000000000020d60 020d60 000040 00   A  5   1  8
  [ 9] .rela.dyn         RELA            0000000000020da0 020da0 000798 18   A  4   0  8
  [10] .rela.plt         RELA            0000000000021538 021538 0001e0 18  AI  4  25  8
  [11] .relr.dyn         RELR            0000000000021718 021718 000110 08   A  0   0  8
  [12] .plt              PROGBITS        0000000000021830 021830 000160 00  AX  0   0 16
  [13] .text             PROGBITS        00000000000219c0 0219c0 125dd4 00  AX  0   0 64
  [14] .rodata           PROGBITS        00000000001477a0 1477a0 021da6 00   A  0   0 16
  [15] .eh_frame_hdr     PROGBITS        0000000000169548 169548 006d3c 00   A  0   0  4
  [16] .eh_frame         PROGBITS        0000000000170288 170288 02b38c 00   A  0   0  8
'''
arm64_plts = e2e.plt_sections(ARM64_SECTIONS)
check('arm64 libc section table: .plt is its one PLT section', arm64_plts == [(0x21830, 0x21990, '.plt')],
      repr(arm64_plts))
# That libc's first FDEs start in .text, none covers .plt; the FUNC symbols
# nearest after .plt are perror_internal and _init_first.
ok, detail = e2e.classify({label(0x21958)}, [(0x21aec, 0x21aec + 188), (0x21f20, 0x21f20 + 132)], {},
                          {0x220c0: 0x22188, 0x22188: 0x221c0}, arm64_plts)
check('aarch64 CI failure: libc.so.6+0x21958 (malloc@plt, no FDE) is provably unnameable',
      ok and detail.startswith('libc.so.6+0x21958: FDE not found, in .plt 0x21830..0x21990'), detail)

flags = '''\
  [12] .plt              PROGBITS        0000000000021830 021830 000160 00   A  0   0 16
  [13] .plt.sec          PROGBITS        0000000000030000 030000 000100 10  AX  0   0 16
  [14] .text             PROGBITS        00000000000319c0 0319c0 000100 00  AX  0   0 64
  [15] .plt.got          PROGBITS        0000000000040000 040000 000010 08  AX  0   0  8
'''
found = e2e.plt_sections(flags)
check('only executable PLT sections count', found == [(0x30000, 0x30100, '.plt.sec'), (0x40000, 0x40010, '.plt.got')],
      repr(found))

print('libc-symbols e2e proof checks: %s' % ('all passed' if not failures else '%d failed' % failures))
sys.exit(1 if failures else 0)
