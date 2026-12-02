#!/usr/bin/env bash
# Source GNUstep.sh first. Uses only a newly owned display :151.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
trace=${1:?Supply the inline.gstrace from source-line-checks.py}
out=${PD_INLINE_GUI_OUTPUT:-"$root/Tests/out/inline-gui"}
mkdir -p "$out"
for tool in timeout import; do
  command -v "$tool" >/dev/null || { echo "inline GUI checks require $tool (coreutils/ImageMagick)" >&2; exit 1; }
done
clang $(gnustep-config --objc-flags) -fobjc-arc -Wno-protocol -I"$root" -I"$root/Runtime/include" \
  "$root/Tests/GUI/InlineFrameChecks.m" "$root/Dashboard/PDInspectorView.m" \
  "$root/Dashboard/PDSourceWindowController.m" "$root/Dashboard/PDTheme.m" \
  "$root/Dashboard/PDDetailController.m" "$root/Dashboard/PDTrackRenderer.m" \
  "$root/Dashboard/PDTimelineView.m" "$root/Dashboard/PDInvestigationWindowController.m" \
  -L"$root/GSPerformance/obj" -lGSPerformance $(gnustep-config --gui-libs) \
  -Wl,-rpath,"$root/GSPerformance/obj" -o "$out/checks"
source "$root/scripts/private-xvfb.sh"
export PD_PRIVATE_X_DISPLAY=:151
pd_start_private_xvfb "$out/xvfb.log"
trap 'kill "$xvfb_pid" 2>/dev/null || :; wait "$xvfb_pid" 2>/dev/null || :' EXIT
export DISPLAY=:151
for theme in Adwaita Sombre; do
  timeout --signal=TERM --kill-after=5s 90s \
    "$out/checks" "$trace" "$out/$theme.png" -GSTheme "$theme" >"$out/$theme.log" 2>&1
  tail -1 "$out/$theme.log"
done
