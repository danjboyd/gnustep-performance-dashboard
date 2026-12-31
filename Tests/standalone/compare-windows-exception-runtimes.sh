#!/usr/bin/env bash
# Build two unmodified runtime snapshots in temporary prefixes. Never install
# into or replace the packaged SDK. The probe lives next to its tested DLL.
set -euo pipefail
probe_root=$(cd "$(dirname "$0")/../.." && pwd)
probe_out="$probe_root/Tests/out/windows-exception-runtimes"
probe_work=$(mktemp -d "${RUNNER_TEMP:-/tmp}/pd-win-exception.XXXXXX")
mkdir -p "$probe_out"
exec > >(tee "$probe_out/comparison.log") 2>&1
clang --version > "$probe_out/compiler.txt"
pacman -Q > "$probe_out/packages.txt"
gnustep-config --objc-flags > "$probe_out/objc-flags.txt"
gnustep-config --base-libs > "$probe_out/base-libs.txt"
for probe_version in release master; do
  case "$probe_version" in
    release) probe_commit=e877e782fb965c4e870d2ecf6aff58dddc6290ae ;;
    master) probe_commit=82affec66250e86bb204b41e1bf9a6a6aecbf022 ;;
  esac
  probe_source="$probe_work/$probe_version/source"
  probe_build="$probe_work/$probe_version/build"
  probe_prefix="$probe_work/$probe_version/prefix"
  probe_evidence="$probe_out/$probe_version"
  mkdir -p "$probe_evidence"
  git init --quiet --initial-branch=diagnostic "$probe_source"
  git -C "$probe_source" remote add origin https://github.com/gnustep/libobjc2.git
  git -C "$probe_source" fetch --quiet --depth 1 origin "$probe_commit" \
    > "$probe_evidence/clone.log" 2>&1
  git -C "$probe_source" checkout --quiet --detach FETCH_HEAD \
    >> "$probe_evidence/clone.log" 2>&1
  test "$(git -C "$probe_source" rev-parse HEAD)" = "$probe_commit"
  git -C "$probe_source" submodule update --quiet --init --depth 1 \
    >> "$probe_evidence/clone.log" 2>&1
  git -C "$probe_source" log -1 --format='%H%n%cI%n%s' > "$probe_evidence/source-identity.txt"
  git -C "$probe_source" status --porcelain > "$probe_evidence/source-clean-before.txt"
  cp "$probe_source/COPYING" "$probe_evidence/upstream-COPYING"
  # Match CLANG64's package choices (Release, libc++, strict compatibility,
  # versioned DLL name), without its test-only FastPathAlloc patch. Tests OFF.
  LDFLAGS=-lc++ cmake -S "$probe_source" -B "$probe_build" -G Ninja \
    -DCMAKE_C_COMPILER=clang -DCMAKE_CXX_COMPILER=clang++ \
    -DCMAKE_OBJC_COMPILER=clang -DCMAKE_OBJCXX_COMPILER=clang++ \
    -DCMAKE_BUILD_TYPE=Release -DTESTS=OFF \
    -DSTRICT_APPLE_COMPATIBILITY=ON -DCMAKE_DLL_NAME_WITH_SOVERSION=ON \
    -DGNUSTEP_INSTALL_TYPE=NONE -DCMAKE_INSTALL_PREFIX="$(cygpath -m "$probe_prefix")" \
    -DCMAKE_INSTALL_LIBDIR=lib -DCMAKE_INSTALL_BINDIR=bin \
    > "$probe_evidence/configure.log" 2>&1
  cmake --build "$probe_build" -j2 > "$probe_evidence/build.log" 2>&1
  cmake --install "$probe_build" > "$probe_evidence/install.log" 2>&1
  git -C "$probe_source" status --porcelain > "$probe_evidence/source-clean-after.txt"
  test ! -s "$probe_evidence/source-clean-after.txt"
  # gnustep-config emits a shell word list. Explicit prefix flags come first.
  set -x
  clang -I"$probe_prefix/include" $(gnustep-config --objc-flags) \
    -O2 -fobjc-arc -fobjc-arc-exceptions \
    "$probe_root/Tests/standalone/exception-lifetime.m" \
    -L"$probe_prefix/lib" $(gnustep-config --base-libs) -lwinpthread \
    -o "$probe_prefix/bin/foundation-probe.exe" \
    > "$probe_evidence/probe-build.log" 2>&1
  set +x
  env PATH="$probe_prefix/bin:$PATH" "$probe_prefix/bin/foundation-probe.exe" \
    | tee "$probe_evidence/results.txt"
  python - "$probe_evidence" "$probe_prefix" <<'PY'
from pathlib import Path
import hashlib, json, subprocess, sys
out, prefix = Path(sys.argv[1]), Path(sys.argv[2]).resolve()
providers = []
for line in (out / 'results.txt').read_text().splitlines():
    if not line.startswith('PROVIDER '):
        continue
    left, name = line.split(' path=', 1)
    path = Path(name).resolve()
    if not path.is_file():
        raise SystemExit('Unknown loaded provider: ' + name)
    symbol = left.split('symbol=', 1)[1]
    if symbol == 'objc_getClass' and prefix not in path.parents:
        raise SystemExit('Wrong runtime DLL loaded: ' + str(path))
    providers.append(dict(symbol=symbol, path=str(path),
                          sha256=hashlib.sha256(path.read_bytes()).hexdigest()))
if sorted(p['symbol'] for p in providers) != ['NSClassFromString', 'objc_getClass']:
    raise SystemExit('Missing or duplicate provider identity')
(out / 'providers.json').write_text(json.dumps(providers, indent=2) + '\n')
PY
  # The manual-retain/release root-class illustration has no Foundation link.
  clang -I"$probe_prefix/include" -O2 -fobjc-runtime=gnustep-2.0 \
    -fno-objc-arc -fexceptions -fobjc-exceptions \
    "$probe_root/Tests/standalone/exception-lifetime-mrc.m" \
    -L"$probe_prefix/lib" -lobjc -lwinpthread -lc++ \
    -o "$probe_prefix/bin/mrc-probe.exe" \
    > "$probe_evidence/mrc-build.log" 2>&1
  env PATH="$probe_prefix/bin:$PATH" "$probe_prefix/bin/mrc-probe.exe" \
    | tee "$probe_evidence/mrc-results.txt"
  objdump -p "$probe_prefix/bin/mrc-probe.exe" > "$probe_evidence/mrc-imports.txt"
  if grep -i 'gnustep-base\|GSPerformance\|xctest' "$probe_evidence/mrc-imports.txt"; then
    echo 'Unexpected Foundation/product/test-framework dependency in MRC probe' >&2
    exit 1
  fi
  python - "$probe_evidence" "$probe_prefix" <<'PY'
from pathlib import Path
import hashlib, json, sys
out, prefix = Path(sys.argv[1]), Path(sys.argv[2]).resolve()
providers = []
for line in (out / 'mrc-results.txt').read_text().splitlines():
    if line.startswith('PROVIDER '):
        left, name = line.split(' path=', 1)
        path = Path(name).resolve()
        if not path.is_file() or prefix not in path.parents:
            raise SystemExit('MRC probe loaded wrong runtime: ' + name)
        providers.append(dict(symbol=left.split('symbol=', 1)[1], path=str(path),
                              sha256=hashlib.sha256(path.read_bytes()).hexdigest()))
if sorted(p['symbol'] for p in providers) != ['objc_getClass', 'objc_retain']:
    raise SystemExit('Missing or duplicate MRC runtime provider')
(out / 'mrc-providers.json').write_text(json.dumps(providers, indent=2) + '\n')
PY
  cp "$probe_prefix/bin/mrc-probe.exe" "$probe_evidence/"
  cp "$probe_prefix/bin/foundation-probe.exe" "$probe_evidence/"
  cp "$probe_prefix/bin/libobjc-4.6.dll" "$probe_evidence/"
  sha256sum "$probe_evidence/foundation-probe.exe" "$probe_evidence/libobjc-4.6.dll" \
    > "$probe_evidence/binary-sha256.txt"
  printf 'SNAPSHOT version=%s source=%s\n' "$probe_version" "$probe_commit"
done
cp "$probe_root/Tests/standalone/exception-lifetime.m" "$probe_out/illustration.m"
cp "$probe_root/Tests/standalone/exception-lifetime-mrc.m" "$probe_out/illustration-mrc.m"
