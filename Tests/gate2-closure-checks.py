#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""End-to-end checks for Tests/gate2-closure.py on a synthetic extracted tree.

The tree has AppRun and usr/ with two tiny dynamic ELFs (a runtime library
and a tool that needs it), so csd-review-state.py's payload_closure()
resolves it with nothing but libc from the host.  A synthetic
payload-closure.json stands in for CI's record.

  a  the same ELF set as CI     -> exit 0, match true, JSON beside the receipts
  b  one ELF extra on this host -> exit 1, its path in onlyHere
  c  one ELF only in CI's set   -> exit 1, its path in onlyInCI
  e  the libc symbol table and its metadata staged (package-stage.sh's
     layout) -> still exit 0 with the same ELF set: the table is text and
     needs no closure entry
  d  a tree without AppRun      -> exit 2

Exits 77 with the reason (Tests/run.sh counts a skip, never a pass) where
the policy's tools (cc, readelf, ldd) are missing.
"""
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / 'Tests/gate2-closure.py'
missing = [tool for tool in ('cc', 'readelf', 'ldd') if not shutil.which(tool)]
if sys.platform != 'linux' or missing:
    print('gate2-closure checks skipped: ' + ('not Linux' if sys.platform != 'linux' else 'missing ' + ', '.join(missing)))
    sys.exit(77)

failures = 0


def check(name, ok, detail=''):
    global failures
    print(('PASS ' if ok else 'FAIL ') + name + ('' if ok else ': ' + detail))
    failures += 0 if ok else 1


def build(tree):
    lib, bin_ = tree / 'usr/runtime/lib', tree / 'usr/runtime/bin'
    lib.mkdir(parents=True)
    bin_.mkdir(parents=True)
    (tree / 'AppRun').write_text('#!/bin/sh\nexit 0\n')
    (tree / 'AppRun').chmod(0o755)
    src = tree.parent / 'src'
    src.mkdir()
    # It calls into libc so that it has a NEEDED entry: the closure counts only
    # dynamic ELFs with dependencies, and --as-needed drops an unused libc.
    (src / 'tiny.c').write_text('#include <unistd.h>\nint pd_tiny(void) { return getpid() > 0 ? 7 : 0; }\n')
    (src / 'tool.c').write_text('int pd_tiny(void);\nint main(void) { return pd_tiny() == 7 ? 0 : 1; }\n')
    subprocess.run(['cc', '-shared', '-fPIC', '-Wl,-soname,libpdtiny.so.0', '-o', str(lib / 'libpdtiny.so.0'),
                    str(src / 'tiny.c')], check=True)
    subprocess.run(['cc', '-o', str(bin_ / 'pdtool'), str(src / 'tool.c'), str(lib / 'libpdtiny.so.0')], check=True)
    # A non-ELF payload file is ignored by the closure, as the real tree's resources are.
    (tree / 'usr/share').mkdir()
    (tree / 'usr/share/notes.txt').write_text('not an ELF\n')
    return ['usr/runtime/bin/pdtool', 'usr/runtime/lib/libpdtiny.so.0']


def receipts(directory, paths):
    directory.mkdir(parents=True, exist_ok=True)
    records = [dict(path=p, resolution='synthetic') for p in paths]
    (directory / 'payload-closure.json').write_text(json.dumps(
        dict(closure=dict(elfCount=len(records), records=records))) + '\n')


def run(artifact, tree, *extra):
    result = subprocess.run([sys.executable, str(SCRIPT), str(artifact), str(tree), *extra],
                            capture_output=True, text=True)
    return result.returncode, result.stdout + result.stderr


with tempfile.TemporaryDirectory(prefix='pd-gate2-closure-') as temp:
    temp = Path(temp)
    tree = temp / 'squashfs-root'
    paths = build(tree)

    # a: the same set
    art = temp / 'art-a'
    receipts(art, paths)
    rc, out = run(art, tree)
    written = art / 'gate2-closure.json'
    data = json.loads(written.read_text()) if written.is_file() else {}
    check('a matching ELF set: exit 0, match true, gate2-closure.json beside payload-closure.json',
          rc == 0 and data.get('match') is True and data.get('elfCount') == 2 and data.get('notFound') == 0
          and data.get('onlyHere') == [] and data.get('onlyInCI') == [], f'rc={rc} {out.strip()} {data}')

    # b: one ELF extra here
    extra = tree / 'usr/runtime/bin/pdextra'
    shutil.copy2(tree / 'usr/runtime/bin/pdtool', extra)
    art = temp / 'art-b'
    receipts(art, paths)
    rc, out = run(art, tree)
    data = json.loads((art / 'gate2-closure.json').read_text())
    check('b extra ELF on this host: exit 1, path in onlyHere',
          rc == 1 and data['match'] is False and data['onlyHere'] == ['usr/runtime/bin/pdextra']
          and data['onlyInCI'] == [], f'rc={rc} {out.strip()} {data}')
    extra.unlink()

    # c: one ELF only in CI's set
    art = temp / 'art-c'
    receipts(art, paths + ['usr/runtime/lib/libpdgone.so.0'])
    rc, out = run(art, tree, '--output', str(temp / 'c.json'))
    data = json.loads((temp / 'c.json').read_text())
    check('c ELF missing on this host: exit 1, path in onlyInCI (--output honoured)',
          rc == 1 and data['match'] is False and data['onlyInCI'] == ['usr/runtime/lib/libpdgone.so.0']
          and data['onlyHere'] == [] and not (art / 'gate2-closure.json').exists(), f'rc={rc} {out.strip()} {data}')

    # e: the packaged libc symbol table, as package-stage.sh stages it
    recipe = json.loads((ROOT / 'packaging/linux/libc-symbols.json').read_text())
    table = tree / 'usr/runtime/share/gsperformance/libc-symbols' / (recipe['buildId'] + '.tsv')
    table.parent.mkdir(parents=True)
    table.write_text('# build-id %s\n92620 48b start_thread\n' % recipe['buildId'])
    for name in ('metadata/libc-symbols-recipe.json', 'metadata/libc-symbols-build-receipt.json',
                 'metadata/licenses/libc-symbols/libc-symbols-NOTICE'):
        (tree / 'usr' / name).parent.mkdir(parents=True, exist_ok=True)
        (tree / 'usr' / name).write_text('{}\n')
    art = temp / 'art-e'
    receipts(art, paths)
    rc, out = run(art, tree)
    data = json.loads((art / 'gate2-closure.json').read_text()) if (art / 'gate2-closure.json').is_file() else {}
    check('e libc symbol table staged: exit 0, the same 2 ELFs, nothing only here',
          rc == 0 and data.get('match') is True and data.get('elfCount') == 2 and data.get('onlyHere') == [],
          f'rc={rc} {out.strip()} {data}')

    # d: not an extracted AppImage
    (tree / 'AppRun').unlink()
    art = temp / 'art-d'
    receipts(art, paths)
    rc, out = run(art, tree)
    check('d tree without AppRun: exit 2, nothing written',
          rc == 2 and 'not an extracted AppImage' in out and not (art / 'gate2-closure.json').exists(),
          f'rc={rc} {out.strip()}')

print(f'gate2-closure checks: {5 - failures} of 5 passed')
sys.exit(1 if failures else 0)
