#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""packaging/linux/build-libc-symbols.py on a synthetic libc and libc6-dbg .deb.

A tiny shared library stands in for libc.so.6: an exported function, a
local alias at its start (as glibc's __GI_ names are), two local functions
at one offset (an alias group with a decorated name) and a zero-size local
symbol.  objcopy --only-keep-debug gives its .debug file, which dpkg-deb
packs at usr/lib/debug/.build-id/xx/yyyy.debug.

  table      only the unexported functions, aliases ordered decorations
             last, the zero-size symbol kept, header from the recipe
  repeat     the same inputs give the same bytes; the receipt's table
             SHA-256 is the staged file's
  wrong deb  a .deb whose SHA-256 is not the recipe's is refused
  wrong libc a --libc with another build-id is refused before any table

Exits 77 with the reason where cc, objcopy, readelf or dpkg-deb is missing.
"""
import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
TOOL = ROOT / 'packaging/linux/build-libc-symbols.py'
missing = [t for t in ('cc', 'objcopy', 'readelf', 'dpkg-deb') if not shutil.which(t)]
if sys.platform != 'linux' or missing:
    print('libc-symbols build checks skipped: ' + ('not Linux' if sys.platform != 'linux' else 'missing ' + ', '.join(missing)))
    sys.exit(77)

SOURCE = r'''
__attribute__((noinline, used)) static int hidden_work(int x) { return x * 3 + 1; }
__attribute__((noinline, used)) static int other_work(int x) { return x ^ 0x55; }
int pub(int x) { return hidden_work(x) + other_work(x); }
__asm__(".local __GI_pub\n.set __GI_pub, pub\n.type __GI_pub, @function");
__asm__(".local grp_work\n.set grp_work, other_work\n.type grp_work, @function");
__asm__(".local __GI_grp\n.set __GI_grp, other_work\n.type __GI_grp, @function");
__asm__(".text\n.local zero_marker\n.type zero_marker, @function\nzero_marker:\n.size zero_marker, 0\nnop");
'''
failures = 0


def check(name, ok, detail=''):
    global failures
    print(('PASS ' if ok else 'FAIL ') + name + ('' if ok else ': ' + detail))
    failures += 0 if ok else 1


def sha(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def build_id(path):
    return re.search(r'Build ID: ([0-9a-f]+)', subprocess.check_output(['readelf', '-n', str(path)], text=True))[1]


with tempfile.TemporaryDirectory(prefix='pd-libc-symbols-') as temp:
    temp = Path(temp)
    (temp / 'fake.c').write_text(SOURCE)
    lib = temp / 'libfake.so.6'
    subprocess.run(['cc', '-O2', '-shared', '-fPIC', '-Wl,--build-id=sha1', '-Wl,-soname,libfake.so.6',
                    '-o', str(lib), str(temp / 'fake.c')], check=True)
    bid = build_id(lib)
    pkg = temp / 'pkg'
    debug_dir = pkg / 'usr/lib/debug/.build-id' / bid[:2]
    debug_dir.mkdir(parents=True)
    subprocess.run(['objcopy', '--only-keep-debug', str(lib), str(debug_dir / (bid[2:] + '.debug'))], check=True)
    (pkg / 'DEBIAN').mkdir()
    (pkg / 'DEBIAN/control').write_text('Package: libfake-dbg\nVersion: 1.0-1\nArchitecture: amd64\n'
                                        'Maintainer: test <test@invalid>\nDescription: synthetic\n')
    deb = temp / 'libfake-dbg_1.0-1_amd64.deb'
    subprocess.run(['dpkg-deb', '--root-owner-group', '-Zxz', '-b', str(pkg), str(deb)], check=True, capture_output=True)
    recipe = dict(schemaVersion=1, kind='pd-libc-symbols-recipe', arch='x86_64', soname='libfake.so.6',
                  buildId=bid, libc6Version='1.0-1',
                  package=dict(name='libfake-dbg', version='1.0-1', debianArch='amd64', file=deb.name,
                               sha256=sha(deb), size=deb.stat().st_size, fallbackURL='https://invalid/none'),
                  source=dict(name='fake', version='1.0-1', license='LGPL-2.1-or-later', referenceOnly=False))
    recipe_path = temp / 'recipe.json'
    recipe_path.write_text(json.dumps(recipe))

    def tool(name, deb_path=deb, libc=lib):
        out, receipt = temp / ('out-' + name), temp / ('receipt-' + name + '.json')
        r = subprocess.run([sys.executable, str(TOOL), '--recipe', str(recipe_path), '--work', str(temp / ('w-' + name)),
                            '--output', str(out), '--receipt', str(receipt), '--deb', str(deb_path), '--libc', str(libc)],
                           capture_output=True, text=True)
        return r, out / (bid + '.tsv'), receipt

    r, table, receipt = tool('a')
    text = table.read_text() if table.is_file() else ''
    rows = {l.split(' ', 2)[2] for l in text.splitlines() if l and not l.startswith('#')}
    names = {n for row in rows for n in row.split('|')}
    header = dict(l[2:].split(' ', 1) for l in text.splitlines() if l.startswith('# '))
    check('table: hidden_work, the alias group and the zero-size symbol; nothing exported or at an export start',
          r.returncode == 0 and 'hidden_work' in names and 'zero_marker' in names
          and 'grp_work|other_work|__GI_grp' in rows and not names & {'pub', '__GI_pub'},
          f'rc={r.returncode} {r.stderr.strip()} rows={sorted(rows)}')
    check('table header carries the recipe identity', header.get('build-id') == bid
          and header.get('package') == 'libfake-dbg 1.0-1' and header.get('deb-sha256') == sha(deb)
          and header.get('generated-by', '').endswith(sha(recipe_path)), str(header))
    zero = [l for l in text.splitlines() if l.endswith(' zero_marker')]
    check('zero-size symbol recorded with size 0', len(zero) == 1 and zero[0].split()[1] == '0', str(zero))

    r2, table2, receipt2 = tool('b')
    data = json.loads(receipt2.read_text()) if receipt2.is_file() else {}
    check('repeat: same bytes, and the receipt names the staged table by SHA-256',
          r2.returncode == 0 and table2.read_bytes() == table.read_bytes()
          and data.get('table', {}).get('sha256') == sha(table2) and data['table']['rows'] == len(rows),
          f'rc={r2.returncode} {data.get("table")}')

    bad = temp / 'bad.deb'
    bad.write_bytes(deb.read_bytes() + b'\0')
    r3, table3, _ = tool('c', deb_path=bad)
    check('a .deb that is not the recipe\'s is refused', r3.returncode != 0 and 'is not the recipe' in r3.stderr
          and not table3.exists(), f'rc={r3.returncode} {r3.stderr.strip()}')

    r4, table4, _ = tool('d', libc=Path('/bin/true'))
    check('a --libc with another build-id is refused before any table', r4.returncode != 0
          and 'the recipe is for' in r4.stderr and not table4.exists(), f'rc={r4.returncode} {r4.stderr.strip()}')

print(f'libc-symbols build checks: {6 - failures} of 6 passed')
sys.exit(1 if failures else 0)
