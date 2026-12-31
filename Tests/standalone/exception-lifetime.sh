#!/usr/bin/env bash
# Evidence-only: compile directly against the selected Foundation/libobjc SDK.
set -euo pipefail
probe_root=$(cd "$(dirname "$0")/../.." && pwd)
probe_out="$probe_root/Tests/out/standalone-exception-lifetime"
mkdir -p "$probe_out"
exec > >(tee "$probe_out/build-and-run.log") 2>&1
probe_libs=(-pthread -ldl)
probe_suffix=
case "$(uname -s)" in
  MINGW*|MSYS*) probe_libs=(-lwinpthread); probe_suffix=.exe ;;
esac
clang --version
gnustep-config --objc-flags
gnustep-config --base-libs
if command -v pacman >/dev/null; then
  pacman -Q mingw-w64-clang-x86_64-libobjc2 mingw-w64-clang-x86_64-gnustep-base
fi
# gnustep-config deliberately emits a shell word list, as in its documented use.
set -x
clang $(gnustep-config --objc-flags) -O2 -fobjc-arc -fobjc-arc-exceptions \
  "$probe_root/Tests/standalone/exception-lifetime.m" \
  $(gnustep-config --base-libs) "${probe_libs[@]}" \
  -o "$probe_out/exception-lifetime$probe_suffix"
set +x
"$probe_out/exception-lifetime$probe_suffix" | tee "$probe_out/results.txt"
while IFS= read -r probe_provider; do
  if command -v cygpath >/dev/null; then probe_provider=$(cygpath -u "$probe_provider"); fi
  sha256sum "$probe_provider"
done < <(sed -n 's/^PROVIDER symbol=[^ ]* path=//p' "$probe_out/results.txt")
sha256sum "$probe_root/Tests/standalone/exception-lifetime.m" \
  "$probe_out/exception-lifetime$probe_suffix"
