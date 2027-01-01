#!/bin/sh
# Hosted CI only. Build isolated runtimes; never install or replace the SDK.
set -eu
out=$1
mkdir -p "$out"
git clone --quiet https://github.com/gnustep/libobjc2.git "$out/source"
for pair in v2.3:e877e782fb965c4e870d2ecf6aff58dddc6290ae master:82affec66250e86bb204b41e1bf9a6a6aecbf022; do
  name=${pair%%:*}
  revision=${pair#*:}
  git -C "$out/source" checkout --quiet --detach "$revision"
  test "$(git -C "$out/source" rev-parse HEAD)" = "$revision"
  # Match the SDK import name so Windows actually loads the isolated DLL.
  runtime_name=objc
  case "$(uname -s)" in MINGW*|MSYS*) runtime_name=objc-4.6;; esac
  cmake -S "$out/source" -B "$out/build-$name" -G Ninja \
    -DCMAKE_C_COMPILER=clang -DCMAKE_CXX_COMPILER=clang++ \
    -DCMAKE_OBJC_COMPILER=clang -DCMAKE_OBJCXX_COMPILER=clang++ \
    -DCMAKE_BUILD_TYPE=RelWithDebInfo -DTESTS=OFF -DLIBOBJC_NAME="$runtime_name"
  cmake --build "$out/build-$name" --parallel 2
  flags=$(gnustep-config --objc-flags | sed 's/-MMD//; s/-MP//')
  for mode in mrc arc; do
    arcflags=-fno-objc-arc
    if [ "$mode" = arc ]; then arcflags='-fobjc-arc -fobjc-arc-exceptions'; fi
    extra=-ldl
    case "$(uname -s)" in MINGW*|MSYS*) extra=;; esac
    for opt in 0 2; do
      bin="$out/results-$name/$mode-o$opt"
      mkdir -p "$bin"
      clang $flags -DHAVE_MODE_T $arcflags -g "-O$opt" \
        Tests/diagnostics/minimal-rethrow.m -o "$bin/probe.exe" \
        $(gnustep-config --base-libs) $extra
    done
  done
  python3 Tests/diagnostics/minimal-rethrow.py --build "$out/build-$name" \
    --output "$out/results-$name" --revision "$revision"
done
