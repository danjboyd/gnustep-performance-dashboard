#!/usr/bin/env python3
"""The CSD builder's Debian packages come from one snapshot.debian.org serial.

packaging/release-inputs.json "debianSnapshot" holds the serial and what the
serial was resolved to (the libc6 and libc6-dbg the libc symbol table is built
from). Debian updates reach the signed product only when that serial is bumped
on purpose, in the same reviewed commit as the libc table rebuild
(docs/release.md, "Bumping the snapshot serial").

  serial         print the pinned serial
  sources        print the deb822 sources for the serial (debian, -updates, -security)
  stanza         print the Dockerfile RUN line that installs those sources
  check          offline: the serial is well formed and resolves to the libc
                 recipe's packages (a serial bump without a table rebuild fails)
  check-resolved the built image: its sources are the serial's, apt serves the
                 recipe's libc6-dbg, and its libc6 is the recipe's
"""
import argparse
import base64
import json
import re
import sys
from pathlib import Path

INPUTS = 'packaging/release-inputs.json'
RECIPE = 'packaging/linux/libc-symbols.json'
SERIAL = re.compile(r'[0-9]{8}T[0-9]{6}Z')
SOURCES = '/etc/apt/sources.list.d/debian.sources'
KEYRING = '/usr/share/keyrings/debian-archive-keyring.pgp'


class SnapshotError(Exception):
    pass


def require(condition, message):
    if not condition:
        raise SnapshotError(message)


def load(path):
    return json.loads(Path(path).read_text())


def pin(root):
    snapshot = load(Path(root) / INPUTS).get('debianSnapshot')
    require(isinstance(snapshot, dict), INPUTS + ' has no debianSnapshot')
    serial = snapshot.get('serial', '')
    require(SERIAL.fullmatch(serial) is not None, 'debianSnapshot serial malformed: %r' % serial)
    return snapshot


def sources(serial):
    """deb822 sources; plain http because the base image has no CA bundle
    before its first install, and apt checks the Release signatures."""
    stanza = ('Types: deb\nURIs: http://snapshot.debian.org/archive/%s/%s/\nSuites: %s\n'
              'Components: main\nSigned-By: ' + KEYRING + '\nCheck-Valid-Until: no\n')
    return '\n'.join([stanza % ('debian', serial, 'trixie trixie-updates'),
                      stanza % ('debian-security', serial, 'trixie-security')])


def dockerfile_stanza(serial):
    """One RUN line, so a generated Dockerfile needs no build-context file."""
    text = base64.b64encode(sources(serial).encode()).decode()
    conf = base64.b64encode(b'Acquire::Retries "5";\n').decode()
    return ('RUN rm -f /etc/apt/sources.list && echo %s | base64 -d > %s'
            ' && echo %s | base64 -d > /etc/apt/apt.conf.d/80pd-snapshot-retries' % (text, SOURCES, conf))


def check(root):
    """Offline: the pinned serial's resolution is the libc recipe's."""
    snapshot = pin(root)
    recipe = load(Path(root) / RECIPE)
    resolved = snapshot.get('resolved')
    require(isinstance(resolved, dict), 'debianSnapshot.resolved missing')
    require(resolved.get('serial') == snapshot['serial'],
            'debianSnapshot serial %s was not resolved (resolved at %s): rebuild the libc table'
            % (snapshot['serial'], resolved.get('serial')))
    require(resolved.get('libc6') == recipe['libc6Version'],
            'snapshot serves libc6 %s, the libc recipe is for %s' % (resolved.get('libc6'), recipe['libc6Version']))
    dbg = resolved.get('libc6-dbg') or {}
    package = recipe['package']
    for field in ('version', 'sha256', 'size'):
        require(dbg.get(field) == package[field],
                'snapshot libc6-dbg %s %r differs from the libc recipe %r' % (field, dbg.get(field), package[field]))
    return snapshot['serial']


def apt_stanzas(text):
    """Parse `apt-cache show` / Packages text into stanzas of fields."""
    result = []
    for block in re.split(r'\n\s*\n', text.strip()):
        fields = {}
        for line in block.splitlines():
            if line[:1] not in (' ', '\t') and ':' in line:
                key, value = line.split(':', 1)
                fields[key] = value.strip()
        if fields:
            result.append(fields)
    return result


def check_resolved(root, sources_text, apt_show, inventory):
    """The built image: snapshot sources only, and the recipe's libc packages."""
    serial = check(root)
    recipe = load(Path(root) / RECIPE)
    uris = re.findall(r'^URIs:\s*(\S+)', sources_text, re.M)
    require(uris, 'image apt sources list no URIs')
    for uri in uris:
        require(re.fullmatch(r'http://snapshot\.debian\.org/archive/debian(-security)?/%s/' % serial, uri),
                'image apt source is not the pinned snapshot: ' + uri)
    package = recipe['package']
    served = [s for s in apt_stanzas(apt_show) if s.get('Package') == 'libc6-dbg']
    require(served, 'apt serves no libc6-dbg')
    match = [s for s in served if s.get('Version') == package['version']]
    require(match, 'snapshot %s serves libc6-dbg %s, the libc recipe is for %s'
            % (serial, ', '.join(s.get('Version', '?') for s in served), package['version']))
    require(match[0].get('SHA256') == package['sha256'] and match[0].get('Size') == str(package['size']),
            'snapshot libc6-dbg %s bytes differ from the libc recipe' % package['version'])
    versions = dict(line.split('\t', 1) for line in inventory.splitlines() if '\t' in line)
    require(versions.get('libc6:amd64') == recipe['libc6Version'],
            'image libc6 %s, the libc recipe is for %s' % (versions.get('libc6:amd64'), recipe['libc6Version']))
    return serial


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('command', choices=('serial', 'sources', 'stanza', 'check', 'check-resolved'))
    parser.add_argument('--root', default=str(Path(__file__).resolve().parents[2]))
    parser.add_argument('--sources')
    parser.add_argument('--apt-show')
    parser.add_argument('--inventory')
    args = parser.parse_args(argv)
    try:
        if args.command == 'check-resolved':
            require(args.sources and args.apt_show and args.inventory,
                    'check-resolved needs --sources, --apt-show and --inventory')
            serial = check_resolved(args.root, Path(args.sources).read_text(),
                                    Path(args.apt_show).read_text(), Path(args.inventory).read_text())
            print('debian snapshot %s: image sources, libc6 and libc6-dbg match the libc recipe' % serial)
            return 0
        if args.command == 'check':
            print('debian snapshot %s resolves to the libc recipe' % check(args.root))
            return 0
        serial = pin(args.root)['serial']
        print({'serial': serial, 'sources': sources(serial).rstrip('\n'), 'stanza': dockerfile_stanza(serial)}[args.command])
        return 0
    except SnapshotError as error:
        print('debian-snapshot: ' + str(error), file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
