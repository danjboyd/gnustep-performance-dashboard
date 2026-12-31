#!/usr/bin/env python3
"""The vendored-updater release check's newest-release guard, on a small
local repository: a newer packager release with the same updater/objc
passes, and one that changes it fails, naming the release where the
difference starts."""
import importlib.util
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('release_checks', ROOT/'Tests/vendored-updater-release-checks.py')
release_checks = importlib.util.module_from_spec(spec)
spec.loader.exec_module(release_checks)


class Guard(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix='pd-updater-guard-')
        self.repo = Path(self.temporary.name)
        self.git('init', '-q')

    def tearDown(self):
        self.temporary.cleanup()

    def git(self, *args):
        subprocess.run(['git', '-C', str(self.repo), '-c', 'user.name=test', '-c', 'user.email=test@example.invalid',
                        '-c', 'commit.gpgsign=false', '-c', 'tag.gpgsign=false', *args],
                       check=True, capture_output=True)

    def release(self, tag, files):
        for name, content in files.items():
            path = self.repo/name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(content)
        self.git('add', '-A')
        self.git('commit', '-q', '--allow-empty', '-m', tag)
        self.git('tag', tag)

    def failure(self, recorded, releases):
        return release_checks.newer_release_failure(self.repo, recorded, releases)

    def test_identical_newer_release_passes(self):
        self.release('v0.1.1', {'updater/objc/a.m': 'one\n', 'scripts/x.ps1': '1\n'})
        self.release('v0.1.2', {'scripts/x.ps1': '2\n'})
        self.assertIsNone(self.failure('v0.1.1', ['v0.1.1', 'v0.1.2']))

    def test_recorded_newest_release_passes(self):
        self.release('v0.1.1', {'updater/objc/a.m': 'one\n'})
        self.assertIsNone(self.failure('v0.1.1', ['v0.1.1']))

    def test_different_newer_release_fails_and_names_where_it_starts(self):
        self.release('v0.1.1', {'updater/objc/a.m': 'one\n', 'scripts/x.ps1': '1\n'})
        self.release('v0.1.2', {'scripts/x.ps1': '2\n'})
        self.release('v0.1.3', {'updater/objc/a.m': 'two\n'})
        self.release('v0.1.10', {'scripts/x.ps1': '3\n'})
        message = self.failure('v0.1.1', ['v0.1.1', 'v0.1.2', 'v0.1.3', 'v0.1.10'])
        self.assertIsNotNone(message)
        self.assertIn('newest release v0.1.10', message)
        self.assertIn('the difference starts in v0.1.3', message)

    def test_added_updater_file_fails(self):
        self.release('v0.1.1', {'updater/objc/a.m': 'one\n'})
        self.release('v0.1.2', {'updater/objc/b.m': 'new\n'})
        self.assertIn('starts in v0.1.2', self.failure('v0.1.1', ['v0.1.1', 'v0.1.2']) or '')


if __name__ == '__main__':
    unittest.main(verbosity=2)
