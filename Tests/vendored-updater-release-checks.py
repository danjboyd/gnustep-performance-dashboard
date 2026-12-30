#!/usr/bin/env python3
"""Check the vendored updater against the gnustep-packager release it names.

VENDORED.md records the packager release commit and the relaunch commits
added to it. This check reads those from gnustep-packager itself and
requires:

- the recorded release is the packager's newest release tag (vX.Y.Z), so
  the check fails when the packager publishes a newer release, not only
  when this copy drifts;
- the release tag resolves to the recorded release commit;
- the vendored file set equals the release's updater/objc file set;
- with the documented local Makefile changes removed, the vendored copy
  differs from the release only by the relaunch commits: the files it
  changes are files those commits change, and its added and removed lines
  are exactly the lines those commits add and remove.

Usage: vendored-updater-release-checks.py [--packager GIT_DIR_OR_URL]
The default clones the public repository into a temporary directory. When
it cannot be reached (offline), the check skips with a message and exit 0;
set PD_REQUIRE_PACKAGER=1 to make that a failure (push CI does).
"""
import argparse
import collections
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
    relaunch = re.search(r'`(c51eb94)` and\s*`([0-9a-f]{40})`', text)
    if not relaunch:
        sys.exit('VENDORED.md names no relaunch commits')
    return release.group(1), release.group(2), relaunch.group(2)


def changed_lines(diff):
    lines = collections.Counter()
    for line in diff.splitlines():
        if line.startswith(('+++ ', '--- ')):
            continue
        if line.startswith(('+', '-')):
            lines[line] += 1
    return lines


def changed_files(diff, prefix):
    return {line.split(' b/', 1)[1][len(prefix):] for line in diff.splitlines()
            if line.startswith('diff --git ')}


def tree(repo, revision, destination):
    destination.mkdir()
    archive = subprocess.run(['git', '-C', str(repo), 'archive', revision, 'updater/objc'],
                             check=True, capture_output=True).stdout
    subprocess.run(['tar', '-x', '-C', str(destination), '--strip-components=2'],
                   input=archive, check=True)


def files(directory):
    return {str(p.relative_to(directory)) for p in directory.rglob('*') if p.is_file()}


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--packager', default=DEFAULT_PACKAGER)
    args = parser.parse_args()
    tag, release, relaunch = recorded()
    failures = []
    with tempfile.TemporaryDirectory(prefix='pd-vendored-release-') as temporary:
        work = Path(temporary)
        repo = work/'packager.git'
        clone = subprocess.run(['git', 'clone', '-q', '--bare', args.packager, str(repo)],
                               capture_output=True, text=True)
        if clone.returncode:
            message = 'cannot clone %s: %s' % (args.packager, clone.stderr.strip().splitlines()[-1:])
            if os.environ.get('PD_REQUIRE_PACKAGER') == '1':
                print('FAIL - ' + message)
                return 1
            print('skip - ' + message)
            return 0
        releases = [t for t in git(repo, 'tag', '-l', 'v*').split() if re.fullmatch(r'v\d+\.\d+\.\d+', t)]
        newest = max(releases, key=lambda t: tuple(map(int, t[1:].split('.'))), default=None)
        if newest != tag:
            failures.append('the packager\'s newest release is %s; the vendored copy is %s' % (newest, tag))
        if git(repo, 'cat-file', '-t', relaunch).strip() != 'commit':
            git(repo, 'fetch', '-q', 'origin', relaunch)
        tagged = git(repo, 'rev-parse', tag + '^{commit}').strip()
        if tagged != release:
            failures.append('%s is %s upstream, VENDORED.md records %s' % (tag, tagged, release))
        base = git(repo, 'merge-base', release, relaunch).strip()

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
        ours_diff = ours.stdout
        theirs = git(repo, 'diff', '--no-color', base, relaunch, '--', 'updater/objc')

        extra_files = changed_files(ours_diff, 'vendored/') - changed_files(theirs, 'updater/objc/')
        if extra_files:
            failures.append('files changed from %s that the relaunch commits do not change: %s'
                            % (tag, sorted(extra_files)))
        ours_lines, theirs_lines = changed_lines(ours_diff), changed_lines(theirs)
        if ours_lines != theirs_lines:
            failures.append('changed lines differ from the relaunch commits: only vendored %d, only relaunch %d'
                            % (sum((ours_lines - theirs_lines).values()), sum((theirs_lines - ours_lines).values())))
            for line in sorted((ours_lines - theirs_lines) + (theirs_lines - ours_lines))[:20]:
                print('  ' + line[:160])

    for failure in failures:
        print('FAIL - ' + failure)
    if failures:
        return 1
    print('ok - vendored updater = gnustep-packager %s (%s) plus the relaunch commits up to %s; '
          '%d changed lines, all theirs' % (tag, release[:7], relaunch[:7], sum(ours_lines.values())))
    return 0


if __name__ == '__main__':
    sys.exit(main())
