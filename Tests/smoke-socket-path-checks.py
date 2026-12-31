#!/usr/bin/env python3
"""The message-port socket path the AppImage smoke launch gives the app.

gnustep-packager v0.1.29 (packaging/release-inputs.json), as v0.1.12, starts the smoke
launch with TMPDIR=<logRoot>/validate-appimage/smoke-env/tmp
(Get-GpAppImageSmokeBaseEnvironment; logRoot is the manifest's
outputs.logRoot, resolved beside the manifest). It does not make that
directory private, so libs-base 1.32 puts its temporary files in a
GNUstepSecure<uid> subdirectory, and NSMessagePort names its sockets
<that>/NSMessagePort/ports/<pid>.<n>. A path longer than sun_path holds is
cut without an error (docs/upstream-issues entry 8) and the app stops at
"Unable to register application with ANY name", which the launch-only smoke
counts as running.

The unit checks below test this model. --layout computes the path for this
checkout and exits 1 when it does not fit; it is not in the suite yet,
because it fails on CI's checkout today. It goes in with the packager pin
that gives the smoke a short private TMPDIR, and this model changes with it.
"""
import argparse
import json
import os
from pathlib import Path, PurePosixPath
import sys
import unittest

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parents[1]
MANIFEST = ROOT / "packaging/package.manifest.json"
# sizeof(struct sockaddr_un.sun_path) on Linux, less the terminating NUL
# that strncpy leaves room for.
SUN_PATH_MAX = 107
# A pid of 7 digits (pid_max 4194304) and a port index of 2.
WORST_PORT_NAME = "4194303.99"


def smoke_tmpdir(manifest_dir, log_root):
    """The packager smoke TMPDIR (v0.1.12 to v0.1.29) for a manifest's outputs.logRoot."""
    root = PurePosixPath(os.path.normpath(str(PurePosixPath(manifest_dir) / log_root)))
    return root / "validate-appimage" / "smoke-env" / "tmp"


def temporary_directory(tmpdir, uid, private):
    """NSTemporaryDirectory() in libs-base 1.32 for a TMPDIR: the directory
    itself when it is the user's with mode 0700 or 0600, else a
    GNUstepSecure<uid> subdirectory."""
    return PurePosixPath(tmpdir) if private else PurePosixPath(tmpdir) / ("GNUstepSecure%d" % uid)


def socket_path(temporary, port_name=WORST_PORT_NAME):
    return PurePosixPath(temporary) / "NSMessagePort" / "ports" / port_name


def fits(path):
    return len(str(path).encode()) <= SUN_PATH_MAX


def layout(root=ROOT, uid=None):
    manifest = json.loads((root / "packaging/package.manifest.json").read_text())
    tmpdir = smoke_tmpdir(root / "packaging", manifest["outputs"]["logRoot"])
    path = socket_path(temporary_directory(tmpdir, os.geteuid() if uid is None else uid, private=False))
    return tmpdir, path


class Model(unittest.TestCase):
    def test_tmpdir_follows_the_manifest_log_root(self):
        self.assertEqual(str(smoke_tmpdir("/r/packaging", "../dist/logs")),
                         "/r/dist/logs/validate-appimage/smoke-env/tmp")
        manifest = json.loads(MANIFEST.read_text())
        self.assertEqual(manifest["outputs"]["logRoot"], "../dist/logs",
                         "the manifest's logRoot changed: recheck the smoke socket model")

    def test_secure_subdirectory_only_when_not_private(self):
        self.assertEqual(str(temporary_directory("/t", 1001, private=False)), "/t/GNUstepSecure1001")
        self.assertEqual(str(temporary_directory("/t", 0, private=True)), "/t")

    def test_limit_is_sun_path_less_its_nul(self):
        self.assertTrue(fits("/" + "a" * (SUN_PATH_MAX - 1)))
        self.assertFalse(fits("/" + "a" * SUN_PATH_MAX))
        self.assertFalse(fits("/" + "é" * 54), "the limit counts bytes, not characters")

    def test_checkout_depth_decides(self):
        # 16 bytes of checkout root fit; the hosted runner's checkout
        # (<runner work dir>/<repo>/<repo>, 78 bytes) gives 169.
        for root, expected in (("/" + "r" * 15, True), ("/" + "r" * 16, False), ("/" + "r" * 79, False)):
            with self.subTest(root=len(root)):
                tmpdir = smoke_tmpdir(root + "/packaging", "../dist/logs")
                self.assertEqual(fits(socket_path(temporary_directory(tmpdir, 1001, private=False))), expected)

    def test_a_short_private_tmpdir_fits(self):
        # What the planned packager change gives: mktemp -d /tmp/gp-smoke-XXXXXX, mode 0700.
        path = socket_path(temporary_directory("/tmp/gp-smoke-AbC123", 1001, private=True))
        self.assertEqual(len(str(path)), 51)
        self.assertTrue(fits(path))


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--layout", action="store_true",
                        help="compute this checkout's smoke socket path and fail if it does not fit")
    parser.add_argument("--uid", type=int)
    args, rest = parser.parse_known_args()
    if not args.layout:
        unittest.main(argv=[sys.argv[0]] + rest)
        return
    tmpdir, path = layout(uid=args.uid)
    size = len(str(path).encode())
    print("smoke TMPDIR %d bytes; socket path %d bytes, limit %d" % (len(str(tmpdir).encode()), size, SUN_PATH_MAX))
    if size > SUN_PATH_MAX:
        print("smoke socket path overflows sun_path by %d bytes" % (size - SUN_PATH_MAX))
        sys.exit(1)


if __name__ == "__main__":
    main()
