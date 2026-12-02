#!/bin/bash
# Tests/repeat-noise-check.sh - false-positive rate and negative control for
# `record --repeat` + run-set `diff --fail-above`.
#
#   bash Tests/repeat-noise-check.sh [iterations] [gstrace] [cburn] [outdir]
#
# Each iteration records two independent cburn run sets (--repeat 5, default
# warm-up) and diffs them with --fail-above 10: that must pass (a fail is a
# false positive).  It also records a set with a 25% busy-loop slowdown
# (PD_CBURN_SLOWDOWN_PERCENT=25), which must fail with exit 1 at the same
# threshold.  10% rather than 5%: sets recorded one after the other drift
# (up to 3.8% on a quiet development host, more on shared CI runners), and
# drift between sets is not part of the noise model.
# Prints one line per iteration and a summary; exits 0 only when there are
# no false positives and every slowdown is caught.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
N=${1:-10}
GSTRACE=${2:-$ROOT/Tools/gstrace/obj/gstrace}
CBURN=${3:-$ROOT/Tests/out/cburn}
OUT=${4:-$ROOT/Tests/out/repeat-noise}
FAIL_ABOVE=10
mkdir -p "$OUT"

record_set() { # name [env...]
  local name=$1; shift
  "$GSTRACE" record --repeat 5 --instrument time-profiler --force -o "$OUT/$name.gstrace" \
    "$@" --launch "$CBURN" >"$OUT/$name.record.log" 2>&1
}

false_pos=0 missed=0 errors=0
for i in $(seq 1 "$N"); do
  record_set a || { errors=$((errors + 1)); echo "iteration $i: recording a failed"; continue; }
  record_set b || { errors=$((errors + 1)); echo "iteration $i: recording b failed"; continue; }
  record_set slow --env PD_CBURN_SLOWDOWN_PERCENT=25 \
    || { errors=$((errors + 1)); echo "iteration $i: recording slow failed"; continue; }
  "$GSTRACE" diff "$OUT/a.gstrace" "$OUT/b.gstrace" --fail-above "$FAIL_ABOVE" >"$OUT/same-$i.txt" 2>&1
  same=$?
  "$GSTRACE" diff "$OUT/a.gstrace" "$OUT/slow.gstrace" --fail-above "$FAIL_ABOVE" >"$OUT/slow-$i.txt" 2>&1
  slow=$?
  [ "$same" = 0 ] || false_pos=$((false_pos + 1))
  [ "$slow" = 1 ] || missed=$((missed + 1))
  total() { awk '/\(total\)$/ {print $1 $2 " +-" $3 $4 " -> " $5 $6 " +-" $7 $8 ", " $12 ", noise " $13; exit}' "$1"; }
  echo "iteration $i: same exit=$same ($(total "$OUT/same-$i.txt")); slowdown exit=$slow ($(total "$OUT/slow-$i.txt"))"
done
echo "false positives: $false_pos/$N; slowdowns missed: $missed/$N; recording errors: $errors"
[ "$false_pos" = 0 ] && [ "$missed" = 0 ] && [ "$errors" = 0 ]
