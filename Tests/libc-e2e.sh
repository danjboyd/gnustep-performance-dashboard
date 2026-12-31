#!/bin/bash
# Tests/libc-e2e.sh - the packaged libc symbol table, end to end, read by
# this tree's gstrace (Tests/libc-symbols-e2e.py), then the AppImage's
# walk-up layout.  One copy, used two ways:
#
#   sourced by Tests/run.sh, which calls libc_e2e when PD_LIBC_SYMBOLS_DIR
#   is set (its pass/fail/skip/check count in the suite's totals);
#
#   bash Tests/libc-e2e.sh --tables DIR [--recipe RECIPE] [--require]
#   run on its own (CI's "libc symbol table e2e" step, inside a mount
#   namespace with the table's libc bound over the runner's).  Needs the
#   gstrace and httpish that Tests/run.sh built.  Exits 1 on any failure;
#   with --require a host libc of another build is a failure, not a skip.

# libc_e2e <tables-dir> [--require]: uses ROOT, OUT, GSTRACE, the caller's
# pass/fail/skip/check and PD_LIBC_RECIPE (default: the x86_64 recipe).
libc_e2e() {
  local tables=$1 require=${2:-} rc walk libc trace
  libc=/lib/$(uname -m)-linux-gnu/libc.so.6
  echo "libc-e2e: $libc is build $(readelf -n "$libc" 2>/dev/null | sed -n 's/.*Build ID: //p')"
  # The walk-up reads the trace the e2e recorded under this libc: the
  # suite's own httpish.gstrace may come from another libc build (the CI
  # runner's, before the step binds the pinned one), which has no table.
  trace="$OUT/libc-e2e-httpish.gstrace"
  rm -rf "$trace"
  python3 "$ROOT/Tests/libc-symbols-e2e.py" --gstrace "$GSTRACE" --httpish "$OUT/httpish" \
    --tables "$tables" ${PD_LIBC_RECIPE:+--recipe "$PD_LIBC_RECIPE"} $require \
    --keep-trace "$trace" >"$OUT/libc-symbols-e2e.log" 2>&1
  rc=$?
  if [ $rc -eq 0 ]; then
    grep -E '^PASS |checks:' "$OUT/libc-symbols-e2e.log"
    pass "libc symbol table: libc frames named from the table, the locator without it"
    # The packaged agent is stripped: the same checks with a stripped copy
    # (GSP_AGENT_PATH), so readers that need the agent's own symbol names
    # fail here at push time, not first in the Release run.
    rm -rf "$OUT/stripped-agent" "$OUT/libc-e2e-stripped.gstrace"
    mkdir -p "$OUT/stripped-agent"
    strip --strip-all -o "$OUT/stripped-agent/libgsperf-agent.so" "$ROOT/Runtime/obj/libgsperf-agent.so" &&
      GSP_AGENT_PATH="$OUT/stripped-agent/libgsperf-agent.so" \
      python3 "$ROOT/Tests/libc-symbols-e2e.py" --gstrace "$GSTRACE" --httpish "$OUT/httpish" \
        --tables "$tables" ${PD_LIBC_RECIPE:+--recipe "$PD_LIBC_RECIPE"} $require \
        --keep-trace "$OUT/libc-e2e-stripped.gstrace" >"$OUT/libc-symbols-e2e-stripped.log" 2>&1
    if [ $? -eq 0 ]; then
      pass "libc symbol table with a stripped agent, as packaged: the same frames and locators"
    else
      cat "$OUT/libc-symbols-e2e-stripped.log"
      fail "libc symbol table with a stripped agent, as packaged"
    fi
    # The AppImage's layout, with GSP_LIBC_SYMBOLS unset: the table in
    # usr/runtime/share (the packager rewrites usr/share), found by gstrace
    # from usr/runtime/bin and by the app from usr/app/<name>.app.
    walk="$OUT/libc-walkup"
    rm -rf "$walk"
    mkdir -p "$walk/usr/runtime/bin" "$walk/usr/runtime/share/gsperformance/libc-symbols" \
             "$walk/usr/app/PerformanceDashboard.app" "$walk/usr/share/applications"
    cp "$tables"/*.tsv "$walk/usr/runtime/share/gsperformance/libc-symbols/"
    cp "$GSTRACE" "$walk/usr/runtime/bin/gstrace-bin"
    cp "$GSTRACE" "$walk/usr/app/PerformanceDashboard.app/PerformanceDashboard"
    walk_info() { env -u GSP_LIBC_SYMBOLS LD_LIBRARY_PATH="$ROOT/GSPerformance/obj:${LD_LIBRARY_PATH:-}" \
                    "$1" info "$trace" 2>/dev/null | grep -c 'libc\.so\.6: [1-9][0-9]* of [0-9]* named from the packaged table'; }
    check "libc symbol table in usr/runtime/share: found from usr/runtime/bin and from usr/app" \
      "[ \$(walk_info '$walk/usr/runtime/bin/gstrace-bin') = 1 ] && [ \$(walk_info '$walk/usr/app/PerformanceDashboard.app/PerformanceDashboard') = 1 ]"
    rm -rf "$walk/usr/runtime/share/gsperformance"
    check "libc symbol table walk-up: without the table, no frames named from it" \
      "[ \$(walk_info '$walk/usr/runtime/bin/gstrace-bin') = 0 ]"
  elif [ $rc -eq 77 ]; then
    skip "libc symbol table e2e: $(tail -1 "$OUT/libc-symbols-e2e.log")"
  else
    cat "$OUT/libc-symbols-e2e.log"
    fail "libc symbol table e2e"
  fi
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  set -u
  tables= require=
  while [ $# -gt 0 ]; do
    case $1 in
      --tables) tables=$2; shift 2 ;;
      --recipe) PD_LIBC_RECIPE=$2; shift 2 ;;
      --require) require=--require; shift ;;
      *) echo "usage: bash Tests/libc-e2e.sh --tables DIR [--recipe RECIPE] [--require]" >&2; exit 2 ;;
    esac
  done
  [ -n "$tables" ] || { echo "libc-e2e: --tables DIR is required" >&2; exit 2; }
  ROOT=$(cd "$(dirname "$0")/.." && pwd)
  OUT=$ROOT/Tests/out
  GSTRACE=$ROOT/Tools/gstrace/obj/gstrace
  FAILED=0 PASSED=0 SKIPPED=0
  pass() { PASSED=$((PASSED + 1)); echo "ok   - $1"; }
  fail() { FAILED=$((FAILED + 1)); echo "FAIL - $1"; }
  skip() { SKIPPED=$((SKIPPED + 1)); echo "skip - $1"; }
  check() { if eval "$2"; then pass "$1"; else fail "$1"; fi; }
  for need in "$GSTRACE" "$OUT/httpish"; do
    [ -e "$need" ] || { echo "libc-e2e: $need is missing; run Tests/run.sh first" >&2; exit 1; }
  done
  libc_e2e "$tables" $require
  echo "libc-e2e: $PASSED passed, $FAILED failed, $SKIPPED skipped"
  [ $FAILED -eq 0 ] && { [ -z "$require" ] || [ $SKIPPED -eq 0 ]; }
  exit $?
fi
