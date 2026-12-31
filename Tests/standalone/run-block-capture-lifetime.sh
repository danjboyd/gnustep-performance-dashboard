#!/usr/bin/env bash
# An independent Foundation/libobjc diagnostic, never linked into PD's suite.
set -euo pipefail
pd_probe_source_root=$(cd "$(dirname "$0")/../.." && pwd)
pd_probe_out=${1:?usage: run-block-capture-lifetime.sh OUTPUT_DIRECTORY}
mkdir -p "$pd_probe_out"
pd_probe_source="$pd_probe_source_root/Tests/standalone/block-capture-lifetime.m"
{
  uname -a
  clang --version
  gcc --version
  gnustep-config --objc-flags
  gnustep-config --base-libs
  sed -n 's/^LIBOBJC2_TAG=/libobjc2_build_recipe_tag=/p; s/^BASE_TAG=/foundation_build_recipe_tag=/p' \
    "$pd_probe_source_root/.github/scripts/install-gnustep.sh"
  dpkg-query -W -f='${Package} ${Version}\n' gobjc gcc clang libblocksruntime0 libblocksruntime-dev 2>&1 || true
} > "$pd_probe_out/versions.txt"
# GNUstep's config intentionally emits shell-separated compiler arguments.
clang $(gnustep-config --objc-flags) -I"$PREFIX/include" -fobjc-runtime=gnustep-2.2 \
  -fobjc-arc -fobjc-arc-exceptions -fblocks \
  -Wall -Wextra "$pd_probe_source" -o "$pd_probe_out/probe-clang" \
  $(gnustep-config --base-libs) -ldl \
  > "$pd_probe_out/clang-build.log" 2>&1
"$pd_probe_out/probe-clang" | tee "$pd_probe_out/clang-result.txt"
ldd "$pd_probe_out/probe-clang" > "$pd_probe_out/linked-libraries.txt"
# Compile the SAME .m with GCC, clearly recording that the unsupported branch
# does not exercise block/ARC/weak lifetime. This is not a GCC reproduction.
gcc -Wall -Wextra -Werror -x objective-c "$pd_probe_source" \
  -o "$pd_probe_out/probe-gcc-compatibility" \
  > "$pd_probe_out/gcc-compatibility-build.log" 2>&1
set +e
"$pd_probe_out/probe-gcc-compatibility" > "$pd_probe_out/gcc-compatibility-result.txt" 2>&1
pd_gcc_compatibility_exit=$?
gcc -fblocks -fobjc-arc -x objective-c -fsyntax-only "$pd_probe_source" \
  > "$pd_probe_out/gcc-required-features.log" 2>&1
pd_gcc_required_features_exit=$?
set -e
printf 'compatibility_exit=%s required_features_exit=%s gcc_lifetime_probe_executed=0\n' \
  "$pd_gcc_compatibility_exit" "$pd_gcc_required_features_exit" \
  > "$pd_probe_out/gcc-status.txt"
if [[ "$pd_gcc_compatibility_exit" != 77 ]]; then
  cat "$pd_probe_out/gcc-compatibility-result.txt"
  exit 1
fi
python3 - "$pd_probe_out" <<'PY'
from pathlib import Path
import hashlib, json, subprocess, sys
out = Path(sys.argv[1])
providers = []
for line in (out / 'clang-result.txt').read_text().splitlines():
    if not line.startswith('PROVIDER '):
        continue
    left, path = line.split(' path=', 1)
    record = {'symbol': left.split('symbol=', 1)[1], 'reported_path': path}
    if path != 'UNKNOWN':
        binary = Path(path).resolve()
        record.update(path=str(binary), sha256=hashlib.sha256(binary.read_bytes()).hexdigest())
        notes = subprocess.run(['readelf', '-n', str(binary)], capture_output=True, text=True)
        record['build_ids'] = [x.strip() for x in notes.stdout.splitlines() if 'Build ID:' in x]
        needed = subprocess.run(['readelf', '-d', str(binary)], capture_output=True, text=True)
        record['needed'] = [x.strip() for x in needed.stdout.splitlines() if '(NEEDED)' in x]
    providers.append(record)
(out / 'loaded-providers.json').write_text(json.dumps(providers, indent=2) + '\n')
PY
cat "$pd_probe_out/versions.txt" "$pd_probe_out/gcc-compatibility-result.txt" \
  "$pd_probe_out/gcc-status.txt" "$pd_probe_out/loaded-providers.json"
