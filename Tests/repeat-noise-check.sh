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
# The slowdown must also measure at least MIN_SLOWDOWN (15%) on the total:
# a 25% slowdown that reads near 0% means the measurement, not the gate,
# failed.  Each record log is checked too: cburn prints its result ("done N"),
# which grows by exactly the slowdown, so a missed slowdown can be told apart
# from an environment variable that never reached the target.
# Prints one line per iteration and a summary; exits 0 only when there are
# no false positives and every slowdown is caught and measured.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
N=${1:-10}
GSTRACE=${2:-$ROOT/Tools/gstrace/obj/gstrace}
CBURN=${3:-$ROOT/Tests/out/cburn}
OUT=${4:-$ROOT/Tests/out/repeat-noise}
FAIL_ABOVE=10
MIN_SLOWDOWN=15
SLOWDOWN=25
mkdir -p "$OUT"

record_set() { # name [env...]
  local name=$1; shift
  "$GSTRACE" record --repeat 5 --instrument time-profiler --force -o "$OUT/$name.gstrace" \
    "$@" --launch "$CBURN" >"$OUT/$name.record.log" 2>&1
}

# The distinct "done" values cburn printed in a record log (warm-up and runs).
done_values() { awk '/^done / {print $2}' "$1" | sort -u; }

false_pos=0 missed=0 errors=0 unmeasured=0 undelivered=0
for i in $(seq 1 "$N"); do
  record_set a || { errors=$((errors + 1)); echo "iteration $i: recording a failed"; continue; }
  record_set b || { errors=$((errors + 1)); echo "iteration $i: recording b failed"; continue; }
  record_set slow --env PD_CBURN_SLOWDOWN_PERCENT=$SLOWDOWN \
    || { errors=$((errors + 1)); echo "iteration $i: recording slow failed"; continue; }
  "$GSTRACE" diff "$OUT/a.gstrace" "$OUT/b.gstrace" --fail-above "$FAIL_ABOVE" >"$OUT/same-$i.txt" 2>&1
  same=$?
  "$GSTRACE" diff "$OUT/a.gstrace" "$OUT/slow.gstrace" --fail-above "$FAIL_ABOVE" >"$OUT/slow-$i.txt" 2>&1
  slow=$?
  [ "$same" = 0 ] || false_pos=$((false_pos + 1))
  [ "$slow" = 1 ] || missed=$((missed + 1))
  total() { awk '/\(total\)$/ {print $1 $2 " +-" $3 $4 " -> " $5 $6 " +-" $7 $8 ", " $12 ", noise " $13; exit}' "$1"; }
  echo "iteration $i: same exit=$same ($(total "$OUT/same-$i.txt")); slowdown exit=$slow ($(total "$OUT/slow-$i.txt"))"
  # Did every slow run do SLOWDOWN% more work than every normal run?
  normal=$(done_values "$OUT/a.record.log"); slowed=$(done_values "$OUT/slow.record.log")
  if [ "$(printf '%s\n' "$normal" | wc -l)" != 1 ] || [ "$(printf '%s\n' "$slowed" | wc -l)" != 1 ] \
     || [ "$(done_values "$OUT/b.record.log")" != "$normal" ] \
     || ! awk -v n="$normal" -v s="$slowed" -v p="$SLOWDOWN" \
          'BEGIN { exit !(n > 0 && s / n > 1 + p / 200 && s / n < 1 + 3 * p / 200) }'; then
    undelivered=$((undelivered + 1))
    echo "iteration $i: the slowdown did not reach every slow run (cburn results: normal [$normal], slow [$slowed])"
  fi
  # A slowdown that is caught must also measure: the total grew MIN_SLOWDOWN% or more.
  pct=$(awk '/\(total\)$/ {sub(/%$/, "", $12); print $12; exit}' "$OUT/slow-$i.txt")
  if ! awk -v x="${pct:-x}" -v m="$MIN_SLOWDOWN" 'BEGIN { exit !(x + 0 == x && x >= m) }'; then
    unmeasured=$((unmeasured + 1))
    echo "iteration $i: the ${SLOWDOWN}% slowdown measured ${pct:-nothing}% (needs ${MIN_SLOWDOWN}% or more);" \
         "if the target did the extra work, the host's CPU speed changed between sets (compare the same-workload change)"
  fi
done
echo "false positives: $false_pos/$N; slowdowns missed: $missed/$N; slowdowns measured under ${MIN_SLOWDOWN}%: $unmeasured/$N;" \
     "slowdown not delivered: $undelivered/$N; recording errors: $errors"
[ "$false_pos" = 0 ] && [ "$missed" = 0 ] && [ "$unmeasured" = 0 ] && [ "$undelivered" = 0 ] && [ "$errors" = 0 ]
