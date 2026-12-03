#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Build the static llvm-symbolizer the AppImage ships, from its reviewed recipe.

    build-llvm-symbolizer.py --recipe packaging/linux/llvm-symbolizer.json
        --work <dir> --output <dir> --receipt <file>
        [--tarball <file> --signature <file>] [--jobs n] [--launcher <ccache>]

Fails closed, before compiling anything, when the tarball's size or SHA-256,
its signature (gpgv, against the pinned signer key) or the signer key file
differ from the recipe, or a static zlib/zstd package is below its minimum.  Builds only
the recipe's target with its exact CMake arguments, strips it into
<output>/llvm-symbolizer with an llvm-addr2line symlink, then checks the
result: DT_NEEDED only glibc's own libraries (the recipe's allowlist), no RPATH, no glibc symbol version
above the recipe's ceiling, and the expected --version line.  The receipt
records every input identity and the checked properties of the output.
Without --tarball/--signature both are downloaded from the recipe's URLs.
"""
import argparse
import base64
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tarfile
import time
import urllib.request


def fail(message):
    raise SystemExit("build-llvm-symbolizer: " + message)


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def run(args, **kwargs):
    return subprocess.run(args, check=True, text=True, capture_output=True, **kwargs).stdout


def dearmor(text):
    """The binary packets of one ASCII-armored OpenPGP block (gpgv wants a keyring)."""
    lines = text.strip().splitlines()
    if not lines or lines[0] != "-----BEGIN PGP PUBLIC KEY BLOCK-----":
        fail("signer key is not an armored public key block")
    body, seen_blank = [], False
    for line in lines[1:]:
        if line.startswith("-----END PGP"):
            break
        if not seen_blank:
            seen_blank = line.strip() == ""
            continue
        if line.startswith("="):
            break
        body.append(line.strip())
    return base64.b64decode("".join(body))


def verify_signature(recipe, recipe_dir, tarball, signature, work):
    signer = recipe["signer"]
    key = recipe_dir / signer["keyFile"]
    if sha256(key) != signer["keyFileSHA256"]:
        fail("signer key file SHA-256 differs from the recipe")
    keyring = work / "signer.gpg"
    keyring.write_bytes(dearmor(key.read_text()))
    result = subprocess.run(["gpgv", "--status-fd", "1", "--keyring", str(keyring), str(signature), str(tarball)],
                            text=True, capture_output=True)
    valid = re.findall(r"^\[GNUPG:\] VALIDSIG ([0-9A-F]{40}) .* ([0-9A-F]{40})$", result.stdout, re.M)
    if result.returncode != 0 or not valid:
        fail("signature does not verify against the pinned signer key:\n" + result.stdout + result.stderr)
    signing_key, primary = valid[0]
    if signer["fingerprint"] not in (signing_key, primary):
        fail("signature made by " + primary + ", not the recipe's signer " + signer["fingerprint"])
    return {"tool": run(["gpgv", "--version"]).splitlines()[0], "verified": True,
            "signerFingerprint": primary, "signingKey": signing_key}


def static_packages(minimum):
    """The installed versions of the static library packages, each at least the recipe's floor.

    The floor lets Debian security updates through; the receipt records the
    exact versions linked, and corresponding source follows the receipt."""
    versions = {}
    for name, floor in sorted(minimum.items()):
        result = subprocess.run(["dpkg-query", "-W", "-f=${Version}", name], text=True, capture_output=True)
        installed = result.stdout.strip() if result.returncode == 0 else ""
        if not installed:
            fail("static library package %s is not installed (the recipe needs at least %s)" % (name, floor))
        if subprocess.run(["dpkg", "--compare-versions", installed, "ge", floor]).returncode != 0:
            fail("static library package %s %s is below the recipe's minimum %s" % (name, installed, floor))
        versions[name] = installed
    return versions


def fetch(url, path):
    with urllib.request.urlopen(url) as source, open(path, "wb") as dest:
        shutil.copyfileobj(source, dest)


def inspect(binary, recipe):
    """The checked properties of a built (or staged) llvm-symbolizer."""
    dynamic = run(["readelf", "-d", str(binary)])
    needed = sorted(re.findall(r"\(NEEDED\).*?\[([^]]+)\]", dynamic))
    runpath = re.search(r"\((?:RPATH|RUNPATH)\)", dynamic) is not None
    symbols = run(["objdump", "-T", str(binary)])
    versions = sorted(set(re.findall(r"GLIBC_([0-9]+(?:\.[0-9]+)*)", symbols)),
                      key=lambda v: [int(x) for x in v.split(".")])
    max_glibc = versions[-1] if versions else None
    version_text = run([str(binary), "--version"], timeout=20)
    expect = recipe["expect"]
    problems = []
    if runpath:
        problems.append("an RPATH/RUNPATH, which would search the AppImage's runtime/lib before the system glibc")
    if not set(expect["requiredNeeded"]) <= set(needed) or not set(needed) <= set(expect["allowedNeeded"]):
        problems.append("DT_NEEDED %s, want %s and nothing outside %s"
                        % (needed, expect["requiredNeeded"], expect["allowedNeeded"]))
    ceiling = [int(x) for x in expect["maxGlibc"].split(".")]
    if max_glibc is None or [int(x) for x in max_glibc.split(".")] > ceiling:
        problems.append("glibc symbol version %s above the ceiling %s" % (max_glibc, expect["maxGlibc"]))
    if expect["versionLine"] not in version_text:
        problems.append("--version lacks %r" % expect["versionLine"])
    return {"needed": needed, "maxGlibc": max_glibc,
            "versionLine": next((l.strip() for l in version_text.splitlines() if "LLVM version" in l), None)}, problems


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--recipe", required=True)
    parser.add_argument("--work", required=True)
    parser.add_argument("--output", required=True)
    parser.add_argument("--receipt", required=True)
    parser.add_argument("--tarball")
    parser.add_argument("--signature")
    parser.add_argument("--jobs", type=int, default=os.cpu_count() or 2)
    parser.add_argument("--launcher", help="compiler launcher, such as ccache")
    args = parser.parse_args()

    recipe_path = Path(args.recipe).resolve(strict=True)
    recipe = json.loads(recipe_path.read_text())
    if recipe.get("schemaVersion") != 1 or recipe.get("kind") != "pd-llvm-symbolizer-recipe":
        fail("recipe format mismatch")
    work, output = Path(args.work).resolve(), Path(args.output).resolve()
    if output.exists():
        fail("output directory already exists: " + str(output))
    work.mkdir(parents=True, exist_ok=True)

    # Inputs, all before the first compiler.
    tarball = Path(args.tarball) if args.tarball else work / recipe["archiveURL"].rsplit("/", 1)[1]
    signature = Path(args.signature) if args.signature else work / recipe["signatureURL"].rsplit("/", 1)[1]
    if not args.tarball:
        fetch(recipe["archiveURL"], tarball)
    if not args.signature:
        fetch(recipe["signatureURL"], signature)
    if tarball.stat().st_size != recipe["archiveSize"] or sha256(tarball) != recipe["archiveSHA256"]:
        fail("source tarball size or SHA-256 differs from the recipe")
    signature_record = verify_signature(recipe, recipe_path.parent, tarball, signature, work)
    packages = static_packages(recipe["staticLibraryPackagesMinimum"])
    zlib = next((line for line in run(["dpkg", "-L", "zlib1g-dev"]).splitlines()
                 if line.endswith("/" + recipe["staticZlib"])), None)
    if not zlib:
        fail("zlib1g-dev has no " + recipe["staticZlib"])

    # Only the recipe's subtrees of the tarball.
    source = work / "source"
    if source.exists():
        shutil.rmtree(source)
    source.mkdir()
    top = "llvm-project-%s.src" % recipe["version"]
    wanted = tuple(top + "/" + part for part in recipe["extract"])
    with tarfile.open(tarball, "r:xz") as archive:
        members = [m for m in archive.getmembers()
                   if m.name in wanted or m.name.startswith(tuple(w + "/" for w in wanted))]
        archive.extractall(source, members=members, filter="data")
    llvm = source / top / "llvm"

    build = work / "build"
    if build.exists():
        shutil.rmtree(build)
    cmake_args = list(recipe["cmakeArgs"]) + ["-DZLIB_LIBRARY=" + zlib]
    launcher = []
    if args.launcher:
        launcher = ["-DCMAKE_C_COMPILER_LAUNCHER=" + args.launcher, "-DCMAKE_CXX_COMPILER_LAUNCHER=" + args.launcher]
    started = time.monotonic()
    subprocess.run(["cmake", "-S", str(llvm), "-B", str(build)] + cmake_args + launcher, check=True)
    subprocess.run(["ninja", "-C", str(build), "-j", str(args.jobs), recipe["target"]], check=True)
    seconds = round(time.monotonic() - started, 1)

    output.mkdir(parents=True)
    binary = output / "llvm-symbolizer"
    subprocess.run(["strip", "-o", str(binary), str(build / "bin" / recipe["target"])], check=True)
    os.symlink("llvm-symbolizer", output / "llvm-addr2line")
    properties, problems = inspect(binary, recipe)
    if problems:
        fail("the built tool fails its recipe checks: " + "; ".join(problems))

    receipt = {
        "schemaVersion": 1,
        "kind": "pd-llvm-symbolizer-build-receipt",
        "recipeSHA256": sha256(recipe_path),
        "name": recipe["name"], "version": recipe["version"], "tag": recipe["tag"],
        "license": recipe["license"],
        "archive": {"url": recipe["archiveURL"], "sha256": sha256(tarball), "size": tarball.stat().st_size},
        "signature": dict(url=recipe["signatureURL"], sha256=sha256(signature), **signature_record),
        "cmakeArgs": cmake_args,
        "compilerLauncher": args.launcher,
        "tools": {"clang": run(["clang", "--version"]).splitlines()[0],
                  "cmake": run(["cmake", "--version"]).splitlines()[0],
                  "ninja": run(["ninja", "--version"]).strip()},
        "staticLibraryPackages": packages,
        "host": next((l.split("=", 1)[1].strip('"') for l in Path("/etc/os-release").read_text().splitlines()
                      if l.startswith("PRETTY_NAME=")), None),
        "buildSeconds": seconds,
        "output": {"file": "llvm-symbolizer", "symlink": "llvm-addr2line",
                   "sha256": sha256(binary), "size": binary.stat().st_size, **properties},
    }
    Path(args.receipt).write_text(json.dumps(receipt, indent=2) + "\n")
    print("build-llvm-symbolizer: %s (%d B, sha256 %s) in %.0f s" % (binary, receipt["output"]["size"],
                                                                     receipt["output"]["sha256"], seconds))
    return 0


if __name__ == "__main__":
    sys.exit(main())
