#!/usr/bin/env python3
"""Both Linux CI jobs keep the gate diagnostics in the same artifact shape.

The x86_64 job uploads x86-gate-diagnostics: the repeat-noise, route-gate and
absolute-floor logs and their per-fixture outputs, kept even when the job
fails.  The aarch64 job runs the same gates in make check, so it uploads
aarch64-gate-diagnostics with the same paths.  This check reads ci.yml and
requires, for each job: one upload step with that artifact name, if:
always(), the same upload action, placed after the job's make check; the
two path lists identical in order; and every path's file or directory named
by Tests/run.sh or the gate scripts it runs, so neither list names output
that no longer exists.  A self-test mutates a copy and expects a refusal."""
import copy
import re
import sys
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / '.github/workflows/ci.yml'
JOBS = {'linux': 'x86-gate-diagnostics', 'linux-arm64': 'aarch64-gate-diagnostics'}
PRODUCERS = ['Tests/run.sh', 'Tests/repeat-noise-check.sh', 'Tests/paired-cpu-gate-checks.py',
             'Tests/signpost-abs-floor-checks.py']


def upload_step(job, artifact):
    steps = job.get('steps', [])
    found = [(i, s) for i, s in enumerate(steps)
             if str(s.get('uses', '')).startswith('actions/upload-artifact@')
             and (s.get('with') or {}).get('name') == artifact]
    if len(found) != 1:
        raise AssertionError('%s: %d upload steps' % (artifact, len(found)))
    index, step = found[0]
    checks = [i for i, s in enumerate(steps) if str(s.get('name', '')).startswith('make check')]
    if not checks or index < checks[0]:
        raise AssertionError('%s: not after make check' % artifact)
    if str(step.get('if', '')).strip() != 'always()':
        raise AssertionError('%s: not if: always()' % artifact)
    return step


def paths(step):
    return [line.strip() for line in str(step['with'].get('path', '')).splitlines() if line.strip()]


def verify(workflow):
    steps = {key: upload_step(workflow['jobs'][key], name) for key, name in JOBS.items()}
    x86, arm = steps['linux'], steps['linux-arm64']
    if x86['uses'] != arm['uses']:
        raise AssertionError('different upload actions: %s, %s' % (x86['uses'], arm['uses']))
    if paths(x86) != paths(arm):
        raise AssertionError('path lists differ:\n%s\n%s' % (paths(x86), paths(arm)))
    if not paths(x86):
        raise AssertionError('empty path list')
    producers = '\n'.join((ROOT / p).read_text() for p in PRODUCERS)
    for path in paths(x86):
        if not path.startswith('Tests/out/'):
            raise AssertionError('%s: outside Tests/out' % path)
        # The first concrete component after Tests/out/ (a file or a directory).
        head = path[len('Tests/out/'):].split('/')[0]
        if '*' in head or not re.search(re.escape(head) + r'\b', producers):
            raise AssertionError('%s: %s is not produced by the suite' % (path, head))
    return len(paths(x86))


class GateDiagnostics(unittest.TestCase):
    def setUp(self):
        self.workflow = yaml.safe_load(WORKFLOW.read_text())

    def test_both_jobs_keep_the_same_gate_diagnostics(self):
        self.assertGreater(verify(self.workflow), 0)

    def arm_step(self, workflow):
        return upload_step(workflow['jobs']['linux-arm64'], JOBS['linux-arm64'])

    def test_refuses_a_missing_path(self):
        w = copy.deepcopy(self.workflow)
        step = self.arm_step(w)
        step['with']['path'] = '\n'.join(paths(step)[:-1])
        self.assertRaises(AssertionError, verify, w)

    def test_refuses_a_conditional_upload(self):
        w = copy.deepcopy(self.workflow)
        self.arm_step(w)['if'] = 'failure()'
        self.assertRaises(AssertionError, verify, w)

    def test_refuses_a_missing_artifact(self):
        w = copy.deepcopy(self.workflow)
        self.arm_step(w)['with']['name'] = 'native-arm64-gates'
        self.assertRaises(AssertionError, verify, w)

    def test_refuses_output_the_suite_does_not_write(self):
        w = copy.deepcopy(self.workflow)
        for key, name in JOBS.items():
            step = upload_step(w['jobs'][key], name)
            step['with']['path'] = '\n'.join(paths(step) + ['Tests/out/no-such-gate.log'])
        self.assertRaises(AssertionError, verify, w)


if __name__ == '__main__':
    unittest.main(verbosity=1)
