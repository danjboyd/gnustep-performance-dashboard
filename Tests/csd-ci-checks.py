#!/usr/bin/env python3
"""Offline CI policy/data-flow tests; never build an image, SDK, theme or app."""
import copy
import hashlib
import os
import importlib.util
import json
import shutil
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import yaml

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('csd_ci_state', ROOT / '.github/scripts/csd-review-state.py')
state = importlib.util.module_from_spec(spec)
spec.loader.exec_module(state)


class CSDCIChecks(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='pd-ci-policy-')
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.builder = self.root / 'builder'
        self.prefix = self.root / 'sdk'
        for relative in ('packaging/linux', 'docs', '.github/containers', 'builder/toolchains/linux-amd64-clang',
                         'sdk/lib', 'sdk/System/Library/Makefiles'):
            (self.root / relative).mkdir(parents=True, exist_ok=True)
        self.config = dict(builder=dict(revision='a' * 40), lock='packaging/linux/lock.json', backendNeededPolicy='packaging/linux/v017-backend-needed.json', fallbackSource=dict(name='robin-map-fallback', url='https://example.invalid/robin.git', revision='c' * 40))
        self.lock = dict(install_domain='LOCAL', components=[dict(name=name, url='https://example.invalid/' + name,
                          revision='b' * 40, configure_args=[], patches=[]) for name in state.NAMES])
        self.write('packaging/linux/csd-ci-inputs.json', self.config)
        self.write('packaging/linux/lock.json', self.lock)
        (self.builder / 'toolchains/linux-amd64-clang/Dockerfile').write_text('FROM debian:13\n')
        self.write('docs/v017-builder-source-digests.json', dict(fileSHA256={
            'toolchains/linux-amd64-clang/Dockerfile': state.sha(self.builder / 'toolchains/linux-amd64-clang/Dockerfile')}))
        (self.root / '.github/containers/csd-review.Dockerfile').write_text('FROM pd-csd-sdk-base\n')
        self.inventory = self.root / 'packages.txt'
        self.inventory.write_text('clang\t19\nlibc6\t2.41\n')
        self.container = state.fingerprint(self.root, self.builder, self.inventory,
                                            'debian@sha256:' + 'd' * 64, 'sha256:' + '1' * 64, '1001', '1001')
        (self.prefix / 'lib/fake.so').write_bytes(b'\x7fELFsynthetic SDK bytes, not executable')
        (self.prefix / 'System/Library/Makefiles/GNUstep.sh').write_text('# synthetic fixture\n')
        (self.prefix / 'pd-backend-build.log').write_text('clang -shared libgnustep-back-032 synthetic-link-command\n')
        self.provenance = dict(schema_version=1, kind='custom-gnustep-toolchain-provenance', official=False,
            install_domain='LOCAL', prefix=str(self.prefix.resolve()), lock=dict(sha256=state.sha(self.root / self.config['lock'])),
            components=[dict(c, resolved_commit=c['revision'], applied_patches=c['patches']) for c in self.lock['components']],
            elf_files={'lib/fake.so': dict(sha256=state.sha(self.prefix / 'lib/fake.so'))})
        self.write('sdk/gnustep-toolchain-provenance.json', self.provenance)
        self.write('sdk/pd-csd-build-sources.json', dict(gitSources=[dict(self.config['fallbackSource'], resolvedCommit='c' * 40)]))
        receipt = state.validate_sdk(self.root, self.prefix, self.container, False)
        self.write('sdk/pd-csd-cache-receipt.json', receipt)

    def write(self, relative, data):
        (self.root / relative).write_text(json.dumps(data))

    def test_cache_key_binds_lock_builder_and_container_inventory(self):
        original = state.cache_key(self.root, self.container)
        self.lock['components'][0]['revision'] = 'e' * 40
        self.write('packaging/linux/lock.json', self.lock)
        self.assertNotEqual(original, state.cache_key(self.root, self.container))
        changed = copy.deepcopy(self.container)
        changed['cacheIdentity'] = 'f' * 64
        self.assertNotEqual(state.cache_key(self.root, self.container), state.cache_key(self.root, changed))
        self.config['builder']['revision'] = 'f' * 40
        self.write('packaging/linux/csd-ci-inputs.json', self.config)
        changed['builderCommit'] = 'f' * 40
        self.assertIn('f' * 40, state.cache_key(self.root, changed))

    def test_fingerprint_inventory_and_resolved_image_id_both_rekey(self):
        other = state.fingerprint(self.root, self.builder, self.inventory,
                                 'debian@sha256:' + 'd' * 64, 'sha256:' + '2' * 64, '1001', '1001')
        self.assertNotEqual(other['cacheIdentity'], self.container['cacheIdentity'])
        self.inventory.write_text('clang\t20\nlibc6\t2.41\n')
        changed = state.fingerprint(self.root, self.builder, self.inventory,
                                   'debian@sha256:' + 'd' * 64, 'sha256:' + '3' * 64, '1001', '1001')
        self.assertNotEqual(changed['cacheIdentity'], self.container['cacheIdentity'])

    def test_inspected_builder_file_tampering_refused(self):
        (self.builder / 'toolchains/linux-amd64-clang/Dockerfile').write_text('changed')
        with self.assertRaisesRegex(ValueError, 'builder file changed'):
            state.fingerprint(self.root, self.builder, self.inventory, 'debian@sha256:' + 'd' * 64, 'image', '1001', '1001')

    def test_cache_restore_verifies_payload_bytes_and_receipt(self):
        state.validate_sdk(self.root, self.prefix, self.container)
        (self.prefix / 'lib/fake.so').write_bytes(b'corrupt cached payload')
        with self.assertRaisesRegex(ValueError, 'payload hash mismatch'):
            state.validate_sdk(self.root, self.prefix, self.container)

    def test_moved_prefix_and_wrong_source_refused(self):
        self.provenance['prefix'] = '/old/absolute/prefix'
        self.write('sdk/gnustep-toolchain-provenance.json', self.provenance)
        with self.assertRaisesRegex(ValueError, 'prefix moved'):
            state.validate_sdk(self.root, self.prefix, self.container)
        self.provenance['prefix'] = str(self.prefix.resolve())
        self.provenance['components'][0]['resolved_commit'] = '0' * 40
        self.write('sdk/gnustep-toolchain-provenance.json', self.provenance)
        with self.assertRaisesRegex(ValueError, 'source/patch mismatch'):
            state.validate_sdk(self.root, self.prefix, self.container)

    def test_cache_receipt_and_link_log_are_bound(self):
        receipt = state.load(self.prefix / 'pd-csd-cache-receipt.json')
        receipt['cacheKey'] = 'stale'
        self.write('sdk/pd-csd-cache-receipt.json', receipt)
        with self.assertRaisesRegex(ValueError, 'receipt identity mismatch'):
            state.validate_sdk(self.root, self.prefix, self.container)
        (self.prefix / 'pd-backend-build.log').unlink()
        with self.assertRaises(OSError):
            state.validate_sdk(self.root, self.prefix, self.container)

    def test_inventory_cannot_escape_prefix(self):
        (self.root / 'outside').write_bytes(b'x')
        self.provenance['elf_files']['../outside'] = dict(sha256=state.sha(self.root / 'outside'))
        self.write('sdk/gnustep-toolchain-provenance.json', self.provenance)
        with self.assertRaisesRegex(ValueError, 'escapes prefix'):
            state.validate_sdk(self.root, self.prefix, self.container)

    def test_unexpected_backend_dependencies_refuse(self):
        baseline = dict(backendSHA256='1' * 64, expectedNeeded=['libc.so.6'])
        self.write('packaging/linux/v017-backend-needed.json', baseline)
        log = self.prefix / 'pd-backend-build.log'
        backend = self.prefix / 'lib/fake.so'
        with patch.object(state.subprocess, 'check_output', return_value=' (NEEDED) [libc.so.6]\n'):
            self.assertEqual(state.check_closure(self.root, backend, log)['unexpected'], [])
        with patch.object(state.subprocess, 'check_output', return_value=' (NEEDED) [libsurprise.so.1]\n'):
            with self.assertRaisesRegex(ValueError, 'unexpected backend DT_NEEDED'):
                state.check_closure(self.root, backend, log)

    def test_actual_fallback_checkout_must_match_before_cache(self):
        tree = self.prefix.parent / '.sdk-build/sources/libobjc2/build/_deps/robinmap-src'
        tree.mkdir(parents=True)
        (tree / '.git').mkdir()
        with patch.object(state.subprocess, 'check_output', side_effect=['c' * 40, 'https://example.invalid/robin.git', '']):
            self.assertEqual(state.record_build_sources(self.root, self.prefix)['gitSources'][0]['resolvedCommit'], 'c' * 40)
        with patch.object(state.subprocess, 'check_output', side_effect=['0' * 40, 'https://example.invalid/robin.git']):
            with self.assertRaisesRegex(ValueError, 'fallback source identity changed'):
                state.record_build_sources(self.root, self.prefix)

    def test_builder_checkout_preserves_raw_blob_despite_eol_attributes(self):
        repo = self.root / 'raw-builder-fixture'
        repo.mkdir()
        def git(*args, data=None):
            return subprocess.run(['git', '-C', str(repo), *args], input=data,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=True).stdout
        git('init', '-q')
        (repo / '.gitattributes').write_text('*.patch text eol=lf\n')
        git('add', '.gitattributes')
        raw = b'first\r\nsecond\n'
        blob = git('hash-object', '-w', '--stdin', data=raw).decode().strip()
        git('update-index', '--add', '--cacheinfo', '100644', blob, 'fixture.patch')
        git('checkout-index', '--all', '--force')
        initial = subprocess.run(['git', '-C', str(repo), 'diff-files', '--exit-code'], capture_output=True)
        self.assertNotEqual(initial.returncode, 0)
        (repo / '.git/info/attributes').write_text('* -text\n')
        git('checkout-index', '--all', '--force')
        self.assertEqual((repo / 'fixture.patch').read_bytes(), raw)
        git('update-index', '--refresh')
        git('diff-files', '--exit-code')
        workflow = (ROOT / '.github/workflows/csd-review.yml').read_text()
        self.assertLess(workflow.index('Preserve immutable builder blob bytes'), workflow.index('csd-review-host.sh prepare'))

    def test_workflow_is_manual_unsigned_read_only_and_pinned(self):
        workflow = yaml.load((ROOT / '.github/workflows/csd-review.yml').read_text(), Loader=yaml.BaseLoader)
        self.assertEqual(set(workflow['on']), {'workflow_dispatch', 'workflow_call'})
        self.assertEqual(workflow['permissions'], {'contents': 'read'})
        pins = state.load(ROOT / 'packaging/linux/csd-ci-inputs.json')['actions']
        steps = workflow['jobs']['linux-csd-review']['steps']
        for step in steps:
            if 'uses' in step:
                action, revision = step['uses'].split('@')
                self.assertRegex(revision, '^[0-9a-f]{40}$')
                self.assertEqual(revision, pins[action.split('/')[1]])
            for forbidden in ('git push', 'gh release', 'secrets.', 'sign-update-feed.py', '--release'):
                self.assertNotIn(forbidden, step.get('run', ''))
            self.assertNotIn('${{ inputs.version }}', step.get('run', ''))
        restores = [s for s in steps if s.get('id') == 'sdk-cache']
        self.assertEqual(len(restores), 1)
        self.assertNotIn('restore-keys', restores[0]['with'])
        self.assertEqual(restores[0]['with']['key'], '${{ steps.container.outputs.cache_key }}')

    def test_backend_gate_precedes_receipt_and_workflow_cache_save(self):
        consume = (ROOT / '.github/scripts/csd-review-container.sh').read_text()
        sdk = consume.split('  sdk)')[1].split('  review)')[0]
        self.assertLess(sdk.index('closure --root'), sdk.index('--write-receipt'))
        # Gate is outside the fresh-only branch and thus repeats for cache hits.
        self.assertIn('    fi\n    # Repeat on fresh AND restored SDKs', sdk)
        workflow = yaml.load((ROOT / '.github/workflows/csd-review.yml').read_text(), Loader=yaml.BaseLoader)
        steps = workflow['jobs']['linux-csd-review']['steps']
        sdk_step = next(i for i, step in enumerate(steps) if step.get('run', '').endswith('csd-review-host.sh sdk'))
        save_step = next(i for i, step in enumerate(steps) if 'actions/cache/save@' in step.get('uses', ''))
        self.assertLess(sdk_step, save_step)

    def test_symbolizer_is_cached_by_its_recipe_alone_and_rebound_before_staging(self):
        workflow = yaml.load((ROOT / '.github/workflows/csd-review.yml').read_text(), Loader=yaml.BaseLoader)
        steps = workflow['jobs']['linux-csd-review']['steps']
        key = "pd-llvm-symbolizer-v1-linux-amd64-${{ hashFiles('packaging/linux/llvm-symbolizer.json') }}"
        restore = next(i for i, step in enumerate(steps) if step.get('id') == 'symbolizer-cache')
        review = next(i for i, step in enumerate(steps) if step.get('run', '').endswith('csd-review-host.sh review'))
        saves = [i for i, step in enumerate(steps) if 'actions/cache/save@' in step.get('uses', '')
                 and step['with']['path'] == 'out/csd-ci/symbolizer']
        self.assertEqual(steps[restore]['with'], {'path': 'out/csd-ci/symbolizer', 'key': key})
        self.assertEqual(len(saves), 1)
        self.assertEqual(steps[saves[0]]['with']['key'], key)
        self.assertLess(restore, review)
        self.assertLess(review, saves[0])
        consume = (ROOT / '.github/scripts/csd-review-container.sh').read_text().split('  review)')[1]
        # Built with the image's own compiler, before the SDK environment.
        self.assertLess(consume.index('build-llvm-symbolizer.py'), consume.index('GNUstep.sh'))
        self.assertIn("cached build is for another recipe", consume)
        self.assertLess(consume.index('export PD_LLVM_SYMBOLIZER_DIR'), consume.index('package-linux.sh --version'))

    def test_libgsperf_layout_is_gated_and_used_on_the_final_appimage(self):
        consume = (ROOT / '.github/scripts/csd-review-container.sh').read_text().split('  review)')[1].split('\n    ;;')[0]
        order = ['package-linux.sh --version', '"$pd_final" extract',
                 'check-csd-package.py libgsperf "$pd_final_usr"',
                 'Tests/libgsperf-link-checks.py --require --usr "$pd_final_usr"', '"$pd_final" prepare']
        positions = [consume.index(marker) for marker in order]
        self.assertEqual(positions, sorted(positions))
        self.assertIn('--gstrace "$pd_final_usr/runtime/bin/gstrace"', consume)
        # Every stage builds and gates the directory, CSD or not.
        stage = (ROOT / 'scripts/package-stage.sh').read_text()
        runtime = stage.index('scripts/stage-linux-runtime.py" "$stage_root"')
        staged = stage.index('scripts/stage-libgsperf.sh" "$stage_root" "$repo_root"')
        gated = stage.index('check-csd-package.py" libgsperf "$stage_root"')
        self.assertLess(runtime, staged)
        self.assertLess(staged, gated)
        self.assertNotIn('PD_CSD_TOOLCHAIN_LOCK', stage[staged - 200:gated])

    def test_libc_symbol_table_is_built_bound_gated_and_read_in_the_review(self):
        consume = (ROOT / '.github/scripts/csd-review-container.sh').read_text().split('  review)')[1].split('\n    ;;')[0]
        order = ['build-libc-symbols.py', "libc-symbols: built %s", 'export PD_LIBC_SYMBOLS_DIR',
                 'package-linux.sh --version', '"$pd_final" extract',
                 'check-csd-package.py libc-symbols "$pd_final_usr" --container-inputs "$pd_state"',
                 'Tests/libc-symbols-e2e.py --require', '"$pd_final" prepare', 'collect-csd-sources.py']
        positions = [consume.index(marker) for marker in order]
        self.assertEqual(positions, sorted(positions))
        self.assertIn('--libc /lib/x86_64-linux-gnu/libc.so.6 >"$pd_work/logs/libc-symbols-gate.json"', consume)
        self.assertIn('env -u GSP_LIBC_SYMBOLS', consume)
        # The custom CSD path cannot stage without the table.
        stage = (ROOT / 'scripts/package-stage.sh').read_text()
        start = stage.index('if [[ -z "${PD_LIBC_SYMBOLS_DIR:-}" && -n "${PD_CSD_TOOLCHAIN_LOCK:-}" ]]; then')
        snippet = stage[start:stage.index('\nfi\n', start) + 4]
        def stage_with(lock):
            return subprocess.run(['bash', '-c', 'set -euo pipefail\n' + snippet],
                                  env=dict(os.environ, PD_CSD_TOOLCHAIN_LOCK=lock, PD_LIBC_SYMBOLS_DIR=''),
                                  capture_output=True, text=True, timeout=5)
        refused = stage_with('reviewed.lock')
        self.assertEqual(refused.returncode, 1)
        self.assertIn('the custom CSD path requires PD_LIBC_SYMBOLS_DIR', refused.stderr)
        self.assertEqual(stage_with('').returncode, 0)

    def test_built_libc_symbol_table_must_be_the_reviewed_one(self):
        consume = (ROOT / '.github/scripts/csd-review-container.sh').read_text().split('  review)')[1]
        script = consume.split('build-libc-symbols.py', 1)[1].split("<<'PDEOF'\n", 1)[1].split('PDEOF\n', 1)[0]
        with tempfile.TemporaryDirectory(prefix='pd-libc-symbols-bind-') as temporary:
            repo, out = Path(temporary) / 'repo', Path(temporary) / 'out'
            (repo / 'packaging/linux').mkdir(parents=True); out.mkdir()
            shutil.copy2(ROOT / 'packaging/linux/csd-ci-inputs.json', repo / 'packaging/linux/csd-ci-inputs.json')
            active = json.loads((ROOT / 'packaging/linux/csd-ci-inputs.json').read_text())['reviewInputs']
            reviewed = json.loads((ROOT / active).read_text())
            content = b'# build-id x\n1 1 reviewed_table\n'
            reviewed['libcSymbols']['table'].update(sha256=hashlib.sha256(content).hexdigest(), size=len(content))
            (repo / active).write_text(json.dumps(reviewed))
            table = out / (reviewed['libcSymbols']['buildId'] + '.tsv')
            run = lambda: subprocess.run([sys.executable, '-', out, repo], input=script, text=True, capture_output=True)
            table.write_bytes(content)
            self.assertEqual(run().returncode, 0)
            table.write_bytes(content + b'2 1 other\n')
            result = run()
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('reviewed ' + hashlib.sha256(content).hexdigest(), result.stderr)
            del reviewed['libcSymbols']
            (repo / active).write_text(json.dumps(reviewed))
            self.assertIn('has no libcSymbols entry', run().stderr)

    def test_built_symbolizer_must_be_the_reviewed_one(self):
        consume = (ROOT / '.github/scripts/csd-review-container.sh').read_text().split('  review)')[1]
        script = consume.split("<<'PDEOF'\n", 1)[1].split('PDEOF\n', 1)[0]
        with tempfile.TemporaryDirectory(prefix='pd-symbolizer-bind-') as temporary:
            repo, out = Path(temporary) / 'repo', Path(temporary) / 'out'
            (repo / 'packaging/linux').mkdir(parents=True); out.mkdir()
            recipe = repo / 'packaging/linux/llvm-symbolizer.json'
            shutil.copy2(ROOT / 'packaging/linux/llvm-symbolizer.json', recipe)
            shutil.copy2(ROOT / 'packaging/linux/csd-ci-inputs.json', repo / 'packaging/linux/csd-ci-inputs.json')
            active = json.loads((ROOT / 'packaging/linux/csd-ci-inputs.json').read_text())['reviewInputs']
            reviewed = json.loads((ROOT / active).read_text())
            def build(content):
                (out / 'llvm-symbolizer').write_bytes(content)
                (out / 'build-receipt.json').write_text(json.dumps(dict(
                    recipeSHA256=hashlib.sha256(recipe.read_bytes()).hexdigest(),
                    output=dict(sha256=hashlib.sha256(content).hexdigest()))))
                return subprocess.run([sys.executable, '-', recipe, out, repo], input=script, text=True,
                                      capture_output=True)
            content = b'reviewed symbolizer'
            reviewed['symbolizer']['buildReceipt'].update(outputSHA256=hashlib.sha256(content).hexdigest(),
                                                          outputSize=len(content))
            (repo / active).write_text(json.dumps(reviewed))
            self.assertEqual(build(content).returncode, 0)
            result = build(b'another build')
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('reviewed ' + hashlib.sha256(content).hexdigest(), result.stderr)

    def test_packaged_inline_check_runs_with_every_host_addr2line_masked(self):
        sys.path.insert(0, str(ROOT / 'Tests'))
        try:
            import header_inline_fixture as fixture
        finally:
            sys.path.pop(0)
        host = (ROOT / '.github/scripts/csd-review-host.sh').read_text()
        review = host.split('  sdk|review)')[1]
        # A second container of the same image, after review, with masks.
        first = review.index('csd-review-container.sh" "$1"')
        second = review.index('csd-review-container.sh" packaged-inline')
        self.assertLess(first, second)
        self.assertIn('if [[ "$1" == review ]]', review[first:second])
        self.assertIn('"${pd_masks[@]}"', review[second - 400:second])
        self.assertIn('-v "$pd_no_tool:$pd_tool:ro"', review)
        self.assertIn('readlink -f', review)
        self.assertIn('chmod 0644 "$pd_no_tool"', review)
        # It masks exactly the candidates gstrace's lookup tries.
        listed = review.split('for t in ', 1)[1].split('; do', 1)[0].split()
        self.assertEqual(tuple(listed), fixture.HOST_ADDR2LINE_PATTERNS)
        lookup = (ROOT / 'GSPerformance/GSPSymbolicator.m').read_text()
        lookup = lookup.split('addr2linePathForExecutable', 1)[1].split('#endif', 1)[0]
        for literal in ('@"/usr/bin/llvm-addr2line"', '@"llvm-addr2line-"', '@"/usr/bin"',
                        '@"llvm-"', '@"/usr/lib/%@/bin/llvm-addr2line"', '@"/usr/bin/addr2line"'):
            self.assertIn(literal, lookup)
        container = (ROOT / '.github/scripts/csd-review-container.sh').read_text()
        phase = container.split('  packaged-inline)', 1)[1].split(';;', 1)[0]
        self.assertIn('env -u GSP_ADDR2LINE', phase)
        self.assertIn('Tests/packaged-inline-checks.py --require-host-hidden', phase)
        self.assertIn('final-appimage/squashfs-root/usr', phase)

    def test_review_pins_uninstalled_xctest_paths_for_direct_and_nested_make(self):
        consume = (ROOT / '.github/scripts/csd-review-container.sh').read_text().split('  review)')[1]
        self.assertIn('export XCTEST_INCLUDE_DIR="$pd_tests" XCTEST_LIBRARY_DIR="$pd_tests/XCTest/obj"', consume)
        self.assertIn('GNUSTEP_MAKEFILES=$GNUSTEP_MAKEFILES XCTEST_INCLUDE_DIR=$XCTEST_INCLUDE_DIR XCTEST_LIBRARY_DIR=$XCTEST_LIBRARY_DIR', consume)
        self.assertIn('make -C Tests/Unit check -j2 GNUSTEP_MAKEFILES="$GNUSTEP_MAKEFILES"', consume)
        self.assertLess(consume.index('export MAKEFLAGS='), consume.index('make -C Tests/Unit check'))

    def test_extra_elf_and_changed_symlink_refuse_cache(self):
        (self.prefix / 'lib/untracked.so').write_bytes(b'\x7fELFunlisted')
        with self.assertRaisesRegex(ValueError, 'ELF inventory incomplete'):
            state.validate_sdk(self.root, self.prefix, self.container)
        (self.prefix / 'lib/untracked.so').unlink()
        (self.prefix / 'lib/alias.so').symlink_to('fake.so')
        with self.assertRaisesRegex(ValueError, 'receipt identity mismatch'):
            state.validate_sdk(self.root, self.prefix, self.container)

    def test_missing_required_dependency_and_quiet_link_log_refuse(self):
        self.write('packaging/linux/v017-backend-needed.json', dict(expectedNeeded=['libc.so.6', 'libXfixes.so.3']))
        with patch.object(state.subprocess, 'check_output', return_value=' (NEEDED) [libc.so.6]\n'):
            with self.assertRaisesRegex(ValueError, 'missing required'):
                state.check_closure(self.root, self.prefix / 'lib/fake.so', self.prefix / 'pd-backend-build.log')
        self.write('packaging/linux/v017-backend-needed.json', dict(expectedNeeded=['libc.so.6']))
        (self.prefix / 'pd-backend-build.log').write_text('Linking bundle libgnustep-back-032...')
        with patch.object(state.subprocess, 'check_output', return_value=' (NEEDED) [libc.so.6]\n'):
            with self.assertRaisesRegex(ValueError, 'verbose backend linker'):
                state.check_closure(self.root, self.prefix / 'lib/fake.so', self.prefix / 'pd-backend-build.log')

    def test_payload_closure_refuses_missing_and_unreviewed_host_entries(self):
        dynamic = ' (NEEDED) [libc.so.6]\n'
        for output, failure in [('libc.so.6 => not found\n', 'unresolved'),
                                ('libsurprise.so.1 => /usr/lib/libsurprise.so.1 (0x0)\n', 'unreviewed host')]:
            with patch.object(state.subprocess, 'check_output', return_value=dynamic), \
                 patch.object(state.subprocess, 'run', return_value=subprocess.CompletedProcess([], 0, output, '')):
                with self.assertRaisesRegex(ValueError, failure):
                    state.payload_closure(ROOT, self.prefix)
        with patch.object(state.subprocess, 'check_output', return_value=dynamic), \
             patch.object(state.subprocess, 'run', return_value=subprocess.CompletedProcess([], 0, 'libc.so.6 => /usr/lib/libc.so.6 (0x0)\n', '')):
            self.assertEqual(state.payload_closure(ROOT, self.prefix)['elfCount'], 1)

    def test_release_selector_separates_unsigned_review_from_signing(self):
        workflow = yaml.load((ROOT / '.github/workflows/release.yml').read_text(), Loader=yaml.BaseLoader)
        jobs = workflow['jobs']
        self.assertEqual(jobs['linux-managed']['if'], "needs.version.outputs.producer == 'managed'")
        self.assertEqual(jobs['linux-custom']['if'], "needs.version.outputs.producer == 'custom-csd'")
        self.assertNotIn('release', jobs)
        self.assertNotIn('secrets', json.dumps(workflow))
        docker = (ROOT / '.github/containers/csd-review.Dockerfile').read_text()
        self.assertIn('libxfixes-dev', docker)
        self.assertNotIn('rm -rf /var/lib/apt/lists', docker)
        config = state.load(ROOT / 'packaging/linux/csd-ci-inputs.json')
        self.assertEqual(config['lock'], 'packaging/linux/v017-custom-toolchain.lock.proposed.json')
        self.assertEqual(config['fallbackSource'], state.load(ROOT / 'packaging/linux/robin-map-source.json'))

    def test_shell_syntax_and_consumption_stays_in_debian_container(self):
        for name in ('csd-review-host.sh', 'csd-review-container.sh'):
            subprocess.run(['bash', '-n', str(ROOT / '.github/scripts' / name)], check=True)
        host = (ROOT / '.github/scripts/csd-review-host.sh').read_text()
        self.assertIn('docker run --rm -v', host)
        self.assertIn('\"$pd_image\" bash', host)
        consume = (ROOT / '.github/scripts/csd-review-container.sh').read_text()
        self.assertIn('--jobs 2', consume)
        self.assertIn('pd-backend-build.log', consume)
        self.assertIn('make -C "$pd_theme" -j2', consume)
        self.assertIn('closure --root', consume)
        self.assertIn('package-linux.sh --version', consume)
        self.assertNotIn('fetch-toolchain.py', consume)
        self.assertNotIn('--release', consume)


if __name__ == '__main__':
    unittest.main()
