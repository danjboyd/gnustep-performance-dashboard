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

- Source: gnustep-packager v0.1.21
  (`deb31fb9057ae2cb2794fde2492ad90c2b489a7a`) plus the two relaunch
  commits that v0.1.21 does not have, `c51eb94` and
  `c74947f18e1566a1a5a385f1c73bc4e9e40e4b62` (published on
  danjboyd/gnustep-packager branch `fix/relaunch-argv`). They keep the
  app's startup arguments across Linux AppImage updates.
- How it was made: the copy from `c74947f` (whose `updater/objc` is
  v0.1.20's plus the relaunch commits, since `updater/objc` is unchanged
  from v0.1.10 to v0.1.20) had
  `git diff v0.1.20 v0.1.21 -- updater/objc` applied. Four files applied
  cleanly. In `gp-update-helper/Source/main.m` the relaunch-argument check
  is kept and v0.1.21's per-run download folder replaces the old download
  path.
- The **whole** `objc/` source tree has been compared with `updater/objc` at
  v0.1.21: after removing exactly `OBJCFLAGS += -DHAVE_MODE_T` and the
  documented `$(GP_EXTRA_OBJCFLAGS)` recipe additions from each of the
  three Makefiles, the only differences are the relaunch commits' changes,
  the same set of lines as against v0.1.20 before this sync. There are no
  deliberately omitted upstream changes. `VENDORED.sha256` records the full
  file inventory and normalized content hashes of this copy.
- API change: `GPUpdaterDownloadToFile()` now fails if the destination
  already exists. Only gp-update-helper calls it, once per run, into a new
  folder of its own, and a failed download is discarded.
- `Tests/vendored-updater-checks.py` preserves that check after builds by
  checking source files and ignoring generated objects/binaries. The five
  files above (GPUpdater.h/.m, GPUpdaterDownload.h/.m and the helper's
  main.m) are the only content changes since the previous vendored copy.
- Windows-specific files and Windows inputs/workflows were not edited.
  Shared updater behavior still needs separate Windows qualification.
- Source preparation only: builds and runtime acceptance are pending.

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

Until the relaunch commits are in a packager release, sync by applying the
upstream `updater/objc` diff between releases to this copy instead, as above.

This sync adds the Linux startup argv capture API and validated argument replay.
Dashboard calls it before its recording-argument/defaults initialization. Runtime
checks cover capture, empty/malformed/oversized vectors, quoting and replacement.
Windows relaunch argument behavior is unchanged and separately qualified.

On Linux, relaunch arguments reside in the mode-0600 UI plan and apply script
until replacement succeeds. The script removes itself and the UI plan before
launching the replacement; failed or cancelled updates retain private state
for the normal cleanup path. Capture failure warns without argument values
and leaves an empty relaunch vector while normal Dashboard startup continues.
