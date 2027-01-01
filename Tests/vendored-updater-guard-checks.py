#!/usr/bin/env python3
"""The vendored-updater release check's newest-release guard, on a small
local repository: a newer packager release with the same updater/objc
passes, and one that changes it fails, naming the release where the
difference starts, unless VENDORED.md records that release as reviewed and
deferred with exactly the files it changes."""
import contextlib
import importlib.util
import io
import json
import os
import re
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest import mock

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

    def failure(self, recorded, releases, reviewed=None):
        return release_checks.newer_release_failure(self.repo, recorded, releases, reviewed)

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

    def changed_later(self):
        self.release('v0.1.29', {'updater/objc/a.m': 'one\n', 'updater/objc/b.m': 'one\n'})
        self.release('v0.1.31', {'scripts/x.ps1': '1\n'})
        self.release('v0.1.32', {'updater/objc/a.m': 'two\n', 'updater/objc/b.m': 'two\n'})

    def test_reviewed_deferred_release_passes_with_a_note(self):
        self.changed_later()
        failure, notes = release_checks.newer_release_check(
            self.repo, 'v0.1.31', ['v0.1.29', 'v0.1.31', 'v0.1.32'], {'v0.1.32': {'a.m', 'b.m'}})
        self.assertIsNone(failure)
        self.assertEqual(notes, ['v0.1.32 changes updater/objc and is recorded as reviewed and deferred'])
        self.assertIn('starts in v0.1.32', self.failure('v0.1.31', ['v0.1.29', 'v0.1.31', 'v0.1.32']) or '')

    def test_later_unreviewed_change_fails_again(self):
        self.changed_later()
        self.release('v0.1.33', {'scripts/x.ps1': '2\n'})
        self.assertIsNone(self.failure('v0.1.31', ['v0.1.31', 'v0.1.32', 'v0.1.33'], {'v0.1.32': {'a.m', 'b.m'}}))
        self.release('v0.1.34', {'updater/objc/c.m': 'new\n'})
        message = self.failure('v0.1.31', ['v0.1.31', 'v0.1.32', 'v0.1.33', 'v0.1.34'], {'v0.1.32': {'a.m', 'b.m'}})
        self.assertIn('newest release v0.1.34', message or '')
        self.assertIn('the difference starts in v0.1.34', message or '')

    def test_reviewed_entry_must_name_exactly_the_changed_files(self):
        self.changed_later()
        message = self.failure('v0.1.31', ['v0.1.31', 'v0.1.32'], {'v0.1.32': {'a.m'}})
        self.assertIn('starts in v0.1.32', message or '')
        self.assertIn("VENDORED.md lists other files: ['a.m']", message or '')

    def consumer_with_newer_release(self):
        content = {f'updater/objc/{name}': 'OBJCFLAGS := base\nclang $(OBJCFLAGS)\n'
                   for name in release_checks.MAKEFILES}
        content['updater/objc/GPUpdaterCore/Source/a.m'] = 'original\n'
        self.release('v0.1.1', content)
        revision = subprocess.check_output(['git', '-C', str(self.repo), 'rev-parse', 'HEAD'], text=True).strip()
        self.release('v0.1.2', {'updater/objc/GPUpdaterCore/Source/a.m': 'new release\n'})
        temporary = tempfile.TemporaryDirectory(prefix='pd-guard-consumer-')
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name)
        vendor = root / 'third_party/gnustep-packager-updater'
        for name, raw in content.items():
            relative = name.removeprefix('updater/objc/')
            if relative in release_checks.MAKEFILES:
                raw += release_checks.MODE_T
                raw = raw.replace('clang $(OBJCFLAGS)', 'clang $(OBJCFLAGS)' + release_checks.EXTRA)
            path = vendor / 'objc' / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(raw)
        (vendor / 'VENDORED.md').write_text(
            f'Source: gnustep-packager v0.1.1\n(`{revision}`)\n\n## Reviewed and deferred\n\nNone.\n')
        subprocess.run(['git', '-C', str(root), 'init', '-q'], check=True, capture_output=True)
        subprocess.run(['git', '-C', str(root), 'add', '-A'], check=True, capture_output=True)
        return root, vendor

    def run_consumer(self, root, vendor, ref, base='', event='push', require_fresh=False):
        receipt = root / 'receipt.json'
        output = io.StringIO()
        env = {'GITHUB_EVENT_NAME': event, 'GITHUB_REF': ref,
               'GITHUB_BASE_REF': base, 'PD_REQUIRE_PACKAGER': '1'}
        with mock.patch.object(release_checks, 'ROOT', root), \
             mock.patch.object(release_checks, 'VENDOR', vendor), \
             mock.patch.dict(os.environ, env), contextlib.redirect_stdout(output):
            args = ['--packager', str(self.repo), '--receipt', str(receipt)]
            if require_fresh:
                args.append('--require-fresh')
            result = release_checks.main(args)
        return result, output.getvalue(), json.loads(receipt.read_text())

    def test_new_release_warns_only_for_ordinary_work_push(self):
        root, vendor = self.consumer_with_newer_release()
        for event, ref, base, warning in [
            ('push', 'refs/heads/work/probe', '', True),
            ('push', 'refs/heads/main', '', False),
            ('push', 'refs/heads/feature/v0120', '', False),
            ('push', 'refs/heads/release/v0.1.1', '', False),
            ('push', 'refs/tags/v0.1.1', '', False),
            ('pull_request', 'refs/pull/1/merge', 'main', False),
            ('pull_request', 'refs/heads/work/probe', 'feature/v0120', False),
            ('pull_request', 'refs/heads/work/probe', 'release/v0.1.1', False),
            ('pull_request_target', 'refs/heads/work/probe', 'main', False),
            ('workflow_dispatch', 'refs/heads/work/probe', '', False),
            ('', '', '', False),
            ('push', 'refs/heads/work/', '', False),
            ('push', 'refs/heads/work/probe', 'main', False),
            ('push', 'refs/heads/work/../main', '', False),
        ]:
            with self.subTest(event=event, ref=ref, base=base):
                code, output, receipt = self.run_consumer(root, vendor, ref, base, event)
                self.assertEqual(code, 0 if warning else 1, output)
                self.assertEqual(receipt['integrity']['status'], 'pass')
                self.assertEqual(receipt['freshness']['status'], 'warn' if warning else 'fail')
                self.assertEqual(receipt['freshness']['newestRelease'], 'v0.1.2')
                self.assertRegex(receipt['freshness']['newestRevision'], r'^[0-9a-f]{40}$')
                self.assertFalse(receipt['countsAsReview'])
                self.assertIn('GPUpdaterCore/Source/a.m', receipt['freshness']['unreviewedChange'])
                self.assertNotIn('same updater/objc', output)
                if warning:
                    self.assertIn('WARNING - freshness only:', output)
                    self.assertIn('not a review or deferral', output)

    def test_explicit_freshness_requirement_cannot_be_downgraded_by_work_ref(self):
        root, vendor = self.consumer_with_newer_release()
        code, output, receipt = self.run_consumer(root, vendor, 'refs/heads/work/probe', require_fresh=True)
        self.assertEqual(code, 1, output)
        self.assertEqual(receipt['freshnessMode'], 'strict')

    def test_source_tampering_is_fatal_on_work_push_even_with_freshness_warning(self):
        root, vendor = self.consumer_with_newer_release()
        (vendor / 'objc/GPUpdaterCore/Source/a.m').write_text('tampered\n')
        code, output, receipt = self.run_consumer(root, vendor, 'refs/heads/work/probe')
        self.assertEqual(code, 1, output)
        self.assertEqual(receipt['integrity']['status'], 'fail')
        self.assertEqual(receipt['freshness']['status'], 'warn')
        self.assertIn('beyond the documented Makefile changes', output)

    def test_unavailable_source_is_fatal_even_on_work_push_without_require_environment(self):
        root, vendor = self.consumer_with_newer_release()
        output = io.StringIO()
        receipt = root / 'unavailable.json'
        with mock.patch.object(release_checks, 'ROOT', root), \
             mock.patch.object(release_checks, 'VENDOR', vendor), \
             mock.patch.dict(os.environ, {'GITHUB_EVENT_NAME': 'push',
                 'GITHUB_REF': 'refs/heads/work/probe', 'GITHUB_BASE_REF': '',
                 'PD_REQUIRE_PACKAGER': '0'}), contextlib.redirect_stdout(output):
            code = release_checks.main(['--packager', str(root / 'missing.git'), '--receipt', str(receipt)])
        self.assertEqual(code, 1, output.getvalue())
        self.assertEqual(json.loads(receipt.read_text())['integrity']['status'], 'fail')
        self.assertNotIn('skip -', output.getvalue())

    def test_wrong_recorded_revision_is_fatal_on_work_push(self):
        root, vendor = self.consumer_with_newer_release()
        newer = subprocess.check_output(['git', '-C', str(self.repo), 'rev-parse', 'v0.1.2'], text=True).strip()
        path = vendor / 'VENDORED.md'
        path.write_text(re.sub(r'[0-9a-f]{40}', newer, path.read_text()))
        code, output, receipt = self.run_consumer(root, vendor, 'refs/heads/work/probe')
        self.assertEqual(code, 1, output)
        self.assertEqual(receipt['integrity']['status'], 'fail')
        self.assertIn('VENDORED.md records', output)

    def test_added_local_file_is_fatal_on_work_push(self):
        root, vendor = self.consumer_with_newer_release()
        path = vendor / 'objc/new.m'
        path.write_text('unreleased\n')
        subprocess.run(['git', '-C', str(root), 'add', str(path)], check=True, capture_output=True)
        code, output, receipt = self.run_consumer(root, vendor, 'refs/heads/work/probe')
        self.assertEqual(code, 1, output)
        self.assertEqual(receipt['integrity']['status'], 'fail')
        self.assertIn('file sets differ', output)

    def test_vendored_md_entries_parse(self):
        text = ('# Vendored\n\nSource: x\n\n## Reviewed and deferred\n\nIntro.\n\n'
                '- v0.1.32 reviewed 2026-12-31: Windows argument and PATH handling. Adopted in v0.1.20.\n'
                '  Files: `GPUpdaterCore/Source/GPUpdaterApplyOutcome.m`, `gp-update-helper/Source/main.m`\n')
        self.assertEqual(release_checks.reviewed_releases(text),
                         {'v0.1.32': {'GPUpdaterCore/Source/GPUpdaterApplyOutcome.m', 'gp-update-helper/Source/main.m'}})
        self.assertEqual(release_checks.reviewed_releases('# Vendored\n'), {})
        real = (ROOT/'third_party/gnustep-packager-updater/VENDORED.md').read_text()
        self.assertIsInstance(release_checks.reviewed_releases(real), dict)


if __name__ == '__main__':
    unittest.main(verbosity=2)
