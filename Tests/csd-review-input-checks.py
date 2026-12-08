#!/usr/bin/env python3
"""Mutation checks for combined review identity and exact direct-library gates."""
import importlib.util
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("csd_review", ROOT / "scripts/check-csd-package.py")
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)


ACTIVE_REVIEW = json.loads((ROOT / "packaging/linux/csd-ci-inputs.json").read_text())["reviewInputs"]


class ReviewChecks(unittest.TestCase):
    def test_historical_review_records_are_unchanged(self):
        self.assertEqual(hashlib.sha256((ROOT / 'packaging/linux/v017-review-inputs.json').read_bytes()).hexdigest(),
                         'b087dd3684612a583a35d8ce17618cc988727f4c4c290ebc479a1899ea6d7297')
        self.assertEqual(hashlib.sha256((ROOT / 'packaging/linux/v018-review-inputs.json').read_bytes()).hexdigest(),
                         '8e041324164a41a785faedbd90df85559605d325dcdb08c905836e15582fbf8e')
        self.assertEqual(hashlib.sha256((ROOT / 'packaging/linux/v019-review-inputs.json').read_bytes()).hexdigest(),
                         '8fb4e12fb81e4c4fa5689fcd4f1c916224a7b9b1819d87c60e6733841b8051d5')
        self.assertEqual(hashlib.sha256((ROOT / 'packaging/linux/v0110-review-inputs.json').read_bytes()).hexdigest(),
                         '868e3cc0df5e2a7ef8c27d4df120b5c099e9d022e9326f483ce5d9b983e2f554')
        self.assertEqual(hashlib.sha256((ROOT / 'packaging/linux/v0111-review-inputs.json').read_bytes()).hexdigest(),
                         'ef61f2fac8fac00e0485976ad5389724bb9e6f96b98b1b3b521106d2b6d34d5b')
        self.assertEqual(hashlib.sha256((ROOT / 'packaging/linux/v0112-review-inputs.json').read_bytes()).hexdigest(),
                         'd6b9ff9ba442a01b41412ad4863782667d51310f7955f1a16645f015426f4291')
        self.assertEqual(hashlib.sha256((ROOT / 'packaging/linux/v0113-review-inputs.json').read_bytes()).hexdigest(),
                         '4ed50ef6301c7147f3103b75f6e550d2ae8e950a152e8dd42c819b5d5e31583d')

    def test_v018_record_is_unchanged_and_v019_retains_its_inputs(self):
        previous = ROOT / 'packaging/linux/v018-review-inputs.json'
        self.assertEqual(hashlib.sha256(previous.read_bytes()).hexdigest(),
                         '8e041324164a41a785faedbd90df85559605d325dcdb08c905836e15582fbf8e')
        old = json.loads(previous.read_text())
        current = json.loads((ROOT / 'packaging/linux/v019-review-inputs.json').read_text())
        old.pop('applicationReview')
        current.pop('applicationReview')
        self.assertEqual(current, old)

    def test_v0111_retains_the_v0110_inputs(self):
        old = json.loads((ROOT / 'packaging/linux/v0110-review-inputs.json').read_text())
        current = json.loads((ROOT / 'packaging/linux/v0111-review-inputs.json').read_text())
        for record in (old, current):
            record.pop('note')
            record.pop('applicationReview')
        self.assertEqual(current, old)

    def test_v0112_retains_the_v0111_inputs_apart_from_the_symbolizer(self):
        old = json.loads((ROOT / 'packaging/linux/v0111-review-inputs.json').read_text())
        current = json.loads((ROOT / 'packaging/linux/v0112-review-inputs.json').read_text())
        # package-stage.sh changed only to stage the symbolizer, so its bound
        # digest is the one that may differ.
        self.assertIn('symbolizer', current)
        for record in (old, current):
            record.pop('note')
            record.pop('applicationReview')
            record['applicationPatches'][0]['appliedSource'].pop('sha256')
        current.pop('symbolizer')
        self.assertEqual(current, old)

    def test_v0113_retains_the_v0112_inputs_apart_from_the_libc_symbols(self):
        old = json.loads((ROOT / 'packaging/linux/v0112-review-inputs.json').read_text())
        current = json.loads((ROOT / 'packaging/linux/v0113-review-inputs.json').read_text())
        # package-stage.sh changed only to stage the libc symbol table, so its
        # bound digest is the one that may differ.
        self.assertEqual(current['reviewedPatchCount'], 17)
        self.assertIn('libcSymbols', current)
        for record in (old, current):
            record.pop('note')
            record.pop('applicationReview')
            record['applicationPatches'][0]['appliedSource'].pop('sha256')
        current.pop('libcSymbols')
        self.assertEqual(current, old)

    def test_v0114_retains_the_v0113_inputs_but_the_libc_table(self):
        self.assertEqual(ACTIVE_REVIEW, 'packaging/linux/v0114-review-inputs.json')
        old = json.loads((ROOT / 'packaging/linux/v0113-review-inputs.json').read_text())
        current = json.loads((ROOT / ACTIVE_REVIEW).read_text())
        # package-stage.sh changes only to stage and check libgsperf, so its
        # bound digest is the one that may differ, and must be the current file's.
        self.assertEqual(current['applicationPatches'][0]['appliedSource']['sha256'],
                         hashlib.sha256((ROOT / 'scripts/package-stage.sh').read_bytes()).hexdigest())
        # The libc table is rebuilt for the builder image's glibc security
        # update; it binds the current recipe, and the notice is unchanged.
        libc = current['libcSymbols']
        self.assertEqual((libc['libc6Version'], libc['buildId'], libc['table']['sha256'], libc['table']['rows']),
                         ('2.41-12+deb13u6', 'e907bd205d03af51e2d0b55c81ba97353bd2e3f5',
                          '556c981011c452d6e35ce75ff608489e0e62c3a7c0d646b27a07235edc86f8a2', 1590))
        self.assertEqual(libc['recipe']['sha256'],
                         hashlib.sha256((ROOT / 'packaging/linux/libc-symbols.json').read_bytes()).hexdigest())
        self.assertEqual(libc['notice'], old['libcSymbols']['notice'])
        for record in (old, current):
            record.pop('note')
            record.pop('applicationReview')
            record.pop('libcSymbols')
            record['applicationPatches'][0]['appliedSource'].pop('sha256')
        self.assertEqual(current, old)

    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="pd-review-input-")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.inputs = self.root / "linux"
        shutil.copytree(ROOT / "packaging/linux", self.inputs)
        self.manifest = self.inputs / Path(ACTIVE_REVIEW).name

    def update_manifest(self, change):
        value = json.loads(self.manifest.read_text())
        change(value)
        self.manifest.write_text(json.dumps(value))

    def removal_case(self, content, custom=True):
        source = (ROOT / "scripts/package-stage.sh").read_text()
        start = source.index("# In the custom CSD path, the GUI installs")
        stop = source.index("# gnustep-base ignores config files", start)
        runtime = self.root / "runtime"
        defaults = runtime / "etc/GNUstep/GlobalDefaults.plist"
        defaults.parent.mkdir(parents=True, exist_ok=True)
        defaults.write_text(content)
        result = subprocess.run(["bash", "-c", "set -euo pipefail\n" + source[start:stop]],
            env=dict(os.environ, runtime=str(runtime), PD_CSD_TOOLCHAIN_LOCK="reviewed" if custom else ""),
            capture_output=True, text=True, timeout=3)
        return result, defaults.read_text()

    def test_csd_default_removal_fails_closed_on_missing_duplicate_or_variant(self):
        exact = "  GSX11HandlesWindowDecorations = NO;\n"
        result, content = self.removal_case("{\n" + exact + "}\n")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("GSX11HandlesWindowDecorations", content)
        for content in ("{\n}\n", "{\n\tGSX11HandlesWindowDecorations = NO;\n}\n",
                        "{\n" + exact * 2 + "}\n", "{\n" + exact + " GSX11HandlesWindowDecorations=NO;\n}\n"):
            with self.subTest(content=content):
                result, remaining = self.removal_case(content)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("package-stage:", result.stderr)

    def test_managed_defaults_are_unchanged(self):
        original = "{\n  GSX11HandlesWindowDecorations = NO;\n}\n"
        result, content = self.removal_case(original, custom=False)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(content, original)

    def test_reviewed_combination_and_order(self):
        result = check.check_review_inputs(self.manifest)
        self.assertEqual(result["sdkPatchCount"], 16)
        self.assertEqual(result["applicationPatchCount"], 1)
        self.update_manifest(lambda value: value["sdkPatchOrder"].reverse())
        with self.assertRaisesRegex(ValueError, "order/count"):
            check.check_review_inputs(self.manifest)

    def test_changed_sdk_patch_bytes_refused(self):
        value = json.loads(self.manifest.read_text())
        target = self.inputs / value["sdkPatchOrder"][-1]["path"]
        target.write_bytes(target.read_bytes() + b"changed")
        with self.assertRaisesRegex(ValueError, "SHA-256 mismatch"):
            check.check_review_inputs(self.manifest)

    def symbolizer_record(self):
        """A review record for the llvm-symbolizer, derived from the recipe."""
        recipe = json.loads((self.inputs / "llvm-symbolizer.json").read_text())
        digest = lambda name: hashlib.sha256((self.inputs / name).read_bytes()).hexdigest()
        return {"recipe": {"path": "llvm-symbolizer.json", "sha256": digest("llvm-symbolizer.json")},
                "signerKey": {"path": recipe["signer"]["keyFile"], "sha256": digest(recipe["signer"]["keyFile"])},
                "notices": [{"path": n["path"], "sha256": n["sha256"]} for n in recipe["notices"]],
                "buildReceipt": {"archiveSHA256": recipe["archiveSHA256"], "outputSHA256": "e" * 64,
                                 "outputSize": 6856240},
                "referenceLicenseAllowlist": sorted(check.REFERENCE_ONLY_LICENSES),
                "stagedFiles": check.symbolizer_staged_files(recipe)}

    def test_symbolizer_record_binds_recipe_key_notices_receipt_and_layout(self):
        record = self.symbolizer_record()
        self.update_manifest(lambda value: value.update(symbolizer=record))
        result = check.check_review_inputs(self.manifest)["symbolizer"]
        self.assertEqual((result["outputSHA256"], result["noticeCount"]), ("e" * 64, 6))
        self.assertEqual(record["stagedFiles"][:2], ["runtime/bin/llvm-symbolizer", "runtime/bin/llvm-addr2line"])
        mutations = [
            ("archive differs", lambda r: r["buildReceipt"].update(archiveSHA256="0" * 64)),
            ("output identity missing", lambda r: r["buildReceipt"].update(outputSHA256="not-a-digest")),
            ("recipe SHA-256 mismatch", lambda r: r["recipe"].update(sha256="0" * 64)),
            ("signer key differs", lambda r: r["signerKey"].update(sha256="0" * 64)),
            ("notices differ", lambda r: r["notices"].pop()),
            ("licence allowlist", lambda r: r["referenceLicenseAllowlist"].append("GPL-3.0-or-later")),
            ("staged files differ", lambda r: r["stagedFiles"].remove("runtime/bin/llvm-addr2line")),
        ]
        for message, mutate in mutations:
            changed = json.loads(json.dumps(record))
            mutate(changed)
            self.update_manifest(lambda value: value.update(symbolizer=changed))
            with self.assertRaisesRegex(ValueError, message):
                check.check_review_inputs(self.manifest)
        # A notice whose bytes changed under an unchanged record.
        self.update_manifest(lambda value: value.update(symbolizer=record))
        (self.inputs / record["notices"][0]["path"]).write_text("changed")
        with self.assertRaisesRegex(ValueError, "notice"):
            check.check_review_inputs(self.manifest)

    def test_libc_symbols_record_binds_recipe_notice_packages_table_and_layout(self):
        record = json.loads(self.manifest.read_text())["libcSymbols"]
        result = check.check_review_inputs(self.manifest)["libcSymbols"]
        self.assertEqual((result["tableSHA256"], result["sourceFiles"]), (record["table"]["sha256"], 3))
        self.assertEqual(record["stagedFiles"][0], "runtime/share/gsperformance/libc-symbols/" + record["buildId"] + ".tsv")
        mutations = [
            ("recipe SHA-256 mismatch", lambda r: r["recipe"].update(sha256="0" * 64)),
            ("not the application's", lambda r: r["recipe"].update(path="llvm-symbolizer.json")),
            ("notice differs", lambda r: r["notice"].update(sha256="0" * 64)),
            ("libc build differs", lambda r: r.update(libc6Version=r["libc6Version"] + ".1")),
            (".deb differs", lambda r: r["package"].update(size=1)),
            ("source files differ", lambda r: r["sourceFiles"].pop()),
            ("needs its SHA-256", lambda r: r["table"].update(rows=0)),
            ("staged files differ", lambda r: r["stagedFiles"].pop()),
        ]
        for message, mutate in mutations:
            with self.subTest(message=message):
                changed = json.loads(json.dumps(record))
                mutate(changed)
                self.update_manifest(lambda value: value.update(libcSymbols=changed))
                with self.assertRaisesRegex(ValueError, message):
                    check.check_review_inputs(self.manifest)
        # A recipe that marks the glibc source reference-only is refused, even
        # with the record's digest updated to match.
        self.update_manifest(lambda value: value.update(libcSymbols=record))
        recipe_path = self.inputs / "libc-symbols.json"
        recipe = json.loads(recipe_path.read_text())
        recipe["source"]["referenceOnly"] = True
        recipe_path.write_text(json.dumps(recipe))
        self.update_manifest(lambda value: value["libcSymbols"]["recipe"].update(sha256=check.digest(recipe_path)))
        with self.assertRaisesRegex(ValueError, "not included"):
            check.check_review_inputs(self.manifest)
        # The notice's bytes changed under an unchanged record.
        recipe_path.write_bytes((ROOT / "packaging/linux/libc-symbols.json").read_bytes())
        self.update_manifest(lambda value: value.update(libcSymbols=record))
        (self.inputs / record["notice"]["path"]).write_text("changed")
        with self.assertRaisesRegex(ValueError, "notice"):
            check.check_review_inputs(self.manifest)

    def test_application_patch_cannot_be_asserted_against_other_source(self):
        self.update_manifest(lambda value: value["applicationPatches"][0]["appliedSource"].update(sha256="0" * 64))
        with self.assertRaisesRegex(ValueError, "applied application source SHA-256 mismatch"):
            check.check_review_inputs(self.manifest)

    def test_forced_negative_xfixes_refused_even_with_updated_lock_digest(self):
        lock = self.inputs / "v017-custom-toolchain.lock.proposed.json"
        value = json.loads(lock.read_text())
        value["components"][-1]["configure_args"].append("ac_cv_lib_Xfixes_XFixesSelectSelectionInput=no")
        lock.write_text(json.dumps(value))
        self.update_manifest(lambda value: value["toolchainLock"].update(sha256=check.digest(lock)))
        with self.assertRaisesRegex(ValueError, "forces an XFixes"):
            check.check_review_inputs(self.manifest)

    def test_exact_direct_dependencies_reject_extra_and_missing(self):
        policy = self.inputs / "v017-backend-needed.json"
        expected = json.loads(policy.read_text())["expectedNeeded"]
        backend = self.root / "fixture"
        backend.write_bytes(b"synthetic ELF identity only")
        log = self.root / "link.log"
        log.write_text("synthetic executed-command fixture\n")
        for libraries, accepted in ((expected, True), (expected + ["libXft.so.2"], False),
                                    ([name for name in expected if name != "libXfixes.so.3"], False)):
            output = "\n".join(" (NEEDED) Shared library: [" + name + "]" for name in libraries)
            with self.subTest(libraries=libraries), patch.object(check.subprocess, "run",
                    return_value=subprocess.CompletedProcess([], 0, output, "")):
                if accepted:
                    self.assertEqual(check.check_backend_needed(backend, policy, log)["needed"], sorted(expected))
                else:
                    with self.assertRaisesRegex(ValueError, "DT_NEEDED differs"):
                        check.check_backend_needed(backend, policy, log)

    def test_combined_packaging_route_cannot_omit_link_log(self):
        fixtures_spec = importlib.util.spec_from_file_location("csd_fixtures", ROOT / "Tests/csd-package-checks.py")
        fixtures = importlib.util.module_from_spec(fixtures_spec)
        fixtures_spec.loader.exec_module(fixtures)
        fixture = fixtures.CSDChecks("test_matching_synthetic_input_identities_only")
        fixture.setUp()
        self.addCleanup(fixture.doCleanups)
        args = fixture.fixture_inputs()
        lock = Path(args.lock)
        value = json.loads(lock.read_text())
        value["pd_review"] = {"review_inputs": "review.json"}
        lock.write_text(json.dumps(value))
        provenance = Path(args.sdk) / "gnustep-toolchain-provenance.json"
        value = json.loads(provenance.read_text())
        value["lock"]["sha256"] = check.digest(lock)
        provenance.write_text(json.dumps(value))
        (lock.parent / "review.json").write_text(json.dumps({"backendNeededPolicy": {"path": "policy.json"}}))
        (lock.parent / "policy.json").write_text("{}")
        with patch.object(check, "check_review_inputs", return_value={"lockSHA256": check.digest(lock)}), \
                patch.dict(os.environ, {}, clear=True):
            with self.assertRaisesRegex(ValueError, "require PD_CSD_BACKEND_LINK_LOG"):
                check.check_inputs(args)

    def test_explicit_production_manifest_refuses_a_different_lock(self):
        fixtures_spec = importlib.util.spec_from_file_location("csd_other_fixture", ROOT / "Tests/csd-package-checks.py")
        fixtures = importlib.util.module_from_spec(fixtures_spec)
        fixtures_spec.loader.exec_module(fixtures)
        fixture = fixtures.CSDChecks("test_matching_synthetic_input_identities_only")
        fixture.setUp()
        self.addCleanup(fixture.doCleanups)
        args = fixture.fixture_inputs()
        args.review_inputs = str(ROOT / ACTIVE_REVIEW)
        with self.assertRaisesRegex(ValueError, "review manifest names another lock"):
            check.check_inputs(args)


if __name__ == "__main__":
    unittest.main()
