#!/usr/bin/env bash
# Build release/master libobjc in isolated prefixes; never replace the SDK.
set -euo pipefail
pd_compare_root=$(cd "$(dirname "$0")/../.." && pwd)
pd_compare_out=${1:?usage: compare-block-capture-runtimes.sh OUTPUT_DIRECTORY}
pd_compare_work=$(mktemp -d "${RUNNER_TEMP:-/tmp}/pd-block-runtimes.XXXXXX")
mkdir -p "$pd_compare_out"
for pd_compare_version in release master before-425 after-425; do
  pd_compare_ref=master
  case "$pd_compare_version" in
    release) pd_compare_ref=v2.3 ;;
    before-425) pd_compare_ref=aca3916553665f01550832d02462bcf137c94c39 ;;
    after-425) pd_compare_ref=fd475057c191ab64586679ffe5e46636776aecbe ;;
  esac
  pd_compare_source="$pd_compare_work/$pd_compare_version/source"
  pd_compare_build="$pd_compare_work/$pd_compare_version/build"
  pd_compare_prefix="$pd_compare_work/$pd_compare_version/prefix"
  pd_compare_evidence="$pd_compare_out/$pd_compare_version"
  mkdir -p "$pd_compare_evidence"
  git init --quiet --initial-branch=diagnostic "$pd_compare_source"
  git -C "$pd_compare_source" remote add origin https://github.com/gnustep/libobjc2.git
  git -C "$pd_compare_source" fetch --quiet --depth 1 origin "$pd_compare_ref" \
    > "$pd_compare_evidence/clone.log" 2>&1
  git -C "$pd_compare_source" checkout --quiet --detach FETCH_HEAD \
    >> "$pd_compare_evidence/clone.log" 2>&1
  git -C "$pd_compare_source" submodule update --quiet --init --depth 1 \
    >> "$pd_compare_evidence/clone.log" 2>&1
  git -C "$pd_compare_source" log -1 --format='%H%n%cI%n%s' \
    > "$pd_compare_evidence/source-identity.txt"
  git -C "$pd_compare_source" status --porcelain \
    > "$pd_compare_evidence/source-clean-before.txt"
  cp "$pd_compare_source/COPYING" "$pd_compare_evidence/upstream-COPYING"
  cmake -S "$pd_compare_source" -B "$pd_compare_build" -G Ninja \
    -DCMAKE_C_COMPILER=clang -DCMAKE_CXX_COMPILER=clang++ \
    -DTESTS=OFF -DCMAKE_BUILD_TYPE=RelWithDebInfo \
    -DGNUSTEP_INSTALL_TYPE=NONE -DCMAKE_INSTALL_PREFIX="$pd_compare_prefix" \
    -DCMAKE_INSTALL_LIBDIR=lib > "$pd_compare_evidence/configure.log" 2>&1
  cmake --build "$pd_compare_build" -j2 > "$pd_compare_evidence/build.log" 2>&1
  cmake --install "$pd_compare_build" > "$pd_compare_evidence/install.log" 2>&1
  # Source-tree public headers include this generated header by basename.
  # Keep GCC's exact policy checker from stopping at a missing header before
  # it ever reaches the illustration's unsupported block syntax.
  cp "$pd_compare_prefix/include/objc/objc-config.h" "$pd_compare_source/objc/objc-config.h"
  # Use the tested runtime's own root class exactly as its ARC tests do.
  clang -O2 -fblocks -fobjc-runtime=gnustep-2.2 -I"$pd_compare_source/Test" \
    -I"$pd_compare_prefix/include" -I"$pd_compare_prefix/include/objc" -c "$pd_compare_source/Test/Test.m" \
    -o "$pd_compare_evidence/Test.o" > "$pd_compare_evidence/root-build.log" 2>&1
  clang -O2 -fblocks -fobjc-arc -fobjc-arc-exceptions -fobjc-runtime=gnustep-2.2 \
    -I"$pd_compare_source/Test" -I"$pd_compare_prefix/include" -I"$pd_compare_prefix/include/objc" \
    -c "$pd_compare_root/Tests/standalone/block-capture-runtime-only.m" \
    -o "$pd_compare_evidence/probe.o" > "$pd_compare_evidence/probe-build.log" 2>&1
  clang "$pd_compare_evidence/Test.o" "$pd_compare_evidence/probe.o" \
    -L"$pd_compare_prefix/lib" -Wl,-rpath,"$pd_compare_prefix/lib" -lobjc -ldl \
    -o "$pd_compare_evidence/probe" > "$pd_compare_evidence/link.log" 2>&1
  env LD_LIBRARY_PATH="$pd_compare_prefix/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
    "$pd_compare_evidence/probe" | tee "$pd_compare_evidence/result.txt"
  env LD_LIBRARY_PATH="$pd_compare_prefix/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
    ldd "$pd_compare_evidence/probe" > "$pd_compare_evidence/linked-libraries.txt"
  if grep -q libgnustep "$pd_compare_evidence/linked-libraries.txt"; then
    printf 'Unexpected GNUstep library dependency in runtime-only probe\n' >&2
    exit 1
  fi
  # Cross-check the original Foundation probe against this SAME fresh runtime,
  # so the pinned-SDK gate is also measured with the passing runtime.
  clang -I"$pd_compare_prefix/include" $(gnustep-config --objc-flags) \
    -fobjc-arc -fobjc-arc-exceptions -fblocks -fobjc-runtime=gnustep-2.2 \
    "$pd_compare_root/Tests/standalone/block-capture-lifetime.m" \
    -L"$pd_compare_prefix/lib" $(gnustep-config --base-libs) -ldl \
    -Wl,-rpath,"$pd_compare_prefix/lib" -o "$pd_compare_evidence/foundation-probe" \
    > "$pd_compare_evidence/foundation-build.log" 2>&1
  set +e
  env LD_LIBRARY_PATH="$pd_compare_prefix/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
    "$pd_compare_evidence/foundation-probe" > "$pd_compare_evidence/foundation-result.txt" 2>&1
  pd_compare_foundation_exit=$?
  python3 "$pd_compare_root/Tests/standalone/check-block-capture-result.py" \
    "$pd_compare_evidence/foundation-result.txt" > "$pd_compare_evidence/foundation-gate.log" 2>&1
  pd_compare_foundation_gate=$?
  python3 "$pd_compare_root/Tests/standalone/check-block-capture-result.py" --runtime-only \
    "$pd_compare_evidence/result.txt" > "$pd_compare_evidence/runtime-gate.log" 2>&1
  pd_compare_runtime_gate=$?
  set -e
  printf 'foundation_execution=%s foundation_lifetime_gate=%s runtime_lifetime_gate=%s\n' \
    "$pd_compare_foundation_exit" "$pd_compare_foundation_gate" "$pd_compare_runtime_gate" \
    > "$pd_compare_evidence/lifetime-gate-status.txt"
  cp "$pd_compare_root/Tests/standalone/block-capture-runtime-only.m" \
    "$pd_compare_source/Test/pd-block-capture-lifetime.m"
  set +e
  bash "$pd_compare_root/Tests/Scripts/gcc-syntax-check.sh" --files \
    "$pd_compare_source/Test/pd-block-capture-lifetime.m" \
    > "$pd_compare_evidence/gcc-syntax-check.log" 2>&1
  pd_compare_gcc_exit=$?
  set -e
  printf 'gcc_syntax_check_exit=%s\n' "$pd_compare_gcc_exit" \
    > "$pd_compare_evidence/gcc-syntax-status.txt"
  printf 'RUNTIME version=%s commit=%s gcc_syntax_exit=%s\n' "$pd_compare_version" \
    "$(git -C "$pd_compare_source" rev-parse HEAD)" "$pd_compare_gcc_exit"
  cat "$pd_compare_evidence/source-identity.txt" "$pd_compare_evidence/gcc-syntax-check.log"
  python3 - "$pd_compare_evidence" "$pd_compare_prefix" <<'PY'
from pathlib import Path
import hashlib, json, subprocess, sys
out, prefix = Path(sys.argv[1]), Path(sys.argv[2]).resolve()
providers = []
for line in (out / 'result.txt').read_text().splitlines():
    if not line.startswith('PROVIDER '):
        continue
    left, name = line.split(' path=', 1)
    if name == 'UNKNOWN':
        raise SystemExit('Cannot identify actual runtime symbol provider')
    binary = Path(name).resolve()
    if prefix not in binary.parents:
        raise SystemExit('Probe resolved a symbol outside its isolated runtime prefix: ' + str(binary))
    notes = subprocess.run(['readelf', '-n', str(binary)], capture_output=True, text=True)
    providers.append({'symbol': left.split('symbol=', 1)[1], 'path': str(binary),
        'sha256': hashlib.sha256(binary.read_bytes()).hexdigest(),
        'build_ids': [x.strip() for x in notes.stdout.splitlines() if 'Build ID:' in x]})
(out / 'providers.json').write_text(json.dumps(providers, indent=2) + '\n')
PY
done
clang --version > "$pd_compare_out/clang-version.txt"
gcc --version > "$pd_compare_out/gcc-version.txt"
cp "$pd_compare_root/Tests/standalone/block-capture-runtime-only.m" "$pd_compare_out/illustration.m"
