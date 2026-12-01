#!/usr/bin/env bash
# Source GNUstep.sh first. Borrow only the caller's explicitly owned :151,
# otherwise start/reap our own private Xvfb.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
out="$root/Tests/out/display-cycle"
mkdir -p "$out"
clang $(gnustep-config --objc-flags) -fobjc-arc -O2 -D_GNU_SOURCE \
  "$root/Tests/fixtures/display-cycle.m" -o "$root/Tests/out/display-cycle-fixture" \
  $(gnustep-config --gui-libs) -ldl
# Keep the fixture path separate from the evidence directory.
export PD_DISPLAY_FIXTURE="$root/Tests/out/display-cycle-fixture"
if [ -n "${PD_OWNED_XVFB_PID:-}" ]; then
  [ "${DISPLAY:-}" = :151 ] || { echo 'display checks require owned :151' >&2; exit 1; }
  kill -0 "$PD_OWNED_XVFB_PID"
else
  source "$root/scripts/private-xvfb.sh"
  export PD_PRIVATE_X_DISPLAY=:151
  pd_start_private_xvfb "$out/xvfb.log"
  trap 'kill "$xvfb_pid" 2>/dev/null || :; wait "$xvfb_pid" 2>/dev/null || :' EXIT
  export DISPLAY=:151
fi
python3 "$root/Tests/display-cycle-checks.py"
