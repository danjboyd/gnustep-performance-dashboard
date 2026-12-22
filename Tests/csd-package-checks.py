#!/usr/bin/env python3
"""Static unit fixtures only; no custom SDK or inspected binary is executed."""
import argparse
import copy
import hashlib
import importlib.util
import json
import os
import re
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("csd_check", ROOT / "scripts/check-csd-package.py")
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)


class CSDChecks(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="pd-csd-unit-")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.stage = self.root / "stage"
        self.backend = self.stage / check.STAGED_BACK
        self.gui = self.stage / check.GUI
        self.backend.parent.mkdir(parents=True)
        self.gui.parent.mkdir(parents=True)
        # Synthetic fixtures, deliberately not executable ELF payloads.
        self.backend.write_bytes(b"\x7fELF" + b"\0".join(check.KEYS))
        self.gui.write_bytes(b"\x7fELFfixture")

    def test_required_backend_keys_fail_closed(self):
        for key in check.KEYS:
            with self.subTest(key=key):
                self.backend.write_bytes(b"\x7fELF" + key)
                with self.assertRaisesRegex(ValueError, "backend lacks"):
                    check.check_staged(self.stage)

    def test_exact_defined_gui_export_required(self):
        for output in ("", "                 U GSThemeInstallBackendDefaults\n",
                       "00000000 T GSThemeInstallBackendDefaultsSuffix\n"):
            with self.subTest(output=output), patch.object(check.subprocess, "run",
                    return_value=subprocess.CompletedProcess([], 0, output, "")):
                with self.assertRaisesRegex(ValueError, "dynamic export"):
                    check.check_staged(self.stage)
        with patch.object(check.subprocess, "run", return_value=subprocess.CompletedProcess(
                [], 0, "00000000 T GSThemeInstallBackendDefaults\n", "")):
            self.assertEqual(check.check_staged(self.stage)["backendSHA256"], check.digest(self.backend))

    def test_nm_failure_is_not_success(self):
        with patch.object(check.subprocess, "run", side_effect=subprocess.CalledProcessError(1, "nm")):
            with self.assertRaises(subprocess.CalledProcessError):
                check.check_staged(self.stage)

    def fixture_inputs(self):
        sdk = self.root / "sdk"
        backend = sdk / check.BACK
        backend.parent.mkdir(parents=True)
        backend.write_bytes(b"test backend identity")
        theme = self.root / "Adwaita.theme"
        theme.mkdir()
        (theme / "Adwaita").write_bytes(b"test theme identity")
        lock_path = self.root / "lock.json"
        component = dict(name="libs-back", url="https://example.invalid/back.git",
                         revision="a" * 40, configure_args=[], patches=[])
        components = [dict(component, name=name) for name in
                      ("libobjc2", "libdispatch", "tools-make", "libs-base", "libs-corebase", "libs-gui", "libs-back")]
        lock_path.write_text(json.dumps(dict(schema_version=1, kind="custom-toolchain-lock",
                                             install_domain="LOCAL", components=components)))
        provenance = dict(schema_version=1, kind="custom-gnustep-toolchain-provenance",
                         official=False, install_domain="LOCAL", lock=dict(sha256=check.digest(lock_path)),
                         components=[dict(**value, resolved_commit="a" * 40, applied_patches=[]) for value in components],
                         elf_files={check.BACK: dict(sha256=check.digest(backend))})
        provenance_path = sdk / "gnustep-toolchain-provenance.json"
        provenance_path.write_text(json.dumps(provenance))
        receipt_path = self.root / "theme-build.json"
        theme_revision = json.loads((ROOT / "packaging/release-inputs.json").read_text())["adwaita"]["revision"]
        receipt_path.write_text(json.dumps(dict(schemaVersion=1,
            toolchainLockSHA256=check.digest(lock_path), toolchainProvenanceSHA256=check.digest(provenance_path),
            themeBinarySHA256=check.digest(theme / "Adwaita"), themeSourceRevision=theme_revision)))
        return argparse.Namespace(lock=str(lock_path), sdk=str(sdk), backend=str(backend.parent),
                                  backend_sha256=check.digest(backend), theme=str(theme),
                                  theme_sha256=check.digest(theme / "Adwaita"), theme_receipt=str(receipt_path))

    def test_matching_synthetic_input_identities_only(self):
        args = self.fixture_inputs()
        self.assertEqual(check.check_inputs(args)["backendSHA256"], args.backend_sha256)

    def test_mismatched_sha_sdk_theme_receipt_rejected(self):
        for field in ("backend_sha256", "theme_sha256"):
            args = self.fixture_inputs() if not (self.root / "sdk").exists() else self.args
            self.args = args
            modified = copy.copy(args)
            setattr(modified, field, "0" * 64)
            with self.subTest(field=field), self.assertRaisesRegex(ValueError, "SHA-256 mismatch"):
                check.check_inputs(modified)
        receipt = Path(args.theme_receipt)
        value = json.loads(receipt.read_text())
        value["toolchainLockSHA256"] = "0" * 64
        receipt.write_text(json.dumps(value))
        with self.assertRaisesRegex(ValueError, "theme build receipt"):
            check.check_inputs(args)

    def test_non_sdk_backend_rejected(self):
        args = self.fixture_inputs()
        outside = self.root / "old-backend"
        outside.mkdir()
        (outside / "libgnustep-back-032").write_bytes(b"test backend identity")
        args.backend = str(outside)
        with self.assertRaisesRegex(ValueError, "escapes"):
            check.check_inputs(args)

    def test_missing_explicit_inputs_fail_before_stage_mutation(self):
        marker = self.stage / "keep-me"
        marker.write_text("unchanged")
        env = {key: value for key, value in os.environ.items()
               if not key.startswith("PD_CSD_") and key not in ("LIBS_BACK_BUNDLE", "ADWAITA_THEME")}
        env.update(PD_CSD_TOOLCHAIN_LOCK="not-used-yet", GNUSTEP_CLI_ROOT=str(self.root / "sdk"))
        result = subprocess.run(["bash", str(ROOT / "scripts/package-stage.sh"), str(self.stage)],
                                env=env, text=True, capture_output=True, timeout=3)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("custom CSD requires the SDK backend bundle", result.stderr)
        self.assertEqual(marker.read_text(), "unchanged")

    def test_custom_sdk_cannot_silently_take_legacy_mode(self):
        sdk = self.root / "sdk"
        sdk.mkdir()
        (sdk / "gnustep-toolchain-provenance.json").write_text("{}")
        env = {key: value for key, value in os.environ.items() if not key.startswith("PD_CSD_")}
        env["GNUSTEP_CLI_ROOT"] = str(sdk)
        result = subprocess.run(["bash", str(ROOT / "scripts/package-stage.sh"), str(self.stage)],
                                env=env, text=True, capture_output=True, timeout=3)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("requires explicit PD_CSD_TOOLCHAIN_LOCK", result.stderr)

    def test_appimage_entry_refuses_custom_identity_before_any_build(self):
        # Both explicit CSD mode and a custom prefix must fail before input
        # fetching, packager invocation or creation/removal of dist outputs.
        sdk = self.root / "sdk"
        sdk.mkdir()
        (sdk / "gnustep-toolchain-provenance.json").write_text("{}")
        for variable in ("PD_CSD_TOOLCHAIN_LOCK", "GNUSTEP_CLI_ROOT"):
            with self.subTest(variable=variable):
                env = {key: value for key, value in os.environ.items()
                       if not key.startswith("PD_CSD_") and key != "GNUSTEP_CLI_ROOT"}
                env[variable] = str(sdk) if variable == "GNUSTEP_CLI_ROOT" else "reviewed-lock.json"
                env["GNUSTEP_PACKAGER"] = "/must-not-be-accessed"
                result = subprocess.run(["bash", str(ROOT / "scripts/package-linux.sh")],
                                        env=env, text=True, capture_output=True, timeout=3)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("custom CSD requires its exact SDK prefix" if variable == "PD_CSD_TOOLCHAIN_LOCK"
                              else "requires explicit PD_CSD_TOOLCHAIN_LOCK", result.stderr)
                self.assertNotIn("pinned-checkout", result.stderr)


REAL_RUN = subprocess.run


class SymbolizerChecks(unittest.TestCase):
    """The bundled llvm-symbolizer: recipe, referenceOnly guards, staged gate (synthetic, never executed)."""

    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="pd-symbolizer-unit-")
        self.addCleanup(self.temporary.cleanup)
        self.stage = Path(self.temporary.name) / "stage"
        self.recipe_source = ROOT / check.SYMBOLIZER_RECIPE
        self.recipe = json.loads(self.recipe_source.read_text())
        (self.stage / "runtime/bin").mkdir(parents=True)
        (self.stage / check.STAGED_SYMBOLIZER_NOTICES).mkdir(parents=True)
        self.binary = self.stage / check.STAGED_SYMBOLIZER
        self.binary.write_bytes(b"\x7fELF synthetic symbolizer fixture")
        self.binary.chmod(0o755)
        os.symlink("llvm-symbolizer", self.stage / check.STAGED_ADDR2LINE)
        for notice in self.recipe["notices"]:
            source = self.recipe_source.parent / notice["path"]
            (self.stage / check.STAGED_SYMBOLIZER_NOTICES / source.name).write_bytes(source.read_bytes())
        self.write_recipe(self.recipe)
        self.receipt = {
            "schemaVersion": 1, "kind": "pd-llvm-symbolizer-build-receipt",
            "recipeSHA256": check.digest(self.stage / check.STAGED_SYMBOLIZER_RECIPE),
            "name": self.recipe["name"], "version": self.recipe["version"], "tag": self.recipe["tag"],
            "license": self.recipe["license"],
            "archive": {"url": self.recipe["archiveURL"], "sha256": self.recipe["archiveSHA256"],
                        "size": self.recipe["archiveSize"]},
            "signature": {"url": self.recipe["signatureURL"], "verified": True,
                          "signerFingerprint": self.recipe["signer"]["fingerprint"]},
            "output": {"sha256": check.digest(self.binary), "size": self.binary.stat().st_size,
                       "versionLine": self.recipe["expect"]["versionLine"]},
            "staticLibraryPackages": dict(self.recipe["staticLibraryPackagesMinimum"])}
        self.write_receipt()
        self.readelf = (" 0x1 (NEEDED) Shared library: [libm.so.6]\n 0x1 (NEEDED) Shared library: [libc.so.6]\n"
                        " 0x1 (NEEDED) Shared library: [ld-linux-x86-64.so.2]\n")
        self.objdump = "0 DF *UND* 0 (GLIBC_2.3) __tls_get_addr\n0 DF *UND* 0 (GLIBC_2.38) __isoc23_strtol\n"

    def write_recipe(self, recipe):
        path = self.stage / check.STAGED_SYMBOLIZER_RECIPE
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(recipe, indent=2) + "\n")
        if hasattr(self, "receipt"):
            self.receipt["recipeSHA256"] = check.digest(path)
            self.write_receipt()

    def write_receipt(self):
        (self.stage / check.STAGED_SYMBOLIZER_RECEIPT).write_text(json.dumps(self.receipt))

    def tools(self, command, **kwargs):
        if command[0] == "dpkg":
            return REAL_RUN(command, **kwargs)
        return subprocess.CompletedProcess(command, 0, self.readelf if command[0] == "readelf" else self.objdump, "")

    def gate(self):
        with patch.object(check.subprocess, "run", side_effect=self.tools):
            return check.check_symbolizer(self.stage)

    def reference(self):
        return check.symbolizer_reference_source(self.stage / check.STAGED_SYMBOLIZER_RECIPE,
                                                 self.stage / check.STAGED_SYMBOLIZER_RECEIPT)

    def test_repository_recipe_notices_key_and_neutral_target(self):
        recipe = self.recipe
        self.assertEqual(recipe["license"], "Apache-2.0 WITH LLVM-exception")
        self.assertIs(recipe["referenceOnly"], True)
        self.assertIn(recipe["license"], check.REFERENCE_ONLY_LICENSES)
        check.verified_digest(self.recipe_source.parent / recipe["signer"]["keyFile"],
                              recipe["signer"]["keyFileSHA256"], "signer key")
        for notice in recipe["notices"]:
            check.verified_digest(self.recipe_source.parent / notice["path"], notice["sha256"], notice["path"])
            self.assertIn("`" + Path(notice["path"]).name + "`",
                          (self.recipe_source.parent / "licenses/README.md").read_text())
        self.assertIn("-DLLVM_TARGETS_TO_BUILD=host", recipe["cmakeArgs"])
        self.assertIn("-DCMAKE_SKIP_RPATH=ON", recipe["cmakeArgs"])
        # Built inside a git checkout (CI), LLVM would embed that checkout's
        # revision and remote in its version string: 32 bytes and a new
        # digest for every commit.
        self.assertIn("-DLLVM_APPEND_VC_REV=OFF", recipe["cmakeArgs"])
        self.assertFalse([arg for arg in recipe["cmakeArgs"] if re.search(r"x86|aarch64|amd64|arm64", arg)])
        self.assertTrue(set(recipe["expect"]["requiredNeeded"]) <= set(recipe["expect"]["allowedNeeded"]))

    def test_staged_gate_accepts_the_receipts_tool(self):
        result = self.gate()
        self.assertEqual(result["maxGlibc"], "2.38")
        self.assertEqual(result["referenceSource"]["sha256"], self.recipe["archiveSHA256"])
        self.assertIs(result["referenceSource"]["referenceOnly"], True)

    def test_staged_gate_fails_closed(self):
        cases = {
            "DT_NEEDED": lambda: setattr(self, "readelf", self.readelf + " 0x1 (NEEDED) Shared library: [libz.so.1]\n"),
            "RUNPATH": lambda: setattr(self, "readelf", self.readelf + " 0x1d (RUNPATH) Library runpath: [$ORIGIN/../lib]\n"),
            "above the recipe ceiling": lambda: setattr(self, "objdump", self.objdump + "0 DF *UND* 0 (GLIBC_2.42) f\n"),
            "no glibc symbol versions": lambda: setattr(self, "objdump", ""),
            "differs from the build receipt": lambda: self.binary.write_bytes(b"\x7fELF other"),
            "notice": lambda: (self.stage / check.STAGED_SYMBOLIZER_NOTICES / "zlib-copyright").write_text("x"),
            "relative symlink": lambda: ((self.stage / check.STAGED_ADDR2LINE).unlink(),
                                         os.symlink(str(self.binary), self.stage / check.STAGED_ADDR2LINE)),
        }
        for message, damage in cases.items():
            with self.subTest(message=message):
                self.setUp()
                damage()
                with self.assertRaisesRegex((ValueError, FileNotFoundError), message):
                    self.gate()

    def test_lgpl_reference_only_fails(self):
        recipe = dict(self.recipe, license="LGPL-2.1-or-later")
        self.write_recipe(recipe)
        self.receipt["license"] = recipe["license"]
        self.write_receipt()
        with self.assertRaisesRegex(ValueError, "referenceOnly is not allowed for llvm-project: its licence "
                                    "'LGPL-2.1-or-later' is not on the reference-only allowlist"):
            self.reference()
        for license in ("GPL-3.0-or-later", "LGPL-2.1-or-later", "MPL-2.0", "", None):
            with self.subTest(license=license), self.assertRaisesRegex(ValueError, "not on the reference-only allowlist"):
                check.require_reference_only_license(license, "fixture")

    def test_reference_requires_the_receipts_verified_tarball(self):
        expected = self.reference()
        records = [{"name": "libobjc2"}, dict(expected)]
        self.assertEqual(check.check_reference_sources(records, self.stage / check.STAGED_SYMBOLIZER_RECIPE,
                                                       self.stage / check.STAGED_SYMBOLIZER_RECEIPT), expected)
        records[1]["sha256"] = "0" * 64
        with self.assertRaisesRegex(ValueError, "differs from the one the build receipt verified"):
            check.check_reference_sources(records, self.stage / check.STAGED_SYMBOLIZER_RECIPE,
                                          self.stage / check.STAGED_SYMBOLIZER_RECEIPT)
        lgpl = [dict(expected), {"name": "libs-gui", "license": "LGPL-2.1-or-later", "referenceOnly": True}]
        with self.assertRaisesRegex(ValueError, "referenceOnly is not allowed for libs-gui"):
            check.check_reference_sources(lgpl, self.stage / check.STAGED_SYMBOLIZER_RECIPE,
                                          self.stage / check.STAGED_SYMBOLIZER_RECEIPT)

    def test_receipt_static_packages_are_at_or_above_the_recipe_floor(self):
        floor = self.recipe["staticLibraryPackagesMinimum"]["libzstd-dev"]
        self.receipt["staticLibraryPackages"]["libzstd-dev"] = floor + "+deb13u2"
        self.write_receipt()
        self.assertEqual(self.gate()["referenceSource"]["sha256"], self.recipe["archiveSHA256"])
        for linked, message in ((dict(self.receipt["staticLibraryPackages"], **{"libzstd-dev": "1.5.6+dfsg-1"}), "at or above"),
                                ({"zlib1g-dev": self.receipt["staticLibraryPackages"]["zlib1g-dev"]}, "at or above")):
            with self.subTest(linked=linked):
                self.receipt["staticLibraryPackages"] = linked
                self.write_receipt()
                with self.assertRaisesRegex(ValueError, message):
                    self.reference()

    def test_receipt_must_bind_recipe_tarball_and_signature(self):
        damages = {
            "made from another recipe": lambda r: r.update(recipeSHA256="0" * 64),
            "verified tarball differs": lambda r: r["archive"].update(sha256="1" * 64),
            "verified tarball differs ": lambda r: r["archive"].update(size=1),
            "verified signature": lambda r: r["signature"].update(verified=False),
            "verified signature ": lambda r: r["signature"].update(signerFingerprint="F" * 40),
            "format mismatch": lambda r: r.update(kind="other"),
        }
        for message, damage in damages.items():
            with self.subTest(message=message):
                self.setUp()
                damage(self.receipt)
                self.write_receipt()
                with self.assertRaisesRegex(ValueError, message.strip()):
                    self.reference()


class SymbolizerBuildScriptChecks(unittest.TestCase):
    """The build script's input checks, offline: no download, compiler or built tool."""

    def setUp(self):
        spec = importlib.util.spec_from_file_location("symbolizer_build", ROOT / "scripts/build-llvm-symbolizer.py")
        self.build = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.build)
        self.recipe = json.loads((ROOT / check.SYMBOLIZER_RECIPE).read_text())
        self.temporary = tempfile.TemporaryDirectory(prefix="pd-symbolizer-build-unit-")
        self.addCleanup(self.temporary.cleanup)
        self.work = Path(self.temporary.name)

    def test_pinned_key_dearmors_to_one_public_key(self):
        packets = self.build.dearmor((ROOT / "packaging/linux" / self.recipe["signer"]["keyFile"]).read_text())
        tag = packets[0] & 0x3F if packets[0] & 0x40 else (packets[0] >> 2) & 0x0F
        self.assertTrue(packets[0] & 0x80)
        self.assertEqual(tag, 6, "first packet is not a public key")
        with self.assertRaisesRegex(SystemExit, "not an armored public key"):
            self.build.dearmor("not a key")

    def test_signature_must_verify_with_the_recipe_signer(self):
        tarball, signature = self.work / "t", self.work / "s"
        tarball.write_bytes(b"fixture")
        signature.write_bytes(b"fixture")
        refused = subprocess.CompletedProcess([], 2, "", "gpgv: bad signature")
        with patch.object(self.build.subprocess, "run", return_value=refused), \
             self.assertRaisesRegex(SystemExit, "does not verify"):
            self.build.verify_signature(self.recipe, ROOT / "packaging/linux", tarball, signature, self.work)
        other = subprocess.CompletedProcess([], 0, "[GNUPG:] VALIDSIG " + "A" * 40 + " 2025 x 0 4 0 1 8 00 " + "B" * 40 + "\n", "")
        with patch.object(self.build.subprocess, "run", return_value=other), \
             self.assertRaisesRegex(SystemExit, "not the recipe's signer"):
            self.build.verify_signature(self.recipe, ROOT / "packaging/linux", tarball, signature, self.work)
        recipe = copy.deepcopy(self.recipe)
        recipe["signer"]["keyFileSHA256"] = "0" * 64
        with self.assertRaisesRegex(SystemExit, "signer key file SHA-256"):
            self.build.verify_signature(recipe, ROOT / "packaging/linux", tarball, signature, self.work)

    def test_static_package_floor_records_newer_and_refuses_older(self):
        minimum = self.recipe["staticLibraryPackagesMinimum"]
        def installed(versions):
            def run(command, **kwargs):
                if command[0] == "dpkg-query":
                    version = versions.get(command[-1])
                    return subprocess.CompletedProcess(command, 0 if version else 1, version or "", "")
                self.assertEqual(command[:2], ["dpkg", "--compare-versions"])
                return REAL_RUN(command, **kwargs)
            return run
        newer = {name: version + "+deb13u9" for name, version in minimum.items()}
        for versions in (dict(minimum), newer):
            with self.subTest(versions=versions), \
                 patch.object(self.build.subprocess, "run", side_effect=installed(versions)):
                self.assertEqual(self.build.static_packages(minimum), versions)
        older = dict(minimum, **{"libzstd-dev": "1.5.6+dfsg-1"})
        with patch.object(self.build.subprocess, "run", side_effect=installed(older)), \
             self.assertRaisesRegex(SystemExit, "libzstd-dev 1.5.6\\+dfsg-1 is below the recipe's minimum"):
            self.build.static_packages(minimum)
        missing = {"zlib1g-dev": minimum["zlib1g-dev"]}
        with patch.object(self.build.subprocess, "run", side_effect=installed(missing)), \
             self.assertRaisesRegex(SystemExit, "libzstd-dev is not installed"):
            self.build.static_packages(minimum)

    def test_wrong_tarball_fails_before_any_compiler(self):
        tarball, signature = self.work / "llvm.tar.xz", self.work / "llvm.sig"
        tarball.write_bytes(b"not the release")
        signature.write_bytes(b"sig")
        argv = ["build", "--recipe", str(ROOT / check.SYMBOLIZER_RECIPE), "--work", str(self.work / "w"),
                "--output", str(self.work / "o"), "--receipt", str(self.work / "r.json"),
                "--tarball", str(tarball), "--signature", str(signature)]
        with patch.object(sys, "argv", argv), patch.object(self.build.subprocess, "run") as run, \
             self.assertRaisesRegex(SystemExit, "size or SHA-256 differs"):
            self.build.main()
        run.assert_not_called()


class LibcSymbolsGate(unittest.TestCase):
    """The staged libc symbol table: recipe, receipt, table, notice and the d5 image binding (synthetic)."""

    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="pd-libc-symbols-unit-")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.stage = self.root / "stage"
        self.recipe_source = ROOT / check.LIBC_SYMBOLS_RECIPE
        self.recipe = json.loads(self.recipe_source.read_text())
        self.id = self.recipe["buildId"]
        package = self.recipe["package"]
        table, recipe, receipt, notice = (self.stage / p for p in check.libc_symbols_staged_files(self.recipe))
        for path in (table, recipe, notice):
            path.parent.mkdir(parents=True, exist_ok=True)
        recipe.write_bytes(self.recipe_source.read_bytes())
        notice.write_bytes((self.recipe_source.parent / self.recipe["notice"]["path"]).read_bytes())
        self.table = table
        self.receipt_path = receipt
        self.write_table(["# build-id " + self.id, "# soname libc.so.6", "# arch x86_64",
                          "# package %s %s" % (package["name"], package["version"]),
                          "# deb-sha256 " + package["sha256"], "8a2c0 2a __syscall_cancel_arch",
                          "9e9f0 2d0 start_thread"])
        # The table record, naming this synthetic table for the recipe's build.
        self.tables = self.root / "libc-symbols-tables.json"
        self.write_tables(self.receipt["table"])
        self.inputs = self.root / "container-inputs.json"
        self.inputs.write_text(json.dumps({"distributionPackages": [
            "libc-bin\t" + self.recipe["libc6Version"], "libc6:amd64\t" + self.recipe["libc6Version"]]}))

    def write_table(self, lines, receipt=True):
        self.table.write_text("\n".join(lines) + "\n")
        if receipt:
            package = self.recipe["package"]
            self.receipt = {
                "schemaVersion": 1, "kind": "pd-libc-symbols-build-receipt",
                "recipe": {"path": check.LIBC_SYMBOLS_RECIPE, "sha256": check.digest(self.recipe_source)},
                "deb": {"file": package["file"], "size": package["size"], "sha256": package["sha256"]},
                "debugFile": {"buildId": self.id}, "libc": {"buildId": self.id},
                "table": {"sha256": check.digest(self.table), "size": self.table.stat().st_size,
                          "rows": sum(1 for l in lines if not l.startswith("#"))}}
            self.write_receipt()

    def write_tables(self, table):
        self.tables.write_text(json.dumps({"schemaVersion": 1, "kind": "pd-libc-symbols-tables", "tables": [
            dict(buildId=self.id, libc6Version=self.recipe["libc6Version"],
                 **{key: table[key] for key in ("sha256", "size", "rows")})]}))

    def write_receipt(self):
        self.receipt_path.write_text(json.dumps(self.receipt))

    def gate(self, build_id=None, **kwargs):
        with patch.object(check, "elf_build_id", return_value=build_id or self.id):
            return check.check_libc_symbols(self.stage, tables=self.tables, **kwargs)

    def test_repository_recipe_includes_its_source(self):
        source = self.recipe["source"]
        self.assertIs(source["referenceOnly"], False)
        suffixes = (".dsc", ".orig.tar.xz", ".debian.tar.xz")
        self.assertEqual(sorted(next(x for x in suffixes if f["file"].endswith(x)) for f in source["files"]),
                         sorted(suffixes))
        self.assertNotIn(source["license"], check.REFERENCE_ONLY_LICENSES)
        self.assertEqual(self.recipe["libc6Version"], self.recipe["package"]["version"])

    def test_staged_gate_accepts_the_receipts_table_and_the_image(self):
        result = self.gate(container_inputs=self.inputs, libc="/lib/libc.so.6")
        self.assertEqual((result["rows"], result["imageLibc6"], result["imageLibcBuildId"]),
                         (2, self.recipe["libc6Version"], self.id))

    def test_staged_gate_fails_closed(self):
        cases = {
            "differs from the repository": lambda: (self.stage / check.STAGED_LIBC_SYMBOLS_RECIPE).write_text("{}"),
            "differs from the build receipt": lambda: self.table.write_text(self.table.read_text() + "1 1 x\n"),
            "header differs from the recipe": lambda: self.write_table(["# build-id " + self.id, "1 1 x"]),
            "row malformed": lambda: self.write_table(self.table.read_text().splitlines() + ["junk"]),
            "must hold exactly": lambda: (self.stage / check.STAGED_LIBC_SYMBOLS_DIR / ("0" * 40 + ".tsv")).write_text(""),
            # usr/share is the packager's: a table staged there never reaches the AppImage.
            "the packager rewrites usr/share": lambda: (self.stage / check.UNCARRIED_LIBC_SYMBOLS_DIR).mkdir(parents=True),
            "another recipe": lambda: (self.receipt["recipe"].update(sha256="0" * 64), self.write_receipt()),
            "differs from the recipe's": lambda: (self.receipt["deb"].update(size=1), self.write_receipt()),
            "notice SHA-256 mismatch": lambda: self.stage.joinpath(check.libc_symbols_staged_files(self.recipe)[3])
                                                         .write_text("x"),
        }
        for message, damage in cases.items():
            with self.subTest(message=message):
                self.setUp()
                damage()
                with self.assertRaisesRegex((ValueError, FileNotFoundError), message):
                    self.gate()

    def test_a_table_that_did_not_reproduce_fails(self):
        # The receipt agrees with the staged table, but not with the table
        # record: the build gave other bytes than the reproduced ones.
        recorded = dict(self.receipt["table"])
        self.write_table(self.table.read_text().splitlines() + ["9f000 10 extra_row"])
        self.write_tables(recorded)
        with self.assertRaisesRegex(ValueError, "did not reproduce: the build receipt has sha256 %s .*"
                                    "the table record has %s" % (self.receipt["table"]["sha256"], recorded["sha256"])):
            self.gate()
        built = self.receipt["table"]
        for key, value in (("sha256", "0" * 64), ("size", built["size"] + 1), ("rows", built["rows"] + 1)):
            with self.subTest(record=key):
                self.write_tables(dict(built, **{key: value}))
                with self.assertRaisesRegex(ValueError, "did not reproduce"):
                    self.gate()
        self.write_tables(self.receipt["table"])
        self.assertEqual(self.gate()["rows"], 3)
        self.tables.write_text(json.dumps({"schemaVersion": 1, "kind": "pd-libc-symbols-tables", "tables": []}))
        with self.assertRaisesRegex(ValueError, "no single entry"):
            self.gate()

    def test_repository_table_record_names_the_recipes_build(self):
        entry = check.recorded_libc_table(ROOT / check.LIBC_SYMBOLS_TABLES, self.recipe)
        self.assertEqual(set(entry), {"sha256", "size", "rows"})

    def test_image_must_be_the_recipes(self):
        newer = self.recipe["libc6Version"] + ".1"
        self.inputs.write_text(json.dumps({"distributionPackages": ["libc6:amd64\t" + newer]}))
        with self.assertRaisesRegex(ValueError, "is not the recipe's"):
            self.gate(container_inputs=self.inputs)
        self.inputs.write_text(json.dumps({"distributionPackages": ["libc6\t" + self.recipe["libc6Version"]]}))
        with self.assertRaisesRegex(ValueError, "is not the recipe's"):
            self.gate(container_inputs=self.inputs)
        with self.assertRaisesRegex(ValueError, "the table is for"):
            self.gate(build_id="f" * 40, libc="/lib/libc.so.6")


if __name__ == "__main__":
    unittest.main()
