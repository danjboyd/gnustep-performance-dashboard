#!/usr/bin/env bash
# Fast regression gate against the SDK selected by this job's GNUstep.sh.
# No upstream checkout, runtime replacement or Performance Dashboard linkage.
set -euo pipefail
pd_capture_root=$(cd "$(dirname "$0")/../.." && pwd)
pd_capture_out=${1:?usage: check-pinned-block-capture.sh OUTPUT_DIRECTORY}
mkdir -p "$pd_capture_out"
{
  clang --version
  gnustep-config --objc-flags
  gnustep-config --base-libs
} > "$pd_capture_out/toolchain.txt"
clang $(gnustep-config --objc-flags) -fobjc-arc -fobjc-arc-exceptions -fblocks \
  "$pd_capture_root/Tests/standalone/block-capture-lifetime.m" \
  -o "$pd_capture_out/probe" $(gnustep-config --base-libs) -ldl \
  > "$pd_capture_out/build.log" 2>&1
"$pd_capture_out/probe" | tee "$pd_capture_out/result.txt"
ldd "$pd_capture_out/probe" > "$pd_capture_out/linked-libraries.txt"
python3 "$pd_capture_root/Tests/standalone/check-block-capture-result.py" "$pd_capture_out/result.txt"
