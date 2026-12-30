#!/bin/sh
# Actual delegate success/error/cancel/exception boundaries, private display.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
OUT="$ROOT/Tests/out/open-trace"
mkdir -p "$OUT"
# GNUstep IPC socket paths must fit even in deeply nested worktrees.
private_tmp=$(mktemp -d /tmp/pd-open-trace.XXXXXX)
export TMP="$private_tmp" DBUS_SESSION_BUS_ADDRESS=unix:path=/nonexistent
# The app links the Trellis welcome window (TRELLIS_ROOT, as for make).
TRELLIS_ROOT=${TRELLIS_ROOT:-$ROOT/out/gnustep-trellis}
# -fobjc-arc-exceptions as in Dashboard/GNUmakefile, so the catch paths match.
clang $(gnustep-config --objc-flags) -fobjc-arc -fobjc-arc-exceptions -fblocks -Wno-protocol \
  -Wno-deprecated-declarations -DPD_ENABLE_SIGNPOSTS=1 -I. -IRuntime/include \
  -I"$TRELLIS_ROOT/Source/Engine" -I"$TRELLIS_ROOT/Source/View" \
  -Ithird_party/gnustep-packager-updater/objc/GPUpdaterCore/Headers \
  -Ithird_party/gnustep-packager-updater/objc/GPUpdaterUI/Headers \
  Tests/GUI/OpenTraceChecks.m Dashboard/PD*.m \
  -LGSPerformance/obj -lGSPerformance -L"$TRELLIS_ROOT/obj" -lTrellis -lTrellisEngine \
  -Lthird_party/gnustep-packager-updater/objc/GPUpdaterUI -lGPUpdaterUI \
  -Lthird_party/gnustep-packager-updater/objc/GPUpdaterCore -lGPUpdaterCore \
  $(gnustep-config --gui-libs) -Wl,-rpath,"$ROOT/GSPerformance/obj" -Wl,-rpath,"$TRELLIS_ROOT/obj" -o "$OUT/checks"
# A trace whose worker threads are named after they start (rename records).
renamed=""
states=""
runset=""
if [ -x Tools/gstrace/obj/gstrace ] && [ -f Runtime/obj/libgsperf.so ]; then
  clang $(gnustep-config --objc-flags) -fobjc-arc -O1 -IRuntime/include Tests/fixtures/httpish.m \
    -o "$OUT/httpish" $(gnustep-config --base-libs) -LRuntime/obj -lgsperf -Wl,-rpath,"$ROOT/Runtime/obj"
  Tools/gstrace/obj/gstrace record --force --min-free 0 -o "$OUT/renamed.gstrace" \
    --instrument time-profiler --launch "$OUT/httpish" 1 3 2 >"$OUT/renamed-record.log" 2>&1
  renamed="$OUT/renamed.gstrace"
  # Thread states with blocked observations, for the Thread States lane.
  Tools/gstrace/obj/gstrace record --force --min-free 0 -o "$OUT/states.gstrace" \
    --wall-threads blocked --thread-states --instrument time-profiler \
    --launch "$OUT/httpish" 1.5 4 6 >"$OUT/states-record.log" 2>&1
  states="$OUT/states.gstrace"
  # A run set of three, with run 3 marked as failed (exit 1), for the run picker.
  cc -O0 -g Tests/fixtures/cburn.c -o "$OUT/cburn" -lpthread
  rm -rf "$OUT/runs.gstrace"
  Tools/gstrace/obj/gstrace record --min-free 0 -o "$OUT/runs.gstrace" --repeat 3 --warmup 0 \
    --instrument time-profiler --launch "$OUT/cburn" >"$OUT/runs-record.log" 2>&1
  python3 -I -c 'import plistlib, sys
path = sys.argv[1] + "/RunSet.plist"
with open(path, "rb") as f: plist = plistlib.load(f)
plist["Runs"][2]["ExitCode"] = 1
with open(path, "wb") as f: plistlib.dump(plist, f)' "$OUT/runs.gstrace"
  runset="$OUT/runs.gstrace"
fi
# PD_OPEN_TRACE_STATES_TRACE overrides the lane's trace (e.g. a large one to time).
states=${PD_OPEN_TRACE_STATES_TRACE:-$states}
# PD_OPEN_TRACE_RUNSET_TRACE replays a saved run set (e.g. two identical runs).
runset=${PD_OPEN_TRACE_RUNSET_TRACE:-$runset}
display_file=$(mktemp)
Xvfb -displayfd 3 -screen 0 1280x900x24 -nolisten tcp -ac 3>"$display_file" >"$OUT/xvfb.log" 2>&1 &
xpid=$!
trap 'kill "$xpid" 2>/dev/null || :; rm -f "$display_file"; rm -rf "$private_tmp"' EXIT HUP INT TERM
n=0
while [ ! -s "$display_file" ] && [ "$n" -lt 10 ]; do sleep 1; n=$((n + 1)); done
[ -s "$display_file" ] || { echo 'Private Xvfb failed to start'; exit 1; }
export DISPLAY=:$(cat "$display_file") XAUTHORITY=
for theme in Adwaita Sombre; do
  mkdir -p "$OUT/defaults-$theme"
  config=$(gnustep-config --variable=GNUSTEP_CONFIG_FILE)
  { [ ! -f "$config" ] || sed '/^GNUSTEP_USER_CONFIG_FILE=/d; /^GNUSTEP_USER_DEFAULTS_DIR=/d' "$config"
    echo 'GNUSTEP_USER_CONFIG_FILE='
    echo "GNUSTEP_USER_DEFAULTS_DIR=$OUT/defaults-$theme"
  } >"$OUT/config-$theme"
  chmod 600 "$OUT/config-$theme"
  env GNUSTEP_CONFIG_FILE="$OUT/config-$theme" PD_OPEN_TRACE_SAMPLE="$ROOT/Tests/data/sample.gstrace" \
    PD_OPEN_TRACE_RENAMED="$renamed" PD_OPEN_TRACE_RENAMED_WORKERS=3 PD_OPEN_TRACE_STATES="$states" PD_OPEN_TRACE_STATES_PNG="$OUT/states-$theme.png" \
    PD_OPEN_TRACE_RUNSET="$runset" PD_OPEN_TRACE_RUNSET_PNG="$OUT/runs-$theme" \
    "$OUT/checks" -GSTheme "$theme" >"$OUT/$theme.log" 2>&1 || { cat "$OUT/$theme.log"; exit 1; }
  grep -h 'Thread States redraw' "$OUT/$theme.log" || :
  tail -1 "$OUT/$theme.log"
done
# Layout at 1280x800 in both themes, on a display of that size: the trace
# window, as opened and filling the screen, must show the detail pane's
# controls whole, with the Thread States trace above and with one of 32
# worker and client threads (many lanes).  v0.1.17 GUI QA reported them
# clipped and the window painted over only about 870 of its 1160 px; that
# came from root screenshots, which miss 32-bit windows (screen-capture.py).
if [ -n "$states" ]; then
  many=${PD_OPEN_TRACE_LAYOUT_MANY_TRACE:-$OUT/many-states.gstrace}
  if [ ! -d "$many" ]; then
    Tools/gstrace/obj/gstrace record --force --min-free 0 -o "$many" \
      --wall-threads blocked --thread-states --instrument time-profiler \
      --launch "$OUT/httpish" 1.5 16 16 >"$OUT/many-states-record.log" 2>&1 \
      || { cat "$OUT/many-states-record.log"; exit 1; }
  fi
  layout_file=$(mktemp)
  Xvfb -displayfd 4 -screen 0 1280x800x24 -nolisten tcp -ac 4>"$layout_file" >"$OUT/xvfb-layout.log" 2>&1 &
  lpid=$!
  n=0
  while [ ! -s "$layout_file" ] && [ "$n" -lt 10 ]; do sleep 1; n=$((n + 1)); done
  [ -s "$layout_file" ] || { echo 'Private 1280x800 Xvfb failed to start'; kill "$lpid" 2>/dev/null; exit 1; }
  for theme in Adwaita Sombre; do
    for case in states:"$states" many:"$many"; do
      name=${case%%:*}
      DISPLAY=:$(cat "$layout_file") env GNUSTEP_CONFIG_FILE="$OUT/config-$theme" \
        PD_OPEN_TRACE_LAYOUT_TRACE="${case#*:}" PD_OPEN_TRACE_LAYOUT_PNG="$OUT/layout-1280x800-$name-$theme.png" \
        "$OUT/checks" -GSTheme "$theme" >"$OUT/layout-$name-$theme.log" 2>&1 \
        || { cat "$OUT/layout-$name-$theme.log"; kill "$lpid" 2>/dev/null; rm -f "$layout_file"; exit 1; }
      echo "$theme $name: $(grep -E '^(ok|FAIL):' "$OUT/layout-$name-$theme.log" | tail -1)"
    done
  done
  kill "$lpid" 2>/dev/null || :
  rm -f "$layout_file"
fi
