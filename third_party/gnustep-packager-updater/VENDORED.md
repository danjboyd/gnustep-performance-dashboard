# Vendored gnustep-packager updater

`objc/` is a copy of `updater/objc` from
[danjboyd/gnustep-packager](https://github.com/danjboyd/gnustep-packager)
at the source revision recorded below (separate from the packaging-driver
pin in `packaging/release-inputs.json`), with these local build changes:

- `OBJCFLAGS += -DHAVE_MODE_T` in the three `Makefile`s, as ScreenshotTool
  has: the Windows toolchain (gnustep-cli-new) otherwise defines `mode_t`
  twice, in libdispatch's `os/generic_win_base.h` and in the CRT. Re-apply
  it after a sync until the packager has it.

- `$(GP_EXTRA_OBJCFLAGS)` in Objective-C compile/link recipes lets the parent
  pass reproducible source-prefix maps while keeping SDK flags and caller
  `OBJCFLAGS`. The parent passes its explicit `GNUSTEP_CONFIG` too.

- Source: gnustep-packager v0.1.31
  (`306dd5d84ba2bdd2af6aa78368ccc2a219a941c2`), from the release tag, with
  no other upstream commits. Its `updater/objc` is byte-identical to
  v0.1.29's (`2c5f378`), which this copy was first taken from; v0.1.30 and
  v0.1.31 change only the packager's own scripts. The relaunch commits this copy carried before
  (`c51eb94`, `c74947f` on branch `fix/relaunch-argv`) are no longer
  applied: the release has the same behavior in its own commits.
- The **whole** `objc/` source tree equals `updater/objc` at v0.1.31 once
  exactly `OBJCFLAGS += -DHAVE_MODE_T` and the documented
  `$(GP_EXTRA_OBJCFLAGS)` recipe additions are removed from each of the three
  Makefiles. `VENDORED.sha256` records the full file inventory and
  normalized content hashes, `Tests/vendored-updater-checks.py` checks them
  after builds (ignoring generated objects and binaries), and push CI's
  `Tests/vendored-updater-release-checks.py` checks the copy against the
  release itself and against the packager's newest release.
- Changes since the previous copy (v0.1.21 plus the relaunch commits): the
  Linux AppImage restart keeps the app's launch arguments; each window
  installs only the update it prepared and always clears its saved
  arguments; an update another running window has begun is left alone and
  reported; downloads are hashed under non-ASCII paths and removed when
  finished. `GPUpdaterCore` gains `GPUpdaterPrivateFile.m`.
- Windows-specific files and Windows inputs/workflows were not edited.
  Shared updater behavior still needs separate Windows qualification.

`Dashboard/GNUmakefile` builds GPUpdaterCore, GPUpdaterUI and
gp-update-helper from this copy and puts the helper in the app bundle. A
fix merged in gnustep-packager reaches Performance Dashboard only when this
copy is synced:

```sh
rm -rf third_party/gnustep-packager-updater/objc
git -C <gnustep-packager> archive <revision> updater/objc |
  tar -x -C third_party/gnustep-packager-updater --strip-components=1
# then re-apply the local build changes above and update the source commit here
```

Sync from a release tag, then update the release, its commit and
`VENDORED.sha256` here.

The updater's Linux startup argv capture API and validated argument replay
keep launch arguments across an AppImage restart. Dashboard calls it before
its recording-argument/defaults initialization. Runtime
checks cover capture, empty/malformed/oversized vectors, quoting and replacement.
Windows relaunch argument behavior is unchanged and separately qualified.

On Linux, relaunch arguments reside in the mode-0600 UI plan and apply
script, which the helper writes in that update's own folder beside its
download. The restarted app clears that folder when it starts; failed or
cancelled updates leave it for the same cleanup. Capture failure warns without argument values
and leaves an empty relaunch vector while normal Dashboard startup continues.

## Reviewed and deferred

Packager releases after the vendored one that change `updater/objc`,
reviewed and left for a later sync. The release check passes while each
such release is listed here with exactly the files it changes (paths under
`updater/objc`), and fails on any that is not.

- v0.1.32 reviewed 2026-12-31: Windows argument and PATH handling; a clearer message when a prepared update is gone. No Linux behaviour change; adopted in v0.1.20.
  Files: `GPUpdaterCore/Source/GPUpdaterApplyOutcome.m`, `gp-update-helper/Source/main.m`
- v0.1.33 reviewed 2026-12-31: a clear error on Windows when the download folder's path is too long. No Linux behaviour change; adopted in v0.1.20.
  Files: `gp-update-helper/Source/main.m`
