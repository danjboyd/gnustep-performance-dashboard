#!/usr/bin/env python3
"""Static CSD packaging gates. Never loads or executes the inspected payload."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys

BACK = "Local/Library/Bundles/libgnustep-back-032.bundle/libgnustep-back-032"
GUI = "runtime/lib/libgnustep-gui.so.0.32"
STAGED_BACK = "runtime/System/Library/Bundles/libgnustep-back-032.bundle/libgnustep-back-032"
HOOK = "GSThemeInstallBackendDefaults"
KEYS = (b"GSBackWindowShadows", b"GSBackWindowCornerRadius")


def require(condition, message):
    if not condition:
        raise ValueError(message)


def digest(path):
    result = hashlib.sha256()
    with Path(path).open("rb") as source:
        for chunk in iter(lambda: source.read(1024 * 1024), b""):
            result.update(chunk)
    return result.hexdigest()


def verified_digest(path, expected, label):
    require(bool(re.fullmatch(r"[0-9a-f]{64}", expected)), label + " needs an explicit SHA-256")
    actual = digest(path)
    require(actual == expected, label + " SHA-256 mismatch")
    return actual


def inside(root, path):
    path = Path(path).resolve(strict=True)
    require(path.is_relative_to(root.resolve()), "payload path escapes its owned root")
    return path


def check_staged(stage):
    stage = Path(stage).resolve(strict=True)
    backend = inside(stage, stage / STAGED_BACK)
    gui = inside(stage, stage / GUI)
    backend_bytes = backend.read_bytes()
    require(backend_bytes.startswith(b"\x7fELF"), "backend is not ELF")
    for key in KEYS:
        require(key in backend_bytes, "staged backend lacks " + key.decode())
    with gui.open("rb") as source:
        require(source.read(4) == b"\x7fELF", "GUI library is not ELF")
    result = subprocess.run(["nm", "-D", "--defined-only", str(gui)],
                            check=True, text=True, capture_output=True, timeout=10)
    exported = {fields[-1].split("@", 1)[0] for line in result.stdout.splitlines()
                if len(fields := line.split()) >= 3 and fields[-2].upper() != "U"}
    require(HOOK in exported, "staged GUI lacks defined dynamic export " + HOOK)
    return {"backendSHA256": digest(backend), "guiSHA256": digest(gui),
            "scope": "required strings/export present; visual/runtime correctness unqualified"}


# The bundled llvm-symbolizer (packaging/linux/llvm-symbolizer.json).  Its
# staged layout: runtime/bin/llvm-symbolizer, runtime/bin/llvm-addr2line ->
# llvm-symbolizer, metadata/llvm-symbolizer-recipe.json (the recipe, verbatim),
# metadata/llvm-symbolizer-build-receipt.json (the CSD builder's build receipt) and
# each recipe notice verbatim under metadata/licenses/llvm-symbolizer/.
SYMBOLIZER_RECIPE = "packaging/linux/llvm-symbolizer.json"
STAGED_SYMBOLIZER = "runtime/bin/llvm-symbolizer"
STAGED_ADDR2LINE = "runtime/bin/llvm-addr2line"
STAGED_SYMBOLIZER_RECIPE = "metadata/llvm-symbolizer-recipe.json"
STAGED_SYMBOLIZER_RECEIPT = "metadata/llvm-symbolizer-build-receipt.json"
STAGED_SYMBOLIZER_NOTICES = "metadata/licenses/llvm-symbolizer"
# Licences whose binaries may ship with a reference to their upstream source
# instead of a copy in the corresponding-source archive.  Copyleft licences
# (GPL, LGPL, MPL, ...) must never be added here.
REFERENCE_ONLY_LICENSES = frozenset({"Apache-2.0 WITH LLVM-exception"})


def require_reference_only_license(license, name):
    require(license in REFERENCE_ONLY_LICENSES,
            "referenceOnly is not allowed for %s: its licence %r is not on the reference-only allowlist %s; "
            "include its corresponding source in the archive instead"
            % (name, license, sorted(REFERENCE_ONLY_LICENSES)))


def debian_version_at_least(version, minimum):
    return subprocess.run(["dpkg", "--compare-versions", version, "ge", minimum], timeout=10).returncode == 0


def glibc_key(version):
    return [int(part) for part in version.split(".")]


def symbolizer_reference_source(recipe_path, receipt_path):
    """The sources.json record of the llvm-symbolizer's referenced upstream tarball.

    Binds the record to the build receipt: the tarball the CSD builder verified
    (size, SHA-256 and signature) must be the recipe's, built from this exact recipe."""
    recipe = json.loads(Path(recipe_path).read_text())
    receipt = json.loads(Path(receipt_path).read_text())
    require(recipe.get("schemaVersion") == 1 and recipe.get("kind") == "pd-llvm-symbolizer-recipe",
            "llvm-symbolizer recipe format mismatch")
    require(receipt.get("schemaVersion") == 1 and receipt.get("kind") == "pd-llvm-symbolizer-build-receipt",
            "llvm-symbolizer build receipt format mismatch")
    require(recipe.get("referenceOnly") is True,
            "llvm-symbolizer recipe does not declare referenceOnly; its source must be included")
    require_reference_only_license(recipe.get("license"), recipe.get("name"))
    require(receipt.get("recipeSHA256") == digest(recipe_path),
            "llvm-symbolizer build receipt was made from another recipe")
    require(receipt.get("license") == recipe["license"] and receipt.get("version") == recipe["version"]
            and receipt.get("tag") == recipe["tag"], "llvm-symbolizer build receipt identity differs from the recipe")
    archive = receipt.get("archive", {})
    require(archive.get("url") == recipe["archiveURL"] and archive.get("sha256") == recipe["archiveSHA256"]
            and archive.get("size") == recipe["archiveSize"],
            "llvm-symbolizer build receipt's verified tarball differs from the recipe")
    linked, minimum = receipt.get("staticLibraryPackages", {}), recipe["staticLibraryPackagesMinimum"]
    require(set(linked) == set(minimum) and all(debian_version_at_least(linked[name], floor)
                                                for name, floor in minimum.items()),
            "llvm-symbolizer build receipt's static packages %s are not those of the recipe at or above %s"
            % (linked, minimum))
    signature = receipt.get("signature", {})
    require(signature.get("verified") is True and signature.get("url") == recipe["signatureURL"]
            and signature.get("signerFingerprint") == recipe["signer"]["fingerprint"],
            "llvm-symbolizer build receipt lacks the recipe signer's verified signature")
    return dict(name=recipe["name"], version=recipe["version"], tag=recipe["tag"], license=recipe["license"],
                referenceOnly=True, url=archive["url"], sha256=archive["sha256"], size=archive["size"],
                signatureURL=signature["url"], signerFingerprint=signature["signerFingerprint"],
                recipeSHA256=receipt["recipeSHA256"], builtFor=STAGED_SYMBOLIZER)


def check_reference_sources(records, recipe_path, receipt_path):
    """sources.json's referenceOnly records against the allowlist and the build receipt."""
    references = [record for record in records if record.get("referenceOnly")]
    for record in references:
        require_reference_only_license(record.get("license"), record.get("name"))
    expected = symbolizer_reference_source(recipe_path, receipt_path)
    require(len(references) == 1,
            "exactly one referenceOnly source (llvm-symbolizer) expected, found %d" % len(references))
    record = references[0]
    require(record.get("sha256") == expected["sha256"],
            "referenced llvm-project tarball SHA-256 %s differs from the one the build receipt verified (%s)"
            % (record.get("sha256"), expected["sha256"]))
    require(record == expected, "referenced llvm-symbolizer source record differs from its recipe/receipt")
    return expected


def needed_problem(needed, expect):
    if not set(expect["requiredNeeded"]) <= set(needed) or not set(needed) <= set(expect["allowedNeeded"]):
        return "DT_NEEDED %s, want %s and nothing outside %s" % (needed, expect["requiredNeeded"], expect["allowedNeeded"])
    return None


def check_symbolizer(stage):
    """Static gate for the staged llvm-symbolizer; never executes it."""
    stage = Path(stage).resolve(strict=True)
    recipe_path = inside(stage, stage / STAGED_SYMBOLIZER_RECIPE)
    receipt_path = inside(stage, stage / STAGED_SYMBOLIZER_RECEIPT)
    recipe = json.loads(recipe_path.read_text())
    receipt = json.loads(receipt_path.read_text())
    reference = symbolizer_reference_source(recipe_path, receipt_path)
    binary = stage / STAGED_SYMBOLIZER
    require(binary.is_file() and not binary.is_symlink(), "staged llvm-symbolizer missing or not a regular file")
    inside(stage, binary)
    require(os.access(binary, os.X_OK), "staged llvm-symbolizer is not executable")
    with binary.open("rb") as source:
        require(source.read(4) == b"\x7fELF", "staged llvm-symbolizer is not ELF")
    link = stage / STAGED_ADDR2LINE
    require(link.is_symlink() and os.readlink(link) == "llvm-symbolizer",
            "runtime/bin/llvm-addr2line must be a relative symlink to llvm-symbolizer")
    output = receipt.get("output", {})
    sha = digest(binary)
    require(output.get("sha256") == sha and output.get("size") == binary.stat().st_size,
            "staged llvm-symbolizer differs from the build receipt's output")
    expect = recipe["expect"]
    require(output.get("versionLine") == expect["versionLine"],
            "build receipt's --version line differs from the recipe")
    dynamic = subprocess.run(["readelf", "-d", "-W", str(binary)], check=True, text=True,
                             capture_output=True, timeout=20).stdout
    needed = sorted(re.findall(r"\(NEEDED\).*?\[([^]]+)\]", dynamic))
    problem = needed_problem(needed, expect)
    require(problem is None, "staged llvm-symbolizer " + str(problem))
    require(not re.search(r"\((?:RPATH|RUNPATH)\)", dynamic), "staged llvm-symbolizer has an RPATH/RUNPATH")
    symbols = subprocess.run(["objdump", "-T", str(binary)], check=True, text=True,
                             capture_output=True, timeout=20).stdout
    versions = set(re.findall(r"GLIBC_([0-9]+(?:\.[0-9]+)*)", symbols))
    require(versions, "staged llvm-symbolizer has no glibc symbol versions")
    highest = max(versions, key=glibc_key)
    require(glibc_key(highest) <= glibc_key(expect["maxGlibc"]),
            "staged llvm-symbolizer needs GLIBC_%s, above the recipe ceiling %s" % (highest, expect["maxGlibc"]))
    notices = stage / STAGED_SYMBOLIZER_NOTICES
    for notice in recipe["notices"]:
        path = inside(stage, notices / Path(notice["path"]).name)
        verified_digest(path, notice["sha256"], "llvm-symbolizer notice " + notice["path"])
    return {"symbolizerSHA256": sha, "needed": needed, "maxGlibc": highest,
            "noticeCount": len(recipe["notices"]), "referenceSource": reference,
            "scope": "static identity/linkage/notice gate; runtime source-line lookup is checked separately"}


# libgsperf for targets (scripts/stage-libgsperf.sh): runtime/libgsperf/lib
# holds only the two links to runtime/lib/libgsperf.so.0, include/ the
# repository's public headers verbatim, and the app's Resources a link
# beside its copy of the recording agent.
STAGED_LIBGSPERF = "runtime/lib/libgsperf.so.0"
STAGED_LIBGSPERF_LINKS = {
    "runtime/libgsperf/lib/libgsperf.so.0": "../../lib/libgsperf.so.0",
    "runtime/libgsperf/lib/libgsperf.so": "libgsperf.so.0",
    "app/PerformanceDashboard.app/Resources/libgsperf.so.0": "../../../runtime/lib/libgsperf.so.0",
}
STAGED_LIBGSPERF_INCLUDE = "runtime/libgsperf/include"
LIBGSPERF_ALLOWED_NEEDED = {"libc.so.6", "libdl.so.2", "libpthread.so.0"}


def check_libgsperf(stage):
    """Static gate for the libgsperf-only directory; never executes anything."""
    stage = Path(stage).resolve(strict=True)
    root = Path(__file__).resolve().parents[1]
    library = stage / STAGED_LIBGSPERF
    require(library.is_file() and not library.is_symlink(), STAGED_LIBGSPERF + " missing or a link")
    with library.open("rb") as source:
        require(source.read(4) == b"\x7fELF", STAGED_LIBGSPERF + " is not ELF")
    dynamic = subprocess.run(["readelf", "-d", "-W", str(library)], check=True, text=True,
                             capture_output=True, timeout=20).stdout
    require(re.search(r"\(SONAME\).*\[libgsperf\.so\.0\]", dynamic) is not None,
            STAGED_LIBGSPERF + " SONAME is not libgsperf.so.0")
    needed = sorted(re.findall(r"\(NEEDED\).*?\[([^]]+)\]", dynamic))
    require(set(needed) <= LIBGSPERF_ALLOWED_NEEDED,
            STAGED_LIBGSPERF + " needs %s; only libc libraries may come with it" % needed)
    for relative, target in STAGED_LIBGSPERF_LINKS.items():
        link = stage / relative
        require(link.is_symlink() and os.readlink(link) == target,
                relative + " must be a relative link to " + target)
        require(inside(stage, link) == library.resolve(), relative + " does not reach " + STAGED_LIBGSPERF)
    lib_dir = stage / "runtime/libgsperf/lib"
    require(sorted(p.name for p in lib_dir.iterdir()) == ["libgsperf.so", "libgsperf.so.0"],
            "runtime/libgsperf/lib must hold libgsperf and nothing else")
    agent = stage / "app/PerformanceDashboard.app/Resources/libgsperf-agent.so"
    require(agent.is_file(), "app Resources lacks the recording agent the libgsperf link sits beside")
    include = stage / STAGED_LIBGSPERF_INCLUDE
    headers = {}
    for sub in ("os", "GSPerformance"):
        expected = sorted(p.name for p in (root / "Runtime/include" / sub).glob("*.h"))
        staged = sorted(p.name for p in (include / sub).iterdir()) if (include / sub).is_dir() else []
        require(expected and staged == expected, "staged %s headers differ from Runtime/include/%s" % (sub, sub))
        for name in expected:
            path = inside(stage, include / sub / name)
            require(not (include / sub / name).is_symlink() and path.read_bytes()
                    == (root / "Runtime/include" / sub / name).read_bytes(),
                    "staged header %s/%s differs from the repository's" % (sub, name))
            headers[sub + "/" + name] = digest(path)
    return {"librarySHA256": digest(library), "needed": needed, "links": STAGED_LIBGSPERF_LINKS,
            "headers": headers,
            "scope": "static layout/linkage gate; signposts through it are checked by Tests/libgsperf-link-checks.py"}


def review_inputs_for_lock(lock_path, application_root=None):
    lock_path = Path(lock_path).resolve(strict=True)
    lock = json.loads(lock_path.read_text())
    name = lock.get("pd_review", {}).get("review_inputs")
    if not name:
        return None
    root = Path(application_root) if application_root else Path(__file__).resolve().parents[1]
    config = root / "packaging/linux/csd-ci-inputs.json"
    if config.is_file():
        active = json.loads(config.read_text()).get("reviewInputs")
        if active:
            return inside(root, root / active)
    return inside(lock_path.parent, lock_path.parent / name)


def check_inputs(args):
    lock_path = Path(args.lock).resolve(strict=True)
    lock = json.loads(lock_path.read_text())
    require(lock.get("schema_version") == 1 and lock.get("kind") == "custom-toolchain-lock",
            "custom lock format mismatch")
    require([component["name"] for component in lock["components"]] ==
            ["libobjc2", "libdispatch", "tools-make", "libs-base", "libs-corebase", "libs-gui", "libs-back"],
            "CSD candidate requires the exact seven-component inventory/order")
    require(lock.get("install_domain") == "LOCAL", "CSD candidate requires reviewed LOCAL layout")
    review_path = getattr(args, "review_inputs", None)
    if not review_path:
        review_path = review_inputs_for_lock(lock_path)
    if review_path:
        review = check_review_inputs(review_path)
        require(review["lockSHA256"] == digest(lock_path), "review manifest names another lock")
    sdk = Path(args.sdk).resolve(strict=True)
    provenance_path = sdk / "gnustep-toolchain-provenance.json"
    provenance = json.loads(provenance_path.read_text())
    lock_sha = digest(lock_path)
    require(provenance.get("schema_version") == 1
            and provenance.get("kind") == "custom-gnustep-toolchain-provenance",
            "custom SDK provenance format mismatch")
    require(provenance.get("official") is False, "custom SDK must declare official=false")
    require(provenance.get("lock", {}).get("sha256") == lock_sha, "SDK lock identity mismatch")
    require(provenance.get("install_domain") == "LOCAL", "SDK domain mismatch")
    for component in lock["components"]:
        for patch in component.get("patches", []):
            path = inside(lock_path.parent, lock_path.parent / patch["path"])
            verified_digest(path, patch["sha256"], "patch " + patch["path"])
    components = provenance.get("components", [])
    require(len(components) == len(lock["components"]), "SDK component count mismatch")
    for expected, actual in zip(lock["components"], components):
        require(actual.get("name") == expected["name"]
                and actual.get("url") == expected["url"]
                and actual.get("resolved_commit") == expected["revision"]
                and actual.get("revision") == expected["revision"]
                and actual.get("configure_args", []) == expected.get("configure_args", [])
                and actual.get("applied_patches", []) == expected.get("patches", []),
                "SDK source/patch/configuration mismatch for " + expected["name"])
    backend = inside(sdk, Path(args.backend) / "libgnustep-back-032")
    require(backend == (sdk / BACK).resolve(strict=True), "explicit backend is not this SDK's exact bundle")
    backend_sha = verified_digest(backend, args.backend_sha256, "backend")
    require(provenance.get("elf_files", {}).get(str(backend.relative_to(sdk)), {}).get("sha256") == backend_sha,
            "backend not tied to SDK ELF provenance")
    if review_path:
        manifest_path = Path(review_path).resolve(strict=True)
        policy_name = json.loads(manifest_path.read_text())["backendNeededPolicy"]["path"]
        policy_path = inside(manifest_path.parent, manifest_path.parent / policy_name)
        link_log = os.environ.get("PD_CSD_BACKEND_LINK_LOG")
        require(link_log, "combined CSD inputs require PD_CSD_BACKEND_LINK_LOG")
        check_backend_needed(backend, policy_path, link_log)
    theme = Path(args.theme).resolve(strict=True) / "Adwaita"
    theme_sha = verified_digest(theme, args.theme_sha256, "theme")
    receipt = json.loads(Path(args.theme_receipt).read_text())
    require(receipt.get("schemaVersion") == 1
            and receipt.get("themeBinarySHA256") == theme_sha
            and receipt.get("toolchainLockSHA256") == lock_sha
            and receipt.get("toolchainProvenanceSHA256") == digest(provenance_path),
            "theme build receipt does not bind this binary to this SDK identity")
    release_inputs = json.loads((Path(__file__).resolve().parents[1] / "packaging/release-inputs.json").read_text())
    require(receipt.get("themeSourceRevision") == release_inputs["adwaita"]["revision"],
            "theme source revision mismatch")
    return {"lockSHA256": lock_sha, "backendSHA256": backend_sha, "themeSHA256": theme_sha,
            "scope": "input identity checks only; rebuild origin requires reviewed build receipt/logs"}


def symbolizer_staged_files(recipe):
    """Every path package-stage.sh stages for the llvm-symbolizer, in order."""
    return ([STAGED_SYMBOLIZER, STAGED_ADDR2LINE, STAGED_SYMBOLIZER_RECIPE, STAGED_SYMBOLIZER_RECEIPT]
            + [STAGED_SYMBOLIZER_NOTICES + "/" + Path(notice["path"]).name for notice in recipe["notices"]])


def check_symbolizer_record(manifest_path, record):
    """The review record's llvm-symbolizer inputs: the recipe, its signer key
    and notices (each by SHA-256), the upstream archive and the reproducible
    output the receipt must report, the reference-only licence allowlist and
    the staged file list.  Static: nothing is built or run."""
    base = manifest_path.parent
    recipe_path = inside(base, base / record["recipe"]["path"])
    verified_digest(recipe_path, record["recipe"]["sha256"], "review symbolizer recipe")
    require(record["recipe"]["path"] == Path(SYMBOLIZER_RECIPE).name,
            "review symbolizer recipe is not the application's")
    recipe = json.loads(recipe_path.read_text())
    require(recipe.get("schemaVersion") == 1 and recipe.get("kind") == "pd-llvm-symbolizer-recipe",
            "review symbolizer recipe format mismatch")
    key = record["signerKey"]
    require(key["path"] == recipe["signer"]["keyFile"] and key["sha256"] == recipe["signer"]["keyFileSHA256"],
            "review symbolizer signer key differs from the recipe's")
    verified_digest(inside(base, base / key["path"]), key["sha256"], "review symbolizer signer key")
    notices = [dict(path=notice["path"], sha256=notice["sha256"]) for notice in recipe["notices"]]
    require(record["notices"] == notices, "review symbolizer notices differ from the recipe's")
    for notice in notices:
        verified_digest(inside(base, base / notice["path"]), notice["sha256"], "review symbolizer notice")
    receipt = record["buildReceipt"]
    require(receipt["archiveSHA256"] == recipe["archiveSHA256"],
            "review symbolizer archive differs from the recipe's")
    require(re.fullmatch("[0-9a-f]{64}", receipt["outputSHA256"]) is not None
            and isinstance(receipt["outputSize"], int) and receipt["outputSize"] > 0,
            "review symbolizer output identity missing")
    require(record["referenceLicenseAllowlist"] == sorted(REFERENCE_ONLY_LICENSES)
            and recipe["license"] in REFERENCE_ONLY_LICENSES,
            "review symbolizer licence allowlist differs from the gate's")
    require(record["stagedFiles"] == symbolizer_staged_files(recipe),
            "review symbolizer staged files differ from package-stage.sh's layout")
    return {"recipeSHA256": record["recipe"]["sha256"], "outputSHA256": receipt["outputSHA256"],
            "noticeCount": len(notices)}


# The packaged table of glibc's unexported functions (packaging/linux/libc-symbols.json).
# Its staged layout: runtime/share/gsperformance/libc-symbols/<build-id>.tsv
# (the only file there; the packager rewrites usr/share, so nothing of it may
# be under share/), metadata/libc-symbols-recipe.json (the recipe, verbatim),
# metadata/libc-symbols-build-receipt.json and the recipe's notice under
# metadata/licenses/libc-symbols/.
LIBC_SYMBOLS_RECIPE = "packaging/linux/libc-symbols.json"
# The table each libc build gives, from reproduced builds (one entry per build).
LIBC_SYMBOLS_TABLES = "packaging/linux/libc-symbols-tables.json"
STAGED_LIBC_SYMBOLS_DIR = "runtime/share/gsperformance/libc-symbols"
UNCARRIED_LIBC_SYMBOLS_DIR = "share/gsperformance"   # usr/share is the packager's
STAGED_LIBC_SYMBOLS_RECIPE = "metadata/libc-symbols-recipe.json"
STAGED_LIBC_SYMBOLS_RECEIPT = "metadata/libc-symbols-build-receipt.json"
STAGED_LIBC_SYMBOLS_NOTICES = "metadata/licenses/libc-symbols"


def libc_symbols_staged_files(recipe):
    """Every path package-stage.sh stages for the libc symbol table, in order."""
    return [STAGED_LIBC_SYMBOLS_DIR + "/" + recipe["buildId"] + ".tsv", STAGED_LIBC_SYMBOLS_RECIPE,
            STAGED_LIBC_SYMBOLS_RECEIPT, STAGED_LIBC_SYMBOLS_NOTICES + "/" + Path(recipe["notice"]["path"]).name]


def elf_build_id(path):
    output = subprocess.run(["readelf", "-n", str(path)], check=True, text=True, capture_output=True,
                            timeout=20).stdout
    match = re.search(r"Build ID: ([0-9a-f]+)", output)
    return match[1] if match else None


def recorded_libc_table(tables_path, recipe):
    """The table record's entry for the recipe's libc build: its SHA-256,
    size and rows (LIBC_SYMBOLS_TABLES, one entry per build)."""
    tables = json.loads(Path(tables_path).read_text())
    require(tables.get("schemaVersion") == 1 and tables.get("kind") == "pd-libc-symbols-tables",
            "libc-symbols table record format mismatch")
    known = [entry for entry in tables["tables"] if entry["buildId"] == recipe["buildId"]]
    require(len(known) == 1 and known[0]["libc6Version"] == recipe["libc6Version"],
            "libc-symbols table record has no single entry for the recipe's libc build")
    return {key: known[0][key] for key in ("sha256", "size", "rows")}


def check_libc_symbols(stage, container_inputs=None, libc=None, tables=None):
    """Static gate for the staged libc symbol table: the recipe is the
    repository's, the table is the receipt's (by SHA-256 and size) and
    carries the recipe's build-id and package, the notice is the recipe's,
    and nothing else is in the table directory.  With container_inputs, the
    builder image's libc6 version must be the recipe's; with libc, that
    file's build-id must be the recipe's (the table names that build).  The
    receipt's table must also be the one the table record (tables, by default
    the repository's) gives for that build, so a build that did not
    reproduce it fails here."""
    stage = Path(stage).resolve(strict=True)
    root = Path(__file__).resolve().parents[1]
    recipe_path = inside(stage, stage / STAGED_LIBC_SYMBOLS_RECIPE)
    require(recipe_path.read_bytes() == (root / LIBC_SYMBOLS_RECIPE).read_bytes(),
            "staged libc-symbols recipe differs from the repository's")
    recipe = json.loads(recipe_path.read_text())
    require(recipe.get("schemaVersion") == 1 and recipe.get("kind") == "pd-libc-symbols-recipe",
            "libc-symbols recipe format mismatch")
    build_id = recipe["buildId"]
    require(re.fullmatch("[0-9a-f]{40}", build_id) is not None, "libc-symbols recipe build-id malformed")
    source = recipe["source"]
    require(source.get("referenceOnly") is False and source.get("files")
            and all(re.fullmatch("[0-9a-f]{64}", f.get("sha256", "")) and isinstance(f.get("size"), int)
                    for f in source["files"]),
            "libc-symbols recipe must pin its glibc source files for the corresponding-source archive")
    receipt = json.loads(inside(stage, stage / STAGED_LIBC_SYMBOLS_RECEIPT).read_text())
    require(receipt.get("schemaVersion") == 1 and receipt.get("kind") == "pd-libc-symbols-build-receipt",
            "libc-symbols build receipt format mismatch")
    require(receipt["recipe"]["sha256"] == digest(recipe_path), "libc-symbols build receipt is for another recipe")
    require(receipt["deb"]["sha256"] == recipe["package"]["sha256"]
            and receipt["deb"]["size"] == recipe["package"]["size"],
            "libc-symbols build receipt's .deb differs from the recipe's")
    require(receipt["debugFile"]["buildId"] == build_id and receipt["libc"]["buildId"] == build_id,
            "libc-symbols build receipt's build-ids differ from the recipe's")
    directory = stage / STAGED_LIBC_SYMBOLS_DIR
    entries = sorted(p.name for p in directory.iterdir()) if directory.is_dir() else []
    require(entries == [build_id + ".tsv"],
            "%s must hold exactly %s.tsv, found %s" % (STAGED_LIBC_SYMBOLS_DIR, build_id, entries))
    require(not (stage / UNCARRIED_LIBC_SYMBOLS_DIR).exists(),
            "%s must not exist: the packager rewrites usr/share, so the table goes in %s"
            % (UNCARRIED_LIBC_SYMBOLS_DIR, STAGED_LIBC_SYMBOLS_DIR))
    table = inside(stage, directory / (build_id + ".tsv"))
    require(table.is_file() and not table.is_symlink(), "staged libc symbol table is not a regular file")
    require(receipt["table"]["sha256"] == digest(table) and receipt["table"]["size"] == table.stat().st_size,
            "staged libc symbol table differs from the build receipt's")
    header = {}
    rows = 0
    for line in table.read_text().splitlines():
        if line.startswith("# "):
            key, _, value = line[2:].partition(" ")
            header[key] = value
        elif line:
            require(re.fullmatch(r"[0-9a-f]+ [0-9a-f]+ \S+", line) is not None,
                    "libc symbol table row malformed: %r" % line[:80])
            rows += 1
    require(header.get("build-id") == build_id and header.get("soname") == recipe["soname"]
            and header.get("package") == "%s %s" % (recipe["package"]["name"], recipe["package"]["version"])
            and header.get("deb-sha256") == recipe["package"]["sha256"],
            "libc symbol table header differs from the recipe")
    require(rows == receipt["table"]["rows"] and rows > 0, "libc symbol table row count differs from the receipt")
    known = recorded_libc_table(root / LIBC_SYMBOLS_TABLES if tables is None else tables, recipe)
    built = {key: receipt["table"][key] for key in ("sha256", "size", "rows")}
    require(built == known,
            "libc symbol table did not reproduce: the build receipt has sha256 %s (%d bytes, %d rows), "
            "the table record has %s (%d bytes, %d rows) for build %s"
            % (built["sha256"], built["size"], built["rows"], known["sha256"], known["size"], known["rows"],
               build_id))
    notice = inside(stage, stage / STAGED_LIBC_SYMBOLS_NOTICES / Path(recipe["notice"]["path"]).name)
    verified_digest(notice, recipe["notice"]["sha256"], "libc-symbols notice")
    result = {"buildId": build_id, "tableSHA256": receipt["table"]["sha256"], "rows": rows}
    if container_inputs is not None:
        packages = json.loads(Path(container_inputs).read_text())["distributionPackages"]
        versions = [line.split("\t", 1)[1] for line in packages if line.split("\t", 1)[0] == "libc6:amd64"]
        require(versions == [recipe["libc6Version"]],
                "builder image libc6 %s is not the recipe's %s" % (versions, recipe["libc6Version"]))
        result["imageLibc6"] = versions[0]
    if libc is not None:
        found = elf_build_id(libc)
        require(found == build_id, "%s has build-id %s, the table is for %s" % (libc, found, build_id))
        result["imageLibcBuildId"] = found
    return result


def check_libc_symbols_record(manifest_path, record):
    """The review record's libc symbol table inputs: the recipe and its notice
    (each by SHA-256), the libc build, the libc6-dbg .deb and the glibc source
    files the recipe pins (equal to the recipe's), the table the reviewed
    build gave (equal to the table record's for that libc build), and the
    staged file list.  Static: nothing is built or run."""
    base = manifest_path.parent
    require(record["recipe"]["path"] == Path(LIBC_SYMBOLS_RECIPE).name,
            "review libc-symbols recipe is not the application's")
    recipe_path = inside(base, base / record["recipe"]["path"])
    verified_digest(recipe_path, record["recipe"]["sha256"], "review libc-symbols recipe")
    recipe = json.loads(recipe_path.read_text())
    require(recipe.get("schemaVersion") == 1 and recipe.get("kind") == "pd-libc-symbols-recipe",
            "review libc-symbols recipe format mismatch")
    require(record["notice"] == recipe["notice"], "review libc-symbols notice differs from the recipe's")
    verified_digest(inside(base, base / record["notice"]["path"]), record["notice"]["sha256"],
                    "review libc-symbols notice")
    require(record["buildId"] == recipe["buildId"] and record["libc6Version"] == recipe["libc6Version"],
            "review libc-symbols libc build differs from the recipe's")
    package = {key: recipe["package"][key] for key in ("file", "sha256", "size")}
    require(record["package"] == package, "review libc-symbols .deb differs from the recipe's")
    source = recipe["source"]
    require(source.get("referenceOnly") is False and source["license"] not in REFERENCE_ONLY_LICENSES
            and record["sourceFiles"] == [{key: f[key] for key in ("file", "sha256", "size")} for f in source["files"]]
            and len(record["sourceFiles"]) == 3,
            "review libc-symbols source files differ from the recipe's, or are not included")
    table = record["table"]
    require(re.fullmatch("[0-9a-f]{64}", table["sha256"]) is not None
            and all(isinstance(table[key], int) and table[key] > 0 for key in ("size", "rows")),
            "review libc-symbols table needs its SHA-256, size and rows")
    known = recorded_libc_table(inside(base, base / Path(LIBC_SYMBOLS_TABLES).name), recipe)
    require({key: table[key] for key in ("sha256", "size", "rows")} == known,
            "review libc-symbols table differs from the table record's for this libc build")
    require(record["stagedFiles"] == libc_symbols_staged_files(recipe),
            "review libc-symbols staged files differ from package-stage.sh's")
    return {"recipeSHA256": record["recipe"]["sha256"], "buildId": recipe["buildId"],
            "tableSHA256": table["sha256"], "sourceFiles": len(record["sourceFiles"])}


def check_review_inputs(manifest_path):
    manifest_path = Path(manifest_path).resolve(strict=True)
    root = Path(__file__).resolve().parents[1]
    manifest = json.loads(manifest_path.read_text())
    require(manifest.get("schemaVersion") == 1 and manifest.get("kind") == "pd-csd-review-inputs",
            "review input manifest format mismatch")
    record = manifest["toolchainLock"]
    lock_path = inside(manifest_path.parent, manifest_path.parent / record["path"])
    lock_sha = verified_digest(lock_path, record["sha256"], "review lock")
    lock = json.loads(lock_path.read_text())
    require(lock.get("install_domain") == "LOCAL", "review lock domain mismatch")
    require("libxfixes-dev" in lock.get("container", {}).get("apt_packages", []),
            "review image lacks explicit XFixes development input")
    counts = {component["name"]: len(component.get("patches", [])) for component in lock["components"]}
    expected_counts = {"libobjc2": 0, "libdispatch": 0, "tools-make": 0,
                       "libs-base": 0, "libs-corebase": 0, "libs-gui": 1, "libs-back": 7}
    require([component["name"] for component in lock["components"]] == list(expected_counts)
            and counts == expected_counts and manifest.get("sdkPatchCounts") == counts,
            "combined SDK patch inventory mismatch")
    order = [{"component": component["name"], **patch}
             for component in lock["components"] for patch in component.get("patches", [])]
    require(len(order) == 8 and manifest.get("sdkPatchCount") == 8
            and manifest.get("sdkPatchOrder") == order, "combined SDK patch order/count mismatch")
    order_sha = hashlib.sha256(json.dumps(order, sort_keys=True, separators=(",", ":")).encode()).hexdigest()
    require(manifest.get("sdkPatchOrderSHA256") == order_sha, "combined SDK patch order digest mismatch")
    backend = next(component for component in lock["components"] if component["name"] == "libs-back")
    require(not any(value.startswith("ac_cv_lib_Xfixes_") for value in backend.get("configure_args", [])),
            "review lock forces an XFixes configure answer")
    for patch in order:
        verified_digest(inside(lock_path.parent, lock_path.parent / patch["path"]),
                        patch["sha256"], "review patch " + patch["path"])
    application = manifest.get("applicationPatches", [])
    require(len(application) == 1, "one separately bound application patch required")
    require(manifest.get("reviewedPatchCount") == len(order) + len(application) == 9,
            "combined reviewed patch count mismatch")
    for patch in application:
        verified_digest(inside(root, root / patch["path"]), patch["sha256"], "application patch")
        source = patch["appliedSource"]
        verified_digest(inside(root, root / source["path"]), source["sha256"], "applied application source")
    policy_record = manifest["backendNeededPolicy"]
    policy_path = inside(manifest_path.parent, manifest_path.parent / policy_record["path"])
    verified_digest(policy_path, policy_record["sha256"], "backend dependency policy")
    policy = json.loads(policy_path.read_text())
    require(set(policy["expectedNeeded"]) == set(policy["retainedNeeded"]) | {"libXfixes.so.3"}
            and len(policy["expectedNeeded"]) == len(set(policy["expectedNeeded"]))
            and "libXft.so.2" not in policy["expectedNeeded"]
            and "libXt.so.6" not in policy["expectedNeeded"], "backend dependency baseline is not exact retained plus XFixes")
    symbolizer = check_symbolizer_record(manifest_path, manifest["symbolizer"]) if "symbolizer" in manifest else None
    libc_symbols = (check_libc_symbols_record(manifest_path, manifest["libcSymbols"])
                    if "libcSymbols" in manifest else None)
    return {"lockSHA256": lock_sha, "reviewInputsSHA256": digest(manifest_path),
            "sdkPatchCount": len(order), "applicationPatchCount": len(application),
            "symbolizer": symbolizer, "libcSymbols": libc_symbols,
            "scope": "combined source input identities only; no build/runtime qualification"}


def check_backend_needed(backend, policy_path, link_log):
    policy = json.loads(Path(policy_path).read_text())
    log = Path(link_log)
    require(log.is_file() and log.stat().st_size > 0, "executed backend link log required")
    result = subprocess.run(["readelf", "-d", str(backend)], check=True,
                            capture_output=True, text=True, timeout=10)
    needed = sorted(re.findall(r"\(NEEDED\).*?\[([^]]+)\]", result.stdout))
    require(needed == sorted(policy["expectedNeeded"]),
            "backend DT_NEEDED differs from exact retained baseline plus XFixes")
    return {"backendSHA256": digest(backend), "needed": needed,
            "policySHA256": digest(policy_path), "linkLogSHA256": digest(log),
            "scope": "exact direct-library gate; inspect executed link command and transitive closure separately"}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    stage = commands.add_parser("staged")
    stage.add_argument("stage")
    symbolizer = commands.add_parser("symbolizer")
    symbolizer.add_argument("stage")
    libc_symbols = commands.add_parser("libc-symbols")
    libc_symbols.add_argument("stage")
    libc_symbols.add_argument("--container-inputs")
    libc_symbols.add_argument("--libc")
    libgsperf = commands.add_parser("libgsperf")
    libgsperf.add_argument("stage")
    inputs = commands.add_parser("inputs")
    for name in ("lock", "sdk", "backend", "backend-sha256", "theme", "theme-sha256", "theme-receipt"):
        inputs.add_argument("--" + name, required=True)
    inputs.add_argument("--review-inputs")
    review = commands.add_parser("review-inputs")
    review.add_argument("manifest")
    needed = commands.add_parser("backend-needed")
    for name in ("backend", "policy", "link-log"):
        needed.add_argument("--" + name, required=True)
    args = parser.parse_args()
    try:
        if args.command == "staged":
            result = check_staged(args.stage)
        elif args.command == "symbolizer":
            result = check_symbolizer(args.stage)
        elif args.command == "libc-symbols":
            result = check_libc_symbols(args.stage, args.container_inputs, args.libc)
        elif args.command == "libgsperf":
            result = check_libgsperf(args.stage)
        elif args.command == "inputs":
            result = check_inputs(args)
        elif args.command == "review-inputs":
            result = check_review_inputs(args.manifest)
        else:
            result = check_backend_needed(args.backend, args.policy, args.link_log)
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as error:
        print("CSD package check FAILED: " + str(error), file=sys.stderr)
        return 1
    print(json.dumps({"ok": True, **result}, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
