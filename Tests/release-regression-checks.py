#!/usr/bin/env python3
"""Focused release log acceptance cases; no builds or recorder processes."""
import importlib.util
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / 'scripts/check-release-regression.py'
spec = importlib.util.spec_from_file_location('release_regression', SCRIPT)
parser = importlib.util.module_from_spec(spec)
spec.loader.exec_module(parser)
PASS = 'All 225 checks passed.\n'
EINVAL = 'PASS unchangeable/reserved ignored-signal bits skipped on EINVAL\n'


class ReleaseRegression(unittest.TestCase):
    def test_informational_pass_is_not_a_skip(self):
        self.assertEqual(parser.skip_records(EINVAL), [])
        self.assertTrue(parser.check(EINVAL + PASS)[0])

    def test_architecture_not_applicable_is_not_a_missing_facility(self):
        line = 'n/a - ARM PAC instruction: not applicable on x86_64\n'
        self.assertEqual(parser.skip_records(line), [])
        self.assertTrue(parser.check(line + PASS)[0])

    def test_unknown_skip_wording_fails_closed(self):
        for line in ('A new fixture was skipped', 'Skipping a required new check',
                     'new tool: skip due to missing facility'):
            with self.subTest(line=line):
                self.assertFalse(parser.check(line + '\n' + PASS)[0])

    def test_successful_explanations_may_mention_skipped(self):
        self.assertTrue(parser.check('ok   - ignored bits skipped on EINVAL\n' + PASS)[0])

    def test_counted_skip_rejected(self):
        self.assertFalse(parser.check('skip - libc symbol table e2e: unavailable\n' + PASS)[0])

    def test_explicit_nested_skip_rejected(self):
        self.assertFalse(parser.check('SKIP packaged llvm-addr2line checks: no tool\n' + PASS)[0])

    def test_positive_skip_summary_rejected(self):
        self.assertFalse(parser.check('1 checks skipped (not counted as passed).\n' + PASS)[0])

    def test_legacy_skip_notices_rejected(self):
        for line in ('== AppKit fixture skipped',
                     '== full blocked-stack native checks skipped (requires Linux x86_64)',
                     '     (Sombre theme not installed; skipped)',
                     '     (keyboard shortcuts do not reach the app on this display: checks skipped)',
                     'OK (skipped=1)'):
            with self.subTest(line=line):
                self.assertFalse(parser.check(line + '\n' + PASS)[0])

    def test_incomplete_output_rejected_even_without_skips(self):
        for text in ('', EINVAL, 'ok   - one check\n', 'All 0 checks passed.\n',
                     PASS + '== Still running\n', '1 of 225 checks failed.\n'):
            with self.subTest(text=text):
                self.assertFalse(parser.check(text)[0])

    def test_complete_output_allows_final_blank_lines(self):
        self.assertTrue(parser.check('ok   - one check\n' + PASS + '\n')[0])

    def test_cli_and_missing_log_fail_closed(self):
        with tempfile.TemporaryDirectory() as directory:
            log = Path(directory) / 'regression.log'
            missing = subprocess.run([sys.executable, str(SCRIPT), str(log)], capture_output=True)
            self.assertNotEqual(missing.returncode, 0)
            for text, expected in ((EINVAL + PASS, 0), ('SKIP required fixture\n' + PASS, 1), (EINVAL, 1)):
                log.write_text(text)
                result = subprocess.run([sys.executable, str(SCRIPT), str(log)], capture_output=True)
                self.assertEqual(result.returncode, expected)


if __name__ == '__main__':
    unittest.main(verbosity=2)
