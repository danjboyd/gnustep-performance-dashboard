#!/bin/bash
# .github/scripts/libc-e2e-ci.sh - CI's x86_64 libc symbol table e2e.
#
#   libc-e2e-ci.sh key     print the cache key: both pinned .deb sha256s
#   libc-e2e-ci.sh stage   verify the two pinned Debian .debs (fetched from
#                          snapshot.debian.org when not cached), extract the
#                          libc6 runtime, build the A5 table with the recipe's
#                          builder, verify the table against the review record
#                          and the libc's build ID; only then write
#                          PD_LIBC_SYMBOLS_DIR and PD_LIBC_RUNTIME_DIR to
#                          $GITHUB_ENV.  Any mismatch exits 1: no fallback.
#   libc-e2e-ci.sh run     in a private mount namespace (this step only), bind
#                          the deb13u6 glibc libraries over the runner's, drop
#                          back to the runner user and run
#                          Tests/libc-e2e.sh --require.
#
# Pins: packaging/linux/libc-symbols.json (libc6-dbg, the recipe the review
# record names) and packaging/linux/ci-libc-runtime.json (libc6, CI only).
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
DEBS=${PD_LIBC_DEBS:-$ROOT/out/ci-libc-debs}
WORK=${PD_LIBC_WORK:-$ROOT/out/ci-libc}
RECIPE=$ROOT/packaging/linux/libc-symbols.json
RUNTIME=$ROOT/packaging/linux/ci-libc-runtime.json

pin() {   # pin <json> <field>: package.<field>
  python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["package"][sys.argv[2]])' "$1" "$2"
}

fetch_verified() {   # fetch_verified <json> <url-field>
  local file sha size url got
  file=$(pin "$1" file) sha=$(pin "$1" sha256) size=$(pin "$1" size) url=$(pin "$1" "$2")
  mkdir -p "$DEBS"
  if [ ! -f "$DEBS/$file" ]; then
    echo "libc-e2e-ci: fetching $url"
    curl -fsSL --retry 3 --retry-delay 5 -o "$DEBS/$file.part" "$url"
    mv "$DEBS/$file.part" "$DEBS/$file"
  fi
  got=$(sha256sum "$DEBS/$file" | cut -d' ' -f1)
  if [ "$got" != "$sha" ] || [ "$(stat -c %s "$DEBS/$file")" != "$size" ]; then
    echo "libc-e2e-ci: $file is sha256 $got ($(stat -c %s "$DEBS/$file") bytes), pinned $sha ($size bytes)" >&2
    exit 1
  fi
  echo "libc-e2e-ci: $file sha256 $got, $size bytes (pinned)"
}

case ${1:-} in
  key)
    echo "libc-debs-$(pin "$RECIPE" sha256)-$(pin "$RUNTIME" sha256)"
    ;;
  stage)
    fetch_verified "$RECIPE" fallbackURL
    fetch_verified "$RUNTIME" url
    rm -rf "$WORK"; mkdir -p "$WORK"
    dpkg-deb -x "$DEBS/$(pin "$RUNTIME" file)" "$WORK/runtime"
    libc=$WORK/runtime/usr/lib/x86_64-linux-gnu/libc.so.6
    want=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["buildId"])' "$RUNTIME")
    got=$(readelf -n "$libc" | sed -n 's/.*Build ID: //p')
    if [ "$got" != "$want" ]; then
      echo "libc-e2e-ci: extracted libc.so.6 is build $got, pinned $want" >&2
      exit 1
    fi
    echo "libc-e2e-ci: extracted libc.so.6 build ID $got (pinned)"
    python3 "$ROOT/packaging/linux/build-libc-symbols.py" --recipe "$RECIPE" --work "$WORK/build" \
      --output "$WORK/tables" --receipt "$WORK/tables/build-receipt.json" \
      --deb "$DEBS/$(pin "$RECIPE" file)" --libc "$libc"
    rm -rf "$WORK/build"
    # The table must be the one the review record names (as the CSD
    # review phase checks it, .github/scripts/csd-review-container.sh).
    python3 - "$WORK/tables" "$ROOT" "$want" <<'PDEOF'
import hashlib, json, sys
from pathlib import Path
out, repo, build = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3]
inputs = json.loads((repo / 'packaging/linux/csd-ci-inputs.json').read_text())
reviewed = json.loads((repo / inputs['reviewInputs']).read_text()).get('libcSymbols')
if reviewed is None:
    sys.exit('libc-e2e-ci: the review record has no libcSymbols entry')
if reviewed['buildId'] != build:
    sys.exit('libc-e2e-ci: the review record names build %s, the runtime pin %s' % (reviewed['buildId'], build))
table = out / (reviewed['buildId'] + '.tsv')
built = (hashlib.sha256(table.read_bytes()).hexdigest(), table.stat().st_size)
expected = (reviewed['table']['sha256'], reviewed['table']['size'])
if built != expected:
    sys.exit('libc-e2e-ci: built %s (%d bytes), reviewed %s (%d bytes)' % (*built, *expected))
print('libc-e2e-ci: table %s, sha256 %s, %d bytes, %d rows (review record %s)'
      % (table.name, built[0], built[1], reviewed['table']['rows'], inputs['reviewInputs']))
PDEOF
    if [ -n "${GITHUB_ENV:-}" ]; then
      { echo "PD_LIBC_SYMBOLS_DIR=$WORK/tables"; echo "PD_LIBC_RUNTIME_DIR=$WORK/runtime"; } >>"$GITHUB_ENV"
    fi
    ;;
  run)
    : "${PD_LIBC_SYMBOLS_DIR:?stage first}" "${PD_LIBC_RUNTIME_DIR:?stage first}"
    # Bind every glibc library the .deb ships over the runner's copy of the
    # same name, so libc, ld.so, libm and the rest are one build.
    binds=
    for lib in "$PD_LIBC_RUNTIME_DIR"/usr/lib/x86_64-linux-gnu/*.so*; do
      target=$(readlink -f "/lib/x86_64-linux-gnu/$(basename "$lib")" 2>/dev/null || true)
      [ -n "$target" ] && [ -f "$target" ] && binds="$binds $lib=$target"
    done
    want=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["buildId"])' "$RUNTIME")
    # sudo drops LD_* even with -E; pass the GNUstep library path explicitly.
    sudo -E env "PATH=$PATH" "LD_LIBRARY_PATH=${LD_LIBRARY_PATH:-}" PD_BINDS="$binds" PD_BUILD_ID="$want" \
      PD_UID="$(id -u)" PD_GID="$(id -g)" \
      unshare --mount --propagation private -- /bin/bash -c '
        set -eu
        # Both libc.so.6 and ld-linux-x86-64.so.2 must be bound: an empty or
        # partial list (another path layout) would leave the runner glibc.
        n=0 libc=no ldso=no
        for pair in $PD_BINDS; do
          mount --bind "${pair%%=*}" "${pair#*=}"; n=$((n + 1))
          case ${pair%%=*} in */libc.so.6) libc=yes ;; */ld-linux-x86-64.so.2) ldso=yes ;; esac
        done
        if [ $n -lt 2 ] || [ $libc != yes ] || [ $ldso != yes ]; then
          echo "libc-e2e-ci: bound $n glibc libraries (libc.so.6: $libc, ld-linux-x86-64.so.2: $ldso); both are required" >&2
          exit 1
        fi
        got=$(readelf -n /lib/x86_64-linux-gnu/libc.so.6 | sed -n "s/.*Build ID: //p")
        if [ "$got" != "$PD_BUILD_ID" ]; then
          echo "libc-e2e-ci: after the binds libc.so.6 is build ${got:-unknown}, pinned $PD_BUILD_ID" >&2
          exit 1
        fi
        echo "libc-e2e-ci: bound $n glibc libraries (libc.so.6 and ld-linux-x86-64.so.2 among them);" \
          "libc.so.6 is now build $got (pinned)"
        exec setpriv --reuid="$PD_UID" --regid="$PD_GID" --init-groups \
          bash "'"$ROOT"'/Tests/libc-e2e.sh" --tables "$PD_LIBC_SYMBOLS_DIR" --require'
    ;;
  *)
    echo "usage: libc-e2e-ci.sh key|stage|run" >&2; exit 2 ;;
esac
