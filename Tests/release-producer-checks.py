#!/usr/bin/env python3
"""Offline producer selection and automatic-workflow signing boundary checks."""
import importlib.util
import json
from pathlib import Path
import sys
import tempfile
import subprocess
import unittest
import yaml

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('release_selection', ROOT / '.github/scripts/release-selection.py')
selection = importlib.util.module_from_spec(spec)
spec.loader.exec_module(selection)


class ProducerChecks(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.production = Path(tmp.name) / 'production.json'
        self.production.write_text(json.dumps({'schemaVersion': 1, 'linuxProducer': 'custom-csd'}))
        # Selection scenarios use a fixed release fixture, independent of the
        # development branch's current product version.
        self.manifest = Path(tmp.name) / 'manifest.json'
        manifest = json.loads((ROOT / 'packaging/package.manifest.json').read_text())
        manifest['package']['version'] = '0.1.7'
        self.manifest.write_text(json.dumps(manifest))

    def test_custom_branch_tag_and_explicit_review_version(self):
        for ref, override, expected in [('refs/heads/release/v0.1.7', '', '0.1.7'),
                ('refs/tags/v0.1.7', '', '0.1.7'),
                ('refs/heads/release/v0.1.7', '0.1.7-review', '0.1.7-review')]:
            with self.subTest(ref=ref, override=override):
                self.assertEqual(selection.select(self.manifest, self.production, ref, override),
                                 {'version': expected, 'producer': 'custom-csd'})

    def test_invalid_or_missing_selection_and_wrong_version_refused(self):
        for producer in ('auto', 'custom', None):
            self.production.write_text(json.dumps({'schemaVersion': 1, 'linuxProducer': producer}))
            with self.assertRaisesRegex(ValueError, 'producer required'):
                selection.select(self.manifest, self.production, 'refs/heads/release/v0.1.7')
        self.production.unlink()
        with self.assertRaises(OSError):
            selection.select(self.manifest, self.production, 'refs/heads/release/v0.1.7')
        self.production.write_text(json.dumps({'schemaVersion': 1, 'linuxProducer': 'custom-csd'}))
        for ref, override in [('refs/tags/v0.1.6', ''), ('refs/heads/release/v0.1.7', '0.1.8'),
                              ('refs/heads/release/v0.1.7', '0.1.7\ninjected=1')]:
            with self.assertRaisesRegex(ValueError, 'package.version'):
                selection.select(self.manifest, self.production, ref, override)

    def test_release_branch_must_name_package_version(self):
        for ref in ('refs/heads/release/v0.1.6', 'refs/heads/release/v0.1.8', 'refs/heads/release/0.1.7',
                    'refs/heads/release/v0.1.7-rc1', 'refs/heads/release/v0.1.7/fix', 'refs/heads/release/next'):
            for override in ('', '0.1.7'):
                with self.subTest(ref=ref, override=override), \
                        self.assertRaisesRegex(ValueError, 'Release branch must be release/v0.1.7'):
                    selection.select(self.manifest, self.production, ref, override)
        result = subprocess.run([sys.executable, str(ROOT / '.github/scripts/release-selection.py'),
            '--manifest', str(self.manifest), '--production', str(self.production),
            '--ref', 'refs/heads/release/v0.1.8'], capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, '')
        self.assertIn('Release branch must be release/v0.1.7', result.stderr)
        # Other branches and dispatches keep selecting package.version.
        for ref in ('refs/heads/feature/v0118', 'refs/heads/main', ''):
            with self.subTest(ref=ref):
                self.assertEqual(selection.select(self.manifest, self.production, ref)['version'], '0.1.7')

    def test_managed_is_explicit(self):
        self.production.write_text(json.dumps({'schemaVersion': 1, 'linuxProducer': 'managed'}))
        self.assertEqual(selection.select(self.manifest, self.production, 'refs/tags/v0.1.7')['producer'], 'managed')

    def test_versioned_review_inputs_and_missing_manifest_refusal(self):
        inputs = self.manifest.parent / 'linux'
        inputs.mkdir()
        for version in ('0.1.7', '0.1.8', '0.1.9', '0.1.10', '0.1.11', '0.1.12', '0.1.13', '0.1.14', '0.1.15', '0.1.16', '0.1.17', '0.1.18'):
            if version == '0.1.8':
                (inputs / 'v017-review-inputs.json').write_text('{}')
            manifest = json.loads(self.manifest.read_text())
            manifest['package']['version'] = version
            self.manifest.write_text(json.dumps(manifest))
            expected = inputs / ('v' + version.replace('.', '') + '-review-inputs.json')
            for mode, requested in (('production', version), ('review', version + '-review.1')):
                command = [sys.executable, str(ROOT / '.github/scripts/release-selection.py'),
                    '--manifest', str(self.manifest), '--production', str(self.production),
                    '--custom-mode', mode, '--version', requested, '--review-inputs']
                missing = subprocess.run(command, capture_output=True, text=True)
                self.assertNotEqual(missing.returncode, 0)
                self.assertIn('Missing review-inputs manifest for release ' + version, missing.stderr)
                self.assertEqual(missing.stdout, '')
                expected.write_text('{}')
                result = subprocess.run(command, capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout.strip(), str(expected))
                expected.unlink()

    def test_current_release_manifest_exists_and_matches_packaging_selection(self):
        manifest = ROOT / 'packaging/package.manifest.json'
        production = ROOT / 'packaging/linux/release-production.json'
        version = json.loads(manifest.read_text())['package']['version']
        selected = selection.custom_version(manifest, production, 'production', version)
        review = selection.review_inputs(manifest, selected)
        config = json.loads((ROOT / 'packaging/linux/csd-ci-inputs.json').read_text())
        self.assertEqual(review, ROOT / config['reviewInputs'])

    def test_numeric_unsigned_path_requires_custom_and_exact_base(self):
        self.assertEqual(selection.custom_version(self.manifest, self.production, 'production', '0.1.7')['version'], '0.1.7')
        self.assertEqual(selection.custom_version(self.manifest, self.production, 'review', '0.1.7-review.1')['version'], '0.1.7-review.1')
        for mode, version in [('production', '0.1.7-review'), ('production', '0.1.6'),
                              ('review', '0.1.7'), ('unknown', '0.1.7')]:
            with self.subTest(mode=mode, version=version), self.assertRaises(ValueError):
                selection.custom_version(self.manifest, self.production, mode, version)
        self.production.write_text(json.dumps({'schemaVersion': 1, 'linuxProducer': 'managed'}))
        with self.assertRaisesRegex(ValueError, 'Custom producer'):
            selection.custom_version(self.manifest, self.production, 'production', '0.1.7')

    def test_automatic_workflow_has_no_real_signing_surface(self):
        text = (ROOT / '.github/workflows/release.yml').read_text()
        workflow = yaml.safe_load(text)
        triggers = workflow.get('on', workflow.get(True))
        self.assertEqual(triggers['push']['branches'], ['release/**'])
        self.assertEqual(triggers['push']['tags'], ['v*'])
        self.assertEqual(workflow['permissions'], {'contents': 'read'})
        for forbidden in ('secrets.', 'secrets: inherit', 'UPDATE_ED_PRIVATE_KEY',
                          'sign-update-feed.py', '--require-signatures', 'contents: write'):
            self.assertNotIn(forbidden, json.dumps(workflow))
        jobs = workflow['jobs']
        self.assertEqual(jobs['linux-managed']['if'], "needs.version.outputs.producer == 'managed'")
        self.assertEqual(jobs['linux-custom']['if'], "needs.version.outputs.producer == 'custom-csd'")
        self.assertEqual(jobs['linux-custom']['uses'], './.github/workflows/csd-review.yml')
        self.assertEqual(jobs['linux-custom']['with']['mode'], 'production')
        self.assertNotIn('secrets', jobs['linux-custom'])
        self.assertNotIn('release', jobs)
        ci_text = (ROOT / '.github/workflows/ci.yml').read_text()
        self.assertIn('/usr/bin/python3 Tests/release-producer-checks.py', ci_text)
        self.assertIn('python3-yaml', ci_text)
        self.assertIn('python3 Tests/release-assembly-checks.py', ci_text)
        self.assertIn('python3 Tests/update-signing-checks.py', ci_text)
        self.assertIn('GITHUB_STEP_SUMMARY', text)
        config = json.loads((ROOT / 'packaging/linux/release-production.json').read_text())
        self.assertEqual(config['linuxProducer'], 'custom-csd')


if __name__ == '__main__':
    unittest.main()
