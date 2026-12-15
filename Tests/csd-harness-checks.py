#!/usr/bin/env python3
"""Offline shell/make harness fixtures. No compiler, X server or application."""
import ast
import contextlib
import io
from unittest.mock import patch
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
ROOT = Path(__file__).resolve().parents[1]

class HarnessChecks(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='pd-csd-harness-')
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)

    def test_real_make_overrides_survive_config_reset_and_nested_make_without_sdk_mutation(self):
        project=self.root/'project'; sdk=self.root/'sdk'; runner=self.root/'runner'; evidence=self.root/'evidence'
        (project/'scripts').mkdir(parents=True)
        shutil.copy2(ROOT/'scripts/csd-test-build.sh',project/'scripts/csd-test-build.sh')
        makefiles=sdk/'System/Library/Makefiles';makefiles.mkdir(parents=True)
        (makefiles/'GNUstep.sh').write_text(f'export GNUSTEP_MAKEFILES={makefiles}\n')
        (makefiles/'common.make').write_text('GNUSTEP_MAKEFILES := /wrong-config-path\nXCTEST_INCLUDE_DIR := /wrong-includes\n')
        (runner/'obj').mkdir(parents=True);(runner/'XCTest/obj').mkdir(parents=True)
        (runner/'obj/xctest').write_text('#!/bin/sh\nexit 0\n');(runner/'obj/xctest').chmod(0o755)
        (runner/'xctest.make').write_text('check:\n\t@test -f "$(GNUSTEP_MAKEFILES)/Auxiliary/xctest.make"\n\t@test "$(XCTEST_INCLUDE_DIR)" = "'+str(runner)+'"\n\t@test "$(XCTEST_LIBRARY_DIR)" = "'+str(runner/'XCTest/obj')+'"\n\t@echo "fixture check PASS"\n')
        (project/'Tests/Unit').mkdir(parents=True)
        (project/'Tests/Unit/GNUmakefile').write_text('include $(GNUSTEP_MAKEFILES)/common.make\ninclude $(GNUSTEP_MAKEFILES)/Auxiliary/xctest.make\n')
        (project/'Tests/run.sh').write_text('set -eu\nmake -s -C "$(dirname "$0")/Unit" check\n')
        snapshot={str(p.relative_to(sdk)):hashlib.sha256(p.read_bytes()).hexdigest() for p in sdk.rglob('*') if p.is_file()}
        command=['bash',str(project/'scripts/csd-test-build.sh'),str(sdk),str(runner),str(evidence)]
        result=subprocess.run(command,text=True,capture_output=True)
        self.assertEqual(result.returncode,0,result.stdout+result.stderr)
        self.assertIn('fixture check PASS',(evidence/'logs/unit.log').read_text())
        self.assertIn('fixture check PASS',(evidence/'logs/headless.log').read_text())
        self.assertIn('GNUSTEP_MAKEFILES=',(evidence/'make-overrides.txt').read_text())
        self.assertEqual(snapshot,{str(p.relative_to(sdk)):hashlib.sha256(p.read_bytes()).hexdigest() for p in sdk.rglob('*') if p.is_file()})
        again=subprocess.run(command,text=True,capture_output=True)
        self.assertNotEqual(again.returncode,0)
        self.assertIn('stale evidence',again.stderr)

    def test_relative_or_whitespace_paths_refuse_before_any_build(self):
        for bad in ['relative','/tmp/has space']:
            r=subprocess.run(['bash',str(ROOT/'scripts/csd-test-build.sh'),bad,'/missing/runner',str(self.root/'out')],capture_output=True,text=True)
            self.assertNotEqual(r.returncode,0)
            self.assertIn('absolute paths without whitespace',r.stderr)

    def test_reserved_or_nonnumeric_displays_refuse_without_starting_xvfb(self):
        for display in [':0',':120',':0120',':foo','151']:
            env=dict(os.environ,PD_PRIVATE_X_DISPLAY=display)
            r=subprocess.run(['bash','-c','. "$1"; pd_start_private_xvfb "$2"','harness',str(ROOT/'scripts/private-xvfb.sh'),str(self.root/'xvfb.log')],env=env,capture_output=True,text=True)
            self.assertNotEqual(r.returncode,0)
            self.assertIn('other than :0/:120',r.stderr)
            self.assertFalse((self.root/'xvfb.log').exists())

    def test_package_and_record_use_shared_pinned_logged_display(self):
        for name in ['package-linux.sh','check-appimage-record.sh']:
            s=(ROOT/'scripts'/name).read_text()
            self.assertIn('pd_start_private_xvfb "$work/xvfb.log"',s)
            self.assertNotIn('Xvfb -displayfd',s)
        source=(ROOT/'scripts/private-xvfb.sh').read_text()
        self.assertIn('PD_PRIVATE_X_DISPLAY:-:151',source)
        self.assertIn('refusing occupied display',source)
        self.assertIn('owned_pid=',source)

    def test_redirected_phase_failure_reports_log_and_preserves_status(self):
        source = (ROOT / '.github/scripts/csd-review-container.sh').read_text()
        function = source[source.index('pd_run_logged()'):source.index('case "${1:-}" in')]
        log = self.root / 'headless.log'
        command = function + "\npd_run_logged \"$1\" bash -c 'echo fixture_failure; exit 7'\n"
        result = subprocess.run(['bash', '-e', '-c', command, 'fixture', str(log)],
                                text=True, capture_output=True)
        self.assertEqual(result.returncode, 7)
        self.assertIn('CSD phase failed (exit 7)', result.stderr)
        self.assertIn(str(log), result.stderr)
        self.assertIn('fixture_failure', result.stderr)
        self.assertEqual(log.read_text(), 'fixture_failure\n')

    def test_absent_proc_probe_checks_capability_before_optional_fixture(self):
        tree = ast.parse((ROOT / 'Tests/thread-state-checks.py').read_text())
        function = next(node for node in tree.body
                        if isinstance(node, ast.FunctionDef) and node.name == 'proc_namespace_available')
        namespace = dict(shutil=shutil, subprocess=subprocess)
        exec(compile(ast.Module(body=[function], type_ignores=[]), 'namespace-probe', 'exec'), namespace)
        for available, code, expected in ((None, 0, False), ('/usr/bin/bwrap', 1, False),
                                           ('/usr/bin/bwrap', 0, True)):
            with self.subTest(available=available, code=code), \
                    patch.object(shutil, 'which', return_value=available), \
                    patch.object(subprocess, 'run', return_value=subprocess.CompletedProcess(
                        [], code, '', 'namespace denied')) as run, \
                    contextlib.redirect_stdout(io.StringIO()) as output:
                self.assertEqual(namespace['proc_namespace_available'](), expected)
                self.assertEqual(run.call_count, int(bool(available)))
                if available and code:
                    self.assertIn('namespace creation unavailable: namespace denied', output.getvalue())
                if expected:
                    self.assertEqual(output.getvalue(), '')

    def test_shell_syntax(self):
        for name in ['private-xvfb.sh','csd-test-build.sh','package-linux.sh','check-appimage-record.sh']:
            subprocess.run(['bash','-n',str(ROOT/'scripts'/name)],check=True)

if __name__=='__main__':unittest.main()
