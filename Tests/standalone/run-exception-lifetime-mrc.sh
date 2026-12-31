#!/usr/bin/env bash
# Compile against only the selected libobjc SDK and platform libraries.
set -euo pipefail
probe_root=$(cd "$(dirname "$0")/../.." && pwd)
probe_out="$probe_root/Tests/out/exception-lifetime-mrc"
mkdir -p "$probe_out"
exec > >(tee "$probe_out/build-and-run.log") 2>&1
probe_suffix=
probe_libs=(-pthread -ldl)
probe_runtime_lib=
case "$(uname -s)" in
  MINGW*|MSYS*)
    probe_suffix=.exe
    probe_runtime_lib=/clang64/lib
    probe_libs=(-lwinpthread -lc++)
    ;;
  *) probe_runtime_lib="${PREFIX:?CI GNUstep PREFIX is required}/System/Library/Libraries" ;;
esac
clang --version
set -x
clang $(gnustep-config --objc-flags) -O2 -fno-objc-arc \
  -fobjc-exceptions -fexceptions "$probe_root/Tests/standalone/exception-lifetime-mrc.m" \
  -L"$probe_runtime_lib" -lobjc "${probe_libs[@]}" \
  -o "$probe_out/exception-lifetime-mrc$probe_suffix"
set +x
"$probe_out/exception-lifetime-mrc$probe_suffix" | tee "$probe_out/results.txt"
if [[ -z "$probe_suffix" ]]; then
  ldd "$probe_out/exception-lifetime-mrc" > "$probe_out/linked-libraries.txt"
else
  objdump -p "$probe_out/exception-lifetime-mrc.exe" > "$probe_out/linked-libraries.txt"
fi
if grep -i 'gnustep-base\|GSPerformance\|xctest' "$probe_out/linked-libraries.txt"; then
  echo 'Unexpected Foundation/product/test-framework dependency' >&2
  exit 1
fi
while IFS= read -r probe_provider; do
  if command -v cygpath >/dev/null; then probe_provider=$(cygpath -u "$probe_provider"); fi
  sha256sum "$probe_provider"
done < <(sed -n 's/^PROVIDER symbol=[^ ]* path=//p' "$probe_out/results.txt")
sha256sum "$probe_root/Tests/standalone/exception-lifetime-mrc.m"
