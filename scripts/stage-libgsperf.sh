#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Stage libgsperf where a target can use it without the AppImage's GNUstep
# libraries (scripts/package-stage.sh calls this after
# stage-linux-runtime.py has copied runtime/lib/libgsperf.so.0).
#
#   stage-libgsperf.sh STAGE_ROOT REPO_ROOT
#
#   runtime/libgsperf/lib/libgsperf.so.0 -> ../../lib/libgsperf.so.0
#   runtime/libgsperf/lib/libgsperf.so   -> libgsperf.so.0
#   runtime/libgsperf/include/os/*.h, include/GSPerformance/*.h
#   app/PerformanceDashboard.app/Resources/libgsperf.so.0
#                                        -> ../../../runtime/lib/libgsperf.so.0
#
# runtime/libgsperf/lib holds libgsperf and nothing else, so putting it on
# a target's LD_LIBRARY_PATH (gstrace env prints it) adds no GNUstep
# library.  The links are relative, so the tree can move; they are not ELF
# files, so the payload closure is unchanged.  The Resources link puts
# libgsperf.so.0 beside the app's copy of the recording agent, where a
# target built with GSP_SIGNPOST_DYNAMIC looks for it.  usr/share is the
# packager's; runtime/ and app/ are carried intact, links included.
set -euo pipefail
stage_root=$1 repo_root=$2
runtime="$stage_root/runtime"
if [[ ! -f "$runtime/lib/libgsperf.so.0" || -L "$runtime/lib/libgsperf.so.0" ]]; then
  printf 'stage-libgsperf: %s is not a staged library\n' "$runtime/lib/libgsperf.so.0" >&2
  exit 1
fi
rm -rf "$runtime/libgsperf"
mkdir -p "$runtime/libgsperf/lib" "$runtime/libgsperf/include/os" "$runtime/libgsperf/include/GSPerformance"
ln -s ../../lib/libgsperf.so.0 "$runtime/libgsperf/lib/libgsperf.so.0"
ln -s libgsperf.so.0 "$runtime/libgsperf/lib/libgsperf.so"
install -m 0644 "$repo_root"/Runtime/include/os/*.h "$runtime/libgsperf/include/os/"
install -m 0644 "$repo_root"/Runtime/include/GSPerformance/*.h "$runtime/libgsperf/include/GSPerformance/"
resources="$stage_root/app/PerformanceDashboard.app/Resources"
if [[ -d "$resources" ]]; then
  rm -f "$resources/libgsperf.so.0"
  ln -s ../../../runtime/lib/libgsperf.so.0 "$resources/libgsperf.so.0"
fi
