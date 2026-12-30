#!/usr/bin/env python3
"""Local 0.1.5 -> test 0.1.6 chain through real feed selection and helper.

Fresh throwaway key and shell payloads only; no AppImage build, product key,
network, real installation or GUI-relaunch acceptance. Requires make's built
GPUpdaterCore and gp-update-helper. The signed-older-payload case deliberately
documents that the helper does not compare payload versions.
"""
import argparse
import base64
import copy
import hashlib
import json
import os
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
CORE = ROOT / "third_party/gnustep-packager-updater/objc/GPUpdaterCore"
# The id the feed's version signatures cover; the client's must match it.
PACKAGE_ID = "io.github.danjboyd.UpdateChainFixture"


def run(args, **kwargs):
    result = subprocess.run(list(map(str, args)), capture_output=True, **kwargs)
    if result.returncode:
        error = result.stderr if isinstance(result.stderr, str) else result.stderr.decode(errors="replace")
        raise RuntimeError(f"{Path(args[0]).name} exited {result.returncode}: {error}")
    return result


def digest(data):
    return hashlib.sha256(data).hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--helper", type=Path,
                        default=ROOT/"Dashboard/PerformanceDashboard.app/gp-update-helper")
    parser.add_argument("--receipt", type=Path)
    args = parser.parse_args()
    helper = args.helper.resolve(strict=True)
    receipt = {"scope": "local shell fixtures, actual GPUpdaterCore feed parser and v0.1.5-built helper",
               "helperSHA256": digest(helper.read_bytes()),
               "helperSourceSHA256": digest((CORE.parent/"gp-update-helper/Source/main.m").read_bytes()),
               "coreArchiveSHA256": digest((CORE/"libGPUpdaterCore.a").read_bytes()),
               "testScriptSHA256": digest(Path(__file__).read_bytes()),
               "feedAdapterSHA256": digest((ROOT/"Tests/fixtures/update-feed-plan.m").read_bytes()),
               "cases": []}
    with tempfile.TemporaryDirectory(prefix="pd-update-chain-") as temporary:
        work = Path(temporary)
        driver = work/"feed-plan"
        flags = shlex.split(run(["gnustep-config", "--objc-flags"], text=True).stdout)
        libs = shlex.split(run(["gnustep-config", "--base-libs"], text=True).stdout)
        run(["clang", *flags, "-fobjc-arc", "-I"+str(CORE/"Headers"),
             ROOT/"Tests/fixtures/update-feed-plan.m", CORE/"libGPUpdaterCore.a",
             "-o", driver, *libs])
        key = work/"throwaway.pem"
        run(["openssl", "genpkey", "-algorithm", "ED25519", "-out", key])
        key.chmod(0o600)
        private = run(["openssl", "pkey", "-in", key, "-outform", "DER"]).stdout[-32:]
        public = run(["openssl", "pkey", "-in", key, "-pubout", "-outform", "DER"]).stdout[-32:]
        environment = dict(os.environ, UPDATE_ED_PRIVATE_KEY=base64.b64encode(private).decode(),
                           UPDATE_ED_PUBLIC_KEY=base64.b64encode(public).decode())
        tool = work/"bin/appimageupdatetool"
        tool.parent.mkdir()
        marker = work/"alternate-tool-called"
        tool.write_text("#!/bin/sh\ntouch '"+str(marker)+"'\nexit 91\n")
        tool.chmod(0o755)
        environment["PATH"] = str(tool.parent)+os.pathsep+environment["PATH"]
        payload = work/"PerformanceDashboard-0.1.6-test.AppImage"
        feed_path = work/"test-feed.json"
        new = b"#!/bin/sh\n# fixture version: 0.1.6-test\nexit 0\n"
        old = b"#!/bin/sh\n# fixture version: 0.1.4-test\nexit 0\n"
        installed = b"#!/bin/sh\n# fixture version: 0.1.5\nexit 0\n"

        def signed_feed(data, version="0.1.6"):
            payload.write_bytes(data)
            asset = {"backend": "appimage", "platform": "linux-x64", "name": payload.name,
                     "url": payload.as_uri(), "sizeBytes": len(data), "sha256": digest(data)}
            feed = {"formatVersion": 1, "channel": "stable", "package": {"id": PACKAGE_ID}, "releases": [
                {"version": version, "tag": "v"+version, "assets": [asset]}]}
            feed_path.write_text(json.dumps(feed))
            run([sys.executable, ROOT/"scripts/sign-update-feed.py", feed_path, work], env=environment)
            return json.loads(feed_path.read_text())

        good = signed_feed(new)
        for case in ["valid", "tampered-asset", "tampered-feed-signature",
                     "tampered-asset-and-feed-hash", "missing-feed-signature",
                     "metadata-only-edit", "signed-older-payload", "legacy-no-key-tool"]:
            directory = work/case
            directory.mkdir()
            current = directory/"current.AppImage"
            current.write_bytes(installed)
            current.chmod(0o755)
            payload.write_bytes(new)
            feed = copy.deepcopy(good)
            asset = feed["releases"][0]["assets"][0]
            if case in ("tampered-asset", "tampered-asset-and-feed-hash"):
                payload.write_bytes(new+b"# changed after signing\n")
                if case == "tampered-asset-and-feed-hash":
                    asset["sha256"] = digest(payload.read_bytes())
                    asset["sizeBytes"] = payload.stat().st_size
            elif case == "tampered-feed-signature":
                asset["edSignature"] = base64.b64encode(bytes(64)).decode()
            elif case == "missing-feed-signature":
                del asset["edSignature"]
            elif case == "metadata-only-edit":
                feed["releases"][0]["version"] = "0.1.6.1"
                feed["releases"][0]["tag"] = "v0.1.6.1"
            elif case == "signed-older-payload":
                # Genuine signature of older fixture bytes, advertised as 0.1.6.
                feed = signed_feed(old)
            feed_path.write_text(json.dumps(feed))
            config = {"package": {"id": PACKAGE_ID,
                      "name": "UpdateChainFixture", "version": "0.1.5", "backend": "appimage"},
                      "updates": {"channel": "stable", "feedUrl": feed_path.as_uri()},
                      "execution": {"workingRoot": str(directory),
                                    "linux": {"currentAppImagePath": str(current)}}}
            if case != "legacy-no-key-tool":
                config["updates"]["publicEDKey"] = environment["UPDATE_ED_PUBLIC_KEY"]
            config_path, plan_path, state = directory/"config.json", directory/"plan.json", directory/"state.json"
            config_path.write_text(json.dumps(config))
            selection = run([driver, config_path, plan_path], env=environment, text=True)
            plan = json.loads(plan_path.read_text())
            p = subprocess.run([str(helper), "--mode", "prepare", "--plan", str(plan_path),
                                "--state-file", str(state)], env=environment, capture_output=True)
            status = json.loads(state.read_text())
            # The version signature covers the package id, version, channel,
            # platform and SHA-256, so a version edited after signing is refused.
            # A client without a public key refuses before downloading.
            refused = (case.startswith("tampered-") or case == "missing-feed-signature"
                       or case in ("metadata-only-edit", "legacy-no-key-tool"))
            assert (p.returncode != 0) == refused, (case, p.returncode, status)
            assert status["status"] == ("failed" if refused else "readyToApply"), (case, status)
            assert current.read_bytes() == installed, case
            observation = {"case": case, "selectedVersion": plan["release"]["version"],
                           "prepare": status["status"], "installedUnchangedAfterPrepare": True}
            if refused:
                downloads = directory/"downloads"
                observation["rejectedDownloadRemoved"] = not downloads.exists() or not any(
                    p.is_file() for p in downloads.rglob("*"))
                assert observation["rejectedDownloadRemoved"], case
            elif case in ("valid", "signed-older-payload"):
                run([helper, "--mode", "apply", "--plan", plan_path, "--state-file", state], env=environment)
                assert json.loads(state.read_text())["status"] == "completed", case
                expected = old if case == "signed-older-payload" else new
                assert current.read_bytes() == expected, case
                observation["apply"] = "completed"
                observation["installedSHA256"] = digest(current.read_bytes())
                observation["payloadFixtureVersion"] = "0.1.4-test" if case == "signed-older-payload" else "0.1.6-test"
            assert not marker.exists(), "the helper must not run the alternate tool"
            receipt["cases"].append(observation)
            print(selection.stdout.strip()+": "+case+" -> "+observation.get("apply", status["status"]))

        # The same chain at the versions of the v0.1.17 -> v0.1.18 upgrade, where
        # the patch number reaches two digits: the signed 0.1.18 feed is taken
        # by a 0.1.17 install, and 0.1.18 edited to 0.1.18.1 after signing is not.
        upgrade = b"#!/bin/sh\n# fixture version: 0.1.18-test\nexit 0\n"
        current_install = b"#!/bin/sh\n# fixture version: 0.1.17\nexit 0\n"
        good_upgrade = signed_feed(upgrade, "0.1.18")
        for case in ["v017-to-v018", "v017-to-v018-metadata-only-edit"]:
            directory = work/case
            directory.mkdir()
            current = directory/"current.AppImage"
            current.write_bytes(current_install)
            current.chmod(0o755)
            payload.write_bytes(upgrade)
            feed = copy.deepcopy(good_upgrade)
            if case.endswith("metadata-only-edit"):
                feed["releases"][0].update(version="0.1.18.1", tag="v0.1.18.1")
            feed_path.write_text(json.dumps(feed))
            config = {"package": {"id": PACKAGE_ID, "name": "UpdateChainFixture",
                                  "version": "0.1.17", "backend": "appimage"},
                      "updates": {"channel": "stable", "feedUrl": feed_path.as_uri(),
                                  "publicEDKey": environment["UPDATE_ED_PUBLIC_KEY"]},
                      "execution": {"workingRoot": str(directory),
                                    "linux": {"currentAppImagePath": str(current)}}}
            config_path, plan_path, state = directory/"config.json", directory/"plan.json", directory/"state.json"
            config_path.write_text(json.dumps(config))
            selection = run([driver, config_path, plan_path], env=environment, text=True)
            plan = json.loads(plan_path.read_text())
            p = subprocess.run([str(helper), "--mode", "prepare", "--plan", str(plan_path),
                                "--state-file", str(state)], env=environment, capture_output=True)
            status = json.loads(state.read_text())
            refused = case.endswith("metadata-only-edit")
            assert (p.returncode != 0) == refused, (case, p.returncode, status)
            assert status["status"] == ("failed" if refused else "readyToApply"), (case, status)
            assert current.read_bytes() == current_install, case
            observation = {"case": case, "selectedVersion": plan["release"]["version"],
                           "prepare": status["status"], "installedUnchangedAfterPrepare": True}
            if not refused:
                run([helper, "--mode", "apply", "--plan", plan_path, "--state-file", state], env=environment)
                assert json.loads(state.read_text())["status"] == "completed", case
                assert current.read_bytes() == upgrade, case
                observation.update(apply="completed", installedSHA256=digest(current.read_bytes()),
                                   payloadFixtureVersion="0.1.18-test")
            assert not marker.exists(), "the helper must not run the alternate tool"
            receipt["cases"].append(observation)
            print(selection.stdout.strip()+": "+case+" -> "+observation.get("apply", status["status"]))
    receipt["limits"] = ["Asset bytes are signed, and the version signature covers the package id, version, channel, platform and SHA-256.",
        "Older bytes signed by the publisher as a newer version were installed; no payload-version comparison observed.",
        "Synthetic shell fixtures, not an actual candidate AppImage or GUI relaunch acceptance."]
    if args.receipt:
        args.receipt.write_text(json.dumps(receipt, indent=2)+"\n")
    print("All 10 local update-chain scenarios matched the recorded behavior; the signed-older-payload limit remains.")


if __name__ == "__main__":
    main()
