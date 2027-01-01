# Release process

The first release, v0.1.0, targets Debian 13 amd64 only. [The release plan](v0.1.0-plan.md) defines the acceptance
gates; each release's validation ledger, `docs/v<version>-validation.md`, records their evidence
(the first is [v0.1.0's](v0.1.0-validation.md)).
Windows remains experimental and its existing CI/build scripts are retained.

## Approval and artifacts

Releases are tagged `vX.Y.Z`. A candidate is a push of the
`release/vX.Y.Z` branch, whose Release run builds the custom producer in
production mode at the exact `package.version`. `vX.Y.Z-rcN` tags are not
used with the custom producer: production mode requires the exact
`package.version`, so such a tag's Release run fails at its custom job. The
`X.Y.Z-review` and `X.Y.Z-review.N` versions are csd-review.yml's review
mode, started only by dispatch. The owner (the project lead, under
Daniel's 12-30 rule) approves and runs the tag and publication steps once
every check passes; security-sensitive content, releases to colleagues and
any new hold still go to Daniel. Workflows only build and validate; they do
not create tags or publish releases or feeds. The one script that does is
`.github/scripts/publish-execute.py`, and only when run by hand, one step at
a time, from a frozen publication plan that the owner approved (see
Publication steps below).
Commits use Daniel Boyd <danieljboyd@icloud.com>.

Linux assets are `PerformanceDashboard-<version>-x86_64.AppImage`, its
`.zsync`, `SHA256SUMS`, provenance JSON, update-feed JSON, and the corresponding-source archive
`PerformanceDashboard-<version>-sources.tar.gz`. Since v0.1.19 they also include the
app icon, `PerformanceDashboard-<version>-x86_64.icon.png`, which the packager writes and
the feed links as `package.icon`. Checksums cover the
AppImage, zsync, provenance, feed, icon, source archive and `assembly.json`. Preserve the exact package hashes with acceptance
results. The download documentation must name tested distributions and
recording prerequisites, including host libunwind and binutils.

## Local gates and packaging

The v0.1.12 integration derived its product identity from the package manifest
and selected `packaging/linux/v0112-review-inputs.json` in both release selection
and `csd-ci-inputs.json`. v0.1.12 added one packaging input, the static
`llvm-symbolizer` staged as `runtime/bin/llvm-symbolizer` with an
`llvm-addr2line` link. The record's `symbolizer` entry binds its recipe
(`packaging/linux/llvm-symbolizer.json`), signer key, notices, the build
receipt's archive and output digests, the reference-only licence allowlist and
the staged file list. The record keeps v0.1.11's SDK lock, ordered patches and
dependency policy; the bound `package-stage.sh` digest changes because that
script now stages the symbolizer. Historical v0.1.7 through v0.1.11 manifests
remain byte-identical. The preload agent still depends only on libc; the
optional Display Cycle companion uses the platform unwind runtime for exception
cleanup. The release inventory remains the seven-file Linux x86_64 set. Linux
aarch64 is CLI/agent-only and does not imply an aarch64 AppImage. See the
[v0.1.12 release notes](releases/v0.1.12.md) for feature scope and limitations.

The v0.1.13 integration derived its product identity (0.1.13) from the package
manifest and selected `packaging/linux/v0113-review-inputs.json` in both release
selection, which derives the record's name from the package version, and
`csd-ci-inputs.json`. v0.1.13 added one packaging input, the table of glibc's unexported functions staged
as `runtime/share/gsperformance/libc-symbols/<build-id>.tsv` (not under
`share/`: the packager writes `usr/share` itself, and the gate refuses a
`share/gsperformance` directory). The table is built by
`packaging/linux/build-libc-symbols.py` from Debian's `libc6-dbg` for the
builder image's libc6, as `packaging/linux/libc-symbols.json` pins it.
`package-stage.sh` stages the table when `PD_LIBC_SYMBOLS_DIR` is set, and
`check-csd-package.py libc-symbols` gates it. With `--container-inputs` and
`--libc`, the gate also requires the image's libc6 version and libc.so.6
build-id to be the recipe's. The record's `libcSymbols` entry binds the
recipe, notice, `.deb`, glibc source files, table digest and staged files.
glibc is LGPL-2.1-or-later, so its Debian source package (`.dsc`, orig and
debian tarballs, each pinned by SHA-256 and size) goes into the
corresponding-source archive. It is never reference-only. The record keeps
v0.1.12's SDK lock, patches and symbolizer. The bound `package-stage.sh`
digest changes because that script now stages the table. Historical v0.1.7
through v0.1.12 manifests remain byte-identical; a test pins v0.1.12's by
SHA-256. See the [v0.1.13 release notes](releases/v0.1.13.md) for feature
scope and limitations.

In CI, the CSD review phase builds the table inside the review image and
requires it to be the record's (`libcSymbols.table`, SHA-256 and size).
It then exports `PD_LIBC_SYMBOLS_DIR`, which the custom CSD path requires.
On the final AppImage, the review phase runs the libc-symbols gate with
the image's `container-inputs.json` and `libc.so.6`. It then runs
`Tests/libc-symbols-e2e.py --require` with the packaged gstrace. That
check records httpish and requires `libc.so.6` frames to be named from the
table, with `__syscall_cancel_arch` and `start_thread` present. Without
the table, it requires the locator (`~sem_trywait+0x30`,
`~pthread_condattr_setpshared+0x2d0`). The corresponding-source verifier
requires the glibc source whenever the record has `libcSymbols`.

The v0.1.14 integration derived its product identity (0.1.14) from the package
manifest and selected `packaging/linux/v0114-review-inputs.json` in both release
selection and `csd-ci-inputs.json`. Its one new packaging input was the libc
symbol table for Debian's libc6 2.41-12+deb13u6 (build ID `e907bd20…`), a
security update that the CSD builder image installs because its apt sources
are not pinned. The first v0.1.14 Release run failed the libc-symbols build
gate, which found the image's libc.so.6 was not the recipe's deb13u5.
`packaging/linux/libc-symbols.json` now pins deb13u6's `libc6-dbg` and glibc
source files, checked against Debian's signed security index, with snapshot
URLs as fallbacks. Two builds of the table gave identical bytes. The record
keeps v0.1.13's SDK lock, patches and symbolizer.
`package-stage.sh` now also stages libgsperf on its own at `runtime/libgsperf`
(`scripts/stage-libgsperf.sh`), for targets that emit signposts, and gates it
with `check-csd-package.py libgsperf`; that is why the bound `package-stage.sh`
digest changes. `gstrace env` prints the staged paths, on Linux only. The
v0.1.13 record is restored to the bytes released at the v0.1.13 tag, and a test
pins it by SHA-256 with v0.1.7 through v0.1.12's. See the
[v0.1.14 release notes](releases/v0.1.14.md) for feature scope and limitations.

The v0.1.15 integration derived its product identity (0.1.15) from the package
manifest and selected `packaging/linux/v0115-review-inputs.json` in both release
selection and `csd-ci-inputs.json`. It added no packaging input and changed no
file the record binds, so the record equals v0.1.14's apart from its texts; a
test pins v0.1.14's record by SHA-256 with the earlier ones. Its one inputs
change was policy: the CSD builder's apt reads snapshot.debian.org serial
`20261214T144816Z` (see "Debian snapshot serial" below), which still serves
the glibc of the unchanged libc table (2.41-12+deb13u6). Its release push's
aarch64 stress run compared against v0.1.14 (`e163158`) as its before arm.

The v0.1.16 integration derived its product identity (0.1.16) from the package
manifest and selected `packaging/linux/v0116-review-inputs.json` in both release
selection and `csd-ci-inputs.json`. It added no packaging input and changed no
file the record binds, so the record equals v0.1.15's apart from its texts; a
test pins v0.1.15's record by SHA-256 with the earlier ones. The arm64 libc
table and the pinned glibc runtimes that CI binds for the libc e2e
(`packaging/linux/libc-symbols-arm64.json`, `ci-libc-runtime.json`,
`ci-libc-runtime-arm64.json`) are CI inputs, not packaged, and no record
binds them. The snapshot serial was unchanged. Its release push's aarch64
stress run compared against v0.1.15 (`f13b9ba`) as its before arm.

v0.1.17 was a fix-only release on the v0.1.16 tag: the bundled updater
matches gnustep-packager v0.1.21. It derived its product identity (0.1.17)
from the package manifest and selected `packaging/linux/v0117-review-inputs.json`
in both release selection and `csd-ci-inputs.json`. It added no packaging
input and changed no file the record binds (no record binds the updater's
sources), so the record equals v0.1.16's apart from its texts; a test pins
v0.1.16's record by SHA-256 with the earlier ones. The snapshot serial was
unchanged. Its release push's aarch64 stress run compared against v0.1.16
(`bd9b255`) as its before arm. See the
[v0.1.17 release notes](releases/v0.1.17.md).

The v0.1.18 integration derives its product identity (0.1.18) from the package
manifest and selects `packaging/linux/v0118-review-inputs.json` in both release
selection and `csd-ci-inputs.json`. Its record differs from v0.1.17's in the
SDK lock (libs-base base-1_32_0, 15dd3752, with no patches, so the record
reviews 8 SDK patches and 9 in all) and in the backend dependency policy,
which names `libgnustep-base.so.1.32`. v0.1.17's record is unchanged and
pinned by SHA-256 with the earlier ones, and a test requires v0.1.18's to keep
every other v0.1.17 input. The libc table and the snapshot serial are
unchanged. v0.1.18 carries v0.1.17's bundled updater unchanged. The release
push's aarch64 stress run compares against v0.1.17 (`1d814be`) as its before
arm. See the
[v0.1.18 release notes](releases/v0.1.18.md) for feature scope and limitations.

The v0.1.19 integration derives its product identity (0.1.19) from the package
manifest and selects `packaging/linux/v0119-review-inputs.json`, which keeps
every v0.1.18 input and differs only in its texts. v0.1.18's record is
unchanged and pinned by SHA-256 (its bytes at the v0.1.18 tag, `5719873`)
with the earlier ones. The release push's aarch64 stress run compares against
v0.1.18 (`5719873`) as its before arm. The packager pin is
gnustep-packager v0.1.29, whose licence check requires every bundled library
to be named in a notice; `scripts/package-stage-notices.sh` adds the GPL-2.0
text after `package-stage.sh`, whose bound digest is unchanged. Push CI also
checks that the vendored updater equals the recorded packager release apart
from the documented Makefile changes, fails only when a newer packager release
changes `updater/objc`, and runs the update-chain checks. See the
[v0.1.19 release notes](releases/v0.1.19.md) for feature scope and limitations.

### Debian snapshot serial

From v0.1.15 the CSD builder no longer reads the live Debian archive.
`csd-review-host.sh prepare` writes apt sources for one snapshot.debian.org
serial into the SDK base image before the builder recipe's first
`apt-get install`. It covers debian, trixie-updates and debian-security,
and the serial is `debianSnapshot.serial` in `packaging/release-inputs.json`.
The review image refuses to build unless its sources are that serial's. So
a Debian update, glibc included, reaches the signed product only when the
serial is bumped. The image digest is still resolved and recorded as before.
The sources use plain http, because the base image has no CA bundle before
its first install; apt verifies the signed Release files either way.

`debianSnapshot.resolved` records what the serial serves for the libc symbol
table: libc6, and libc6-dbg's version, SHA-256 and size. Two checks enforce it:

- `.github/scripts/debian-snapshot.py check`, run before any build and in
  `Tests/csd-review-input-checks.py`. It requires that record to be for the
  pinned serial and to match `packaging/linux/libc-symbols.json`.
- `check-resolved`, run on the built image. It requires the image's apt
  sources to be the serial's, apt to serve the recipe's libc6-dbg bytes and
  the image's libc6 to be the recipe's.

The first serial, `20261214T144816Z`, still serves 2.41-12+deb13u6, the
table v0.1.14 shipped.

The pin covers the custom CSD producer (release.yml `linux-custom`, through
csd-review.yml and `csd-review-host.sh`), the path that builds the signed
product. The managed producer (release.yml `linux-managed`,
`scripts/ci-release-linux.sh`) still reads the live archive and is not the
signed product's path. Pin it the same way if it is ever used for a release.

#### Bumping the snapshot serial

Make the bump one reviewed commit, never a serial change alone:

1. Pick the new serial (`YYYYMMDDTHHMMSSZ`). Resolve it with apt against
   that serial's sources (`debian-snapshot.py sources` prints them) and note
   the libc6 and libc6-dbg versions, and libc6-dbg's SHA-256 and size.
2. If glibc changed, rebuild the libc table. Update
   `packaging/linux/libc-symbols.json` (build ID, `.deb`, glibc source files),
   build with `packaging/linux/build-libc-symbols.py`, and update the review
   record's `libcSymbols` entry. Two builds must give identical bytes.
3. Set `debianSnapshot.serial` and `debianSnapshot.resolved`.
   `debian-snapshot.py check` must pass.
4. Keep the build receipt (the table build log and the image's
   `logs/debian-snapshot.log` from the CSD review run). Say which serial and
   why in the commit message.

### aarch64 recording stress before publication

Run [aarch64-stress.yml](../.github/workflows/aarch64-stress.yml) on demand
with `workflow_dispatch` and before each release, under the release's approved
dispatch scope. Select the candidate release ref, set `runs` to `200`, and set
`before_ref` to that release's pre-fix commit. A push to `release/**` also
starts the workflow automatically. An automatic run on the exact candidate
can supply the before-release evidence; record which run was used.

For each release, update both the workflow's `before_ref` input default and
its push-event `BEFORE_REF` fallback to the selected pre-fix commit. Keep
release-version literals out of workflow comments. The workflow records 200
httpish captures per arm on the native ARM runner, preserving failed captures
and crash backtraces. Its after arm must have zero failed captures; the
before arm is the control. The workflow is separate from the Release job,
so check and record its result explicitly before publication.

In the release ledger, record the run ID, exact before/after commit SHAs and
failed/attempted counts as `before N/200` and `after N/200`, with links to the
summary and any crash evidence. The v0.1.14 evidence on `bc72055` was
`before 6/200` → `after 0/200`. Keep unsuccessful runs in the ledger when a
later candidate is measured; the recorded result belongs to its exact SHA.


The v0.1.8 welcome-window work adds the pinned `gnustep-trellis` checkout from
`packaging/release-inputs.json`. `package-build.sh` builds it separately with
ARC and `hot_reload=no`, and writes a receipt for both shared libraries.
`package-stage.sh` copies their dependency closure, the welcome resource and
the LGPL notice, then compares source and staged build IDs and resource bytes.
Provenance records both library identities and the receipt. The custom Linux
corresponding-source inventory now requires fifteen Git sources, including
Trellis; omitting it or substituting its revision fails verification.
The v0.1.8 application binding is `packaging/linux/v018-review-inputs.json`;
the published v0.1.7 review record and SDK lock remain unchanged.
Each new release requires its own `vNNN-review-inputs.json`, selected by
`release-selection.py` from `package.version`, and the same path in
`csd-ci-inputs.json`. These manifests record source inputs, not hosted build
results. The v0.1.8 manifest was copied from the earlier record in commit
`624123e`, with the applied `package-stage.sh` digest updated. For v0.1.9,
copy the v0.1.8 record and update only its descriptive `applicationReview`:
the lock, ordered SDK patches, application patch, staging source and backend
policy digests are unchanged. Validate all referenced bytes with
`check-csd-package.py review-inputs` before any builder acquisition. A hosted
producer run still supplies separate build/runtime qualification; it is not
needed to derive this source-input manifest. Source
verification uses each application's archived dependency pins, so the older
fourteen-source v0.1.7 archive remains verifiable.
Before any release, verify that every exact source archive is accessible
without credentials through the existing public-codeload verifier. Adding
this dependency does not waive that gate or authorize publication.

In a shell with GNUstep.sh sourced:

```sh
scripts/check-linux-release.sh
scripts/package-linux.sh --version 0.1.0-rc1
# After review and commit, from a clean tree with pinned inputs:
scripts/package-linux.sh --release --version 0.1.0-rc1
```

The first command requires tools-xctest, Xvfb, xdotool, ImageMagick,
Adwaita and Sombre, and rejects skipped checks. Checks that do not apply to
the current architecture print informational `n/a` lines, which the gate
ignores; counted skips fail it. Packaging additionally needs
PowerShell 7, squashfs-tools, desktop-file-utils and a gnustep-cli-new install
(`GNUSTEP_CLI_ROOT`, default `~/.local/share/gnustep-cli`). The bundled GNUstep
libraries come from that install, and a libgnustep-gui replaced there (for
example by another project's build) reproduces a crash at activation or quit,
so set `GNUSTEP_CLI_ROOT` to an install used only for these packages;
`package-linux.sh` refuses a bundled library without a build ID or from
another compiler than libgnustep-base's.

`packaging/package.manifest.json` describes the package. `package-build.sh`
and `package-stage.sh` build and stage the app, gstrace, the helper and polkit
policy, GNUstep, patched libs-back, Adwaita, configuration and notices.
`packaging/release-inputs.json` and `packaging/linux/libs-back/` pin the other
inputs; `pinned-checkout.sh` checks them out under `out/`.

`check-appimage-record.sh` launches a private Xvfb and verifies that the app
and its bundled gstrace record a fixture's ten known leaks and finish cleanly.
It also inspects the actual CLI-launched target's `/proc/PID/environ` for
caller config set, unset and empty values, explicit overrides, nested launches
and packager host-snapshot precedence, with no transport markers left behind.
Known v0.1.6 preparation limitation: the legacy packager AppRun does not save
the caller's original `GNUSTEP_CONFIG_FILE` before replacing it. The CLI wrapper
saves its caller's value, but cannot recover a value already lost by AppRun.
The config fix alone retained the old packager pin. This adoption selects
v0.1.10, whose host snapshot takes precedence over the CLI fallback, but it
still requires actual generated-AppRun qualification before release.
The local adoption branch supplies that gate in
`Tests/target-config-gui-checks.py`; its three cases use their own Xvfb and
inspect only the verified target's config and transport fields. The source
is prepared; runtime qualification is still required.
AppImage smoke and update checks require `bwrap`. The shared
`scripts/with-private-home.py` helper binds a scratch directory over the
passwd home and isolates its runtime directory. A private `HOME` or caller
`GNUSTEP_CONFIG_FILE` alone is insufficient: AppRun sets its own config.
With `GITHUB_ACTIONS=true` or `CI=true` and a passwd home other than
`/home/danboyd`, the helper logs that it uses the existing ephemeral runner
isolation and runs directly. The development home always requires `bwrap`,
even with CI markers set; namespace failure stops the check there. CI keeps
its existing seccomp/AppArmor settings. `Tests/private-home-checks.py` covers
both paths and the development-home veto.
This is a package smoke test, not the entire real-application acceptance gate.
Gate 2 measures the ELF closure with `Tests/gate2-closure.py ARTIFACT_DIR TREE`.
The script runs CI's own `payload_closure()` (`.github/scripts/csd-review-state.py`)
on the extracted AppImage and writes `gate2-closure.json` beside the artifact's
receipts. It passes only with CI's ELF set and notFound 0.
The closure counts only dynamic ELF files, so the libc symbol table in
`runtime/share/gsperformance/libc-symbols` (text) needs no entry and leaves CI's ELF
set unchanged. The `libc-symbols` gate covers it instead.
Results and provenance (source commit, pins, library build IDs and checks)
are written to `dist/packages/`. A dirty-tree dry run is never release evidence
for an exact committed candidate.

## CI

Ordinary CI builds/tests Linux and continues exercising experimental Windows.
The Linux compiler check separately builds agents with GCC and Clang and
profiles optimized C targets. The separate clean-Debian package check covers CPU profiling of GCC
Objective-C targets with the distro’s legacy runtime at -O0 and -O2.

`.github/workflows/release.yml` accepts `v*` tags, `release/**` branches or
manual dispatch with a candidate version. It builds the Linux AppImage in
Debian 13 using `scripts/ci-release-linux.sh`, then assembles the `release`
workflow artifact with checksums and Linux update feeds. No Windows job or
MSI is required for v0.1.0. A successful workflow still needs the independent
acceptance evidence in the release plan before approval.

For the v0.1.1 integration work, `assemble-candidate.yml` can collect successful
Linux and Windows producer runs at the same commit. It verifies provenance,
payload checksums, channel URLs and application source-archive identity before
creating a combined review artifact. See [the assembly contract](v0.1.1-plan.md#release-assembly-contract).
It does not replace native acceptance or publish anything.

The bootstrap, signed release manifest and both payload archives are locked by
SHA256 in `packaging/release-inputs.json`. `fetch-toolchain.py` verifies the
cache on every use; changed upstream assets fail closed. The bootstrap uses
its local `--manifest` mode and still verifies the signature and payloads.
CI refuses an existing toolchain installation. Provenance includes the input
lock, embedded component inventory and compiler version. Debian package
versions are recorded; this is not a bit-for-bit reproducibility claim.

## Vendored updater guard policy

`Tests/vendored-updater-release-checks.py` separates source integrity from
awareness of newer packager releases. Required CI always rejects a mismatched
recorded tag/revision, file inventory or normalized source copy. It also checks
the newer-release review/deferred list for freshness.

Only an ordinary `push` with an unambiguous `refs/heads/work/*` ref and no PR
base may warn about unreviewed newer updater releases. Main, `feature/*`,
`release/*`, tags, PRs (including PRs into those integration refs), local/manual
runs and unknown or contradictory contexts remain strict. A warning never
counts as review or deferral. A local release qualification can explicitly use
`--require-fresh`; there is no option to downgrade a strict context.

CI writes `Tests/out/vendored-updater-release.json` and retains it in the
`packager-upstream-checks` artifact, including failed checks. It records the
context, effective policy, pinned tag/revision, newest release/revision, separate
integrity and freshness results, and the unreviewed-change diagnostic. Integrity
can fail even when freshness is only a warning. The default optional offline
check still reports unavailable when upstream cannot be fetched; required CI
uses `PD_REQUIRE_PACKAGER=1`, so an unavailable source is fatal on every ref.

## Updates

The app uses the vendored gnustep-packager updater (GPUpdaterCore,
GPUpdaterUI and gp-update-helper). Packaged builds check after launch and
at most daily; source builds without packaged configuration leave it off.
The manual action is **Performance Dashboard ▸ Check for Updates…**.

Linux feeds are at
`https://danjboyd.github.io/gnustep-performance-dashboard/updates/linux/{stable,prerelease}.json`.
Suffix versions use the prerelease channel through `prerelease-manifest.py`.
The release artifact holds feeds under `site/updates/linux/`.

Since v0.1.5, the package embeds an Ed25519 public key and its in-app updater
requires a matching signature over downloaded payload bytes. Release assembly
verifies the signatures before producing the final feed. See the
[key procedure](update-signing-keys.md) and
[v0.1.5 release ledger](v0.1.5-validation.md#published-v015--2026-11-06)
for provisioning guidance and the released artifact identities.

The v0.1.4 client has no public key, so its first update to v0.1.5 follows
the legacy path and cannot enforce the new signature. Independent
AppImageUpdate/zsync updates also bypass the in-app signature verification.
Signatures cover payload bytes, not feed metadata or the advertised version:
v0.1.5 can accept an older signed payload advertised as a newer release.
Rollback protection is planned for v0.1.6; it is not present in v0.1.5.

Publish approved assets first, then the approved feed. Test an RC1-to-RC2
update against a local feed, restart and record with RC2 before candidate
publication. The v0.1.0 validation ledger records local replacement/relaunch and
failed-download acceptance; the v0.1.5 ledger records the exact hosted
AppImage's old-client update/relaunch and recovery checks. Keep the legacy,
zsync and metadata/rollback limits distinct from payload authentication.

### Publication steps

`.github/scripts/publish-execute.py --plan PLAN.json --step N` runs one step
of the approved plan: 0 preflight (read-only), 1 tag, 2 release, 3 hosted
assets gate, 4 feed push, 5 Pages run and live feed gate (read-only). Every
per-release value (version, SHAs, hashes, worktrees, the approval) is in
PLAN.json; the script holds none. Its execution ledger lets each step run
once and in order, and each receipt is created once, never overwritten.
Receipts keep `gh auth status` only as the configured account count, key
frozen hashes by their path within the source tree or the preparation
directory, and write every path relative to its root. GitHub API output
is trimmed before it is written: the step 2 release keeps its id, name,
tag, URL, flags, publication time, body hash and each asset's id, name,
size, digest and URL, and the step 5 workflow-runs fallback keeps each
run's id, name, head SHA, URL, status and conclusion. A receipt that would
carry a login or email key is refused, and the step fails (the v0.1.16
receipts still held the release author and asset uploader and, in the
fallback, the run actor and commit email). Step 5 writes the
Pages receipt and runs the live feed gate independently, so one cannot stop
the other (the v0.1.15 step 5 stopped on the receipt before the gate ran).
`--dry-run` runs step 5 read-only into a new evidence directory, to rehearse
against a live feed. `Tests/publish-execute-checks.py` covers the receipts
without a network.

The [v0.1.14 release ledger](v0.1.14-validation.md#published-v0114-2026-12-12-utc-2026-12-11-ct)
records the most recent publication: source and tag, hosted CI, Release,
signing and Pages runs, the seven asset identities, the live stable-feed
check and gate 2. The
[v0.1.13 ledger](v0.1.13-validation.md#published-v0113-2026-12-04) records
the one before.

## Packaging boundaries

The injected library is `libgsperf-agent.so` (not the signpost API
`libgsperf.so`). It must not link GNUstep, libobjc or a C++ runtime. It is
copied to a stable per-user path before injection. The target's environment
is scrubbed of packaged GNUstep/library overrides so it uses its own runtime.
Host libunwind is dynamically loaded for optimized stacks; missing support
is a recording warning. Source-line lookup prefers a bundled
`runtime/bin/llvm-addr2line` (see below), then the host's tools.

The bundled `llvm-symbolizer` is a static build of LLVM's release tarball:
`scripts/build-llvm-symbolizer.py` follows `packaging/linux/llvm-symbolizer.json`.
It checks the tarball's size, SHA-256 and signature (`gpgv`, against the pinned
`packaging/linux/llvm-release-signer.asc`) and the static zlib/zstd package
minimum versions before it compiles anything (a newer Debian security update
is accepted; the receipt records the exact versions linked). It then refuses a result with an RPATH,
a DT_NEEDED outside glibc's own libraries, a glibc symbol version above the
recipe's ceiling, or the wrong `--version`. Its build receipt records every
input and the output's SHA-256. Staged, it is `runtime/bin/llvm-symbolizer` with
the symlink `runtime/bin/llvm-addr2line -> llvm-symbolizer`; the recipe and
receipt are `metadata/llvm-symbolizer-recipe.json` and
`metadata/llvm-symbolizer-build-receipt.json`; the recipe's notices are copied
verbatim to `metadata/licenses/llvm-symbolizer/`.
`python3 scripts/check-csd-package.py symbolizer STAGE` is the static gate (it
never runs the tool). `PD_PACKAGED_ADDR2LINE=STAGE/runtime/bin/llvm-addr2line
python3 Tests/source-line-checks.py` runs the header-inline lookup against it.

The privileged helper cannot live only inside an ephemeral AppImage mount.
Install Profiling Helper installs the root-owned helper and polkit policy
through pkexec. Helper installation, permission denials, attach and removal
must be verified on a disposable machine before release. Do not weaken the
helper policy to make an acceptance test pass.

## Corresponding sources

`collect-release-sources.py` collects the application commit, pinned GNUstep
components, theme, packaging tools, AppImage runtime and the exact source
versions of staged Debian libraries. The archive includes a source inventory,
checksums and build instructions. Publish it alongside every binary release.

The bundled llvm-symbolizer's source is the one exception to copying: its
`sources.json` record is `referenceOnly`, naming the upstream release tarball
by URL, SHA-256 and signer. Its notices, recipe and build receipt are in the
archive. The collector and verifier accept `referenceOnly` only for a licence on
the allowlist in `scripts/check-csd-package.py` (`Apache-2.0 WITH LLVM-exception`).
Never add a copyleft licence there: GPL or LGPL source must be in the archive.
They also require the record's SHA-256 to be the one the build receipt
verified. zlib and zstd, linked statically into it, get Debian sources like the
bundled shared libraries, at the versions its receipt records.

Custom-SDK candidates must use the reviewed lock and the actual SDK provenance;
the generic collector refuses staged custom metadata or `PD_CSD_TOOLCHAIN_LOCK`.
From a clean, committed application checkout and clean builder checkout at the
reviewed revision, use fresh work and output paths:

```sh
python3 scripts/collect-release-sources.py 0.1.7 \
  --custom-lock packaging/linux/v017-custom-toolchain.lock.proposed.json \
  --sdk-provenance "$PD_SDK/gnustep-toolchain-provenance.json" \
  --builder-source "$PD_BUILDER_SOURCE" \
  --work "$PD_NEW_SOURCE_WORK" --output "$PD_NEW_SOURCE_ARCHIVE"
```

For an older release, take `v017-custom-toolchain.lock.proposed.json` and
`v017-backend-needed.json` from that release's tag, not from HEAD: v0.1.18
changed both in place (libs-base 1.32.0), and the records of v0.1.7 through
v0.1.17 bind their earlier bytes.

This performs source acquisition in the disposable Debian builder, including
Debian sources; it is not an offline check. The custom bundle includes ordered
SDK patches, the application patch/applied-source tie, SDK provenance, and the
reviewed builder source. Follow `custom-sdk/APPLYING-PATCHES.txt`; the CSD
application patch is already applied. SDK provenance currently does not record
a builder revision: the bundled recipe is checked against the reviewed lock's
builder identity. Inspect the resulting archive and compare its inventory and
hashes to the candidate before publication.

Additional package acceptance commands:

```sh
# In a disposable Debian 13 container: see mounts in the script header.
bash scripts/check-debian-package.sh
# On a host with QEMU, busybox, cpio, gcc and a readable Linux kernel:
bash scripts/check-helper-vm.sh /path/to/candidate.AppImage /path/to/vmlinuz
# As an ordinary user, with loopback networking available:
python3 scripts/check-update-failures.py /path/to/candidate.AppImage
```

### Hosted verification and version-literal gate

Use the tracked `.github/scripts/verify-hosted.py` for future publication
plans. It derives release filenames from the explicit reviewed stable version
and selected architectures. The inventory JSON must contain `files` (name to
SHA256) and `sizes` (name to byte length) for exactly those names: seven for
one architecture, or eleven for both (one shared sources archive,
`SHA256SUMS`, `assembly.json`, and four files per architecture), plus each
architecture's `.icon.png` for releases from v0.1.19 on. When the inventory
has an icon, the feed's `package.icon` must name it, with its SHA-256, its
PNG size and a URL beside the AppImage's; without one, the feed must have no
`package.icon`. Supply the
reviewed notes hash and public-anchor JSON; no private key is read. These commands only read hosted data and write fresh local
evidence, and confer no publication authority:

```sh
python3 .github/scripts/verify-hosted.py assets --version "$pd_version" \
  --record "$pd_record" --notes "$pd_notes" --notes-sha256 "$pd_notes_sha256" \
  --anchor "$pd_public_anchor" --evidence "$pd_evidence"
python3 .github/scripts/verify-hosted.py feed --version "$pd_version" \
  --record "$pd_record" --notes "$pd_notes" --notes-sha256 "$pd_notes_sha256" \
  --anchor "$pd_public_anchor" --evidence "$pd_evidence"
```

For a combined inventory, repeat `--arch` in both phases:

```sh
python3 .github/scripts/verify-hosted.py assets --version "$pd_version" \
  --arch x86_64 --arch aarch64 \
  --record "$pd_record" --notes "$pd_notes" --notes-sha256 "$pd_notes_sha256" \
  --anchor "$pd_public_anchor" --evidence "$pd_evidence"
python3 .github/scripts/verify-hosted.py feed --version "$pd_version" \
  --arch x86_64 --arch aarch64 \
  --feed-url "x86_64=$pd_x86_feed_url" --feed-url "aarch64=$pd_arm_feed_url" \
  --record "$pd_record" --notes "$pd_notes" --notes-sha256 "$pd_notes_sha256" \
  --anchor "$pd_public_anchor" --evidence "$pd_evidence"
```

Each staged feed must bind its architecture, platform, exact AppImage/zsync
names and reviewed payload hashes/sizes. Historical single-x86 feeds may omit
`architecture` only when `linux-x64` and both exact names bind it; evidence
records a legacy notice. Combined inventories and aarch64 require explicit
architecture.

Each selected architecture needs its own explicit, distinct live-feed URL
when checking both. Single-architecture x86_64 commands retain the historical
stable URL default; aarch64 requires an explicit URL. Bare `--feed-url URL`
remains accepted for one architecture. The combined inventory is preparation
for future publication; it does not add ARM release production or signing
support. The existing signing helper still rejects AppImage feeds whose
platform is not `linux-x64`, so ARM publication needs that separate work first.

The assets phase requires stable Latest, exact body bytes, the exact selected
names, sizes and hashes, one checksum entry for every asset except
`SHA256SUMS` itself, every selected feed version, and payload/version
signatures. The feed phase requires the matching assets PASS, rechecks
retained files and signatures, then compares live bytes and signatures for
every selected architecture. A failure produces no PASS for that phase; it
does not retry,
replace artifacts or change a remote. Use a fresh evidence directory for a
new assets verification. Keep historical publication evidence unchanged.

CI runs `.github/scripts/check-version-literals.py` against scripts and
workflows. It rejects frozen tag, compact-version and asset-name spellings.
Only explicit immutable documentation-baseline references are allowlisted in
`docs/ci-version-literals.allowlist.json`; each entry has an exact source file,
literal, expected occurrence count and reason. This is not an exemption for
selecting release inputs. Lock and backend policy paths come from committed
configuration; changing the application version does not silently change an
approved SDK baseline.
