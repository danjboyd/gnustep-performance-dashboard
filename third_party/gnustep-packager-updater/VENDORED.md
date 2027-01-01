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

- Source: gnustep-packager v0.1.36
  (`df1aaca64910ba2290b4c7e18e790afaed27a484`), from the release tag, with
  no additional upstream commits.
- The **whole** `objc/` source tree equals `updater/objc` at v0.1.36 once
  exactly `OBJCFLAGS += -DHAVE_MODE_T` and the documented
  `$(GP_EXTRA_OBJCFLAGS)` additions are removed from the three Makefiles.
  `VENDORED.sha256` records that complete upstream inventory and normalized
  content hashes. The local inventory and released-source checks verify it.
- Changes adopted since v0.1.31: Windows helper arguments use GNUstep's
  Unicode argument vector; system tools are resolved from the system
  directory, and an overlong staging path fails clearly. Missing prepared
  updates are distinguished from another window's update. Optional asset
  `kind` is omitted safely when absent and rejected when it is not a string.
  Install-stage errors now say "Update Not Installed", while check errors
  retain "Update Check Failed"; Windows long-download-path errors use
  backslashes consistently. These are upstream changes, not local updater
  behavior patches. Failed installs now restart the installed app. Policy
  refusal is remembered per version for automatic checks; manual checks still
  offer that version with the reason.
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

None. This copy includes all released updater changes through v0.1.36.
The release check fails on integration refs if a later release changes the
updater without being adopted or explicitly reviewed and deferred. Ordinary
work-branch pushes warn about freshness; tag/revision, inventory and normalized
source integrity remain fatal on every ref. A warning is not a
review or deferral. See [the guard policy](../../docs/release.md#vendored-updater-guard-policy).
