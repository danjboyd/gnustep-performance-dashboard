#!/bin/sh
set -eu
out=$1
mkdir -p "$out"
flags=$(gnustep-config --objc-flags | sed 's/-MMD//; s/-MP//')
for mode in mrc arc; do
  arcflags=-fno-objc-arc
  if [ "$mode" = arc ]; then arcflags='-fobjc-arc -fobjc-arc-exceptions'; fi
  for optimization in 0 2; do
    clang $flags -DHAVE_MODE_T $arcflags -g "-O$optimization" \
      Tests/diagnostics/exception-finally-probe.m \
      -o "$out/finally-$mode-o$optimization.exe" $(gnustep-config --base-libs)
  done
done
