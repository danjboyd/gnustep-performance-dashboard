#!/usr/bin/env python3
"""Check the vendored updater against the gnustep-packager release it names.

VENDORED.md records the packager release and its commit. This check reads
the release from gnustep-packager itself and requires:

- every packager release after the recorded one that changes updater/objc
  is listed in VENDORED.md's "Reviewed and deferred" section, with the date,
  the reason and exactly the files it changes on strict refs; freshness fails when the
  packager publishes a release that changes the updater and nobody has
  reviewed it, not only when this copy drifts, and names the first such
  release. A newer release that leaves updater/objc alone passes, with a
  note;
- the release tag resolves to the recorded release commit;
- the vendored file set equals the release's updater/objc file set;
- with the documented local Makefile changes removed, the vendored copy
  equals the release's updater/objc, file for file.

Pinned tag/revision, inventory and normalized source integrity stay fatal in
required CI on every ref. New-release freshness is a warning only for an
unambiguous push to refs/heads/work/*. Main, feature/*, release/*, tags, all
PRs (including integration targets), local/manual runs and unknown contexts
remain strict. Warnings never count as review or deferral.

Usage: vendored-updater-release-checks.py [--packager GIT_DIR_OR_URL]
       [--receipt PATH] [--require-fresh]
The default clones the public repository into a temporary directory. When
it cannot be reached (offline), the check skips with a message and exit 0;
set PD_REQUIRE_PACKAGER=1 to make that a failure (push CI does).
"""
import argparse
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
VENDOR = ROOT/'third_party/gnustep-packager-updater'
DEFAULT_PACKAGER = 'https://github.com/danjboyd/gnustep-packager.git'
MAKEFILES = ('GPUpdaterCore/Makefile', 'GPUpdaterUI/Makefile', 'gp-update-helper/Makefile')
MODE_T = 'OBJCFLAGS += -DHAVE_MODE_T\n'
EXTRA = ' $(GP_EXTRA_OBJCFLAGS)'


def git(repo, *args, text=True):
    return subprocess.run(['git', '-C', str(repo), *args], check=True,
                          capture_output=True, text=text).stdout


def recorded():
    text = (VENDOR/'VENDORED.md').read_text()
    release = re.search(r'Source: gnustep-packager (v\d+\.\d+\.\d+)\s*\(`([0-9a-f]{40})`\)', text)
    if not release:
        sys.exit('VENDORED.md names no packager release with a full commit')
    return release.group(1), release.group(2)


def version(tag):
    return tuple(map(int, tag[1:].split('.')))


REVIEWED = re.compile(r'^- (v\d+\.\d+\.\d+) reviewed (\d{4}-\d{2}-\d{2}): (\S.*)\n  Files: (.+)$', re.M)


def reviewed_releases(text):
    """{tag: set of files under updater/objc} from VENDORED.md's
    "Reviewed and deferred" entries: releases that change the updater,
    reviewed and left for a later adoption."""
    section = text.split('## Reviewed and deferred', 1)
    if len(section) < 2:
        return {}
    body = section[1].split('\n## ', 1)[0]
    return {m[1]: {f.strip().strip('`') for f in m[4].split(',')} for m in REVIEWED.finditer(body)}


def newer_release_check(repo, tag, releases, reviewed=None):
    """(failure or None, notes).  Each release after tag that changes
    updater/objc from the release before it must be in `reviewed` with
    exactly the files it changes."""
    reviewed = reviewed or {}
    later = [t for t in sorted(releases, key=version) if version(t) > version(tag)]
    if not later:
        return None, []
    notes, previous = [], tag
    for release in later:
        changed = set(git(repo, 'diff', '--name-only', previous, release, '--', 'updater/objc').split())
        changed = {name[len('updater/objc/'):] for name in changed}
        if changed:
            if reviewed.get(release) != changed:
                listed = ' (VENDORED.md lists other files: %s)' % sorted(reviewed[release]) if release in reviewed else ''
                return ('the packager\'s newest release %s has a different updater/objc from the vendored %s; '
                        'the difference starts in %s, which changes %s and is not recorded as reviewed%s'
                        % (later[-1], tag, release, sorted(changed), listed)), notes
            notes.append('%s changes updater/objc and is recorded as reviewed and deferred' % release)
        previous = release
    return None, notes


def newer_release_failure(repo, tag, releases, reviewed=None):
    return newer_release_check(repo, tag, releases, reviewed)[0]


def tree(repo, revision, destination):
    destination.mkdir()
    archive = subprocess.run(['git', '-C', str(repo), 'archive', revision, 'updater/objc'],
                             check=True, capture_output=True).stdout
    subprocess.run(['tar', '-x', '-C', str(destination), '--strip-components=2'],
                   input=archive, check=True)


def files(directory):
    return {str(p.relative_to(directory)) for p in directory.rglob('*') if p.is_file()}


def freshness_mode(environment, require_fresh=False):
    """Only an unambiguous ordinary work-branch push can warn. Integration
    refs, PR targets, tags, manual/local runs and unknown contexts stay strict.
    A caller may require strict freshness, never request a downgrade."""
    event = environment.get('GITHUB_EVENT_NAME', '')
    ref = environment.get('GITHUB_REF', '')
    base = environment.get('GITHUB_BASE_REF', '')
    work = re.fullmatch(r'refs/heads/work/[A-Za-z0-9][A-Za-z0-9._/-]*', ref)
    valid = work and not any(part in ('', '.', '..') for part in ref.split('/'))
    valid = valid and '..' not in ref and not ref.endswith('.')
    return 'warn' if not require_fresh and event == 'push' and valid and not base else 'strict'


def write_receipt(path, receipt):
    if path:
        destination = Path(path)
        destination.parent.mkdir(parents=True, exist_ok=True)
        destination.write_text(json.dumps(receipt, indent=2, sort_keys=True) + '\n')


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--packager', default=DEFAULT_PACKAGER)
    parser.add_argument('--receipt', help='write the integrity/freshness result as JSON')
    parser.add_argument('--require-fresh', action='store_true',
                        help='require strict freshness even on a work-branch push')
    args = parser.parse_args(argv)
    tag, release = recorded()
    failures = []
    notes = []
    mode = freshness_mode(os.environ, args.require_fresh)
    receipt = {'schemaVersion': 1, 'recorded': {'tag': tag, 'revision': release},
               'context': {key: os.environ.get(key, '') for key in
                           ('GITHUB_EVENT_NAME', 'GITHUB_REF', 'GITHUB_BASE_REF')},
               'freshnessMode': mode, 'integrity': {'status': 'unavailable'},
               'freshness': {'status': 'unavailable'}, 'countsAsReview': False}
    with tempfile.TemporaryDirectory(prefix='pd-vendored-release-') as temporary:
        work = Path(temporary)
        repo = work/'packager.git'
        clone = subprocess.run(['git', 'clone', '-q', '--bare', args.packager, str(repo)],
                               capture_output=True, text=True)
        if clone.returncode:
            message = 'cannot clone %s: %s' % (args.packager, clone.stderr.strip().splitlines()[-1:])
            required = os.environ.get('PD_REQUIRE_PACKAGER') == '1'
            receipt['integrity'] = {'status': 'fail' if required else 'unavailable', 'failures': [message]}
            write_receipt(args.receipt, receipt)
            print(('FAIL - ' if required else 'skip - ') + message)
            return 1 if required else 0
        releases = [t for t in git(repo, 'tag', '-l', 'v*').split() if re.fullmatch(r'v\d+\.\d+\.\d+', t)]
        newest = max(releases, key=version, default=None)
        newer, deferred = newer_release_check(repo, tag, releases, reviewed_releases((VENDOR/'VENDORED.md').read_text()))
        receipt['freshness'] = {
            'status': ('warn' if mode == 'warn' else 'fail') if newer else 'pass',
            'newestRelease': newest,
            'newestRevision': git(repo, 'rev-parse', newest + '^{commit}').strip() if newest else None,
            'unreviewedChange': newer, 'notes': deferred}
        if deferred:
            notes.extend(deferred)
        elif not newer and newest != tag:
            notes.append('the packager\'s newest release %s has the same updater/objc as %s' % (newest, tag))
        tagged = git(repo, 'rev-parse', tag + '^{commit}').strip()
        if tagged != release:
            failures.append('%s is %s upstream, VENDORED.md records %s' % (tag, tagged, release))

        upstream = work/'release'
        tree(repo, release, upstream)
        # Tracked files only: build output in the source tree is not compared.
        local = work/'vendored'
        prefix = 'third_party/gnustep-packager-updater/objc/'
        for name in git(ROOT, 'ls-files', '-z', '--', prefix).split('\0'):
            if name:
                (local/name[len(prefix):]).parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(ROOT/name, local/name[len(prefix):])
        for name in MAKEFILES:
            path = local/name
            content = path.read_text()
            if content.count(MODE_T) != 1:
                failures.append('%s: expected one HAVE_MODE_T line' % name)
            path.write_text(content.replace(MODE_T, '').replace(EXTRA, ''))

        if files(local) != files(upstream):
            failures.append('file sets differ: only vendored %s, only upstream %s' % (
                sorted(files(local) - files(upstream)), sorted(files(upstream) - files(local))))

        ours = subprocess.run(['git', 'diff', '--no-index', '--no-color', '--', 'release', 'vendored'],
                              cwd=work, capture_output=True, text=True)
        if ours.returncode not in (0, 1):
            sys.exit(ours.stderr)
        if ours.stdout:
            changed = [line.split(' b/', 1)[1] for line in ours.stdout.splitlines()
                       if line.startswith('diff --git ')]
            failures.append('differs from %s beyond the documented Makefile changes: %s' % (tag, changed))

    receipt['integrity'] = {'status': 'fail' if failures else 'pass', 'failures': list(failures)}
    if newer:
        if mode == 'strict':
            failures.append(newer)
        else:
            print('WARNING - freshness only: ' + newer + '; this warning is not a review or deferral')
    receipt['freshness']['notes'] = notes
    write_receipt(args.receipt, receipt)
    for failure in failures:
        print('FAIL - ' + failure)
    if failures:
        return 1
    print('ok - vendored updater = gnustep-packager %s (%s), apart from the documented Makefile changes%s'
          % (tag, release[:7], ''.join('; ' + note for note in notes)))
    return 0


if __name__ == '__main__':
    sys.exit(main())
