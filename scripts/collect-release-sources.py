#!/usr/bin/env python3
"""Collect matching project, GNUstep and bundled Debian library source.

Run in the Debian release builder after staging, with deb-src enabled. The
archive accompanies the AppImage; upstream notices remain in each source.
"""
import argparse
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import urllib.request

root = Path(__file__).resolve().parents[1]
BUILDER = "4d5504bbedf076f824c952f4ab198d09547c8c3c"
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("csd_source_check", root / "scripts/check-csd-package.py")
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)


def git(directory, *args):
    return subprocess.check_output(["git", "-C", str(directory), *args], text=True).strip()


def select_custom(args):
    marker = root / "dist/stage/metadata/custom-toolchain-lock.json"
    requested = any((args.custom_lock, args.sdk_provenance, args.builder_source))
    if not requested:
        if marker.exists() or os.environ.get("PD_CSD_TOOLCHAIN_LOCK"):
            raise ValueError("Custom candidate refuses default home-directory source lock; "
                             "pass --custom-lock, --sdk-provenance and --builder-source")
        return None
    if not all((args.custom_lock, args.sdk_provenance, args.builder_source)):
        raise ValueError("Custom mode requires lock, SDK provenance and builder source")
    check.require(not git(root, "status", "--porcelain"), "custom source requires a clean application checkout")
    lock_path = args.custom_lock.resolve(strict=True)
    lock = json.loads(lock_path.read_text())
    review_path = check.review_inputs_for_lock(lock_path, root)
    reviewed = check.check_review_inputs(review_path)
    check.require(reviewed["lockSHA256"] == check.digest(lock_path), "review lock mismatch")
    if marker.exists():
        check.verified_digest(marker, check.digest(lock_path), "staged custom lock")
        check.verified_digest(marker.with_name("custom-toolchain-provenance.json"),
                              check.digest(args.sdk_provenance), "staged SDK provenance")
    provenance = json.loads(args.sdk_provenance.read_text())
    check.require(provenance.get("schema_version") == 1
                  and provenance.get("kind") == "custom-gnustep-toolchain-provenance"
                  and provenance.get("official") is False
                  and provenance.get("install_domain") == "LOCAL", "custom SDK provenance format mismatch")
    check.require(provenance.get("lock", {}).get("sha256") == check.digest(lock_path), "SDK lock mismatch")
    actual = provenance.get("components", [])
    check.require(len(actual) == len(lock["components"]), "SDK component count mismatch")
    for expected, recorded in zip(lock["components"], actual):
        check.require(recorded.get("name") == expected["name"]
                      and recorded.get("url") == expected["url"]
                      and recorded.get("revision") == expected["revision"]
                      and recorded.get("resolved_commit") == expected["revision"]
                      and recorded.get("configure_args", []) == expected.get("configure_args", [])
                      and recorded.get("applied_patches", []) == expected.get("patches", []),
                      "SDK revision/patch/configuration mismatch: " + expected["name"])
    check.require(lock["pd_review"].get("builder_inspection_revision") == BUILDER
                  and git(args.builder_source, "rev-parse", "HEAD") == BUILDER
                  and not git(args.builder_source, "status", "--porcelain"), "builder identity/cleanliness mismatch")
    return dict(lock=lock, lock_path=lock_path, review_path=review_path,
                review=json.loads(review_path.read_text()), provenance_path=args.sdk_provenance)


def copy_custom(custom, work):
    destination = work / "custom-sdk"
    destination.mkdir()
    lock_path = custom["lock_path"]
    shutil.copy2(lock_path, destination / lock_path.name)
    review_path = custom["review_path"]
    shutil.copy2(review_path, destination / review_path.name)
    legacy = check.inside(lock_path.parent, lock_path.parent / custom["lock"]["pd_review"]["review_inputs"])
    if legacy != review_path:
        shutil.copy2(legacy, destination / legacy.name)
    shutil.copy2(custom["provenance_path"], destination / "gnustep-toolchain-provenance.json")
    review = custom["review"]
    policy = review["backendNeededPolicy"]["path"]
    shutil.copy2(lock_path.parent / policy, destination / policy)
    for patch in review["sdkPatchOrder"]:
        target = destination / patch["path"]
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(lock_path.parent / patch["path"], target)
    for patch in review["applicationPatches"]:
        for entry in (patch, patch["appliedSource"]):
            target = destination / "application" / entry["path"]
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(root / entry["path"], target)
    (destination / "APPLYING-PATCHES.txt").write_text(
        "Extract each upstream archive at the revision in the custom lock. Apply its patches "
        "with git apply in the listed per-component order (16 total), from this directory. "
        "Use the lock configure_args and the archived gnustep-cli-new custom builder at " + BUILDER + ".\n"
        "The CSD application patch is already applied in PerformanceDashboard.tar; do not apply it twice. "
        "The active application review manifest (" + review_path.name + ") binds its patch and applied-source hashes. "
        "The SDK lock's earlier review record is preserved separately as historical evidence.\n"
        "SDK provenance binds component revisions/configuration/applied patches to the lock. "
        "It has no builder-revision field; the included clean builder checkout identity is the "
        "reviewed lock's builder_inspection_revision, not a new SDK provenance claim.\n")


def refuse_reference_only(component):
    """Downloaded components are always included; only the recipe may reference."""
    if component.get("referenceOnly"):
        check.require_reference_only_license(component.get("license"), component["name"])
        raise ValueError("referenceOnly is only supported for the llvm-symbolizer recipe, not " + component["name"])


def symbolizer_reference(stage):
    """The staged llvm-symbolizer's upstream tarball, referenced rather than copied.

    The record's SHA-256 is the one the CSD builder verified (its build receipt),
    and the staged recipe must be the application's reviewed one."""
    receipt = stage / check.STAGED_SYMBOLIZER_RECEIPT
    binary = stage / check.STAGED_SYMBOLIZER
    if not receipt.exists():
        check.require(not binary.exists(), "staged llvm-symbolizer has no build receipt")
        return None
    recipe = stage / check.STAGED_SYMBOLIZER_RECIPE
    check.require(check.digest(recipe) == check.digest(root / check.SYMBOLIZER_RECIPE),
                  "staged llvm-symbolizer recipe differs from the application's")
    return check.symbolizer_reference_source(recipe, receipt)


def symbolizer_static_packages(stage):
    """Debian packages linked statically into the staged llvm-symbolizer, at its receipt's versions."""
    receipt = stage / check.STAGED_SYMBOLIZER_RECEIPT
    if not receipt.exists():
        return []
    packages = []
    for package, version in sorted(json.loads(receipt.read_text())["staticLibraryPackages"].items()):
        installed, name, revision = subprocess.check_output(["dpkg-query", "-W",
            "-f=${Version}\t${source:Package}\t${source:Version}", package], text=True).split("\t")
        check.require(installed == version, "%s %s is installed here, but llvm-symbolizer was built with %s"
                      % (package, installed, version))
        packages.append(dict(package=package, version=version, source=name, revision=revision,
                             staticIn=check.STAGED_SYMBOLIZER))
    return packages


def libc_symbols_packages(stage):
    """The libc6-dbg package the staged libc symbol table was derived from.

    Its glibc source is included, as the recipe pins it: the table is made
    from glibc's (LGPL-2.1-or-later) debug symbols, so it is never
    reference-only."""
    receipt = stage / check.STAGED_LIBC_SYMBOLS_RECEIPT
    if not receipt.exists():
        check.require(not (stage / check.STAGED_LIBC_SYMBOLS_DIR).exists(),
                      "staged libc symbol table has no build receipt")
        return []
    recipe_path = stage / check.STAGED_LIBC_SYMBOLS_RECIPE
    check.require(check.digest(recipe_path) == check.digest(root / check.LIBC_SYMBOLS_RECIPE),
                  "staged libc-symbols recipe differs from the application's")
    recipe = json.loads(recipe_path.read_text())
    check.require(recipe["source"].get("referenceOnly") is False, "libc-symbols glibc source must be included")
    return [dict(package=recipe["package"]["name"], version=recipe["package"]["version"],
                 source=recipe["source"]["name"], revision=recipe["source"]["version"],
                 dataIn=check.libc_symbols_staged_files(recipe)[0])]


def fetch_libc_symbols_source(debian, stage):
    """apt-get source (apt checks the signed archive chain), else each file's
    snapshot.debian.org URL; every file's size and SHA-256 must be the recipe's."""
    source = json.loads((stage / check.STAGED_LIBC_SYMBOLS_RECIPE).read_text())["source"]
    try:
        subprocess.run(["apt-get", "source", "--download-only", f"{source['name']}={source['version']}"],
                       cwd=debian, check=True)
    except (OSError, subprocess.CalledProcessError):
        pass
    for pin in source["files"]:
        path = debian / pin["file"]
        if not (path.is_file() and path.stat().st_size == pin["size"] and check.digest(path) == pin["sha256"]):
            with urllib.request.urlopen(pin["fallbackURL"], timeout=300) as response, path.open("wb") as dest:
                shutil.copyfileobj(response, dest)
        check.require(path.stat().st_size == pin["size"] and check.digest(path) == pin["sha256"],
                      pin["file"] + " is not the libc-symbols recipe's glibc source file")


def evidence_module():
    spec = importlib.util.spec_from_file_location("csd_source_verifier", root / "scripts/verify-csd-sources.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def finish_evidence(custom, work, evidence):
    """Bind the acquisition core's bytes to the independent hosted verifier."""
    verifier = evidence_module()
    sdk = custom["provenance_path"].parent
    config, lock_path, lock = verifier.policy.settings(root)
    commit = git(root, "rev-parse", "HEAD")
    records = verifier.git_sources(root, lock, verifier.policy.load(sdk / "pd-csd-build-sources.json"))
    for entry in records:
        entry["archiveFile"] = entry["name"] + "-" + entry["revision"] + ".tar.gz"
        entry["archiveSHA256"] = check.digest(work / entry["archiveFile"])
    metadata = work / "metadata"
    metadata.mkdir()
    for source in (sdk / "gnustep-toolchain-provenance.json", sdk / "pd-csd-build-sources.json",
                   sdk / "pd-csd-cache-receipt.json", evidence / "theme-receipt.json", evidence / "container-inputs.json"):
        shutil.copy2(source, metadata / source.name)
    stage = root / "dist/stage"
    reference = symbolizer_reference(stage)
    # The custom CSD package always ships the llvm-symbolizer (package-stage.sh
    # requires it there), so its sources must always reference it.
    check.require(reference is not None, "custom CSD sources need the staged llvm-symbolizer and its build receipt")
    for name in (check.STAGED_SYMBOLIZER_RECIPE, check.STAGED_SYMBOLIZER_RECEIPT):
        shutil.copy2(stage / name, metadata / Path(name).name)
    libc_symbols = libc_symbols_packages(stage)
    review = json.loads((root / json.loads((root / "packaging/linux/csd-ci-inputs.json").read_text())["reviewInputs"]).read_text())
    check.require(libc_symbols or "libcSymbols" not in review,
                  "the review record promises the libc symbol table, but the stage has none")
    if libc_symbols:
        for name in (check.STAGED_LIBC_SYMBOLS_RECIPE, check.STAGED_LIBC_SYMBOLS_RECEIPT):
            shutil.copy2(stage / name, metadata / Path(name).name)
    licenses = root / "dist/stage/metadata/licenses/host-libraries.txt"
    shutil.copytree(licenses.parent, work / "licenses")
    shutil.copy2(licenses, metadata / "host-libraries.txt")
    binaries = []
    for package in sorted({line.split("\t")[1].strip() for line in licenses.read_text().splitlines() if "\t" in line}):
        name, revision = subprocess.check_output(["dpkg-query", "-W", "-f=${source:Package}\t${source:Version}", package], text=True).split("\t")
        binaries.append(dict(package=package, source=name, revision=revision))
    binaries += symbolizer_static_packages(root / "dist/stage")
    binaries += libc_symbols
    index = root / "packaging/linux/csd-v7/backports.json"
    index_file = "custom-sdk/csd-v7/backports.json"
    shutil.copy2(index, work / index_file)
    inputs = json.loads((root / "packaging/release-inputs.json").read_text())
    manifest = dict(schemaVersion=1, kind="custom-csd-corresponding-source", applicationCommit=commit,
        applicationLockPath=str(lock_path.relative_to(root)), customToolchainLockSHA256=check.digest(lock_path),
        lockFile="custom-sdk/" + lock_path.name, gitSources=records,
        patches=[dict(component=c["name"], lockPath=p["path"], sha256=p["sha256"],
                      file="custom-sdk/" + p["path"], applicationPath=str((lock_path.parent / p["path"]).relative_to(root)))
                 for c in lock["components"] for p in c.get("patches", [])],
        trellisSource=dict(inputs["gnustep-trellis"], name="gnustep-trellis"),
        themeSource=dict(inputs["adwaita"], name="adwaita"), builderSource=dict(config["builder"], name="gnustep-cli-new"),
        packagerSource=dict(inputs["gnustep-packager"], name="gnustep-packager"), fallbackSource=config["fallbackSource"],
        publicBackportIndex=dict(file=index_file, sha256=check.digest(index)), distributionBinaries=binaries,
        distributionSources=[dict(name=name, revision=revision) for name, revision in
                             sorted({(item["source"], item["revision"]) for item in binaries})],
        referenceSources=[reference] if reference else [])
    (work / "sources.json").write_text(json.dumps(manifest, indent=2) + "\n")
    return verifier, commit


def check_source_tools():
    for command in ('apt-get', 'dpkg-query', 'dpkg-source'):
        if shutil.which(command) is None:
            raise ValueError('CI source collection requires apt/dpkg and dpkg-dev: missing ' + command)


def collect(args):
    version = args.version
    work = args.work or root / "out" / "corresponding-source"
    output = args.output or root / "dist/ci/linux" / f"PerformanceDashboard-{version}-sources.tar.gz"
    if work.exists() or output.exists():
        raise ValueError("Use fresh source work/output paths; refusing stale output")
    custom = select_custom(args)
    evidence = getattr(args, "ci_evidence", None)
    if custom:
        version_spec = importlib.util.spec_from_file_location("custom_version", Path(__file__).resolve().parents[1] / ".github/scripts/release-selection.py")
        selection = importlib.util.module_from_spec(version_spec)
        version_spec.loader.exec_module(selection)
        selection.custom_version(root / "packaging/package.manifest.json", root / "packaging/linux/release-production.json",
                                 os.environ.get("CSD_MODE", "review") if evidence else ("review" if "-review" in version else "production"), version)
    if evidence:
        check_source_tools()
        check.require(custom is not None, "CI evidence requires explicit custom mode")
        verifier = evidence_module()
        verifier.policy.validate_sdk(root, args.sdk_provenance.parent, verifier.policy.load(evidence / "container-inputs.json"))
        verifier.git_sources(root, custom["lock"], verifier.policy.load(args.sdk_provenance.parent / "pd-csd-build-sources.json"))
    toolchain = Path.home() / ".local/share/gnustep-cli"
    lock = custom["lock"] if custom else json.loads((toolchain / "source-lock.json").read_text())
    work.mkdir(parents=True)
    if custom:
        copy_custom(custom, work)
    inputs = json.loads((root / "packaging/release-inputs.json").read_text())
    fallback = json.loads((root / "packaging/linux/robin-map-source.json").read_text())
    libobjc = next(c for c in lock["components"] if c["name"] == "libobjc2")
    if libobjc["revision"] != fallback["upstreamBuildDescription"]["libobjc2Revision"]:
        raise ValueError("libobjc2 changed; audit its fallback source before collecting")
    records = []

    auxiliary = json.loads((root / "packaging/linux/csd-ci-inputs.json").read_text())["auxiliarySources"] if custom else [dict(
        name="appimage-runtime", url="https://github.com/AppImage/type2-runtime.git", revision="caf24f9f712084686bfc24a70b75e50df0aefb9c")]
    for component in lock["components"] + [dict(inputs["gnustep-trellis"], name="gnustep-trellis"),
            dict(inputs["adwaita"], name="adwaita"),
            dict(inputs["gnustep-packager"], name="gnustep-packager"),
            dict(name="gnustep-cli-new", url="https://github.com/danjboyd/gnustep-cli-new.git",
                 revision=BUILDER if custom else "e7915a3984f851a4137591899b047f40ee1f7713"),
            fallback] + auxiliary:
        refuse_reference_only(component)
        repository = component["url"].removesuffix(".git").removeprefix("https://github.com/")
        revision = component["revision"]
        url = component.get("archiveURL") or f"https://codeload.github.com/{repository}/tar.gz/{revision}"
        path = work / f"{component['name']}-{revision}.tar.gz"
        if custom and component["name"] == "gnustep-cli-new":
            git(args.builder_source, "archive", "--format=tar.gz", "-o", str(path.resolve()), BUILDER)
        elif not path.exists():
            with urllib.request.urlopen(url) as source, path.open("wb") as dest:
                shutil.copyfileobj(source, dest)
        expected = component.get("archiveSHA256")
        if expected and hashlib.sha256(path.read_bytes()).hexdigest() != expected:
            raise ValueError("Corresponding source archive digest mismatch: " + path.name)
        record = dict(name=component["name"], revision=revision, url=url)
        if expected:
            record.update(tag=component["tag"], sha256=expected)
        records.append(record)
        print("Collected", path.name, flush=True)
    reference = symbolizer_reference(root / "dist/stage")
    if reference:
        records.append(reference)
        print("Referenced", reference["url"], flush=True)

    debian = work / "debian"
    debian.mkdir(exist_ok=True)
    packages = {line.split("\t")[1].strip() for line in
                (root / "dist/stage/metadata/licenses/host-libraries.txt").read_text().splitlines()
                if "\t" in line}
    sources = set()
    for package in sorted(packages):
        name, revision = subprocess.check_output(["dpkg-query", "-W",
            "-f=${source:Package}\t${source:Version}", package], text=True).split("\t")
        sources.add((name, revision))
    sources |= {(item["source"], item["revision"]) for item in symbolizer_static_packages(root / "dist/stage")}
    pinned = {(item["source"], item["revision"]) for item in libc_symbols_packages(root / "dist/stage")}
    for name, revision in sorted(sources | pinned):
        if (name, revision) in pinned:
            fetch_libc_symbols_source(debian, root / "dist/stage")
        else:
            subprocess.run(["apt-get", "source", "--download-only", f"{name}={revision}"], cwd=debian, check=True)
        records.append(dict(name=name, revision=revision, distribution="Debian"))

    subprocess.run(["git", "archive", "--format=tar", "--prefix=PerformanceDashboard/",
                    "-o", str(work / "PerformanceDashboard.tar"), "HEAD"], cwd=root, check=True)
    for name in (() if custom else ("source-lock.json", "component-inventory.json", "toolchain-manifest.json", "toolchain-assembly.json")):
        if (toolchain / name).exists():
            shutil.copy2(toolchain / name, work / name)
    (work / "README.txt").write_text(("Custom SDK: use custom-sdk/APPLYING-PATCHES.txt and its lock/provenance.\n" if custom else "") + """Corresponding source for Performance Dashboard's AppImage

    PerformanceDashboard.tar contains the application, framework, agent, vendored
    updater, build/staging scripts, licenses and libs-back patches. Extract it and
    see docs/release.md and packaging/linux/libs-back for the build instructions.
    GNUstep sources match the included lock (custom-sdk/*lock*.json in custom mode,
    source-lock.json otherwise); gnustep-cli-new contains the toolchain build recipes.
    referenceOnly entries in sources.json (the bundled llvm-symbolizer) are
    permissively licensed upstream release tarballs, named by URL and SHA-256
    (the digest the builder verified) instead of copied; their licence notices
    are in licenses/ and packaging/linux/llvm-symbolizer.json is the build recipe.
    Debian .dsc/orig/debian archives are the sources for
    the distribution libraries copied into the AppImage, and for zlib and zstd,
    linked statically into llvm-symbolizer, and for glibc, whose debug symbols
    (Debian's libc6-dbg) give runtime/share/gsperformance/libc-symbols/<build-id>.tsv
    (dpkg-source -x FILE.dsc; packaging/linux/libc-symbols.json pins the files).
    See the adjacent binary provenance for compiler and installed package versions.
    Dependency licenses and copyright notices are preserved in their archives.
    """)
    (work / "sources.json").write_text(json.dumps(records, indent=2) + "\n")
    if evidence:
        verifier, commit = finish_evidence(custom, work, evidence)
    (work / "SHA256SUMS").write_text("".join(
        f"{hashlib.sha256(p.read_bytes()).hexdigest()}  {p.relative_to(work)}\n"
        for p in sorted(work.rglob("*")) if p.is_file() and p.name != "SHA256SUMS"))
    if evidence:
        verifier.verify_tree(work, commit, check.digest(custom["lock_path"]))
    output.parent.mkdir(parents=True, exist_ok=True)
    with tarfile.open(output, "x:gz") as archive:
        archive.add(work, arcname=f"PerformanceDashboard-{version}-sources")
    print(output)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("version")
    for name in ("custom-lock", "sdk-provenance", "builder-source", "work", "output", "ci-evidence"):
        parser.add_argument("--" + name, type=Path)
    args = parser.parse_args()
    try:
        collect(args)
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as error:
        parser.exit(1, "Corresponding source FAILED: " + str(error) + "\n")


if __name__ == "__main__":
    main()
