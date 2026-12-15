#!/usr/bin/env bash
# Runs only in the ephemeral Debian13 review image, never on a developer host.
set -euo pipefail
[[ "${GITHUB_ACTIONS:-}" == true ]] || { echo 'explicit hosted CI environment required' >&2; exit 1; }
pd_repo="$(git rev-parse --show-toplevel)"
pd_work="$pd_repo/out/csd-ci"
pd_builder="$pd_work/builder"
pd_sdk="$pd_work/sdk"
pd_lock="$pd_repo/$(python3 -c 'import json; print(json.load(open("packaging/linux/csd-ci-inputs.json"))["lock"])')"
pd_state="$pd_work/container-inputs.json"
pd_policy="$pd_repo/.github/scripts/csd-review-state.py"
python3 "$pd_repo/.github/scripts/release-selection.py" --custom-mode "${CSD_MODE:-review}" --version "${CSD_VERSION:-}" >/dev/null
pd_final="$pd_repo/.github/scripts/csd-review-final.py"
[[ "$(git -C "$pd_builder" rev-parse HEAD)" == 4d5504bbedf076f824c952f4ab198d09547c8c3c ]]
mkdir -p "$pd_work/logs"
# Keep redirected phase failures visible in the Actions console as well as artifacts.
pd_run_logged()
{
  local pd_log="$1" pd_status
  shift
  if "$@" >"$pd_log" 2>&1; then
    return 0
  else
    pd_status=$?
    printf 'CSD phase failed (exit %s); log: %s\n' "$pd_status" "$pd_log" >&2
    tail -n 80 "$pd_log" >&2 || true
    return "$pd_status"
  fi
}

case "${1:-}" in
  sdk)
    if [[ "${SDK_CACHE_HIT:-false}" != true ]]; then
      [[ ! -e "$pd_sdk" ]] || { echo 'non-cache SDK prefix already exists; refusing replacement' >&2; exit 1; }
      MAKEFLAGS="messages=yes" python3 "$pd_builder/scripts/internal/build_infra.py" --json build-custom-toolchain \
        --lock "$pd_lock" --prefix "$pd_sdk" --jobs 2 >"$pd_work/logs/sdk-build.log" 2>&1
      python3 "$pd_policy" build-sources --root "$pd_repo" --prefix "$pd_sdk" --output "$pd_sdk/pd-csd-build-sources.json"
      cp "$pd_work/.sdk-build/sources/libs-back/config.h" "$pd_sdk/pd-backend-config.h"
      cp "$pd_work/.sdk-build/logs/libs-back.log" "$pd_sdk/pd-backend-build.log"
    fi
    # Repeat on fresh AND restored SDKs before any receipt/cache save.
    python3 "$pd_policy" closure --root "$pd_repo" \
      --backend "$pd_sdk/Local/Library/Bundles/libgnustep-back-032.bundle/libgnustep-back-032" \
      --log "$pd_sdk/pd-backend-build.log" --output "$pd_work/logs/backend-closure.json"
    if [[ "${SDK_CACHE_HIT:-false}" != true ]]; then
      python3 "$pd_policy" sdk-verify --root "$pd_repo" --prefix "$pd_sdk" --state "$pd_state" --write-receipt
    fi
    python3 "$pd_policy" sdk-verify --root "$pd_repo" --prefix "$pd_sdk" --state "$pd_state"
    ;;
  review)
    python3 "$pd_policy" sdk-verify --root "$pd_repo" --prefix "$pd_sdk" --state "$pd_state"
    # The static llvm-symbolizer for runtime/bin, built with the image's own
    # clang before any SDK environment is set.  The workflow caches
    # out/csd-ci/symbolizer by the recipe's digest alone; a restored copy is
    # re-bound to this recipe and its receipt here, and the staged copy is
    # gated again in package-stage.sh and in the final AppImage below.
    pd_symbolizer="$pd_work/symbolizer"
    pd_symbolizer_recipe="$pd_repo/packaging/linux/llvm-symbolizer.json"
    if [[ ! -f "$pd_symbolizer/build-receipt.json" ]]; then
      rm -rf "$pd_symbolizer"
      pd_run_logged "$pd_work/logs/llvm-symbolizer-build.log" python3 "$pd_repo/scripts/build-llvm-symbolizer.py" \
        --recipe "$pd_symbolizer_recipe" --work "$pd_work/symbolizer-build" --output "$pd_symbolizer" \
        --receipt "$pd_symbolizer/build-receipt.json" --jobs 2
      rm -rf "$pd_work/symbolizer-build"
    fi
    python3 - "$pd_symbolizer_recipe" "$pd_symbolizer" "$pd_repo" <<'PDEOF'
import hashlib, json, sys
from pathlib import Path
recipe, out, repo = Path(sys.argv[1]), Path(sys.argv[2]), Path(sys.argv[3])
receipt = json.loads((out / 'build-receipt.json').read_text())
digest = lambda p: hashlib.sha256(p.read_bytes()).hexdigest()
if receipt.get('recipeSHA256') != digest(recipe):
    sys.exit('llvm-symbolizer: cached build is for another recipe')
if receipt['output']['sha256'] != digest(out / 'llvm-symbolizer'):
    sys.exit('llvm-symbolizer: cached binary differs from its build receipt')
# The reviewed build: the binary must be the one the review record names.
inputs = json.loads((repo / 'packaging/linux/csd-ci-inputs.json').read_text())
reviewed = json.loads((repo / inputs['reviewInputs']).read_text()).get('symbolizer')
if reviewed is not None:
    expected = reviewed['buildReceipt']
    built = (receipt['output']['sha256'], (out / 'llvm-symbolizer').stat().st_size)
    if built != (expected['outputSHA256'], expected['outputSize']):
        sys.exit('llvm-symbolizer: built %s (%d bytes), reviewed %s (%d bytes)'
                 % (*built, expected['outputSHA256'], expected['outputSize']))
PDEOF
    export PD_LLVM_SYMBOLIZER_DIR="$pd_symbolizer"
    # The table of glibc's unexported functions for this image's libc.so.6
    # (runtime/share/gsperformance/libc-symbols), built from the libc6-dbg its recipe
    # pins: apt-get download in this image, else the recipe's snapshot URL.
    # The build checks the .deb and both build-ids against the recipe; the
    # table must then be the one the review record names.
    pd_libc_symbols="$pd_work/libc-symbols"
    pd_libc_symbols_recipe="$pd_repo/packaging/linux/libc-symbols.json"
    rm -rf "$pd_libc_symbols" "$pd_work/libc-symbols-build"
    pd_run_logged "$pd_work/logs/libc-symbols-build.log" python3 "$pd_repo/packaging/linux/build-libc-symbols.py" \
      --recipe "$pd_libc_symbols_recipe" --work "$pd_work/libc-symbols-build" --output "$pd_libc_symbols" \
      --receipt "$pd_libc_symbols/build-receipt.json" --libc /lib/x86_64-linux-gnu/libc.so.6
    rm -rf "$pd_work/libc-symbols-build"
    python3 - "$pd_libc_symbols" "$pd_repo" <<'PDEOF'
import hashlib, json, sys
from pathlib import Path
out, repo = Path(sys.argv[1]), Path(sys.argv[2])
inputs = json.loads((repo / 'packaging/linux/csd-ci-inputs.json').read_text())
reviewed = json.loads((repo / inputs['reviewInputs']).read_text()).get('libcSymbols')
if reviewed is None:
    sys.exit('libc-symbols: the review record has no libcSymbols entry')
table = out / (reviewed['buildId'] + '.tsv')
built = (hashlib.sha256(table.read_bytes()).hexdigest(), table.stat().st_size)
expected = (reviewed['table']['sha256'], reviewed['table']['size'])
if built != expected:
    sys.exit('libc-symbols: built %s (%d bytes), reviewed %s (%d bytes)' % (*built, *expected))
PDEOF
    export PD_LIBC_SYMBOLS_DIR="$pd_libc_symbols"
    pd_theme="$pd_work/theme"
    bash "$pd_repo/scripts/pinned-checkout.sh" adwaita "$pd_theme" >"$pd_work/logs/theme-checkout.log" 2>&1
    # A new phase shell; builder strips host compile/search overrides too.
    unset GNUSTEP_CONFIG_FILE GNUSTEP_MAKEFILES GNUSTEP_PATHLIST LD_LIBRARY_PATH \
      CPPFLAGS CFLAGS CXXFLAGS OBJCFLAGS OBJCXXFLAGS LDFLAGS PKG_CONFIG_PATH
    set +u
    . "$pd_sdk/System/Library/Makefiles/GNUstep.sh"
    set -u
    export GNUSTEP_CLI_ROOT="$pd_sdk"
    export PATH="$pd_sdk/System/Tools:$pd_sdk/Local/Tools:$pd_sdk/bin:$PATH"
    pd_tests="$pd_work/tools-xctest"
    git init -q "$pd_tests"
    git -C "$pd_tests" remote add origin https://github.com/danjboyd/tools-xctest.git
    git -C "$pd_tests" fetch -q --depth 1 origin 8ff9317d54e6bee57dc266cd9ba288c426790b40
    git -C "$pd_tests" checkout -q --detach 8ff9317d54e6bee57dc266cd9ba288c426790b40
    [[ "$(git -C "$pd_tests" rev-parse HEAD)" == 8ff9317d54e6bee57dc266cd9ba288c426790b40 ]]
    # Build runner serially; use a separate makefiles copy instead of mutating the SDK/cache.
    make -C "$pd_tests" -j1 >"$pd_work/logs/xctest-build.log" 2>&1
    cp -a "$GNUSTEP_MAKEFILES" "$pd_work/test-makefiles"
    export GNUSTEP_MAKEFILES="$pd_work/test-makefiles"
    export XCTEST_INCLUDE_DIR="$pd_tests" XCTEST_LIBRARY_DIR="$pd_tests/XCTest/obj"
    export MAKEFLAGS="-j2 messages=yes GNUSTEP_MAKEFILES=$GNUSTEP_MAKEFILES XCTEST_INCLUDE_DIR=$XCTEST_INCLUDE_DIR XCTEST_LIBRARY_DIR=$XCTEST_LIBRARY_DIR"
    mkdir -p "$GNUSTEP_MAKEFILES/Auxiliary"
    cp "$pd_tests/xctest.make" "$GNUSTEP_MAKEFILES/Auxiliary/"
    export PATH="$pd_tests/obj:$PATH"
    export CPATH="$pd_tests"
    export LIBRARY_PATH="$pd_tests/XCTest/obj"
    export LD_LIBRARY_PATH="$pd_tests/XCTest/obj:$pd_sdk/lib:$pd_sdk/Local/Library/Libraries"
    pd_map="-fmacro-prefix-map=$pd_sdk=/gnustep-cli"
    make -C "$pd_theme" -j2 AUXILIARY_OBJCFLAGS="$pd_map" AUXILIARY_CFLAGS="$pd_map" >"$pd_work/logs/theme-build.log" 2>&1
    python3 "$pd_policy" theme-receipt --root "$pd_repo" --prefix "$pd_sdk" --theme "$pd_theme" \
      --log "$pd_work/logs/theme-build.log" --output "$pd_work/theme-receipt.json"
    # The source builder keeps per-component logs outside the immutable prefix.
    # Cache hits must also retain the original linker log for this hard gate.
    python3 "$pd_policy" closure --root "$pd_repo" \
      --backend "$pd_sdk/Local/Library/Bundles/libgnustep-back-032.bundle/libgnustep-back-032" \
      --log "$pd_sdk/pd-backend-build.log" --output "$pd_work/logs/backend-closure.json"
    pd_archive="$pd_work/powershell.tar.gz"
    curl -fsSL -o "$pd_archive" "$(bash scripts/pinned-checkout.sh --field powershell url)"
    echo "$(bash scripts/pinned-checkout.sh --field powershell sha256)  $pd_archive" | sha256sum -c -
    mkdir -p "$pd_work/powershell"
    tar -xzf "$pd_archive" -C "$pd_work/powershell"
    chmod +x "$pd_work/powershell/pwsh"
    export PATH="$pd_work/powershell:$PATH"
    bash scripts/pinned-checkout.sh gnustep-packager "$pd_work/packager" >"$pd_work/logs/packager-checkout.log" 2>&1
    export GNUSTEP_PACKAGER="$pd_work/packager"
    export PD_CSD_BACKEND_LINK_LOG="$pd_sdk/pd-backend-build.log"
    export PD_CSD_TOOLCHAIN_LOCK="$pd_lock"
    export LIBS_BACK_BUNDLE="$pd_sdk/Local/Library/Bundles/libgnustep-back-032.bundle"
    export ADWAITA_THEME="$pd_theme/Adwaita.theme"
    export PD_CSD_BACKEND_SHA256="$(sha256sum "$LIBS_BACK_BUNDLE/libgnustep-back-032" | cut -d' ' -f1)"
    export PD_CSD_ADWAITA_SHA256="$(sha256sum "$ADWAITA_THEME/Adwaita" | cut -d' ' -f1)"
    export PD_CSD_ADWAITA_BUILD_RECEIPT="$pd_work/theme-receipt.json"
    export APPIMAGE_EXTRACT_AND_RUN=1
    pd_run_logged "$pd_work/logs/package.log" bash scripts/package-linux.sh --version "$CSD_VERSION"
    pd_run_logged "$pd_work/logs/application-build.log" make -j2
    pd_run_logged "$pd_work/logs/unit.log" make -C Tests/Unit check -j2 GNUSTEP_MAKEFILES="$GNUSTEP_MAKEFILES" XCTEST_INCLUDE_DIR="$XCTEST_INCLUDE_DIR" XCTEST_LIBRARY_DIR="$XCTEST_LIBRARY_DIR"
    pd_run_logged "$pd_work/logs/headless.log" env SKIP_GUI=1 bash Tests/run.sh
    python3 "$pd_final" extract --root "$pd_repo" --version "$CSD_VERSION" --packages dist/packages \
      --extracted "$pd_work/final-appimage" --output "$pd_work/logs/payload-closure.json"
    # What ships: the symbolizer's static gate, then source lines through the
    # packaged tool, by GSP_ADDR2LINE and by the packaged gstrace's own lookup.
    pd_final_usr="$pd_work/final-appimage/squashfs-root/usr"
    python3 scripts/check-csd-package.py symbolizer "$pd_final_usr" >"$pd_work/logs/symbolizer-gate.json"
    pd_run_logged "$pd_work/logs/packaged-source-lines.log" \
      env PD_PACKAGED_ADDR2LINE="$pd_final_usr/runtime/bin/llvm-addr2line" \
      PD_PACKAGED_GSTRACE="$pd_final_usr/runtime/bin/gstrace" python3 Tests/source-line-checks.py
    # The shipped libc symbol table: its static gate bound to this image
    # (libc6 version and libc.so.6 build-id), then httpish read by the
    # packaged gstrace through its own lookup, GSP_LIBC_SYMBOLS unset.
    python3 scripts/check-csd-package.py libc-symbols "$pd_final_usr" --container-inputs "$pd_state" \
      --libc /lib/x86_64-linux-gnu/libc.so.6 >"$pd_work/logs/libc-symbols-gate.json"
    pd_run_logged "$pd_work/logs/libc-symbols-e2e.log" env -u GSP_LIBC_SYMBOLS \
      python3 Tests/libc-symbols-e2e.py --require --gstrace "$pd_final_usr/runtime/bin/gstrace" \
      --httpish Tests/out/httpish
    # libgsperf for targets: the libgsperf-only directory and the app's
    # Resources link as shipped (the packager must carry the links), then
    # linked and GSP_SIGNPOST_DYNAMIC targets recorded by the packaged gstrace.
    python3 scripts/check-csd-package.py libgsperf "$pd_final_usr" >"$pd_work/logs/libgsperf-gate.json"
    pd_run_logged "$pd_work/logs/libgsperf-link.log" \
      python3 Tests/libgsperf-link-checks.py --require --usr "$pd_final_usr" \
      --gstrace "$pd_final_usr/runtime/bin/gstrace"
    python3 "$pd_final" prepare --root "$pd_repo" --version "$CSD_VERSION" \
      --packages dist/packages --directory dist/ci/csd-review
    python3 scripts/collect-csd-sources.py --version "$CSD_VERSION" --output dist/ci/csd-review \
      --receipt-output "$pd_work/logs/sources-verification.json" >"$pd_work/logs/source-collection.log" 2>&1
    cp "$pd_state" "$pd_work/theme-receipt.json" "$pd_work/logs/backend-closure.json" \
      "$pd_work/logs/payload-closure.json" "$pd_work/logs/sources-verification.json" \
      "$pd_sdk/pd-csd-cache-receipt.json" dist/ci/csd-review/
    python3 "$pd_final" assemble --root "$pd_repo" --version "$CSD_VERSION" --directory dist/ci/csd-review
    python3 "$pd_final" verify --root "$pd_repo" --version "$CSD_VERSION" --directory dist/ci/csd-review \
      >"$pd_work/logs/review-receipt.sha256"
    ;;
  packaged-inline)
    # Run by csd-review-host.sh in a second container of the same image,
    # after review, with every host addr2line candidate masked by a
    # non-executable file.  The packaged gstrace's own lookup can then answer
    # only with the packaged llvm-addr2line, and the check asserts that.
    pd_run_logged "$pd_work/logs/packaged-inline.log" env -u GSP_ADDR2LINE \
      python3 Tests/packaged-inline-checks.py --require-host-hidden "$pd_work/final-appimage/squashfs-root/usr"
    cat "$pd_work/logs/packaged-inline.log"
    ;;
  *) echo 'usage: csd-review-container.sh sdk|review|packaged-inline' >&2; exit 2 ;;
esac
