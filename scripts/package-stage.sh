#!/usr/bin/env bash
# Stage the Performance Dashboard payload for gnustep-packager.
# Adapted from LinDirStat's scripts/package-stage.sh.
#
# Layout under <stage-root>:
#   app/PerformanceDashboard.app  the built app bundle (with the recording
#                                 agent, gstrace-helper and its polkit policy
#                                 in Resources)
#   runtime/lib                   bundled shared libraries (libGSPerformance,
#                                 GNUstep, libobjc2, libdispatch and their
#                                 non-host dependencies)
#   runtime/System/Library        GNUstep resources, the back bundle, and the
#                                 Adwaita theme (Themes/Adwaita.theme)
#   runtime/bin                   GNUstep tools (defaults, gpbs, gdnc,
#                                 make_services), gstrace and, when given,
#                                 the static llvm-symbolizer with its
#                                 llvm-addr2line symlink
#   runtime/etc/GNUstep           a relocatable GNUstep.conf
#   metadata/                     icon and license notices
#
# Inputs (override with environment variables):
#   GNUSTEP_CLI_ROOT   gnustep-cli-new install (~/.local/share/gnustep-cli)
#   ADWAITA_THEME      a built Adwaita.theme (default: built by
#                      scripts/build-adwaita.sh from its pin in
#                      packaging/release-inputs.json)
#   LIBS_BACK_BUNDLE   a built libgnustep-back-032.bundle (default: built by
#                      scripts/build-libs-back.sh from the pinned revision
#                      and patches in packaging/linux/libs-back)
#   PD_LLVM_SYMBOLIZER_DIR
#                      output of scripts/build-llvm-symbolizer.py: the static
#                      llvm-symbolizer and its build-receipt.json (required
#                      in the custom CSD path, optional otherwise)
set -euo pipefail

if [[ $# -ne 1 ]]; then
  printf 'usage: %s <stage-root>\n' "$0" >&2
  exit 2
fi

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
stage_root="$1"
app_source="$repo_root/Dashboard/PerformanceDashboard.app"
gnustep_root="${GNUSTEP_CLI_ROOT:-$HOME/.local/share/gnustep-cli}"
gnustep_library="$gnustep_root/Local/Library"
gnustep_tools="$gnustep_root/Local/Tools"
export TRELLIS_ROOT="${TRELLIS_ROOT:-$repo_root/out/gnustep-trellis}"

require() {
  if [[ ! -e "$1" ]]; then
    printf 'package-stage: missing %s (%s)\n' "$1" "$2" >&2
    exit 1
  fi
}

# An opt-in custom CSD candidate must bind exact inputs before any fallback
# build or stage mutation. Other releases retain their existing path.
if [[ -f "$gnustep_root/gnustep-toolchain-provenance.json" && -z "${PD_CSD_TOOLCHAIN_LOCK:-}" ]]; then
  printf 'package-stage: custom SDK requires explicit PD_CSD_TOOLCHAIN_LOCK mode\n' >&2
  exit 1
fi
if [[ -n "${PD_CSD_TOOLCHAIN_LOCK:-}" ]]; then
  : "${LIBS_BACK_BUNDLE:?custom CSD requires the SDK backend bundle}"
  : "${ADWAITA_THEME:?custom CSD requires a same-SDK rebuilt theme}"
  : "${PD_CSD_BACKEND_SHA256:?custom CSD requires the backend SHA-256}"
  : "${PD_CSD_ADWAITA_SHA256:?custom CSD requires the theme SHA-256}"
  : "${PD_CSD_ADWAITA_BUILD_RECEIPT:?custom CSD requires a theme build receipt}"
  python3 "$repo_root/scripts/check-csd-package.py" inputs \
    --review-inputs "$repo_root/$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["reviewInputs"])' "$repo_root/packaging/linux/csd-ci-inputs.json")" \
    --lock "$PD_CSD_TOOLCHAIN_LOCK" --sdk "$gnustep_root" \
    --backend "$LIBS_BACK_BUNDLE" --backend-sha256 "$PD_CSD_BACKEND_SHA256" \
    --theme "$ADWAITA_THEME" --theme-sha256 "$PD_CSD_ADWAITA_SHA256" \
    --theme-receipt "$PD_CSD_ADWAITA_BUILD_RECEIPT"
fi

# The pinned toolchain's activation supplies its runtime library path as
# well as the GNUstep build environment used by the theme and back builds.
require "$gnustep_root/System/Library/Makefiles/GNUstep.sh" "set GNUSTEP_CLI_ROOT"
set +u
# shellcheck disable=SC1091
. "$gnustep_root/System/Library/Makefiles/GNUstep.sh"
set -u

if [[ ! -x "$app_source/PerformanceDashboard" ]]; then
  "$repo_root/scripts/package-build.sh"
fi
python3 "$repo_root/scripts/app-version.py" check --bundle "$app_source"
"$repo_root/scripts/pinned-checkout.sh" --verify gnustep-trellis "$TRELLIS_ROOT"
require "$TRELLIS_ROOT/obj/pd-build-receipt.json" "scripts/package-build.sh Trellis build receipt"
python3 "$repo_root/scripts/trellis-package.py" source "$TRELLIS_ROOT"
require "$app_source/Resources/WelcomeWindow.trellis" "welcome layout resource"
for built in "$app_source/Resources/gsp-launch" "$app_source/Resources/libgsperf-agent.so" "$app_source/Resources/libgsperf-display.so" "$app_source/Resources/gstrace-helper" \
             "$repo_root/GSPerformance/obj/libGSPerformance.so.0" "$repo_root/Tools/gstrace/obj/gstrace"; do
  require "$built" "scripts/package-build.sh"
done

require "$gnustep_library/Libraries/libgnustep-base.so" "gnustep-cli-new GNUstep install; set GNUSTEP_CLI_ROOT"
adwaita_theme="${ADWAITA_THEME:-$("$repo_root/scripts/build-adwaita.sh")}"
require "$adwaita_theme/Adwaita" "pinned Adwaita build (scripts/build-adwaita.sh); or set ADWAITA_THEME"
libs_back_bundle="${LIBS_BACK_BUNDLE:-$("$repo_root/scripts/build-libs-back.sh")}"
require "$libs_back_bundle/libgnustep-back-032" "pinned libs-back build (scripts/build-libs-back.sh); or set LIBS_BACK_BUNDLE"

rm -rf "$stage_root"
runtime="$stage_root/runtime"
system_library="$runtime/System/Library"
mkdir -p "$stage_root/app" "$runtime/bin" "$runtime/lib" "$runtime/etc/GNUstep" \
  "$system_library/Libraries" "$system_library/Themes" \
  "$stage_root/metadata/icons" "$stage_root/metadata/licenses"

cp -R "$app_source" "$stage_root/app/PerformanceDashboard.app"
# gnustep-make's launcher entry points at the build machine's openapp; the
# AppImage writes its own desktop entry.
rm -f "$stage_root/app/PerformanceDashboard.app/Resources/PerformanceDashboard.desktop" \
  "$stage_root/app/PerformanceDashboard.app/stamp.make"

# GNUstep resources: base/gui library resources, the back bundle, images,
# key bindings, colour pickers, fonts and printing support. Headers,
# documentation and make files are build-time only.
for item in Bundles ColorPickers Fonts Images KeyBindings PostScript Services Sounds; do
  if [[ -d "$gnustep_library/$item" ]]; then
    cp -R "$gnustep_library/$item" "$system_library/$item"
  fi
done
for item in gnustep-base gnustep-gui; do
  cp -R "$gnustep_library/Libraries/$item" "$system_library/Libraries/$item"
done
# The back bundle is the pinned, patched libs-back, not the install's.
rm -rf "$system_library/Bundles/libgnustep-back-032.bundle"
cp -R "$libs_back_bundle" "$system_library/Bundles/libgnustep-back-032.bundle"
rm -f "$system_library/Bundles/libgnustep-back-032.bundle/stamp.make"
cp -R "$adwaita_theme" "$system_library/Themes/Adwaita.theme"
rm -f "$system_library/Themes/Adwaita.theme/stamp.make"

# Tools: defaults seeds packaged defaults from AppRun; gpbs and gdnc are the
# pasteboard and distributed-notification servers gnustep-gui starts;
# NSWorkspace runs make_services to build the services cache when the user's
# GNUstep home has none. gstrace is the command-line recorder, for anyone
# who extracts the AppImage.
for tool in defaults gpbs gdnc make_services; do
  cp "$gnustep_tools/$tool" "$runtime/bin/$tool"
done
cp "$repo_root/Tools/gstrace/obj/gstrace" "$runtime/bin/gstrace"
# gstrace looks for the recording agent next to libGSPerformance.
cp "$app_source/Resources/libgsperf-agent.so" "$runtime/lib/libgsperf-agent.so"
cp "$app_source/Resources/libgsperf-display.so" "$runtime/lib/libgsperf-display.so"
cp "$app_source/Resources/gsp-launch" "$runtime/lib/gsp-launch"

# The libraries themselves: this project's framework, then the GNUstep
# install; remaining dependencies come from the host
# (scripts/stage-linux-runtime.py). The recording agent in the app's
# Resources links only libc, so nothing is added for it.
python3 "$repo_root/scripts/stage-linux-runtime.py" "$stage_root" \
  "$repo_root/GSPerformance/obj" "$repo_root/Runtime/obj" \
  "$TRELLIS_ROOT/obj" \
  "$gnustep_library/Libraries" "$gnustep_root/lib"

# libgsperf on its own (runtime/libgsperf) for targets that emit signposts,
# and beside the app's recording agent; gstrace env prints the paths.
"$repo_root/scripts/stage-libgsperf.sh" "$stage_root" "$repo_root"
python3 "$repo_root/scripts/check-csd-package.py" libgsperf "$stage_root" >/dev/null

# GNUstep.conf with paths relative to itself (gnustep-base resolves './' and
# '../' against the config file's directory), so the AppImage mount point can
# move. AppRun points GNUSTEP_CONFIG_FILE here. The user domain stays in the
# user's home directory as usual.
conf="$runtime/etc/GNUstep/GNUstep.conf"
{
  printf 'GNUSTEP_USER_CONFIG_FILE=.GNUstep.conf\n'
  printf 'GNUSTEP_USER_DEFAULTS_DIR=GNUstep/Defaults\n'
  printf 'GNUSTEP_MAKEFILES=../../System/Library/Makefiles\n'
  for users in SYSTEM NETWORK LOCAL; do
    printf 'GNUSTEP_%s_USERS_DIR=/home\n' "$users"
  done
  for domain in SYSTEM NETWORK LOCAL; do
    printf 'GNUSTEP_%s_APPS=../../System/Applications\n' "$domain"
    printf 'GNUSTEP_%s_ADMIN_APPS=../../System/Applications/Admin\n' "$domain"
    printf 'GNUSTEP_%s_WEB_APPS=../../System/Library/WebApplications\n' "$domain"
    printf 'GNUSTEP_%s_TOOLS=../../bin\n' "$domain"
    printf 'GNUSTEP_%s_ADMIN_TOOLS=../../bin\n' "$domain"
    printf 'GNUSTEP_%s_LIBRARY=../../System/Library\n' "$domain"
    printf 'GNUSTEP_%s_HEADERS=../../System/Library/Headers\n' "$domain"
    printf 'GNUSTEP_%s_LIBRARIES=../../lib\n' "$domain"
    printf 'GNUSTEP_%s_DOC=../../System/Library/Documentation\n' "$domain"
    printf 'GNUSTEP_%s_DOC_MAN=../../System/Library/Documentation/man\n' "$domain"
    printf 'GNUSTEP_%s_DOC_INFO=../../System/Library/Documentation/info\n' "$domain"
  done
  for dir in APPS:Applications ADMIN_APPS:Applications/Admin WEB_APPS:Library/WebApplications \
             TOOLS:Tools ADMIN_TOOLS:Tools/Admin LIBRARY:Library HEADERS:Library/Headers \
             LIBRARIES:Library/Libraries DOC:Library/Documentation \
             DOC_MAN:Library/Documentation/man DOC_INFO:Library/Documentation/info; do
    printf 'GNUSTEP_USER_DIR_%s=GNUstep/%s\n' "${dir%%:*}" "${dir#*:}"
  done
} > "$conf"
# Adwaita as the packaged default theme, with ifUnset semantics: gnustep-base
# reads GlobalDefaults.plist next to GNUstep.conf below the user's own
# NSGlobalDomain and app defaults, so a theme the user picked still wins.
# GSX11HandlesWindowDecorations = NO lets the theme draw the header bar; the
# Control key acts as GNUstep's Command key, so shortcuts are Ctrl+... as in
# GNOME apps.
cat > "$runtime/etc/GNUstep/GlobalDefaults.plist" <<'EOF'
{
  GSTheme = Adwaita;
  GSX11HandlesWindowDecorations = NO;
  GSFirstCommandKey = Control_L;
  GSSecondCommandKey = Control_R;
  GSFirstControlKey = Alt_L;
  GSSecondControlKey = Alt_R;
  GSFirstAlternateKey = Super_L;
  GSSecondAlternateKey = Super_R;
}
EOF
# In the custom CSD path, the GUI installs each theme's backend preference
# before creating the server. A global legacy override suppresses that hook.
# Preserve the existing managed-toolchain behavior.
if [[ -n "${PD_CSD_TOOLCHAIN_LOCK:-}" ]]; then
  csd_defaults="$runtime/etc/GNUstep/GlobalDefaults.plist"
  csd_legacy_count="$(grep -c '^  GSX11HandlesWindowDecorations = NO;$' "$csd_defaults" || true)"
  if [[ "$csd_legacy_count" != 1 ]]; then
    printf 'package-stage: expected exactly one legacy decoration default, found %s\n' "$csd_legacy_count" >&2
    exit 1
  fi
  sed -i '/^  GSX11HandlesWindowDecorations = NO;$/d' "$runtime/etc/GNUstep/GlobalDefaults.plist"
  csd_legacy_remaining="$(grep -c 'GSX11HandlesWindowDecorations' "$csd_defaults" || true)"
  if [[ "$csd_legacy_remaining" != 0 ]]; then
    printf 'package-stage: legacy decoration default remains after removal\n' >&2
    exit 1
  fi
fi
# gnustep-base ignores config files that group or others can write.
chmod 0644 "$conf" "$runtime/etc/GNUstep/GlobalDefaults.plist"

cp "$repo_root/Dashboard/Resources/PerformanceDashboard.png" \
  "$stage_root/metadata/icons/PerformanceDashboard.png"

licenses="$stage_root/metadata/licenses"
# Every notice carries its license text; a missing file stops the stage.
notice() {
  local file="$1" name="$2" license="$3" url="$4" text
  shift 4
  [[ $# -gt 0 ]] || set -- ""
  for text in "$@"; do
    if [[ -z "$text" || ! -f "$text" ]]; then
      echo "package-stage: license text for $name not found: ${text:-(none given)}" >&2
      exit 1
    fi
  done
  {
    printf '%s\nLicense: %s\nSource: %s\n' "$name" "$license" "$url"
    for text in "$@"; do
      printf '\n'
      cat "$text"
    done
  } > "$licenses/$file"
}
license_texts="$repo_root/packaging/linux/licenses"
notice PerformanceDashboard.txt "Performance Dashboard, performance analysis for GNUstep applications" \
  "GPL-3.0-or-later" "https://github.com/danjboyd/gnustep-performance-dashboard" "$repo_root/COPYING"
notice GSPerformance.txt "GSPerformance, recording agent, signpost/logging libraries and public headers" \
  "LGPL-2.1-or-later" "https://github.com/danjboyd/gnustep-performance-dashboard" "$repo_root/COPYING.LIB"
notice Trellis.txt "Trellis (libTrellis and libTrellisEngine)" "LGPL-2.1-or-later" \
  "https://github.com/danjboyd/gnustep-trellis" "$TRELLIS_ROOT/COPYING.LIB"
notice GNUstep-base.txt "GNUstep Base (libgnustep-base)" "LGPL-2.1-or-later" \
  "https://github.com/gnustep/libs-base" "$license_texts/libs-base-COPYING.LIB"
notice GNUstep-gui.txt "GNUstep GUI (libgnustep-gui)" "LGPL-2.1-or-later" \
  "https://github.com/gnustep/libs-gui" "$license_texts/libs-gui-COPYING.LIB"
notice GNUstep-back.txt "GNUstep Back (libgnustep-back)" "LGPL-2.1-or-later" \
  "https://github.com/gnustep/libs-back" "$license_texts/libs-back-COPYING.LIB"
notice libobjc2.txt "libobjc2 (GNUstep Objective-C runtime)" "MIT" \
  "https://github.com/gnustep/libobjc2" "$license_texts/libobjc2-COPYING"
notice libdispatch.txt "libdispatch and libBlocksRuntime (swift-corelibs-libdispatch)" "Apache-2.0 WITH Swift-exception" \
  "https://github.com/swiftlang/swift-corelibs-libdispatch" "$license_texts/libdispatch-LICENSE"
notice GNUstep-tools.txt "GNUstep tools: defaults, make_services (libs-base, libs-gui; GPL-3.0-or-later), gpbs (libs-back; GPL-3.0-or-later), gdnc (libs-base; GPL-2.0-or-later)" \
  "GPL-3.0-or-later AND GPL-2.0-or-later" "https://github.com/gnustep" "$license_texts/GPL-3.0.txt" "$license_texts/GPL-2.0.txt"
notice gnustep-packager-updater.txt "gnustep-packager updater (GPUpdaterCore, GPUpdaterUI, gp-update-helper)" "MIT" \
  "https://github.com/danjboyd/gnustep-packager" "$license_texts/gnustep-packager-LICENSE"
notice Monocypher.txt "Monocypher (in gp-update-helper)" "BSD-2-Clause OR CC0-1.0" \
  "https://monocypher.org" "$repo_root/third_party/gnustep-packager-updater/objc/gp-update-helper/Source/monocypher/LICENCE.md"
notice Adwaita-theme.txt "Adwaita GNUstep theme (plugins-themes-adwaita)" "LGPL-2.1-or-later" \
  "https://github.com/danjboyd/plugins-themes-Adwaita" "$adwaita_theme/../COPYING.LIB"

cat > "$stage_root/metadata/stage-summary.json" <<EOF
{
  "app": "PerformanceDashboard.app",
  "defaultTheme": "Adwaita"
}
EOF

printf 'package-stage: staged %s (%s)\n' "$stage_root" "$(du -sh "$stage_root" | cut -f1)"
cp "$TRELLIS_ROOT/obj/pd-build-receipt.json" "$stage_root/metadata/trellis-build-receipt.json"
python3 "$repo_root/scripts/trellis-package.py" verify "$stage_root"

# A relocatable CLI entry point also scrubs the packaged runtime from targets.
mv "$stage_root/runtime/bin/gstrace" "$stage_root/runtime/bin/gstrace-bin"
install -m 0755 "$repo_root/packaging/linux/gstrace" "$stage_root/runtime/bin/gstrace"

# The static llvm-symbolizer, staged after stage-linux-runtime.py so nothing
# strips or rewrites it: its bytes must stay those of its build receipt.
# gstrace finds runtime/bin/llvm-addr2line beside its own executable, so no
# environment variable is exported for it.
if [[ -z "${PD_LLVM_SYMBOLIZER_DIR:-}" && -n "${PD_CSD_TOOLCHAIN_LOCK:-}" ]]; then
  printf 'package-stage: the custom CSD path requires PD_LLVM_SYMBOLIZER_DIR\n' >&2
  exit 1
fi
if [[ -n "${PD_LLVM_SYMBOLIZER_DIR:-}" ]]; then
  symbolizer_recipe="$repo_root/packaging/linux/llvm-symbolizer.json"
  install -m 0755 "$PD_LLVM_SYMBOLIZER_DIR/llvm-symbolizer" "$runtime/bin/llvm-symbolizer"
  ln -s llvm-symbolizer "$runtime/bin/llvm-addr2line"
  cp "$symbolizer_recipe" "$stage_root/metadata/llvm-symbolizer-recipe.json"
  cp "$PD_LLVM_SYMBOLIZER_DIR/build-receipt.json" "$stage_root/metadata/llvm-symbolizer-build-receipt.json"
  mkdir -p "$licenses/llvm-symbolizer"
  while IFS= read -r symbolizer_notice; do
    cp "$repo_root/packaging/linux/$symbolizer_notice" "$licenses/llvm-symbolizer/"
  done < <(python3 -c 'import json,sys; [print(n["path"]) for n in json.load(open(sys.argv[1]))["notices"]]' "$symbolizer_recipe")
  python3 "$repo_root/scripts/check-csd-package.py" symbolizer "$stage_root"
fi

# The table of glibc's unexported functions for the builder image's libc.so.6,
# from packaging/linux/build-libc-symbols.py run with --output
# "$PD_LIBC_SYMBOLS_DIR" --receipt "$PD_LIBC_SYMBOLS_DIR/build-receipt.json".
# It goes in runtime/share/gsperformance/libc-symbols/<build-id>.tsv: the
# packager carries runtime/ intact but writes usr/share itself, so a table in
# share/ never reaches the AppImage.  The symbolicator finds it by walking up
# from gstrace (runtime/bin) or the app (app/<name>.app).  The custom CSD
# path requires it.
if [[ -z "${PD_LIBC_SYMBOLS_DIR:-}" && -n "${PD_CSD_TOOLCHAIN_LOCK:-}" ]]; then
  printf 'package-stage: the custom CSD path requires PD_LIBC_SYMBOLS_DIR\n' >&2
  exit 1
fi
if [[ -n "${PD_LIBC_SYMBOLS_DIR:-}" ]]; then
  libc_symbols_recipe="$repo_root/packaging/linux/libc-symbols.json"
  libc_symbols_id="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["buildId"])' "$libc_symbols_recipe")"
  libc_symbols_notice="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["notice"]["path"])' "$libc_symbols_recipe")"
  mkdir -p "$stage_root/runtime/share/gsperformance/libc-symbols" "$licenses/libc-symbols"
  install -m 0644 "$PD_LIBC_SYMBOLS_DIR/$libc_symbols_id.tsv" "$stage_root/runtime/share/gsperformance/libc-symbols/"
  cp "$libc_symbols_recipe" "$stage_root/metadata/libc-symbols-recipe.json"
  cp "$PD_LIBC_SYMBOLS_DIR/build-receipt.json" "$stage_root/metadata/libc-symbols-build-receipt.json"
  cp "$repo_root/packaging/linux/$libc_symbols_notice" "$licenses/libc-symbols/"
  python3 "$repo_root/scripts/check-csd-package.py" libc-symbols "$stage_root"
fi

# Static capability gate after the final library copies/stripping. Presence is
# necessary, never a substitute for compositor and actual runtime tests.
if [[ -n "${PD_CSD_TOOLCHAIN_LOCK:-}" ]]; then
  python3 "$repo_root/scripts/check-csd-package.py" staged "$stage_root"
  cp "$PD_CSD_TOOLCHAIN_LOCK" "$stage_root/metadata/custom-toolchain-lock.json"
  cp "$gnustep_root/gnustep-toolchain-provenance.json" "$stage_root/metadata/custom-toolchain-provenance.json"
  cp "$PD_CSD_ADWAITA_BUILD_RECEIPT" "$stage_root/metadata/adwaita-build-receipt.json"
fi
