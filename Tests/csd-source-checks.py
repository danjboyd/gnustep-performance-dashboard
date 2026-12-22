#!/usr/bin/env python3
"""Offline corresponding-source fixtures; no downloads, compiler or SDK/app run."""
import copy
import contextlib
import hashlib
import importlib.util
import io
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import patch

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('csd_sources', ROOT / 'scripts/verify-csd-sources.py')
source = importlib.util.module_from_spec(spec)
spec.loader.exec_module(source)
COMMIT = 'c' * 40
spec = importlib.util.spec_from_file_location('csd_collector', ROOT / 'scripts/collect-release-sources.py')
collector = importlib.util.module_from_spec(spec)
spec.loader.exec_module(collector)


def symbolizer_receipt(recipe_path):
    """A synthetic build receipt for the recipe: the builder verified its tarball and signature."""
    recipe = json.loads(Path(recipe_path).read_text())
    return dict(schemaVersion=1, kind='pd-llvm-symbolizer-build-receipt', recipeSHA256=source.policy.sha(recipe_path),
                name=recipe['name'], version=recipe['version'], tag=recipe['tag'], license=recipe['license'],
                archive=dict(url=recipe['archiveURL'], sha256=recipe['archiveSHA256'], size=recipe['archiveSize']),
                signature=dict(url=recipe['signatureURL'], verified=True, signerFingerprint=recipe['signer']['fingerprint']),
                output=dict(sha256='5' * 64, size=1, versionLine=recipe['expect']['versionLine']),
                staticLibraryPackages=recipe['staticLibraryPackagesMinimum'])


STATIC_SOURCES = {'zlib1g-dev': 'zlib', 'libzstd-dev': 'libzstd'}


def static_dpkg(command, **kwargs):
    """dpkg-query stand-in: host libraries are 'fixture', static packages the recipe's versions."""
    package = command[-1]
    if package in STATIC_SOURCES:
        version = json.loads((ROOT / 'packaging/linux/llvm-symbolizer.json').read_text())['staticLibraryPackagesMinimum'][package]
        return version + '\t' + STATIC_SOURCES[package] + '\t' + version
    return 'fixture\t1.0'


def debian_source(debian, name, version):
    archive = debian / (name + '_' + version.split(':')[-1] + '.orig.tar.gz')
    tiny_archive(archive)
    (debian / (name + '_' + version.split(':')[-1] + '.dsc')).write_text('Source: ' + name + '\nVersion: ' + version
        + '\nChecksums-Sha256:\n ' + source.policy.sha(archive) + ' ' + str(archive.stat().st_size) + ' ' + archive.name + '\n')


def tiny_archive(path, cmake=None):
    with tarfile.open(path, 'w:gz') as archive:
        data = b'synthetic source fixture only'
        member = tarfile.TarInfo('synthetic/README')
        member.size = len(data)
        archive.addfile(member, io.BytesIO(data))
        if cmake is not None:
            member = tarfile.TarInfo('synthetic/CMakeLists.txt')
            member.size = len(cmake)
            archive.addfile(member, io.BytesIO(cmake))


class CSDSourceChecks(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='pd-csd-source-unit-')
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.project = self.root / 'project'
        self.tree = self.root / 'bundle'
        self.tree.mkdir()
        self.config = source.policy.load(ROOT / 'packaging/linux/csd-ci-inputs.json')
        lock_path = ROOT / self.config['lock']
        self.lock = source.policy.load(lock_path)
        self.lock_sha = source.policy.sha(lock_path)
        paths = [self.config['lock'], 'packaging/release-inputs.json', 'packaging/linux/csd-ci-inputs.json',
                 'packaging/linux/csd-v7/backports.json', self.config['reviewInputs'], 'packaging/linux/robin-map-source.json',
                 source.package_check.SYMBOLIZER_RECIPE]
        paths.append('packaging/linux/' + self.lock['pd_review']['review_inputs'])
        review = source.policy.load(ROOT / self.config['reviewInputs'])
        for patch in review['applicationPatches']:
            paths += [patch['path'], patch['appliedSource']['path']]
        paths += ['packaging/linux/' + p['path'] for c in self.lock['components'] for p in c.get('patches', [])]
        for relative in paths:
            (self.project / relative).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(ROOT / relative, self.project / relative)
        fallback = self.config['fallbackSource']
        build_sources = dict(schemaVersion=1, gitSources=[dict(fallback, resolvedCommit=fallback['revision'])])
        records = source.git_sources(self.project, self.lock, build_sources)
        cmake = fallback['upstreamBuildDescription']['recordedExcerpt'].encode()
        fallback['upstreamBuildDescription']['sha256'] = hashlib.sha256(cmake).hexdigest()
        for item in records:
            archive = self.tree / item['archiveFile']
            archive.parent.mkdir(exist_ok=True)
            tiny_archive(archive, cmake if item['name'] == 'libobjc2' else None)
            item['archiveSHA256'] = source.policy.sha(archive)
            if item['name'] == 'robin-map-fallback':
                fallback['archiveSHA256'] = item['archiveSHA256']
        build_sources = dict(schemaVersion=1, gitSources=[dict(fallback, resolvedCommit=fallback['revision'])])
        self.config['fallbackSource'] = fallback
        (self.project / 'packaging/linux/csd-ci-inputs.json').write_text(json.dumps(self.config))
        (self.project / 'packaging/linux/robin-map-source.json').write_text(json.dumps(fallback))
        copy_lock = 'custom-toolchain-lock/' + lock_path.name
        (self.tree / copy_lock).parent.mkdir(parents=True)
        shutil.copy2(lock_path, self.tree / copy_lock)
        patches = []
        for component in self.lock['components']:
            for patch in component.get('patches', []):
                relative = 'custom-toolchain-lock/' + patch['path']
                (self.tree / relative).parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(lock_path.parent / patch['path'], self.tree / relative)
                patches.append(dict(component=component['name'], lockPath=patch['path'], sha256=patch['sha256'],
                    file=relative, applicationPath='packaging/linux/' + patch['path']))
        index_path = 'custom-toolchain-lock/csd-v7/backports.json'
        shutil.copy2(ROOT / 'packaging/linux/csd-v7/backports.json', self.tree / index_path)
        with tarfile.open(self.tree / 'PerformanceDashboard.tar', 'w', format=tarfile.PAX_FORMAT,
                          pax_headers={'comment': COMMIT}) as archive:
            for file in self.project.rglob('*'):
                if file.is_file():
                    archive.add(file, arcname='PerformanceDashboard/' + str(file.relative_to(self.project)))
        metadata = self.tree / 'metadata'
        metadata.mkdir()
        sdk = dict(official=False, lock=dict(sha256=self.lock_sha), components=[dict(c,
                   resolved_commit=c['revision'], applied_patches=c.get('patches', [])) for c in self.lock['components']])
        (metadata / 'gnustep-toolchain-provenance.json').write_text(json.dumps(sdk))
        (metadata / 'pd-csd-build-sources.json').write_text(json.dumps(build_sources))
        inputs = source.policy.load(ROOT / 'packaging/release-inputs.json')
        receipt = dict(themeSourceRevision=inputs['adwaita']['revision'], toolchainLockSHA256=self.lock_sha,
                       toolchainProvenanceSHA256=source.policy.sha(metadata / 'gnustep-toolchain-provenance.json'))
        (metadata / 'theme-receipt.json').write_text(json.dumps(receipt))
        (metadata / 'container-inputs.json').write_text(json.dumps(dict(builderCommit=self.config['builder']['revision'])))
        (metadata / 'pd-csd-cache-receipt.json').write_text(json.dumps(dict(
            sdkProvenanceSHA256=source.policy.sha(metadata / 'gnustep-toolchain-provenance.json'),
            buildSourcesSHA256=source.policy.sha(metadata / 'pd-csd-build-sources.json'))))
        (metadata / 'host-libraries.txt').write_text('runtime/lib/libfixture.so\tlibfixture1\t1.0\n')
        debian = self.tree / 'debian'
        debian.mkdir()
        tiny_archive(debian / 'fixture_1.0.orig.tar.gz')
        file = debian / 'fixture_1.0.orig.tar.gz'
        (debian / 'fixture_1.0.dsc').write_text('Source: fixture\nVersion: 1.0\nChecksums-Sha256:\n '
            + source.policy.sha(file) + ' ' + str(file.stat().st_size) + ' ' + file.name + '\n')
        self.manifest = dict(schemaVersion=1, applicationCommit=COMMIT, applicationLockPath=self.config['lock'],
            customToolchainLockSHA256=self.lock_sha, lockFile=copy_lock, gitSources=records, patches=patches,
            trellisSource=dict(inputs['gnustep-trellis'], name='gnustep-trellis'),
            themeSource=dict(inputs['adwaita'], name='adwaita'),
            builderSource=dict(self.config['builder'], name='gnustep-cli-new'),
            packagerSource=dict(inputs['gnustep-packager'], name='gnustep-packager'), fallbackSource=fallback,
            publicBackportIndex=dict(file=index_path, sha256=source.policy.sha(self.tree / index_path)),
            distributionSources=[dict(name='fixture', revision='1.0')],
            distributionBinaries=[dict(package='libfixture1', source='fixture', revision='1.0')])
        self.save()
        # The active review record promises the libc symbol table, so its
        # glibc source and recipe are part of every complete archive.
        self.libc_recipe = self.add_libc_symbols()

    def save(self):
        (self.tree / 'sources.json').write_text(json.dumps(self.manifest))
        source.write_checksums(self.tree)

    def verify(self):
        return source.verify_tree(self.tree, COMMIT, self.lock_sha)

    def test_complete_synthetic_archive_has_8_sdk_patches_and_exact_theme_builder_fallback(self):
        result = self.verify()
        self.assertEqual(result['patchCount'], 8)
        self.assertEqual(result['gitSourceCount'], 15)
        by_name = {value['name']: value for value in self.manifest['gitSources']}
        self.assertEqual(by_name['adwaita']['revision'], self.manifest['themeSource']['revision'])
        self.assertEqual(by_name['gnustep-cli-new']['revision'], self.config['builder']['revision'])
        self.assertEqual(by_name['robin-map-fallback']['revision'], self.config['fallbackSource']['revision'])
        archive = self.root / 'sources.tar.gz'
        with tarfile.open(archive, 'w:gz') as target:
            target.add(self.tree, arcname='sources')
        self.assertTrue(source.verify_bundle(archive, COMMIT, self.lock_sha)['ok'])

    def shared_handoff(self, symbolizer=True):
        """The collector's work tree and dist/stage as the custom CSD path leaves them."""
        work = self.root / 'shared-work'
        work.mkdir()
        for entry in self.manifest['gitSources']:
            shutil.copy2(self.tree / entry['archiveFile'], work / (entry['name'] + '-' + entry['revision'] + '.tar.gz'))
        shutil.copy2(self.tree / 'PerformanceDashboard.tar', work / 'PerformanceDashboard.tar')
        shutil.copytree(self.tree / 'debian', work / 'debian')
        shutil.copytree(self.tree / 'custom-toolchain-lock', work / 'custom-sdk')
        stage = self.project / 'dist/stage'
        licenses = stage / 'metadata/licenses'
        licenses.mkdir(parents=True)
        shutil.copy2(self.tree / 'metadata/host-libraries.txt', licenses / 'host-libraries.txt')
        (stage / 'metadata').mkdir(exist_ok=True)
        shutil.copy2(self.project / source.package_check.LIBC_SYMBOLS_RECIPE,
                     stage / source.package_check.STAGED_LIBC_SYMBOLS_RECIPE)
        (stage / source.package_check.STAGED_LIBC_SYMBOLS_RECEIPT).write_text('{}')
        recipe = stage / source.package_check.STAGED_SYMBOLIZER_RECIPE
        if symbolizer:
            shutil.copy2(self.project / source.package_check.SYMBOLIZER_RECIPE, recipe)
            (stage / source.package_check.STAGED_SYMBOLIZER_RECEIPT).write_text(json.dumps(symbolizer_receipt(recipe)))
            for package, version in sorted(json.loads(recipe.read_text())['staticLibraryPackagesMinimum'].items()):
                debian_source(work / 'debian', STATIC_SOURCES[package], version)
        return work, recipe

    def test_custom_sources_refuse_a_stage_without_the_symbolizer(self):
        work, _ = self.shared_handoff(symbolizer=False)
        custom = {'provenance_path': self.tree / 'metadata/gnustep-toolchain-provenance.json'}
        with patch.object(collector, 'root', self.project), patch.object(collector, 'git', return_value=COMMIT), \
             patch.object(collector, 'evidence_module', return_value=source), \
             patch.object(collector.subprocess, 'check_output', side_effect=static_dpkg):
            with self.assertRaisesRegex(ValueError, 'staged llvm-symbolizer and its build receipt'):
                collector.finish_evidence(custom, work, self.tree / 'metadata')

    def test_shared_collector_handoff_preserves_strong_fifteen_source_receipt(self):
        spec = importlib.util.spec_from_file_location('shared_core', ROOT / 'scripts/collect-release-sources.py')
        core = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(core)
        work, _ = self.shared_handoff()
        custom = {'provenance_path': self.tree / 'metadata/gnustep-toolchain-provenance.json'}
        with patch.object(core, 'root', self.project), patch.object(core, 'git', return_value=COMMIT), \
             patch.object(core, 'evidence_module', return_value=source), \
             patch.object(core.subprocess, 'check_output', side_effect=static_dpkg):
            verifier, commit = core.finish_evidence(custom, work, self.tree / 'metadata')
        verifier.write_checksums(work)
        result = verifier.verify_tree(work, commit, self.lock_sha)
        self.assertEqual(result['gitSourceCount'], 15)
        self.assertEqual(result['patchCount'], 8)
        self.assertEqual(result['applicationCommit'], COMMIT)
        # The compatibility CLI must delegate, not acquire any sources itself.
        wrapper = (ROOT / 'scripts/collect-csd-sources.py').read_text()
        self.assertIn('core.collect(', wrapper)
        self.assertNotIn('urlopen', wrapper)
        self.assertNotIn('apt-get', wrapper)
        self.assertIn('custom-sdk/', (work / 'sources.json').read_text())

    def add_symbolizer_reference(self):
        metadata = self.tree / 'metadata'
        recipe = metadata / 'llvm-symbolizer-recipe.json'
        shutil.copy2(self.project / source.package_check.SYMBOLIZER_RECIPE, recipe)
        (metadata / 'llvm-symbolizer-build-receipt.json').write_text(json.dumps(symbolizer_receipt(recipe)))
        record = source.package_check.symbolizer_reference_source(recipe, metadata / 'llvm-symbolizer-build-receipt.json')
        self.manifest['referenceSources'] = [record]
        static = [item for item in self.manifest['distributionBinaries'] if 'staticIn' not in item]
        for package, version in sorted(json.loads(recipe.read_text())['staticLibraryPackagesMinimum'].items()):
            static.append(dict(package=package, version=version, source=STATIC_SOURCES[package], revision=version,
                               staticIn=source.package_check.STAGED_SYMBOLIZER))
            debian_source(self.tree / 'debian', STATIC_SOURCES[package], version)
        self.manifest['distributionBinaries'] = static
        self.manifest['distributionSources'] = [dict(name=n, revision=r) for n, r in
                                                sorted({(item['source'], item['revision']) for item in static})]
        self.save()
        return record

    def test_static_zlib_zstd_sources_follow_the_symbolizer_receipt(self):
        self.add_symbolizer_reference()
        self.verify()
        names = {item['source'] for item in self.manifest['distributionBinaries'] if 'staticIn' in item}
        self.assertEqual(names, {'zlib', 'libzstd'})
        binaries = self.manifest['distributionBinaries']
        zlib = next(item for item in binaries if item['package'] == 'zlib1g-dev')
        zlib['version'] = '1:1.2.0-1'
        self.save()
        with self.assertRaisesRegex(ValueError, 'differs from the llvm-symbolizer build receipt'):
            self.verify()
        self.manifest['distributionBinaries'] = [item for item in binaries if item is not zlib]
        self.save()
        with self.assertRaisesRegex(ValueError, 'differs from the llvm-symbolizer build receipt'):
            self.verify()
        stage = self.project / 'dist/stage'
        (stage / 'metadata').mkdir(parents=True)
        recipe = self.project / source.package_check.SYMBOLIZER_RECIPE
        (stage / source.package_check.STAGED_SYMBOLIZER_RECEIPT).write_text(json.dumps(symbolizer_receipt(recipe)))
        with patch.object(collector.subprocess, 'check_output', side_effect=static_dpkg):
            self.assertEqual({item['source'] for item in collector.symbolizer_static_packages(stage)}, {'zlib', 'libzstd'})
        newer = symbolizer_receipt(recipe)
        newer['staticLibraryPackages'] = {name: version + '+deb13u9' for name, version in newer['staticLibraryPackages'].items()}
        (stage / source.package_check.STAGED_SYMBOLIZER_RECEIPT).write_text(json.dumps(newer))
        def newer_dpkg(command, **kwargs):
            version = newer['staticLibraryPackages'][command[-1]]
            return version + '\t' + STATIC_SOURCES[command[-1]] + '\t' + version
        with patch.object(collector.subprocess, 'check_output', side_effect=newer_dpkg):
            self.assertEqual({item['package']: item['version'] for item in collector.symbolizer_static_packages(stage)},
                             newer['staticLibraryPackages'])
        with patch.object(collector.subprocess, 'check_output', side_effect=static_dpkg), \
             self.assertRaisesRegex(ValueError, 'llvm-symbolizer was built with'):
            collector.symbolizer_static_packages(stage)
        with patch.object(collector.subprocess, 'check_output', return_value='1:1.2.0-1\tzlib\t1:1.2.0-1'), \
             self.assertRaisesRegex(ValueError, 'llvm-symbolizer was built with'):
            collector.symbolizer_static_packages(stage)

    def test_reference_only_symbolizer_source_verifies_against_its_receipt(self):
        record = self.add_symbolizer_reference()
        self.assertEqual(self.verify()['referenceSourceCount'], 1)
        self.assertEqual(record['sha256'], json.loads((ROOT / source.package_check.SYMBOLIZER_RECIPE).read_text())['archiveSHA256'])
        # The reference-only LLVM tarball is named, not copied (glibc's .xz
        # source files are included, in debian/).
        self.assertFalse(any(path.suffix == '.xz' and path.name.startswith('llvm') for path in self.tree.rglob('*')))

    def test_reference_sha_must_equal_the_receipts_verified_tarball(self):
        record = self.add_symbolizer_reference()
        self.manifest['referenceSources'] = [dict(record, sha256='0' * 64)]
        self.save()
        with self.assertRaisesRegex(ValueError, 'differs from the one the build receipt verified'):
            self.verify()

    def test_reference_only_lgpl_component_refused(self):
        self.add_symbolizer_reference()
        gui = next(item for item in self.manifest['gitSources'] if item['name'] == 'libs-gui')
        gui.update(license='LGPL-2.1-or-later', referenceOnly=True)
        self.save()
        with self.assertRaisesRegex(ValueError, "referenceOnly is not allowed for libs-gui: its licence 'LGPL-2.1-or-later'"):
            self.verify()
        with self.assertRaisesRegex(ValueError, "referenceOnly is not allowed for libs-gui"):
            collector.refuse_reference_only(dict(name='libs-gui', license='LGPL-2.1-or-later', referenceOnly=True))
        with self.assertRaisesRegex(ValueError, 'only supported for the llvm-symbolizer recipe'):
            collector.refuse_reference_only(dict(name='other', license='Apache-2.0 WITH LLVM-exception', referenceOnly=True))
        self.assertIsNone(collector.refuse_reference_only(dict(name='libs-gui')))

    def test_reference_receipt_without_record_or_changed_recipe_refused(self):
        self.add_symbolizer_reference()
        self.manifest['referenceSources'] = []
        self.save()
        with self.assertRaisesRegex(ValueError, 'exactly one referenceOnly source'):
            self.verify()
        self.add_symbolizer_reference()
        recipe = self.tree / 'metadata/llvm-symbolizer-recipe.json'
        recipe.write_text(recipe.read_text().replace('"host"', '"host" ', 1) + ' ')
        self.save()
        with self.assertRaisesRegex(ValueError, 'recipe differs from the application'):
            self.verify()

    def test_collector_references_the_staged_symbolizer_by_its_receipt(self):
        stage = self.project / 'dist/stage'
        with patch.object(collector, 'root', self.project):
            self.assertIsNone(collector.symbolizer_reference(stage))
            (stage / 'runtime/bin').mkdir(parents=True)
            (stage / source.package_check.STAGED_SYMBOLIZER).write_bytes(b'synthetic')
            with self.assertRaisesRegex(ValueError, 'has no build receipt'):
                collector.symbolizer_reference(stage)
            (stage / 'metadata').mkdir()
            recipe = stage / source.package_check.STAGED_SYMBOLIZER_RECIPE
            shutil.copy2(self.project / source.package_check.SYMBOLIZER_RECIPE, recipe)
            (stage / source.package_check.STAGED_SYMBOLIZER_RECEIPT).write_text(json.dumps(symbolizer_receipt(recipe)))
            record = collector.symbolizer_reference(stage)
            self.assertEqual((record['referenceOnly'], record['license']), (True, 'Apache-2.0 WITH LLVM-exception'))
            recipe.write_text(recipe.read_text() + ' ')
            with self.assertRaisesRegex(ValueError, "staged llvm-symbolizer recipe differs"):
                collector.symbolizer_reference(stage)

    def test_shared_collector_handoff_carries_the_symbolizer_reference(self):
        work, recipe = self.shared_handoff()
        custom = {'provenance_path': self.tree / 'metadata/gnustep-toolchain-provenance.json'}
        with patch.object(collector, 'root', self.project), patch.object(collector, 'git', return_value=COMMIT), \
             patch.object(collector, 'evidence_module', return_value=source), \
             patch.object(collector.subprocess, 'check_output', side_effect=static_dpkg):
            verifier, commit = collector.finish_evidence(custom, work, self.tree / 'metadata')
        verifier.write_checksums(work)
        result = verifier.verify_tree(work, commit, self.lock_sha)
        self.assertEqual((result['gitSourceCount'], result['referenceSourceCount']), (15, 1))
        manifest = json.loads((work / 'sources.json').read_text())
        self.assertEqual(manifest['referenceSources'][0]['sha256'], symbolizer_receipt(recipe)['archive']['sha256'])

    def libc_symbols_recipe(self):
        """The application's libc-symbols recipe, its glibc source pinned to
        synthetic Debian source files (a .dsc and the two archives it lists)."""
        recipe = json.loads((ROOT / source.package_check.LIBC_SYMBOLS_RECIPE).read_text())
        name, version = recipe['source']['name'], recipe['source']['version']
        debian = self.tree / 'debian'
        orig, delta = debian / (name + '_2.41.orig.tar.xz'), debian / (name + '_' + version + '.debian.tar.xz')
        tiny_archive(orig)
        delta.write_bytes(b'synthetic debian delta')
        dsc = debian / (name + '_' + version + '.dsc')
        dsc.write_text('Source: %s\nVersion: %s\nChecksums-Sha256:\n' % (name, version) + ''.join(
            ' %s %d %s\n' % (source.policy.sha(f), f.stat().st_size, f.name) for f in (orig, delta)))
        recipe['source']['files'] = [dict(file=f.name, sha256=source.policy.sha(f), size=f.stat().st_size,
                                          fallbackURL='https://snapshot.invalid/' + f.name) for f in (dsc, orig, delta)]
        target = self.project / source.package_check.LIBC_SYMBOLS_RECIPE
        target.write_text(json.dumps(recipe, indent=2) + '\n')
        # The project's review record pins the recipe and its source files:
        # pin the synthetic ones, so the record and the recipe beside it agree
        # (check_review_inputs compares them), and carry the notice it names.
        review_path = self.project / self.config['reviewInputs']
        review = json.loads(review_path.read_text())
        record = review['libcSymbols']
        record['recipe']['sha256'] = source.policy.sha(target)
        record['sourceFiles'] = [{key: f[key] for key in ('file', 'sha256', 'size')} for f in recipe['source']['files']]
        review_path.write_text(json.dumps(review, indent=2) + '\n')
        notice = review_path.parent / record['notice']['path']
        notice.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(ROOT / 'packaging/linux' / record['notice']['path'], notice)
        # check_review_inputs also compares the record's table with the table
        # record beside it.
        tables = Path(source.package_check.LIBC_SYMBOLS_TABLES).name
        shutil.copy2(ROOT / 'packaging/linux' / tables, review_path.parent / tables)
        with tarfile.open(self.tree / 'PerformanceDashboard.tar', 'w', format=tarfile.PAX_FORMAT,
                          pax_headers={'comment': COMMIT}) as archive:
            for file in self.project.rglob('*'):
                if file.is_file():
                    archive.add(file, arcname='PerformanceDashboard/' + str(file.relative_to(self.project)))
        return recipe, target

    def add_libc_symbols(self):
        recipe, target = self.libc_symbols_recipe()
        shutil.copy2(target, self.tree / 'metadata/libc-symbols-recipe.json')
        (self.tree / 'metadata/libc-symbols-build-receipt.json').write_text('{}')
        self.manifest['distributionBinaries'].append(dict(
            package='libc6-dbg', version=recipe['package']['version'], source='glibc',
            revision=recipe['source']['version'], dataIn=source.package_check.libc_symbols_staged_files(recipe)[0]))
        self.manifest['distributionSources'] = [dict(name=n, revision=r) for n, r in sorted(
            {(item['source'], item['revision']) for item in self.manifest['distributionBinaries']})]
        self.save()
        return recipe

    def test_glibc_source_for_the_libc_symbol_table_is_included_as_pinned(self):
        recipe = self.libc_recipe
        self.verify()
        self.assertIn(dict(name='glibc', revision=recipe['source']['version']), self.manifest['distributionSources'])
        dsc = self.tree / 'debian' / recipe['source']['files'][0]['file']
        original = dsc.read_text()
        dsc.write_text(original + '\n')
        self.save()
        with self.assertRaisesRegex(ValueError, 'glibc source differs from the libc-symbols recipe'):
            self.verify()
        dsc.write_text(original)
        binaries = self.manifest['distributionBinaries']
        self.manifest['distributionBinaries'] = [item for item in binaries if 'dataIn' not in item]
        self.save()
        with self.assertRaisesRegex(ValueError, 'package inventory differs from its recipe'):
            self.verify()
        self.manifest['distributionBinaries'] = binaries
        metadata_recipe = self.tree / 'metadata/libc-symbols-recipe.json'
        metadata_recipe.write_text(metadata_recipe.read_text() + ' ')
        self.save()
        with self.assertRaisesRegex(ValueError, 'libc-symbols recipe differs from the application'):
            self.verify()
        # A record that promises the table and an archive without its source.
        metadata_recipe.unlink()
        self.manifest['distributionBinaries'] = [item for item in binaries if 'dataIn' not in item]
        self.manifest['distributionSources'] = [dict(name='fixture', revision='1.0')]
        for pin in recipe['source']['files']:
            (self.tree / 'debian' / pin['file']).unlink()
        self.save()
        with self.assertRaisesRegex(ValueError, 'promises the libc symbol table'):
            self.verify()

    def test_collector_fetches_the_pinned_glibc_source_and_refuses_other_bytes(self):
        recipe, target = self.libc_recipe, self.project / source.package_check.LIBC_SYMBOLS_RECIPE
        pins = {pin['file']: (self.tree / 'debian' / pin['file']).read_bytes() for pin in recipe['source']['files']}
        stage = self.project / 'dist/stage'
        with patch.object(collector, 'root', self.project):
            self.assertEqual(collector.libc_symbols_packages(stage), [])
            table = stage / source.package_check.STAGED_LIBC_SYMBOLS_DIR
            table.mkdir(parents=True)
            with self.assertRaisesRegex(ValueError, 'has no build receipt'):
                collector.libc_symbols_packages(stage)
            (stage / 'metadata').mkdir()
            shutil.copy2(target, stage / source.package_check.STAGED_LIBC_SYMBOLS_RECIPE)
            (stage / source.package_check.STAGED_LIBC_SYMBOLS_RECEIPT).write_text('{}')
            self.assertEqual(collector.libc_symbols_packages(stage)[0]['source'], 'glibc')
            served = []
            def fetch(url, timeout=None):
                served.append(url)
                return io.BytesIO(pins[url.rsplit('/', 1)[1]])
            debian = self.root / 'fetched'
            debian.mkdir()
            with patch.object(collector.subprocess, 'run', side_effect=subprocess.CalledProcessError(100, 'apt-get')), \
                 patch.object(collector.urllib.request, 'urlopen', side_effect=fetch):
                collector.fetch_libc_symbols_source(debian, stage)
            self.assertEqual(sorted(p.name for p in debian.iterdir()), sorted(pins))
            self.assertEqual(len(served), 3)
            pins[recipe['source']['files'][1]['file']] += b'changed'
            for file in debian.iterdir():
                file.unlink()
            with patch.object(collector.subprocess, 'run', side_effect=subprocess.CalledProcessError(100, 'apt-get')), \
                 patch.object(collector.urllib.request, 'urlopen', side_effect=fetch), \
                 self.assertRaisesRegex(ValueError, "is not the libc-symbols recipe's glibc source file"):
                collector.fetch_libc_symbols_source(debian, stage)
            (stage / source.package_check.STAGED_LIBC_SYMBOLS_RECIPE).write_text('{}')
            with self.assertRaisesRegex(ValueError, "staged libc-symbols recipe differs"):
                collector.libc_symbols_packages(stage)

    def test_runtime_auxiliary_declaration_and_archive_are_required(self):
        entries = self.manifest['gitSources']
        runtime = next(item for item in entries if item['name'] == 'appimage-runtime')
        self.assertRegex(runtime['revision'], '^[0-9a-f]{40}$')
        self.assertRegex(runtime['archiveSHA256'], '^[0-9a-f]{64}$')
        self.manifest['gitSources'] = [item for item in entries if item is not runtime]
        self.save()
        with self.assertRaisesRegex(ValueError, 'auxiliary source missing/different'):
            self.verify()
        self.manifest['gitSources'] = entries
        self.save()
        (self.tree / runtime['archiveFile']).unlink()
        with self.assertRaises((OSError, ValueError)):
            self.verify()

    def test_fallback_pinned_archive_mismatch_refused(self):
        self.manifest['fallbackSource']['archiveSHA256'] = '0' * 64
        self.save()
        with self.assertRaisesRegex(ValueError, 'fallback archive pin mismatch'):
            self.verify()

    def test_cmake_evidence_changed_refused(self):
        self.manifest['fallbackSource']['upstreamBuildDescription']['sha256'] = '0' * 64
        self.save()
        with self.assertRaisesRegex(ValueError, 'CMake evidence changed'):
            self.verify()

    def test_applied_application_source_change_in_archive_refused(self):
        review = source.policy.load(self.project / self.config['reviewInputs'])
        applied = review['applicationPatches'][0]['appliedSource']['path']
        (self.project / applied).write_text('changed source fixture')
        with tarfile.open(self.tree / 'PerformanceDashboard.tar', 'w', format=tarfile.PAX_FORMAT,
                          pax_headers={'comment': COMMIT}) as archive:
            for file in self.project.rglob('*'):
                if file.is_file():
                    archive.add(file, arcname='PerformanceDashboard/' + str(file.relative_to(self.project)))
        self.save()
        with self.assertRaisesRegex(ValueError, 'applied application source differs'):
            self.verify()

    def test_missing_theme_source_refused(self):
        self.manifest['gitSources'] = [v for v in self.manifest['gitSources'] if v['name'] != 'adwaita']
        self.save()
        with self.assertRaisesRegex(ValueError, 'corresponding source: adwaita'):
            self.verify()

    def test_missing_trellis_source_refused(self):
        self.manifest['gitSources'] = [v for v in self.manifest['gitSources'] if v['name'] != 'gnustep-trellis']
        self.save()
        with self.assertRaisesRegex(ValueError, 'corresponding source: gnustep-trellis'):
            self.verify()

    def test_missing_trellis_record_has_clean_policy_error(self):
        del self.manifest['trellisSource']
        self.save()
        with self.assertRaisesRegex(ValueError, 'Trellis corresponding source record missing'):
            self.verify()

    def test_older_archive_without_trellis_dependency_still_verifies(self):
        inputs = self.project / 'packaging/release-inputs.json'
        value = json.loads(inputs.read_text())
        del value['gnustep-trellis']
        inputs.write_text(json.dumps(value))
        removed = next(v for v in self.manifest['gitSources'] if v['name'] == 'gnustep-trellis')
        (self.tree / removed['archiveFile']).unlink()
        self.manifest['gitSources'] = [v for v in self.manifest['gitSources'] if v is not removed]
        del self.manifest['trellisSource']
        with tarfile.open(self.tree / 'PerformanceDashboard.tar', 'w', format=tarfile.PAX_FORMAT,
                          pax_headers={'comment': COMMIT}) as archive:
            for file in self.project.rglob('*'):
                if file.is_file():
                    archive.add(file, arcname='PerformanceDashboard/' + str(file.relative_to(self.project)))
        self.save()
        self.assertEqual(self.verify()['gitSourceCount'], 14)

    def test_changed_trellis_revision_refused(self):
        entry = next(v for v in self.manifest['gitSources'] if v['name'] == 'gnustep-trellis')
        entry['revision'] = '0' * 40
        self.save()
        with self.assertRaisesRegex(ValueError, 'corresponding source: gnustep-trellis'):
            self.verify()

    def test_csd_patch_missing_or_changed_refused(self):
        patch = next(v for v in self.manifest['patches'] if 'csd-v7' in v['lockPath'])
        (self.tree / patch['file']).write_bytes(b'changed patch')
        self.save()
        with self.assertRaisesRegex(ValueError, 'patch bytes differ'):
            self.verify()

    def test_wrong_app_commit_or_lock_refused(self):
        with self.assertRaisesRegex(ValueError, 'application source commit mismatch'):
            source.verify_tree(self.tree, 'f' * 40, self.lock_sha)
        with self.assertRaisesRegex(ValueError, 'source lock digest mismatch'):
            source.verify_tree(self.tree, COMMIT, '0' * 64)

    def test_fallback_record_cannot_silently_use_old_tag(self):
        self.manifest['fallbackSource'] = dict(self.manifest['fallbackSource'], revision='d' * 40)
        self.save()
        with self.assertRaisesRegex(ValueError, 'corresponding source: robin-map-fallback'):
            self.verify()

    def test_theme_receipt_or_builder_identity_missing_refused(self):
        (self.tree / 'metadata/theme-receipt.json').unlink()
        self.save()
        with self.assertRaises(OSError):
            self.verify()

    def test_debian_original_source_missing_refused(self):
        (self.tree / 'debian/fixture_1.0.orig.tar.gz').unlink()
        self.save()
        with self.assertRaises(OSError):
            self.verify()

    def test_manifest_path_escape_and_incomplete_checksum_inventory_refused(self):
        self.manifest['lockFile'] = '../outside'
        self.save()
        with self.assertRaisesRegex(ValueError, 'unsafe manifest path'):
            self.verify()
        self.manifest['lockFile'] = 'custom-toolchain-lock/v017-custom-toolchain.lock.proposed.json'
        self.save()
        lines = (self.tree / 'SHA256SUMS').read_text().splitlines()
        (self.tree / 'SHA256SUMS').write_text('\n'.join(lines[:-1]) + '\n')
        with self.assertRaisesRegex(ValueError, 'checksum inventory incomplete'):
            self.verify()

    def test_structured_receipt_is_separate_from_collection_stdout_and_never_clobbers(self):
        receipt = self.root / 'collection-proof.json'
        result = dict(ok=True, applicationCommit=COMMIT)
        wrapper_spec = importlib.util.spec_from_file_location('source_wrapper', ROOT / 'scripts/collect-csd-sources.py')
        wrapper = importlib.util.module_from_spec(wrapper_spec)
        wrapper_spec.loader.exec_module(wrapper)
        def collect(*args):
            print('synthetic apt progress: not JSON')
            return result
        args = ['collect-csd-sources.py', '--version', '0.1.7-review', '--output', str(self.root / 'output'),
                '--receipt-output', str(receipt)]
        with patch.object(source.sys, 'argv', args), \
             patch.dict(source.os.environ, GNUSTEP_CLI_ROOT=str(self.root)), \
             patch.object(wrapper, 'collect', side_effect=collect), \
             contextlib.redirect_stdout(io.StringIO()) as output:
            self.assertIsNone(wrapper.main())
            self.assertIn('not JSON', output.getvalue())
            self.assertEqual(json.loads(receipt.read_text()), result)
            with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
                wrapper.main()
            self.assertEqual(json.loads(receipt.read_text()), result)

    def test_outer_tar_path_escape_refused_without_extraction(self):
        archive = self.root / 'unsafe.tar.gz'
        with tarfile.open(archive, 'w:gz') as target:
            member = tarfile.TarInfo('../outside')
            member.size = 1
            target.addfile(member, io.BytesIO(b'x'))
        with self.assertRaisesRegex(ValueError, 'unsafe source bundle path'):
            source.verify_bundle(archive, COMMIT, self.lock_sha)
        self.assertFalse((self.root / 'outside').exists())


if __name__ == '__main__':
    unittest.main()
