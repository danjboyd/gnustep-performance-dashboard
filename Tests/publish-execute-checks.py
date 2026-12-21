#!/usr/bin/env python3
"""The publication wrapper's receipts, without a network or a repository.

.github/scripts/publish-execute.py runs one step of a frozen publication
plan.  This check drives it with a fake `gh` on PATH and a fake verifier in
a synthetic source tree, all inside a temporary directory, and requires:

- the Pages receipt keeps the run's own status beside receiptStatus PASS
  (the v0.1.15 step 5 failed on exactly that keyword collision);
- `gh auth status` is kept only as the configured account count: no account
  name, token or scope reaches any receipt;
- frozen hashes are keyed by root and relative path; an absolute or
  escaping path and a changed file are refused;
- no receipt carries an absolute path (the temporary root, /home, /tmp);
- in step 5 the live feed gate runs even when the Pages receipt cannot be
  written, and the failure names both outcomes;
- the ledger refuses a step out of order or a replay, and --dry-run is
  refused for any step but 5 and for an existing evidence directory.
"""
import hashlib
import importlib.util
import json
import os
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('publish_execute', ROOT / '.github/scripts/publish-execute.py')
pe = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pe)

FEED_NEW = '1' * 40
FAKE_GH = r'''#!/usr/bin/env python3
import json, sys
a = sys.argv[1:]
if a[:2] == ['auth', 'status']:
    print('github.com\n  Logged in to github.com account example-one (keyring)\n  Token: gho_synthetic\n  Token scopes: example-scope')
    print('  Logged in to github.com account example-two (keyring)', file=sys.stderr)
elif a[:2] == ['run', 'list']:
    print(json.dumps([{"databaseId": 77, "workflowName": "pages-build-deployment", "status": "completed",
                       "conclusion": "success", "headSha": "%s", "url": "https://example.invalid/runs/77"}]))
elif a[:2] == ['run', 'view']:
    print(json.dumps({"status": "completed", "conclusion": "success", "headSha": "%s",
                      "jobs": [{"name": "deploy", "conclusion": "success"}], "url": "https://example.invalid/runs/77"}))
else:
    sys.exit(3)
''' % (FEED_NEW, FEED_NEW)
FAKE_VERIFIER = r'''#!/usr/bin/env python3
import json, sys
from pathlib import Path
a = sys.argv[1:]
evidence = Path(a[a.index('--evidence') + 1])
evidence.mkdir(parents=True, exist_ok=True)
(evidence / ('%s-PASS.json' % a[0])).write_text(json.dumps({"status": "PASS", "notesSHA256": a[a.index('--notes-sha256') + 1]}))
print('verified %s with record %s' % (a[0], a[a.index('--record') + 1]))
'''

failures = []


def check(ok, message):
    if not ok:
        failures.append(message)


def setup(tmp):
    bin_dir = tmp / 'bin'
    bin_dir.mkdir()
    (bin_dir / 'gh').write_text(FAKE_GH)
    (bin_dir / 'gh').chmod(0o755)
    source, feed, prep = tmp / 'source', tmp / 'feed', tmp / 'prep'
    (source / '.github/scripts').mkdir(parents=True)
    (source / '.github/scripts/verify-hosted.py').write_text(FAKE_VERIFIER)
    feed.mkdir()
    prep.mkdir()
    (prep / 'body.md').write_text('notes\n')
    (prep / 'reviewed-assets.json').write_text(json.dumps({'files': {}, 'sizes': {}}))
    body = hashlib.sha256(b'notes\n').hexdigest()
    plan = dict(version='9.9.9', repo='example/repo', ask=1, delivery=2, date='2000-01-01',
                source=str(source), feed=str(feed), prep=str(prep), releaseBranch='release/v9.9.9',
                head='2' * 40, feedOld='3' * 40, feedNew=FEED_NEW, feedTree='4' * 40,
                feedPath='updates/linux/stable.json', bodySHA256=body, feedSHA256='5' * 64,
                frozen={'prep': {'body.md': body},
                        'source': {'.github/scripts/verify-hosted.py': hashlib.sha256(FAKE_VERIFIER.encode()).hexdigest()}})
    (tmp / 'plan.json').write_text(json.dumps(plan))
    os.environ['PATH'] = str(bin_dir) + os.pathsep + os.environ['PATH']
    return plan


def receipts_text(evidence):
    return {p.name: p.read_text() for p in sorted(evidence.iterdir())}


def no_private(texts, tmp, label):
    for name, text in texts.items():
        for private in (str(tmp), '/home/', '/tmp/', 'example-one', 'example-two', 'gho_synthetic', 'example-scope'):
            check(private not in text, '%s: %s contains %r' % (label, name, private))


def main():
    # Helpers, as reviewed.
    view = {'status': 'completed', 'conclusion': 'success', 'headSha': 'h', 'jobs': [{'name': 'deploy'}]}
    receipt = pe.pages_receipt(view, 123)
    check(receipt['status'] == 'completed' and receipt['receiptStatus'] == 'PASS' and receipt['runID'] == 123
          and 'receiptStatus' not in view, 'pages_receipt does not keep the run status beside receiptStatus')
    check(pe.authentication_summary('Logged in to a\nToken: t\nLogged in to b')
          == 'Authentication status checked; configured account count: 2', 'authentication_summary count')

    with tempfile.TemporaryDirectory(prefix='pd-publish-execute-') as name:
        tmp = Path(name).resolve()
        plan = setup(tmp)

        # Step 5, dry run: Pages receipt, gate, PASS, no private text.
        evidence = tmp / 'ev-ok'
        rc = pe.main(['--plan', str(tmp / 'plan.json'), '--step', '5', '--dry-run', '--evidence', str(evidence)])
        texts = receipts_text(evidence)
        check(rc == 0, 'step 5 dry run: rc %d' % rc)
        pages = json.loads(texts.get('step5-Pages-PASS.json', '{}'))
        check(pages.get('status') == 'completed' and pages.get('receiptStatus') == 'PASS' and pages.get('runID') == 77
              and pages.get('dryRun') is True, 'step 5: Pages receipt fields: %r' % pages)
        result = json.loads(texts.get('step5-PASS.json', '{}'))
        check(result.get('receipt') == '<prep>/hosted-readback/feed-PASS.json',
              'step 5: receipt path not relative: %r' % result.get('receipt'))
        check(json.loads(texts['execution.json'])['status'] == 'COMPLETE', 'step 5: ledger not COMPLETE')
        no_private(texts, tmp, 'step 5')

        # Replay and order are refused before anything starts.
        check(pe.main(['--plan', str(tmp / 'plan.json'), '--step', '5', '--evidence', str(evidence)]) == 2,
              'a replayed step 5 was not refused')

        # The gate runs even when the Pages receipt cannot be written.
        os.remove(tmp / 'prep/hosted-readback/feed-PASS.json')
        evidence = tmp / 'ev-blocked'
        evidence.mkdir()
        (evidence / 'execution.json').write_text(json.dumps(dict(status='RUNNING', stepsCompleted=[0, 1, 2, 3, 4])))
        (evidence / 'step5-Pages-PASS.json').write_text('{}\n')     # forces the exclusive create to fail
        rc = pe.main(['--plan', str(tmp / 'plan.json'), '--step', '5', '--evidence', str(evidence)])
        fail = json.loads((evidence / 'step5-FAIL.json').read_text())
        check(rc == 1, 'blocked Pages receipt: rc %d' % rc)
        check((tmp / 'prep/hosted-readback/feed-PASS.json').exists(), 'the live feed gate did not run')
        check('Pages receipt not written' in fail['error'] and 'live feed gate PASS' in fail['error'],
              'the failure does not name both outcomes: %r' % fail['error'])
        check(json.loads((evidence / 'execution.json').read_text())['status'] == 'STOPPED', 'ledger not STOPPED')
        no_private(receipts_text(evidence), tmp, 'blocked receipt')

        # Authentication: only the count is written.
        evidence = tmp / 'ev-auth'
        evidence.mkdir()
        run = pe.Run(plan, 0, evidence)
        summary = run.run(['gh', 'auth', 'status'], auth=True)
        check(summary == 'Authentication status checked; configured account count: 2', 'auth summary: %r' % summary)
        no_private(receipts_text(evidence), tmp, 'auth')

        # Frozen hashes: relative keys; absolute, escaping and changed paths refused.
        frozen = run.frozen_hashes()
        check(set(frozen) == {'prep', 'source'} and 'body.md' in frozen['prep'], 'frozen keys: %r' % frozen)
        for bad, why in ((dict(prep={str(tmp / 'prep/body.md'): plan['bodySHA256']}), 'absolute'),
                         (dict(prep={'../prep/body.md': plan['bodySHA256']}), 'escaping'),
                         (dict(prep={'body.md': '0' * 64}), 'changed')):
            try:
                pe.Run(dict(plan, frozen=bad), 0, evidence).frozen_hashes()
                failures.append('frozen hashes accepted a %s path' % why)
            except pe.StepError:
                pass

        # --dry-run is for step 5 and a new directory only.
        for args, why in ((['--step', '4', '--dry-run', '--evidence', str(tmp / 'ev-new')], 'step 4'),
                          (['--step', '5', '--dry-run', '--evidence', str(tmp / 'ev-ok')], 'an existing directory')):
            try:
                pe.main(['--plan', str(tmp / 'plan.json')] + args)
                failures.append('--dry-run accepted ' + why)
            except SystemExit as exc:
                check(exc.code == 2, '--dry-run %s: exit %r' % (why, exc.code))
        check(not (tmp / 'ev-new').exists(), '--dry-run step 4 created its directory')

    for f in failures:
        print('FAIL:', f)
    if failures:
        return 1
    print('publish-execute: Pages receipt, account count, relative frozen hashes and paths, '
          'gate independent of the receipt, ledger and dry-run guards')
    return 0


if __name__ == '__main__':
    sys.exit(main())
