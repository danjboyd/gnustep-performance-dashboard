#!/usr/bin/env bash
# Report-only actual callback owner lifecycles, on a private display.
set -euo pipefail
pd_lifecycle_root=$(cd "$(dirname "$0")/.." && pwd)
cd "$pd_lifecycle_root"
pd_lifecycle_out=${1:?usage: stored-callback-lifecycle.sh OUTPUT_DIRECTORY}
mkdir -p "$pd_lifecycle_out"
clang $(gnustep-config --objc-flags) -fobjc-arc -fobjc-arc-exceptions -fblocks \
  -Wno-deprecated-declarations -I. -IRuntime/include \
  Tests/GUI/StoredCallbackLifetime.m \
  Dashboard/PDTraceWindowController.m Dashboard/PDTimelineView.m \
  Dashboard/PDTrackRenderer.m Dashboard/PDDetailController.m \
  Dashboard/PDInspectorView.m Dashboard/PDTheme.m Dashboard/PDRecordPanel.m \
  Dashboard/PDInvestigationWindowController.m Dashboard/PDSourceWindowController.m \
  Dashboard/PDWelcomeModel.m Dashboard/PDWelcomeArguments.m \
  -LGSPerformance/obj -lGSPerformance $(gnustep-config --gui-libs) \
  -Wl,-rpath,"$pd_lifecycle_root/GSPerformance/obj" \
  -o "$pd_lifecycle_out/lifecycle" > "$pd_lifecycle_out/build.log" 2>&1
. "$pd_lifecycle_root/scripts/private-xvfb.sh"
xvfb_pid=""
pd_lifecycle_cleanup() {
  if [[ -n "$xvfb_pid" ]]; then
    kill "$xvfb_pid" 2>/dev/null || true
    wait "$xvfb_pid" 2>/dev/null || true
  fi
}
trap pd_lifecycle_cleanup EXIT
trap 'exit 130' HUP INT TERM
pd_start_private_xvfb "$pd_lifecycle_out/xvfb.log"
export DISPLAY=":$display_number" PD_OWNED_XVFB_PID="$xvfb_pid"
pd_lifecycle_tmp=$(mktemp -d /tmp/pd-stored-lifecycle.XXXXXX)
export TMP="$pd_lifecycle_tmp" DBUS_SESSION_BUS_ADDRESS=unix:path=/nonexistent
pd_lifecycle_result=0
for pd_lifecycle_theme in Adwaita Sombre; do
  if timeout --signal=TERM --kill-after=5s 40s "$pd_lifecycle_out/lifecycle" \
      -GSTheme "$pd_lifecycle_theme" > "$pd_lifecycle_out/$pd_lifecycle_theme.log" 2>&1; then
    printf 'THEME %s result=PASS\n' "$pd_lifecycle_theme"
  else
    pd_lifecycle_result=1
    printf 'THEME %s result=FAIL\n' "$pd_lifecycle_theme"
  fi
  cat "$pd_lifecycle_out/$pd_lifecycle_theme.log"
done
exit "$pd_lifecycle_result"
