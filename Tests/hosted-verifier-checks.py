#!/usr/bin/env python3
"""Offline mutation checks for hosted verification and the version-literal gate."""
import copy
import hashlib
import importlib.util
import io
import json
import os
import re
from pathlib import Path
import struct
import shutil
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parents[1]


def module(name, file):
    spec = importlib.util.spec_from_file_location(name, ROOT / '.github/scripts' / file)
    result = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(result)
    return result


verify = module('hosted_verifier', 'verify-hosted.py')
gate = module('version_literals', 'check-version-literals.py')


class HostedChecks(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='pd-hosted-check-')
        self.addCleanup(self.temp.cleanup)
        self.work = Path(self.temp.name)

    def fixture(self, version, arch='x86_64', icon=False):
        names, feed = verify.filenames(version, arch)
        staged = self.work / ('stage-' + version + '-' + arch)
        staged.mkdir()
        icon_name = f'PerformanceDashboard-{version}-{arch}.icon.png'
        if icon:
            names = names | {icon_name}
        for name in names - {'SHA256SUMS'}:
            (staged / name).write_bytes(('synthetic ' + name).encode())
        download = f'https://github.com/owner/project/releases/download/v{version}/'
        image = f'PerformanceDashboard-{version}-{arch}.AppImage'
        def payload(name):
            entry = dict(name=name, sha256=verify.sha(staged / name), sizeBytes=(staged / name).stat().st_size)
            return dict(entry, url=download + name) if icon else entry
        asset = dict(payload(image), backend='appimage',
            platform='linux-x64' if arch == 'x86_64' else 'linux-arm64', zsync=payload(image + '.zsync'))
        package = dict(version=version)
        if icon:
            (staged / icon_name).write_bytes(b'\x89PNG\r\n\x1a\n' + struct.pack('>I', 13) + b'IHDR'
                                             + struct.pack('>IIBBBBB', 128, 128, 8, 6, 0, 0, 0) + b'\0\0\0\0')
            package['icon'] = dict(name=icon_name, url=download + icon_name, sha256=verify.sha(staged / icon_name),
                                   width=128, height=128)
        (staged / feed).write_text(json.dumps(dict(package=package, channel='stable', architecture=arch,
            releases=[dict(version=version, tag='v' + version, assets=[asset])])))
        sums = ''.join(verify.sha(staged / n) + '  ' + n + '\n' for n in sorted(names - {'SHA256SUMS'}))
        (staged / 'SHA256SUMS').write_text(sums)
        record = dict(files={n: verify.sha(staged / n) for n in names}, sizes={n: (staged / n).stat().st_size for n in names})
        record_path = self.work / ('record-' + version + '-' + arch)
        record_path.write_text(json.dumps(record))
        notes = self.work / 'notes.md'
        notes.write_bytes(b'exact reviewed body\n')
        args = SimpleNamespace(version=version, arch=arch, repo='owner/project', evidence=self.work / ('evidence-' + version + '-' + arch),
            notes=notes, notes_sha256=verify.sha(notes), anchor=self.work / 'public.json', feed_url='https://example.invalid/stable.json')
        release = dict(id=1, tag_name='v'+version, name='Performance Dashboard v'+version, draft=False, prerelease=False,
            html_url='https://example.invalid/release', body=notes.read_text(), assets=[dict(name=n, size=record['sizes'][n]) for n in names])
        return args, record, feed, staged, release, record_path

    def publish_checks(self, args, record, feed, staged, release, signature=None):
        def download(command, **kwargs):
            self.assertEqual(command[:3], ['gh', 'release', 'download'])
            self.assertEqual(command[3], 'v' + args.version)
            self.assertNotIn('--clobber', command)
            self.assertEqual(set(command[i+1] for i, value in enumerate(command) if value == '--pattern'), set(record['files']))
            shutil.copytree(staged, Path(command[command.index('--dir')+1]))
        with patch.object(verify, 'api', side_effect=[release, dict(id=release['id'])]), \
             patch.object(verify.subprocess, 'run', side_effect=download), \
             patch.object(verify, 'signature', side_effect=signature) as signed:
            feeds = feed if isinstance(feed, dict) else {args.arch: feed}
            result = verify.assets(args, record, feeds)
            self.assertEqual([call.args[0].name for call in signed.call_args_list], list(feeds.values()))
            return result

    def test_feed_icon_is_a_reviewed_published_asset(self):
        args, record, feed, staged, release, record_path = self.fixture('0.1.19', icon=True)
        self.assertEqual(verify.inventory(record_path, '0.1.19'), (record, {'x86_64': feed}))
        result = self.publish_checks(args, record, feed, staged, release)
        self.assertIn('PerformanceDashboard-0.1.19-x86_64.icon.png', result['files'])
        original = json.loads((staged / feed).read_text())
        for field, bad in [('sha256', '0' * 64), ('url', 'https://example.invalid/icon.png'), ('width', 256)]:
            changed = copy.deepcopy(original)
            changed['package']['icon'][field] = bad
            (staged / feed).write_text(json.dumps(changed))
            self.rehash(staged, record, release)
            with self.assertRaisesRegex(ValueError, 'package.icon'):
                verify.local_assets(staged, record, '0.1.19', args.anchor)
        changed = copy.deepcopy(original)
        del changed['package']['icon']
        (staged / feed).write_text(json.dumps(changed))
        self.rehash(staged, record, release)
        with self.assertRaisesRegex(ValueError, 'package.icon'):
            verify.local_assets(staged, record, '0.1.19', args.anchor)

    def test_feed_icon_without_a_reviewed_asset_refuses(self):
        args, record, feed, staged, release, record_path = self.fixture('0.1.19', icon=True)
        icon = 'PerformanceDashboard-0.1.19-x86_64.icon.png'
        (staged / icon).unlink()
        del record['files'][icon], record['sizes'][icon]
        self.rehash(staged, record)
        with self.assertRaisesRegex(ValueError, 'unreviewed asset'):
            verify.local_assets(staged, record, '0.1.19', args.anchor)

    def test_versions_derive_every_asset_and_live_feed_lookup(self):
        for version in ('0.1.8', '0.1.9', '0.2.0'):
            args, record, feed, staged, release, path = self.fixture(version)
            self.assertEqual(verify.inventory(path, version), (record, {args.arch: feed}))
            self.assertEqual(self.publish_checks(args, record, feed, staged, release)['status'], 'PASS')
            with patch.object(verify, 'signature') as signed, \
                 patch.object(verify.urllib.request, 'urlopen', return_value=io.BytesIO((staged/feed).read_bytes())):
                self.assertEqual(verify.live_feed(args, record, {args.arch: feed})['SHA256'], record['files'][feed])
                self.assertEqual(signed.call_args_list[0].args[0].name, feed)

    def test_aarch64_inventory_assets_and_feed_are_arch_bound(self):
        args, record, feed, staged, release, path = self.fixture('0.2.0', 'aarch64')
        self.assertEqual(verify.inventory(path, args.version, args.arch), (record, {args.arch: feed}))
        self.assertIn('-aarch64.update-feed.json', feed)
        with self.assertRaises(ValueError): verify.inventory(path, args.version)
        self.publish_checks(args, record, feed, staged, release)
        with patch.object(verify, 'signature'), patch.object(verify.urllib.request, 'urlopen', return_value=io.BytesIO((staged/feed).read_bytes())):
            self.assertEqual(verify.live_feed(args, record, {args.arch: feed})['arch'], 'aarch64')
        for unsafe in ('../aarch64', 'arm64', 'x86_64/../../bad'):
            with self.assertRaises(ValueError): verify.filenames(args.version, unsafe)

    def combined_fixture(self):
        xargs, _, xfeed, xstage, _, _ = self.fixture('0.2.0')
        _, _, afeed, astage, _, _ = self.fixture('0.2.0', 'aarch64')
        stage = self.work / 'combined'
        stage.mkdir()
        for source in (xstage, astage):
            for path in source.iterdir():
                if path.name != 'SHA256SUMS':
                    shutil.copy2(path, stage / path.name)
        sums = ''.join(verify.sha(path) + '  ' + path.name + '\n' for path in sorted(stage.iterdir()))
        (stage / 'SHA256SUMS').write_text(sums)
        record = dict(files={p.name: verify.sha(p) for p in stage.iterdir()},
                      sizes={p.name: p.stat().st_size for p in stage.iterdir()})
        path = self.work / 'combined-record.json'
        path.write_text(json.dumps(record))
        xargs.arch = ['x86_64', 'aarch64']
        xargs.evidence = self.work / 'combined-evidence'
        xargs.feed_url = ['x86_64=https://example.invalid/x64.json',
                          'aarch64=https://example.invalid/arm64.json']
        release = dict(id=7, tag_name='v' + xargs.version,
            name='Performance Dashboard v' + xargs.version, draft=False, prerelease=False,
            html_url='https://example.invalid/release', body=xargs.notes.read_text(),
            assets=[dict(name=n, size=size) for n, size in record['sizes'].items()])
        return xargs, record, dict(x86_64=xfeed, aarch64=afeed), stage, release, path

    def test_combined_inventory_checksum_signatures_and_live_endpoints(self):
        args, record, feeds, stage, release, path = self.combined_fixture()
        self.assertEqual(len(record['files']), 11)  # Three shared, four per arch.
        self.assertEqual(verify.inventory(path, args.version, reversed(args.arch)), (record, feeds))
        with self.assertRaises(ValueError):
            verify.inventory(path, args.version)  # Cannot silently select one arch.
        result = self.publish_checks(args, record, feeds, stage, release)
        self.assertEqual(result['arches'], ['x86_64', 'aarch64'])
        requests = []
        def fetch(request, timeout):
            requests.append(request.full_url)
            arch = 'x86_64' if request.full_url.endswith('x64.json') else 'aarch64'
            return io.BytesIO((stage / feeds[arch]).read_bytes())
        with patch.object(verify, 'signature') as signatures, \
             patch.object(verify.urllib.request, 'urlopen', side_effect=fetch):
            result = verify.live_feed(args, record, feeds)
        self.assertEqual(requests, ['https://example.invalid/x64.json', 'https://example.invalid/arm64.json'])
        self.assertEqual(len(signatures.call_args_list), 4)  # Retained + live, both arches.
        self.assertEqual(result['feeds']['aarch64']['SHA256'], record['files'][feeds['aarch64']])
        self.assertTrue((args.evidence / 'live-stable-x86_64.json').is_file())
        self.assertTrue((args.evidence / 'live-stable-aarch64.json').is_file())
        with patch.object(verify, 'signature'), self.assertRaisesRegex(ValueError, 'Feed already verified'):
            verify.live_feed(args, record, feeds)

    def test_combined_second_signature_or_live_mismatch_never_passes(self):
        args, record, feeds, stage, release, _ = self.combined_fixture()
        with self.assertRaises(subprocess.CalledProcessError):
            self.publish_checks(args, record, feeds, stage, release,
                iter([None, subprocess.CalledProcessError(1, ['verify'])]))
        self.assertFalse((args.evidence / 'assets-PASS.json').exists())
        shutil.rmtree(args.evidence)
        self.publish_checks(args, record, feeds, stage, release)
        # A valid first endpoint cannot hide the second endpoint serving x86 bytes.
        data = (stage / feeds['x86_64']).read_bytes()
        with patch.object(verify, 'signature'), \
             patch.object(verify.urllib.request, 'urlopen', side_effect=[io.BytesIO(data), io.BytesIO(data)]):
            with self.assertRaisesRegex(ValueError, 'Live feed bytes differ: aarch64'):
                verify.live_feed(args, record, feeds)
        self.assertFalse((args.evidence / 'feed-PASS.json').exists())

    def test_combined_inventory_and_checksums_refuse_missing_or_extra_names(self):
        args, record, feeds, stage, release, path = self.combined_fixture()
        for names in (['x86_64', 'x86_64'], [], ['arm64']):
            with self.assertRaises(ValueError): verify.inventory(path, args.version, names)
        bad = copy.deepcopy(record)
        del bad['files'][feeds['aarch64']]
        path.write_text(json.dumps(bad))
        with self.assertRaises(ValueError): verify.inventory(path, args.version, args.arch)
        # Rehashing the checksum file does not bless a missing ARM checksum entry.
        sums = stage / 'SHA256SUMS'
        sums.write_text(''.join(line + '\n' for line in sums.read_text().splitlines()
                               if not line.endswith(feeds['aarch64'])))
        record['files']['SHA256SUMS'] = verify.sha(sums)
        record['sizes']['SHA256SUMS'] = sums.stat().st_size
        for asset in release['assets']:
            asset['size'] = record['sizes'][asset['name']]
        with self.assertRaisesRegex(ValueError, 'SHA256SUMS differs'):
            self.publish_checks(args, record, feeds, stage, release)
        self.assertFalse((args.evidence / 'assets-PASS.json').exists())

    def test_explicit_distinct_multiarch_feed_urls_and_legacy_default(self):
        args = SimpleNamespace(arch='x86_64', feed_url=None)
        self.assertEqual(verify.feed_urls(args), {'x86_64': verify.DEFAULT_FEED})
        args.arch = 'aarch64'
        with self.assertRaises(ValueError): verify.feed_urls(args)
        args.feed_url = 'https://example.invalid/arm64.json'
        self.assertEqual(verify.feed_urls(args), {'aarch64': args.feed_url})
        args.arch = ['x86_64', 'aarch64']
        for values in (None, ['https://example.invalid/stable.json'],
                       ['x86_64=https://example.invalid/a', 'aarch64=https://example.invalid/a'],
                       ['x86_64=https://example.invalid/a', 'x86_64=https://example.invalid/b'],
                       ['x86_64=https://example.invalid/a', 'aarch64=file:///tmp/feed']):
            args.feed_url = values
            with self.assertRaises(ValueError): verify.feed_urls(args)

    def test_repeated_arch_cli_selects_one_combined_verification(self):
        args, record, feeds, _, _, path = self.combined_fixture()
        argv = ['verify-hosted.py', 'assets', '--version', args.version,
                '--arch', 'aarch64', '--arch', 'x86_64', '--record', str(path),
                '--notes', str(args.notes), '--notes-sha256', args.notes_sha256,
                '--anchor', str(args.anchor), '--evidence', str(args.evidence)]
        with patch.object(sys, 'argv', argv), patch.object(verify, 'assets', return_value={'status': 'PASS'}) as assets, \
             patch('sys.stdout', new_callable=io.StringIO):
            verify.main()
        self.assertEqual(assets.call_count, 1)
        actual, actual_record, actual_feeds = assets.call_args.args
        self.assertEqual(actual.arch, ['x86_64', 'aarch64'])
        self.assertEqual((actual_record, actual_feeds), (record, feeds))

    def test_feed_architecture_and_payload_mutations_refuse_before_signature(self):
        args, record, feeds, stage, _, _ = self.combined_fixture()
        for arch in args.arch:
            original = json.loads((stage / feeds[arch]).read_text())
            other = 'aarch64' if arch == 'x86_64' else 'x86_64'
            for mutation in ('architecture', 'missing-architecture', 'platform', 'image', 'zsync', 'extra-asset', 'hash'):
                with self.subTest(arch=arch, mutation=mutation):
                    data = copy.deepcopy(original)
                    asset = data['releases'][0]['assets'][0]
                    if mutation == 'architecture': data['architecture'] = other
                    if mutation == 'missing-architecture': del data['architecture']
                    if mutation == 'platform': asset['platform'] = 'linux-arm64' if arch == 'x86_64' else 'linux-x64'
                    if mutation == 'image': asset['name'] = asset['name'].replace(arch, other)
                    if mutation == 'zsync': asset['zsync']['name'] = asset['zsync']['name'].replace(arch, other)
                    if mutation == 'extra-asset': data['releases'][0]['assets'].append(copy.deepcopy(asset))
                    if mutation == 'hash': asset['zsync']['sha256'] = '0' * 64
                    with self.assertRaises(ValueError): verify.feed_binding(data, record, args.version, arch)
        # Historical single-x86 feeds use platform/names but have no root architecture.
        data = json.loads((stage / feeds['x86_64']).read_text())
        del data['architecture']
        verify.feed_binding(data, record, args.version, 'x86_64', legacy_x86=True)
        data['architecture'] = 'aarch64'
        with self.assertRaises(ValueError): verify.feed_binding(data, record, args.version, 'x86_64', legacy_x86=True)

    def rehash(self, stage, record, release=None):
        sums = stage / 'SHA256SUMS'
        sums.write_text(''.join(verify.sha(p) + '  ' + p.name + '\n'
                               for p in sorted(stage.iterdir()) if p.name != 'SHA256SUMS'))
        for p in stage.iterdir():
            record['files'][p.name] = verify.sha(p)
            record['sizes'][p.name] = p.stat().st_size
        if release:
            for asset in release['assets']: asset['size'] = record['sizes'][asset['name']]

    def test_real_released_shape_has_narrow_legacy_binding(self):
        data = json.loads((ROOT / 'Tests/fixtures/hosted-v018-feed.json').read_text())
        self.assertNotIn('architecture', data)
        asset = data['releases'][0]['assets'][0]
        payloads = [asset, asset['zsync']]
        record = dict(files={p['name']: p['sha256'] for p in payloads},
                      sizes={p['name']: p['sizeBytes'] for p in payloads})
        self.assertTrue(verify.feed_binding(data, record, '0.1.8', 'x86_64', legacy_x86=True))
        with self.assertRaisesRegex(ValueError, 'architecture differs'):
            verify.feed_binding(data, record, '0.1.8', 'x86_64')
        args, record, feed, stage, release, _ = self.fixture('0.1.8')
        data = json.loads((stage / feed).read_text()); del data['architecture']
        (stage / feed).write_text(json.dumps(data)); self.rehash(stage, record, release)
        result = self.publish_checks(args, record, feed, stage, release)
        self.assertEqual(len(result['notices']), 1)
        self.assertEqual((args.evidence / 'notices.txt').read_text().splitlines(), result['notices'])

    def test_missing_architecture_inside_combined_inventory_refuses(self):
        args, record, feeds, stage, _, _ = self.combined_fixture()
        data = json.loads((stage / feeds['x86_64']).read_text()); del data['architecture']
        (stage / feeds['x86_64']).write_text(json.dumps(data)); self.rehash(stage, record)
        with patch.object(verify, 'signature') as signature:
            with self.assertRaisesRegex(ValueError, 'architecture differs'):
                verify.local_assets(stage, record, args.version, args.anchor, args.arch)
            signature.assert_not_called()

    def test_stale_inventory_and_unsafe_versions_fail_closed(self):
        args, record, feed, staged, release, path = self.fixture('0.1.8')
        with self.assertRaisesRegex(ValueError, 'version-derived'):
            verify.inventory(path, '0.1.9')
        for version in ('../0.1.9', '0.1.9-review', '0.1.9\n'):
            with self.assertRaises(ValueError): verify.filenames(version)

    def test_hash_size_checksum_and_signature_failure_create_no_pass(self):
        for mutation in ('hash', 'size', 'sums', 'feed-version', 'signature'):
            with self.subTest(mutation=mutation):
                args, record, feed, staged, release, path = self.fixture('0.1.' + str(20 + len(list(self.work.glob('stage-*')))))
                if mutation == 'hash':
                    (staged/feed).write_bytes(b'x' * record['sizes'][feed])
                if mutation == 'size':
                    (staged/feed).write_bytes(b'bad')
                if mutation == 'feed-version':
                    data = json.loads((staged/feed).read_text()); data['package']['version'] = 'stale'
                    (staged/feed).write_text(json.dumps(data))
                    record['files'][feed] = verify.sha(staged/feed); record['sizes'][feed] = (staged/feed).stat().st_size
                    sums = staged/'SHA256SUMS'
                    sums.write_text(''.join(record['files'][n] + '  ' + n + '\n' for n in sorted(record['files']) if n != 'SHA256SUMS'))
                    record['files']['SHA256SUMS'] = verify.sha(sums); record['sizes']['SHA256SUMS'] = sums.stat().st_size
                if mutation == 'sums':
                    sums = staged/'SHA256SUMS'; sums.write_text(sums.read_text() + sums.read_text().splitlines()[0] + '\n')
                    record['files']['SHA256SUMS'] = verify.sha(sums); record['sizes']['SHA256SUMS'] = sums.stat().st_size
                with self.assertRaises((ValueError, subprocess.CalledProcessError)):
                    self.publish_checks(args, record, feed, staged, release,
                        subprocess.CalledProcessError(1, ['signature', '--verify']) if mutation == 'signature' else None)
                self.assertFalse((args.evidence/'assets-PASS.json').exists())

    def test_body_latest_and_version_metadata_refuse_before_download(self):
        args, record, feed, staged, release, path = self.fixture('0.1.9')
        for field, value in [('body', 'changed'), ('draft', True), ('prerelease', True), ('tag_name', 'old')]:
            bad = dict(release, **{field:value})
            with patch.object(verify, 'api', side_effect=[bad, dict(id=1)]), patch.object(verify.subprocess, 'run') as download:
                with self.assertRaises(ValueError): verify.assets(args, record, {args.arch: feed})
                download.assert_not_called()
        with patch.object(verify, 'api', side_effect=[release, dict(id=2)]):
            with self.assertRaises(ValueError): verify.assets(args, record, {args.arch: feed})
        self.assertFalse(args.evidence.exists())

    def test_stale_pass_live_mismatch_and_modified_retained_bytes_refuse(self):
        args, record, feed, staged, release, path = self.fixture('0.1.9')
        with self.assertRaises(FileNotFoundError): verify.live_feed(args, record, {args.arch: feed})
        self.publish_checks(args, record, feed, staged, release)
        with patch.object(verify, 'signature'), patch.object(verify.urllib.request, 'urlopen', return_value=io.BytesIO(b'wrong')):
            with self.assertRaisesRegex(ValueError, 'Live feed bytes'): verify.live_feed(args, record, {args.arch: feed})
        self.assertFalse((args.evidence/'feed-PASS.json').exists())
        changed = copy.deepcopy(record); changed['files'][feed] = '0'*64
        with self.assertRaisesRegex(ValueError, 'Matching hosted asset PASS'): verify.live_feed(args, changed, {args.arch: feed})
        (args.evidence/'assets'/feed).write_bytes(b'changed')
        with self.assertRaisesRegex(ValueError, 'Asset bytes'): verify.live_feed(args, record, {args.arch: feed})

    def test_signature_command_is_verify_only_and_drops_private_environment(self):
        anchor = self.work/'public.json'; anchor.write_text(json.dumps(dict(publicEDKey='public-only')))
        with patch.dict(verify.os.environ, {'UPDATE_ED_PRIVATE_KEY':'test-only-sentinel'}), patch.object(verify.subprocess, 'run') as run:
            verify.signature(self.work/'feed.json', self.work, anchor)
        self.assertIn('--verify', run.call_args.args[0])
        self.assertEqual(set(run.call_args.kwargs['env']), {'PATH', 'UPDATE_ED_PUBLIC_KEY'})


class GateChecks(unittest.TestCase):
    def test_dependency_pin_is_shared_and_part_of_sdk_cache_identity(self):
        pins = ROOT / 'docs/ci-source-pins.env'
        install = (ROOT / '.github/scripts/install-gnustep.sh').read_text()
        workflow = (ROOT / '.github/workflows/ci.yml').read_text()
        self.assertIn('XCTEST_TAG=', pins.read_text())
        self.assertIn('docs/ci-source-pins.env', install)
        self.assertIn('. docs/ci-source-pins.env', workflow)
        self.assertEqual(workflow.count("hashFiles('.github/scripts/install-gnustep.sh', 'docs/ci-source-pins.env')"), 3)
        self.assertIn('--branch "$XCTEST_TAG"', workflow)

    def test_dispatch_versions_are_explicit_and_required(self):
        for name in ('csd-review.yml', 'assemble-candidate.yml', 'windows-package.yml'):
            body = (ROOT / '.github/workflows' / name).read_text()
            block = re.search(r'^      version:\n((?:        .*\n)*)', body, re.M).group(1)
            self.assertIn('required: true', block)
            self.assertNotIn('default:', block)
        windows = (ROOT / '.github/workflows/windows-package.yml').read_text()
        self.assertNotIn('inputs.version ||', windows)
        self.assertIn("$env:GITHUB_EVENT_NAME -ne 'push'", windows)


    def test_env_pin_checkout_is_lf(self):
        output = subprocess.check_output(['git', 'check-attr', 'eol', '--', 'docs/ci-source-pins.env'], cwd=ROOT, text=True)
        self.assertEqual(output.strip(), 'docs/ci-source-pins.env: eol: lf')

    def test_windows_push_version_behaviour(self):
        workflow = (ROOT / '.github/workflows/windows-package.yml').read_text()
        blocks = re.findall(r'        run: \|\n((?:          .*\n)+)', workflow)
        body = next(b for b in blocks if 'IsNullOrWhiteSpace' in b)
        code = '\n'.join(line[10:] for line in body.splitlines()).split('# Git for Windows')[0]
        packaging = (ROOT / 'scripts/package-windows.ps1').read_text()
        pattern = re.search(r"\$Version -notmatch '([^']+)'", packaging).group(1)
        manifest = json.loads((ROOT / 'packaging/package.manifest.json').read_text())
        expected = manifest['package']['version'] + '-hosted.449'
        self.assertRegex(expected, pattern)
        pwsh = shutil.which('pwsh')
        if not pwsh:
            # Non-Windows runners still verify actual manifest data against the
            # packaging script's acceptance expression, not a duplicated version.
            print('NOTE pwsh unavailable: actual manifest/packaging regex checked')
            return
        with tempfile.TemporaryDirectory(prefix='pd-version-expression-') as temp:
            root = Path(temp)
            (root / 'packaging').mkdir()
            path = root / 'packaging/package.manifest.json'
            path.write_text(json.dumps(manifest))
            def invoke(event, version=''):
                return subprocess.run([pwsh, '-NoLogo', '-NoProfile', '-NonInteractive', '-Command',
                    "$ErrorActionPreference='Stop';\n" + code + '\nWrite-Output $env:PD_PACKAGE_VERSION'],
                    cwd=root, env=dict(os.environ, GITHUB_EVENT_NAME=event, GITHUB_RUN_ID='449', PD_PACKAGE_VERSION=version, POWERSHELL_TELEMETRY_OPTOUT='1'),
                    text=True, capture_output=True)
            result = invoke('push')
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout.strip(), expected)
            self.assertRegex(result.stdout.strip(), pattern)
            result = invoke('workflow_dispatch', '0.2.3-review.1')
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout.strip(), '0.2.3-review.1')
            self.assertNotEqual(invoke('workflow_dispatch').returncode, 0)
            self.assertNotEqual(invoke('workflow_dispatch', '../invalid').returncode, 0)
            manifest['package']['version'] = '../invalid'
            path.write_text(json.dumps(manifest))
            self.assertNotEqual(invoke('push').returncode, 0)
            print('PASS actual pwsh: manifest fallback, explicit manual version and invalid-input refusals')

    def test_real_tree_and_mutations(self):
        gate.check(ROOT)
        with tempfile.TemporaryDirectory(prefix='pd-literal-gate-') as temp:
            root = Path(temp)
            for directory in ('.github/scripts', '.github/workflows', 'docs'): (root/directory).mkdir(parents=True)
            allow = root/'docs/ci-version-literals.allowlist.json'; allow.write_text('[]')
            target = root/'.github/scripts/test.py'
            for literal in ('v0.1.9', 'v0.2.0', 'v0.15.42', 'v019', 'PerformanceDashboard-0.1.8-x86_64.update-feed.json', 'PerformanceDashboard-0.15.42-aarch64.AppImage'):
                target.write_text('file="'+literal+'"\n')
                with self.assertRaises(ValueError): gate.check(root)
            target.write_text('file="docs/v019-baseline.json"\n')
            allow.write_text(json.dumps([dict(file='.github/scripts/test.py', literal='docs/v019-baseline.json', count=1, reason='Immutable documentation baseline')]))
            gate.check(root)
            target.write_text(target.read_text()+'selected="v0.1.8"\n')
            with self.assertRaises(ValueError): gate.check(root)
            target.write_text('none=1\n')
            with self.assertRaisesRegex(ValueError, 'Stale documentation'): gate.check(root)
            allow.write_text(json.dumps([dict(file='.github/scripts/test.py', literal='packaging/v019.json', count=1, reason='bad exception')]))
            with self.assertRaisesRegex(ValueError, 'Only explicit documented'): gate.check(root)


if __name__ == '__main__':
    unittest.main()
