#!/bin/bash
# Tests/runtime-libs-checks.sh OUTDIR - scripts/check-runtime-libs.sh against
# a fake package runtime: five stand-in shared objects with the bundled
# libraries' names, built by one compiler with build IDs.  The check must
# pass that tree, then name the file when libgnustep-gui loses its build ID
# and when its .comment names another compiler (the B3 crash's library had
# both).  Prints one line per case; exits nonzero if any case is wrong.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
OUT=${1:?usage: runtime-libs-checks.sh OUTDIR}/runtime-libs
CC=${CC:-cc}
CHECK=$ROOT/scripts/check-runtime-libs.sh
rm -rf "$OUT"; mkdir -p "$OUT"
failed=0

make_runtime() { # dir
  local dir=$1 lib
  mkdir -p "$dir/lib" "$dir/System/Library/Bundles/libgnustep-back-032.bundle"
  printf 'int stand_in(void) { return 0; }\n' >"$OUT/stand-in.c"
  for lib in lib/libgnustep-base.so.1.32 lib/libgnustep-gui.so.0.32 lib/libobjc.so.4.6 lib/libdispatch.so \
             System/Library/Bundles/libgnustep-back-032.bundle/libgnustep-back-032; do
    "$CC" -shared -fPIC -Wl,--build-id "$OUT/stand-in.c" -o "$dir/$lib" || return 1
  done
}

expect() { # name want-rc message-pattern dir
  local got rc
  got=$(bash "$CHECK" "$4" 2>&1); rc=$?
  if [ $rc = "$2" ] && printf '%s\n' "$got" | grep -q -- "$3"; then
    echo "PASS $1"
  else
    echo "FAIL $1: rc $rc, output: $got"; failed=1
  fi
}

make_runtime "$OUT/good" || { echo "FAIL could not build the stand-in libraries"; exit 1; }
# The stand-ins carry the build compiler's .comment; the check needs a clang
# line in libgnustep-base, so give every stand-in the same one when the
# compiler is not clang.
if ! readelf -p .comment "$OUT/good/lib/libgnustep-base.so.1.32" | grep -q 'clang version'; then
  printf 'clang version 0.0.0 (stand-in)\0' >"$OUT/comment-ref"
  for f in $(find "$OUT/good" -type f); do
    objcopy --remove-section .comment --add-section .comment="$OUT/comment-ref" "$f" || exit 1
  done
fi
expect "one compiler with build IDs passes" 0 "have build IDs and one compiler" "$OUT/good"

cp -a "$OUT/good" "$OUT/no-id"
objcopy --remove-section .note.gnu.build-id "$OUT/no-id/lib/libgnustep-gui.so.0.32" || exit 1
expect "libgnustep-gui without a build ID is refused by name" 1 \
  "no build ID for the package's libgnustep-gui.so.0.32" "$OUT/no-id"

cp -a "$OUT/good" "$OUT/other-cc"
printf 'clang version 21.0.0 (https://github.com/swiftlang/llvm-project.git 944ef77b)\0' >"$OUT/comment-other"
objcopy --remove-section .comment --add-section .comment="$OUT/comment-other" \
  "$OUT/other-cc/lib/libgnustep-gui.so.0.32" || exit 1
expect "libgnustep-gui from another compiler is refused with both compilers" 1 \
  'libgnustep-gui.so.0.32 (staged from .*) was built by "clang version 21.0.0' "$OUT/other-cc"

cp -a "$OUT/good" "$OUT/missing"
rm "$OUT/missing/lib/libobjc.so.4.6"
expect "a missing library is refused by name" 1 "the package has no lib/libobjc.so.4.6" "$OUT/missing"

# Base 1.32 changed the soname: a stale 1.31 Base beside it, or in its
# place, is refused.
cp -a "$OUT/good" "$OUT/stale-base"
cp "$OUT/stale-base/lib/libgnustep-base.so.1.32" "$OUT/stale-base/lib/libgnustep-base.so.1.31"
expect "a stale libgnustep-base.so.1.31 beside 1.32 is refused" 1 \
  "stale libgnustep-base.so.1.31 under" "$OUT/stale-base"
cp -a "$OUT/good" "$OUT/old-base"
mv "$OUT/old-base/lib/libgnustep-base.so.1.32" "$OUT/old-base/lib/libgnustep-base.so.1.31"
expect "a package with only libgnustep-base.so.1.31 is refused" 1 \
  "no libgnustep-base.so.1.32 under" "$OUT/old-base"

exit $failed
