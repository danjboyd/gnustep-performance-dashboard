#!/usr/bin/env bash
# Runs Tests/trellis-acceptance-precheck.py on a private Xvfb (for the redraw
# storm stand-in).  Source GNUstep.sh first.  Arguments pass through, e.g.
#   bash Tests/trellis-acceptance-precheck.sh self-test
#   bash Tests/trellis-acceptance-precheck.sh check --display-trace T --storm-class C ...
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$root/Tests/out"
source "$root/scripts/private-xvfb.sh"
export PD_PRIVATE_X_DISPLAY=${PD_PRIVATE_X_DISPLAY:-:153}
pd_start_private_xvfb "$root/Tests/out/trellis-precheck-xvfb.log"
trap 'kill "$xvfb_pid" 2>/dev/null || :; wait "$xvfb_pid" 2>/dev/null || :' EXIT
DISPLAY=$PD_PRIVATE_X_DISPLAY python3 "$root/Tests/trellis-acceptance-precheck.py" "$@"
