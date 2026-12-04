#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Build the packaged table of glibc's unexported functions from its recipe.

    build-libc-symbols.py --recipe packaging/linux/libc-symbols.json
        --work <dir> --output <dir> --receipt <file>
        [--deb <libc6-dbg .deb>] [--libc /lib/x86_64-linux-gnu/libc.so.6]

The .deb is --deb, else `apt-get download <name>=<version>` (apt checks the
signed archive chain), else the recipe's snapshot.debian.org fallback URL.
Whatever the source, its size and SHA-256 must be the recipe's: the recipe
is the binding.  Fails closed, before writing a table, when the .deb, the
debug file's build-id or the build-id of --libc (the image's own libc,
whose .dynsym is subtracted) differ from the recipe.

Writes <output>/<build-id>.tsv: '# key value' header lines, then one line
per unexported function, '<hex offset> <hex size> <name>[|alias...]',
sorted by offset.  A .symtab FUNC/IFUNC symbol is left out when its name is
exported by libc.so.6's .dynsym or its start is an exported function's
start (the dynamic symbol table names those already).  Aliases at one
offset are joined with '|', decorated names (__GI_, __wrap_, .localalias)
last, then shortest, then lexical.  Text, sorted, no timestamps: the same
inputs give the same bytes.  The receipt records every input identity and
the table's SHA-256, size and row count.  Needs readelf and dpkg-deb.
"""
import argparse
import collections
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import urllib.request

DECORATED = re.compile(r'^__GI_|^__wrap_|\.localalias$')


def fail(message):
    raise SystemExit('build-libc-symbols: ' + message)


def sha256(path):
    h = hashlib.sha256()
    with open(path, 'rb') as f:
        for chunk in iter(lambda: f.read(1 << 20), b''):
            h.update(chunk)
    return h.hexdigest()


def run(args, **kwargs):
    return subprocess.run(args, check=True, text=True, capture_output=True, **kwargs).stdout


def build_id(path):
    match = re.search(r'Build ID: ([0-9a-f]+)', run(['readelf', '-n', str(path)]))
    return match[1] if match else None


def functions(path, table):
    """(offset, size, name) of every defined FUNC/IFUNC in .symtab or .dynsym."""
    flag, section = ('--syms', '.symtab') if table == 'symtab' else ('--dyn-syms', '.dynsym')
    current, result = None, []
    for line in run(['readelf', '-W', flag, str(path)]).splitlines():
        header = re.match(r"Symbol table '(\.\w+)'", line)
        if header:
            current = header[1]
            continue
        fields = line.split()
        if (current != section or len(fields) < 8 or not fields[0].endswith(':')
                or fields[3] not in ('FUNC', 'IFUNC') or fields[6] == 'UND'):
            continue
        size = int(fields[2], 16) if fields[2].startswith('0x') else int(fields[2])
        result.append((int(fields[1], 16), size, fields[7].split('@')[0]))
    return result


def obtain(recipe, work, given):
    package = recipe['package']
    if given:
        return Path(given), 'file'
    target = work / package['file']
    try:
        subprocess.run(['apt-get', 'download', f"{package['name']}={package['version']}"],
                       cwd=work, check=True, capture_output=True, text=True)
        if target.is_file():
            return target, 'apt-get download'
    except (OSError, subprocess.CalledProcessError):
        pass
    with urllib.request.urlopen(package['fallbackURL'], timeout=120) as response, open(target, 'wb') as out:
        shutil.copyfileobj(response, out)
    return target, package['fallbackURL']


def table_lines(debug, libc):
    exported = functions(libc, 'dynsym')
    names = {name for _, _, name in exported}
    starts = {offset for offset, _, _ in exported}
    groups = collections.defaultdict(set)
    for offset, size, name in functions(debug, 'symtab'):
        if name and name not in names and offset not in starts:
            groups[(offset, size)].add(name)
    order = lambda n: (bool(DECORATED.search(n)), len(n), n)
    return ['%x %x %s' % (offset, size, '|'.join(sorted(group, key=order)))
            for (offset, size), group in sorted(groups.items())]


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--recipe', required=True, type=Path)
    parser.add_argument('--work', required=True, type=Path)
    parser.add_argument('--output', required=True, type=Path)
    parser.add_argument('--receipt', required=True, type=Path)
    parser.add_argument('--deb')
    parser.add_argument('--libc', default='/lib/x86_64-linux-gnu/libc.so.6', type=Path)
    args = parser.parse_args()
    for tool in ('readelf', 'dpkg-deb'):
        if not shutil.which(tool):
            fail('needs ' + tool)
    recipe = json.loads(args.recipe.read_text())
    if recipe.get('kind') != 'pd-libc-symbols-recipe' or recipe.get('schemaVersion') != 1:
        fail('not a pd-libc-symbols-recipe (schema 1)')
    want = recipe['buildId']
    package = recipe['package']

    libc_id = build_id(args.libc)
    if libc_id != want:
        fail(f'{args.libc} has build-id {libc_id}, the recipe is for {want}')

    args.work.mkdir(parents=True, exist_ok=True)
    deb, origin = obtain(recipe, args.work, args.deb)
    if deb.stat().st_size != package['size'] or sha256(deb) != package['sha256']:
        fail(f'{deb} is not the recipe\'s {package["file"]} (size {deb.stat().st_size}, sha256 {sha256(deb)})')

    tree = args.work / 'deb'
    shutil.rmtree(tree, ignore_errors=True)
    subprocess.run(['dpkg-deb', '-x', str(deb), str(tree)], check=True)
    debug = tree / 'usr/lib/debug/.build-id' / want[:2] / (want[2:] + '.debug')
    if not debug.is_file():
        fail(f'{package["file"]} has no debug file for build-id {want}')
    if build_id(debug) != want:
        fail(f'{debug} does not carry build-id {want}')

    lines = table_lines(debug, args.libc)
    if not lines:
        fail('no unexported functions found')
    header = [
        ('build-id', want), ('soname', recipe['soname']), ('arch', recipe['arch']),
        ('package', f"{package['name']} {package['version']}"), ('deb-sha256', package['sha256']),
        ('glibc-source', recipe['source']['version']),
        ('generated-by', 'build-libc-symbols.py ' + sha256(args.recipe)),
    ]
    text = ''.join(f'# {k} {v}\n' for k, v in header) + '\n'.join(lines) + '\n'
    args.output.mkdir(parents=True, exist_ok=True)
    table = args.output / (want + '.tsv')
    table.write_text(text)

    receipt = {
        'schemaVersion': 1,
        'kind': 'pd-libc-symbols-build-receipt',
        'recipe': {'path': str(args.recipe), 'sha256': sha256(args.recipe)},
        'script': {'path': 'packaging/linux/build-libc-symbols.py', 'sha256': sha256(Path(__file__))},
        'deb': {'file': package['file'], 'origin': origin, 'size': deb.stat().st_size, 'sha256': sha256(deb)},
        'debugFile': {'path': str(debug.relative_to(tree)), 'buildId': want, 'sha256': sha256(debug)},
        'libc': {'path': str(args.libc), 'buildId': libc_id, 'sha256': sha256(args.libc)},
        'table': {'path': 'usr/runtime/share/gsperformance/libc-symbols/' + table.name,
                  'sha256': sha256(table), 'size': table.stat().st_size,
                  'rows': len(lines), 'names': sum(l.split(' ', 2)[2].count('|') + 1 for l in lines)},
    }
    args.receipt.write_text(json.dumps(receipt, indent=2) + '\n')
    print('build-libc-symbols: %s (%d rows, %d B, sha256 %s)' % (table, len(lines), receipt['table']['size'],
                                                                 receipt['table']['sha256']))
    return 0


if __name__ == '__main__':
    sys.exit(main())
