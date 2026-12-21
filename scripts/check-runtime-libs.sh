#!/bin/bash
# scripts/check-runtime-libs.sh RUNTIME - check the GNUstep libraries a local
# package bundles from the gnustep-cli install (GNUSTEP_CLI_ROOT).
#
# RUNTIME is the payload's usr/runtime.  Every library must have a GNU build
# ID, and each must name the same compiler in its .comment section as
# libgnustep-base: a library rebuilt or replaced outside the toolchain (for
# example by another project's make install) fails here instead of crashing
# the packaged app at activation or quit.  Run by package-linux.sh for local
# packages; the custom-toolchain path checks its own lock instead.
set -u

die() { echo "check-runtime-libs: $*" >&2; exit 1; }
[ $# -eq 1 ] && [ -d "$1" ] || die "usage: check-runtime-libs.sh RUNTIME"
runtime=$1
source_root=${GNUSTEP_CLI_ROOT:-the gnustep-cli install}

build_id() { readelf -n "$1" 2>/dev/null | sed -n 's/^ *Build ID: *//p' | head -1; }
compiler() { readelf -p .comment "$1" 2>/dev/null | grep -o '[^]]*clang version .*' | sed 's/^ *//' | sort -u | head -1; }

reference=$runtime/lib/libgnustep-base.so.1.32
[ -f "$reference" ] || die "no libgnustep-base.so.1.32 under $runtime/lib"
# Base 1.32 (base-1_32_0) changed the soname: any other libgnustep-base
# soname beside it is a stale library from an older SDK.
for stale in "$runtime"/lib/libgnustep-base.so.*; do
  case ${stale##*/} in libgnustep-base.so.1.32|libgnustep-base.so.1.32.*) ;;
    *) [ -e "$stale" ] && die "stale ${stale##*/} under $runtime/lib (staged from $source_root): the SDK's Base is 1.32";;
  esac
done
want=$(compiler "$reference")
[ -n "$want" ] || die "libgnustep-base.so.1.32 names no clang compiler in its .comment section"

for lib in lib/libgnustep-base.so.1.32 lib/libgnustep-gui.so.0.32 lib/libobjc.so.4.6 lib/libdispatch.so \
           System/Library/Bundles/libgnustep-back-032.bundle/libgnustep-back-032; do
  file=$runtime/$lib
  [ -f "$file" ] || die "the package has no $lib"
  [ -n "$(build_id "$file")" ] ||
    die "no build ID for the package's $(basename "$lib") (staged from $source_root): rebuilt or replaced outside the toolchain?"
  got=$(compiler "$file")
  [ "$got" = "$want" ] ||
    die "$(basename "$lib") (staged from $source_root) was built by \"${got:-no clang}\", libgnustep-base by \"$want\": rebuilt or replaced outside the toolchain?"
done
echo "check-runtime-libs: GNUstep libraries have build IDs and one compiler ($want)"
