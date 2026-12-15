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

- Source commit: `c74947f18e1566a1a5a385f1c73bc4e9e40e4b62`, published on
  danjboyd/gnustep-packager branch `fix/relaunch-argv`.
- The **whole** `objc/` source tree has been compared byte for byte with
  `updater/objc` at that commit. Every file matches after removing exactly
  `OBJCFLAGS += -DHAVE_MODE_T` and the documented `$(GP_EXTRA_OBJCFLAGS)`
  recipe additions from each of the three Makefiles. There are no
  deliberately omitted upstream changes. `VENDORED.sha256` records the full
  upstream file inventory and normalized content hashes.
- `Tests/vendored-updater-checks.py` preserves that check after builds by
  checking source files and ignoring generated objects/binaries. The four
  shared source/header changes were the only upstream content changes since
  the previous vendored copy; all other source bytes already matched.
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

This sync adds the Linux startup argv capture API and validated argument replay.
Dashboard calls it before its recording-argument/defaults initialization. Runtime
checks cover capture, empty/malformed/oversized vectors, quoting and replacement.
Windows relaunch argument behavior is unchanged and separately qualified.

On Linux, relaunch arguments reside in the mode-0600 UI plan and apply script
until replacement succeeds. The script removes itself and the UI plan before
launching the replacement; failed or cancelled updates retain private state
for the normal cleanup path. Capture failure warns without argument values
and leaves an empty relaunch vector while normal Dashboard startup continues.
