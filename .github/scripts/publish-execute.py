#!/usr/bin/env python3
"""Run one step of a frozen publication plan, once, and write its receipts.

    publish-execute.py --plan PLAN.json --step N
    publish-execute.py --plan PLAN.json --step 5 --dry-run

PLAN.json holds every per-release value: the version and repository, the
approval (ask and delivery), the publication date, the source and feed
worktrees and the preparation directory, the exact source, feed and tree
SHAs, the body and feed hashes, and the frozen input hashes.  Nothing about
a release is written in this file.  Steps follow the publication plan's
numbering:

  0  preflight: `gh auth status`, frozen hashes, assets, signatures, refs,
     tag and release absence (read-only)
  1  lightweight tag, pushed alone, read back
  2  the stable Latest release with the frozen body and the reviewed assets
  3  the hosted assets gate (verify-hosted.py assets)
  4  fast-forward gh-pages to the prepared feed commit, read back
  5  the automatic Pages run for that commit, then the live feed gate
     (verify-hosted.py feed) (read-only)

Each step runs once: the execution ledger (EVIDENCE/execution.json, status
RUNNING, stepsCompleted 0..N-1) must allow it, and every receipt is created
exclusively, never overwritten.  Any failed check writes stepN-FAIL.json and
marks the ledger STOPPED.

Receipts carry no account names, tokens, scopes or absolute paths: `gh auth
status` is kept only as the configured account count, frozen hashes are
keyed by their path within the source tree or the preparation directory,
and every path in a command line, output or error is written relative to
its root (<source>, <feed>, <prep>, <evidence>, <home>).  GitHub API
output is trimmed before it is written: a release keeps its id, name, tag,
URL, draft and prerelease flags, publication time, body hash and each
asset's id, name, size, digest and download URL; a workflow run keeps its
id, name, head_sha, html_url, status and conclusion.  Owner, author and uploader
objects never reach a receipt, and any receipt that would carry a key
naming a login or an email address is refused before it is written (the
step then fails).  A failed command keeps its error: output it cannot trim
that would carry such keys is written as its size and hash.  In step 5 the
Pages receipt and the live feed gate are independent: the gate runs even if
writing the Pages receipt fails, and the step then fails naming both.

--dry-run is accepted only for step 5, which writes nothing to the network:
the evidence directory must be new, the ledger is created there as if steps
0-4 had passed, and every receipt says dryRun true.
"""
import argparse
import datetime
import hashlib
import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path

PLAN_FIELDS = ('version', 'repo', 'ask', 'delivery', 'date', 'source', 'feed',
               'prep', 'releaseBranch', 'head', 'feedOld', 'feedNew',
               'feedTree', 'feedPath', 'bodySHA256', 'feedSHA256', 'frozen')


class StepError(RuntimeError):
    pass


def require(ok, message):
    if not ok:
        raise StepError(message)


def now():
    return datetime.datetime.now(datetime.timezone.utc).isoformat()


def sha(path):
    h = hashlib.sha256()
    with Path(path).open('rb') as f:
        for block in iter(lambda: f.read(1 << 20), b''):
            h.update(block)
    return h.hexdigest()


def pages_receipt(view, run_id):
    """Keep the run's own status/conclusion beside the receipt's status."""
    return dict(view, receiptStatus='PASS', runID=run_id)


def authentication_summary(text):
    """Keep a count only: never account names, token or scope lines."""
    count = len(re.findall(r'Logged in to', text, re.IGNORECASE))
    return 'Authentication status checked; configured account count: ' + str(count)


ACCOUNT_KEY = re.compile(r'login|e-?mail', re.IGNORECASE)
ACCOUNT_KEY_TEXT = re.compile(r'"[^"]*(?:login|e-?mail)[^"]*"\s*:', re.IGNORECASE)


def account_keys(value, where='$'):
    """Paths of keys naming a login or an email address, also inside JSON text."""
    found = []
    if isinstance(value, dict):
        for k, v in value.items():
            here = '%s.%s' % (where, k)
            if ACCOUNT_KEY.search(str(k)):
                found.append(here)
            found += account_keys(v, here)
    elif isinstance(value, list):
        for i, v in enumerate(value):
            found += account_keys(v, '%s[%d]' % (where, i))
    elif isinstance(value, str):
        parsed = None
        if value.lstrip()[:1] in ('{', '['):
            try:
                parsed = json.loads(value)
            except ValueError:
                pass
        if parsed is not None:
            found += account_keys(parsed, where)
        elif ACCOUNT_KEY_TEXT.search(value):
            # Truncated JSON, or a JSON fragment inside other text.
            found.append(where)
    return found


def withheld(text):
    """Command output that would carry account fields, kept as size and hash."""
    data = text.encode()
    return 'withheld (account fields): %d bytes, sha256 %s' % (len(data), hashlib.sha256(data).hexdigest())


def trim_release(text):
    """A release as the receipts need it: no author or uploader objects."""
    r = json.loads(text)
    keep = {k: r.get(k) for k in ('id', 'name', 'tag_name', 'html_url', 'draft', 'prerelease', 'published_at')}
    keep['bodySHA256'] = hashlib.sha256((r.get('body') or '').encode()).hexdigest()
    keep['assets'] = [{k: a.get(k) for k in ('id', 'name', 'size', 'digest', 'browser_download_url')}
                      for a in r.get('assets', [])]
    return json.dumps(keep, indent=2)


def trim_runs(text):
    """Workflow runs as the receipts need them: no actor or head-commit author."""
    r = json.loads(text)
    return json.dumps({'workflow_runs': [{k: w.get(k) for k in ('id', 'name', 'head_sha', 'html_url', 'status',
                                                                 'conclusion')}
                                         for w in r.get('workflow_runs', [])]}, indent=2)


def refs(text):
    return dict((line.split()[1], line.split()[0]) for line in text.splitlines() if line.strip())


class Run:
    def __init__(self, plan, step, evidence, dry_run=False):
        self.plan, self.step, self.dry_run = plan, step, dry_run
        self.source = Path(plan['source']).resolve()
        self.feed = Path(plan['feed']).resolve()
        self.prep = Path(plan['prep']).resolve()
        self.evidence = Path(evidence).resolve()
        self.readback = self.prep / plan.get('hostedReadback', 'hosted-readback')
        self.ledger = self.evidence / 'execution.json'
        self.counter = 0
        roots = [(self.evidence, '<evidence>'), (self.readback, '<prep>/' + plan.get('hostedReadback', 'hosted-readback')),
                 (self.prep, '<prep>'), (self.source, '<source>'), (self.feed, '<feed>')]
        home = os.environ.get('HOME')
        if home and len(home) > 1:
            roots.append((Path(home).resolve(), '<home>'))
        # Longest first, so a root inside another is named by itself.
        self.roots = sorted(((str(p), name) for p, name in roots), key=lambda r: -len(r[0]))

    # Receipts -------------------------------------------------------------
    def scrub(self, value):
        if isinstance(value, dict):
            return {k: self.scrub(v) for k, v in value.items()}
        if isinstance(value, list):
            return [self.scrub(v) for v in value]
        if isinstance(value, Path):
            value = str(value)
        if isinstance(value, str):
            for path, name in self.roots:
                value = value.replace(path, name)
        return value

    def base(self, **fields):
        receipt = dict(step=self.step, time=now(), ask=self.plan['ask'], delivery=self.plan['delivery'])
        if self.dry_run:
            receipt['dryRun'] = True
        receipt.update(fields)
        return receipt

    def write(self, name, obj):
        obj = self.scrub(obj)
        found = account_keys(obj)
        require(not found, 'Receipt %s refused: account fields %s' % (name, ', '.join(found[:5])))
        with (self.evidence / name).open('x') as f:
            json.dump(obj, f, indent=2)
            f.write('\n')
            f.flush()
            os.fsync(f.fileno())

    def load_state(self):
        return json.loads(self.ledger.read_text())

    def save_state(self, state):
        tmp = self.ledger.with_suffix('.tmp')
        tmp.write_text(json.dumps(self.scrub(state), indent=2) + '\n')
        os.replace(tmp, self.ledger)

    # Commands -------------------------------------------------------------
    def run(self, args, cwd=None, expected=0, env=None, auth=False, keep=None):
        self.counter += 1
        argv = [str(a) for a in args]
        r = subprocess.run(argv, cwd=str(cwd or self.source), env=env, capture_output=True,
                           text=True, timeout=1800)
        out, err = r.stdout, r.stderr
        written, failed = out, r.returncode != expected
        if auth:
            out, err = authentication_summary(out + '\n' + err), ''
            written = out
        elif keep is not None and not failed:
            written = keep(out)
        elif failed:
            # A failed command keeps its error: output that cannot be trimmed
            # and would carry account fields is written as size and hash, so
            # the step fails on the command, not on a refused receipt.
            if keep is not None:
                try:
                    written = keep(out)
                except (ValueError, TypeError, AttributeError, KeyError):
                    pass
            if account_keys(written):
                written = withheld(out)
            if account_keys(err):
                err = withheld(err)
        self.write('step%d-command%02d.json' % (self.step, self.counter),
                   dict(argv=argv, time=now(), returncode=r.returncode, stdout=written, stderr=err))
        require(r.returncode == expected,
                'Command %d failed: exit %d: %s' % (self.counter, r.returncode, self.scrub(err[-2000:])))
        return out

    def api(self, path, keep):
        return json.loads(self.run(['gh', 'api', 'repos/%s/%s' % (self.plan['repo'], path)], keep=keep))

    def verifier(self, phase):
        p = self.plan
        return self.run(['python3', self.source / '.github/scripts/verify-hosted.py', phase,
                         '--version', p['version'], '--record', self.prep / p.get('record', 'reviewed-assets.json'),
                         '--notes', self.prep / p.get('notes', 'body.md'), '--notes-sha256', p['bodySHA256'],
                         '--anchor', self.prep / p.get('anchor', 'public-anchor.json'),
                         '--evidence', self.readback, '--repo', p['repo']])

    def date_guard(self):
        require(now()[:10] == self.plan['date'], 'UTC date outside the approved window')

    def feed_commit_checks(self):
        p = self.plan
        require(self.run(['git', 'rev-parse', 'HEAD', 'HEAD^', 'HEAD^{tree}'], cwd=self.feed).splitlines()
                == [p['feedNew'], p['feedOld'], p['feedTree']], 'Feed commit mismatch')
        require(self.run(['git', 'status', '--porcelain=v1'], cwd=self.feed) == '', 'Feed dirty')
        require(self.run(['git', 'diff-tree', '--no-commit-id', '--name-only', '-r', 'HEAD'], cwd=self.feed).strip()
                == p['feedPath'], 'Feed paths mismatch')
        live = self.feed / p['feedPath']
        require(sha(live) == p['feedSHA256']
                and live.read_bytes() == (self.prep / p.get('signedFeed', 'signed-site/' + p['feedPath'])).read_bytes(),
                'Feed bytes mismatch')

    def frozen_hashes(self):
        """Check every frozen input; return them keyed by root and relative path."""
        found = {}
        for root_name, entries in sorted(self.plan['frozen'].items()):
            root = {'source': self.source, 'prep': self.prep}.get(root_name)
            require(root is not None, 'Unknown frozen root: ' + root_name)
            for rel, digest in sorted(entries.items()):
                require(not Path(rel).is_absolute() and '..' not in Path(rel).parts,
                        'Frozen path must be relative to its root: ' + rel)
                require(sha(root / rel) == digest, 'Frozen hash mismatch: %s/%s' % (root_name, rel))
                found.setdefault(root_name, {})[rel] = digest
        return found

    # Steps ----------------------------------------------------------------
    def step0(self, result, inv):
        p = self.plan
        auth = self.run(['gh', 'auth', 'status'], auth=True)
        require(not auth.endswith(': 0'), 'No configured GitHub account')
        self.date_guard()
        frozen = self.frozen_hashes()
        assets = self.prep / 'assets'
        require({x.name for x in assets.iterdir()} == set(inv['files']), 'Asset set mismatch')
        for name, digest in inv['files'].items():
            require(sha(assets / name) == digest and (assets / name).stat().st_size == inv['sizes'][name],
                    'Asset mismatch: ' + name)
        checks = {}
        for line in (assets / 'SHA256SUMS').read_text().splitlines():
            m = re.fullmatch(r'([0-9a-f]{64})  (.+)', line)
            require(m is not None, 'Bad checksum line')
            checks[m[2]] = m[1]
        require(checks == {n: h for n, h in inv['files'].items() if n != 'SHA256SUMS'}, 'Checksum mismatch')
        key = json.loads((self.prep / p.get('anchor', 'public-anchor.json')).read_text())['publicEDKey']
        feed_asset = 'PerformanceDashboard-%s-x86_64.update-feed.json' % p['version']
        signature = self.run(['python3', self.source / 'scripts/sign-update-feed.py', '--verify', assets / feed_asset, assets],
                             env={'PATH': os.defpath, 'UPDATE_ED_PUBLIC_KEY': key})
        require(self.run(['git', 'rev-parse', 'HEAD']).strip() == p['head'], 'Source HEAD mismatch')
        require(self.run(['git', 'status', '--porcelain=v1']) == '', 'Source dirty')
        origin = self.run(['git', 'remote', 'get-url', '--push', 'origin']).strip()
        require(origin in ('git@github.com:%s.git' % p['repo'], 'https://github.com/%s.git' % p['repo'],
                           'https://github.com/' + p['repo']), 'Unexpected origin URL')
        tag = 'refs/tags/v' + p['version']
        branch = 'refs/heads/' + p['releaseBranch']
        remote = refs(self.run(['git', 'ls-remote', 'origin', branch, 'refs/heads/gh-pages', tag]))
        require(remote == {branch: p['head'], 'refs/heads/gh-pages': p['feedOld']}, 'Remote refs mismatch')
        require(self.run(['git', 'for-each-ref', '--format=%(refname)', tag]) == '', 'Local tag exists')
        absent = self.run(['gh', 'api', '--include', 'repos/%s/releases/tags/v%s' % (p['repo'], p['version'])], expected=1)
        require(re.search(r'^HTTP/\S+ 404\b', absent, re.M) is not None, 'Release absence not HTTP 404')
        self.feed_commit_checks()
        result.update(filteredAuthentication=auth, frozenHashes=frozen, inventory=inv, signature=signature,
                      remoteRefs=remote, origin=origin, releaseHTTP=404, tagAbsent=True)

    def step1(self, result, inv):
        p = self.plan
        tag = 'refs/tags/v' + p['version']
        self.run(['git', '-c', 'tag.gpgSign=false', 'tag', 'v' + p['version'], p['head']])
        self.run(['git', '-c', 'push.followTags=false', 'push', 'origin', tag + ':' + tag])
        local = self.run(['git', 'rev-parse', tag]).strip()
        remote = refs(self.run(['git', 'ls-remote', 'origin', tag]))
        kind = self.run(['git', 'cat-file', '-t', tag]).strip()
        require(local == p['head'] and remote == {tag: p['head']} and kind == 'commit', 'Tag readback mismatch')
        result.update(tagObject=local, objectType=kind, remote=remote)

    def step2(self, result, inv):
        p = self.plan
        self.date_guard()
        title = 'Performance Dashboard v' + p['version']
        self.run(['gh', 'release', 'create', 'v' + p['version'], '--repo', p['repo'], '--verify-tag', '--title', title,
                  '--notes-file', self.prep / p.get('notes', 'body.md'), '--latest', '--draft=false',
                  '--prerelease=false'] + [self.prep / 'assets' / n for n in inv['files']])
        release = self.api('releases/tags/v' + p['version'], trim_release)
        latest = self.api('releases/latest', trim_release)
        require(release['id'] == latest['id'] and not release['draft'] and not release['prerelease']
                and release['tag_name'] == 'v' + p['version'] and release['name'] == title, 'Release metadata mismatch')
        require(hashlib.sha256(release['body'].encode()).hexdigest() == p['bodySHA256'], 'Release body mismatch')
        assets = release['assets']
        require(len(assets) == len(inv['files']) and {a['name'] for a in assets} == set(inv['files']),
                'Hosted asset set mismatch')
        for a in assets:
            require(a['size'] == inv['sizes'][a['name']] and a['digest'] == 'sha256:' + inv['files'][a['name']],
                    'Hosted digest mismatch')
        result.update(releaseID=release['id'], url=release['html_url'], stableLatest=True, bodySHA256=p['bodySHA256'],
                      assets=[{k: a.get(k) for k in ('id', 'name', 'size', 'digest', 'browser_download_url')} for a in assets])

    def step3(self, result, inv):
        require(not self.readback.exists(), 'Hosted evidence already exists')
        self.verifier('assets')
        receipt = self.readback / 'assets-PASS.json'
        data = json.loads(receipt.read_text())
        require(data['status'] == 'PASS' and data['notesSHA256'] == self.plan['bodySHA256'], 'Hosted assets PASS mismatch')
        result.update(assetsPASS=data, receipt=receipt, receiptSHA256=sha(receipt))

    def step4(self, result, inv):
        p = self.plan
        prior = json.loads((self.evidence / 'step3-PASS.json').read_text())
        require(sha(self.readback / 'assets-PASS.json') == prior['receiptSHA256'], 'Assets PASS changed')
        self.feed_commit_checks()
        feed_asset = 'PerformanceDashboard-%s-x86_64.update-feed.json' % p['version']
        require((self.feed / p['feedPath']).read_bytes() == (self.prep / 'assets' / feed_asset).read_bytes(),
                'Feed bytes differ from the signed feed asset')
        before = refs(self.run(['git', 'ls-remote', 'origin', 'refs/heads/gh-pages']))
        require(before == {'refs/heads/gh-pages': p['feedOld']}, 'Remote gh-pages moved')
        self.run(['git', '-c', 'push.followTags=false', 'push', 'origin', p['feedNew'] + ':refs/heads/gh-pages'])
        after = refs(self.run(['git', 'ls-remote', 'origin', 'refs/heads/gh-pages']))
        require(after == {'refs/heads/gh-pages': p['feedNew']}, 'Feed push readback mismatch')
        result.update(before=before, after=after, commit=p['feedNew'], parent=p['feedOld'], tree=p['feedTree'],
                      onlyPath=p['feedPath'], feedSHA256=p['feedSHA256'])

    def step5(self, result, inv, poll=20, wait=1200):
        p = self.plan
        new = p['feedNew']
        runs = json.loads(self.run(['gh', 'run', 'list', '--repo', p['repo'], '--commit', new, '--json',
                                    'databaseId,workflowName,status,conclusion,headSha,url']))
        if not runs:
            runs = [dict(databaseId=r['id'], workflowName=r['name'], headSha=r['head_sha'], url=r['html_url'])
                    for r in self.api('actions/runs?per_page=30', trim_runs)['workflow_runs'] if r['head_sha'] == new]
        matches = [r for r in runs if r['headSha'] == new and 'pages' in r['workflowName'].lower()]
        require(len(matches) == 1, 'Missing or ambiguous Pages deployment')
        rid = matches[0]['databaseId']
        deadline = time.monotonic() + wait
        while True:
            view = json.loads(self.run(['gh', 'run', 'view', str(rid), '--repo', p['repo'], '--json',
                                        'status,conclusion,headSha,jobs,url']))
            require(view['headSha'] == new, 'Pages head mismatch')
            if view['status'] == 'completed':
                require(view['conclusion'] == 'success', 'Pages deployment failed')
                break
            require(time.monotonic() < deadline, 'Pages wait timed out')
            print('Waiting read-only for Pages run %s' % rid, flush=True)
            time.sleep(poll)
        # The Pages receipt and the live feed gate are independent: the gate
        # runs whether or not the receipt could be written.
        receipt_error = None
        try:
            self.write('step5-Pages-PASS.json', self.base(**pages_receipt(view, rid)))
        except Exception as exc:    # noqa: BLE001 - reported with the gate's result
            receipt_error = 'Pages receipt not written: %s' % exc
        gate_error = None
        try:
            self.verifier('feed')
            feed = self.readback / 'feed-PASS.json'
            data = json.loads(feed.read_text())
            require(data['status'] == 'PASS', 'Feed PASS mismatch')
        except Exception as exc:    # noqa: BLE001
            gate_error = 'Live feed gate: %s' % exc
        errors = [e for e in (receipt_error, gate_error) if e]
        require(not errors, '; '.join(errors) + ('' if gate_error else '; live feed gate PASS'))
        result.update(pagesRunID=rid, feedPASS=data, receipt=feed, receiptSHA256=sha(feed))

    def execute(self):
        state = self.load_state()
        require(state.get('status') == 'RUNNING' and state.get('stepsCompleted') == list(range(self.step)),
                'Ledger blocks execution')
        self.write('step%d-STARTED.json' % self.step, self.base())
        try:
            result = self.base(status='PASS')
            inv = json.loads((self.prep / self.plan.get('record', 'reviewed-assets.json')).read_text())
            getattr(self, 'step%d' % self.step)(result, inv)
            self.write('step%d-PASS.json' % self.step, result)
            state['stepsCompleted'].append(self.step)
            if self.step == 5:
                state['status'] = 'COMPLETE'
            self.save_state(state)
            print(json.dumps(self.scrub(result), indent=2))
            return 0
        except Exception as exc:    # noqa: BLE001 - every failure is a receipt
            fail = self.base(status='FAIL', error=str(exc))
            try:
                self.write('step%d-FAIL.json' % self.step, fail)
            finally:
                state['status'], state['failure'] = 'STOPPED', self.scrub(fail)
                self.save_state(state)
            print(json.dumps(self.scrub(fail)), flush=True)
            return 1


def load_plan(path):
    plan = json.loads(Path(path).read_text())
    missing = [f for f in PLAN_FIELDS if f not in plan]
    if missing:
        raise SystemExit('plan is missing: ' + ', '.join(missing))
    return plan


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--plan', required=True, type=Path)
    parser.add_argument('--step', required=True, type=int, choices=range(6))
    parser.add_argument('--evidence', type=Path, help='default: PREP/execution-evidence')
    parser.add_argument('--dry-run', action='store_true', help='step 5 only: read-only, into a new evidence directory')
    args = parser.parse_args(argv)
    plan = load_plan(args.plan)
    evidence = args.evidence or Path(plan['prep']) / 'execution-evidence'
    if args.dry_run:
        if args.step != 5:
            parser.error('--dry-run is only for step 5, the read-only step')
        if evidence.exists():
            parser.error('--dry-run needs a new evidence directory')
        evidence.mkdir(parents=True)
        (evidence / 'execution.json').write_text(json.dumps(
            dict(status='RUNNING', stepsCompleted=[0, 1, 2, 3, 4], dryRun=True), indent=2) + '\n')
    try:
        return Run(plan, args.step, evidence, dry_run=args.dry_run).execute()
    except StepError as exc:    # the ledger refused the step: nothing was started
        print('publish-execute: %s' % exc, file=sys.stderr)
        return 2


if __name__ == '__main__':
    sys.exit(main())
