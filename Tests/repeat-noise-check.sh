#!/bin/bash
# Tests/repeat-noise-check.sh - deterministic paired gate controls, with live
# bench/record coverage and sequential sets kept as host-variation evidence.
#
#   bash Tests/repeat-noise-check.sh [iterations] [gstrace] [cburn] [outdir]
#
# Each iteration gates fixed CPU sample inputs with known pair differences,
# through the real reader/comparison CLI. Matched, fixed 25%, below/above 10%
# and high-noise 25% controls exercise the unchanged product thresholds.
# Two live `gstrace bench` runs (5 abba pairs, one warm-up pair) separately
# prove capture, pair metadata and delivery of the 25% busy-loop slowdown.
# Their timing/noise gate outcomes are evidence, never test assertions: even
# a delivered 25% workload can be rejected as too noisy on a variable host.
# cburn prints its result ("done N"), which grows by exactly the slowdown, so
# each bench's output also shows whether the slowdown reached every slowed
# run and no other: a missed slowdown can be told apart from an environment
# variable that never reached the target.
#
# Evidence only, not gated: it also records two cburn run sets and a slowed
# set one after the other (record --repeat 5) and diffs them.  Drift between
# sequential sets (heat, frequency scaling, other load) is not cancelled
# there: on a laptop on the powersave governor two sets of the same workload
# differed by 19.4% and the 25% slowdown read -10.2%.  Those lines show how
# much this host drifts; only a recording error there fails the check.
# Exits 0 only when deterministic gate controls, live capture/pair metadata
# and slowdown delivery all pass.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
N=${1:-10}
GSTRACE=${2:-$ROOT/Tools/gstrace/obj/gstrace}
CBURN=${3:-$ROOT/Tests/out/cburn}
OUT=${4:-$ROOT/Tests/out/repeat-noise}
FAIL_ABOVE=10
MIN_SLOWDOWN=15
SLOWDOWN=25
PAIRS=5
WARMUP=1
mkdir -p "$OUT"

bench() { # name after-command...  (before is always plain cburn)
  local name=$1; shift
  "$GSTRACE" bench --pairs "$PAIRS" --warmup "$WARMUP" --order abba --instrument time-profiler \
    --kind cpu --fail-above "$FAIL_ABOVE" --force --output "$OUT/bench-$name" \
    -- "$CBURN" --vs "$@" >"$OUT/bench-$name.txt" 2>"$OUT/bench-$name.err"
}

record_set() { # name [env...]
  local name=$1; shift
  "$GSTRACE" record --repeat 5 --instrument time-profiler --force -o "$OUT/$name.gstrace" \
    "$@" --launch "$CBURN" >"$OUT/$name.record.log" 2>&1
}

# "<count> <value>" for each distinct result cburn printed, smallest first.
done_counts() { awk '/^done / {print $2}' "$1" | sort -g | uniq -c | awk '{print $1, $2}'; }
# The total row of a comparison: "before +-MAD -> after +-MAD, change%, noise n".
total() { awk '/\(total\)$/ {print $1 $2 " +-" $3 $4 " -> " $5 $6 " +-" $7 $8 ", " $12 ", noise " $13; exit}' "$1"; }
total_pct() { awk '/\(total\)$/ {sub(/%$/, "", $12); print $12; exit}' "$1"; }

runs=$((2 * (PAIRS + WARMUP)))
false_pos=0 missed=0 errors=0 unmeasured=0 undelivered=0 gate_failures=0
for i in $(seq 1 "$N"); do
  if ! python3 "$ROOT/Tests/paired-cpu-gate-checks.py" "$GSTRACE" "$OUT/gate-fixtures" \
      >"$OUT/gate-$i.log" 2>&1; then
    gate_failures=$((gate_failures + 1))
  fi
  cat "$OUT/gate-$i.log"
  bench same "$CBURN"; same=$?
  bench slow /usr/bin/env PD_CBURN_SLOWDOWN_PERCENT=$SLOWDOWN "$CBURN"; slow=$?
  case $same in 0) ;; 1) false_pos=$((false_pos + 1)) ;;
    *) errors=$((errors + 1)); echo "iteration $i: bench same exited $same (see bench-same.err)" ;; esac
  case $slow in 1) ;; 0) missed=$((missed + 1)) ;;
    *) errors=$((errors + 1)); echo "iteration $i: bench slow exited $slow (see bench-slow.err)" ;; esac
  echo "iteration $i: bench same exit=$same ($(total "$OUT/bench-same.txt")); bench slowdown exit=$slow ($(total "$OUT/bench-slow.txt"))"
  for side in same slow; do
    if ! grep -Fq 'Paired comparison (gstrace bench): 5 pairs' "$OUT/bench-$side.txt" \
       || ! grep -Fq 'Paired: 5 usable pairs' "$OUT/bench-$side.err" \
       || ! awk '/\(total\)$/ { if ($1 + 0 > 0 && $5 + 0 > 0) ok = 1 }
                 END { exit !ok }' "$OUT/bench-$side.txt"; then
      errors=$((errors + 1))
      echo "iteration $i: $side bench needs all 5 usable pairs and nonzero CPU samples"
    fi
  done

  # Same: every run printed one result.  Slow: half the runs printed that
  # result and the other half SLOWDOWN% more.
  same_counts=$(done_counts "$OUT/bench-same.txt"); slow_counts=$(done_counts "$OUT/bench-slow.txt")
  if ! awk -v same="$same_counts" -v slow="$slow_counts" -v runs="$runs" -v p="$SLOWDOWN" 'BEGIN {
         if (split(same, s, /[ \n]/) != 2 || s[1] != runs) exit 1
         if (split(slow, w, /[ \n]/) != 4 || w[1] != runs / 2 || w[3] != runs / 2 || w[2] != s[2]) exit 1
         exit !(s[2] > 0 && w[4] / s[2] > 1 + p / 200 && w[4] / s[2] < 1 + 3 * p / 200) }'; then
    undelivered=$((undelivered + 1))
    echo "iteration $i: the slowdown did not reach exactly the slowed runs (cburn results as count value:" \
         "same [$(echo $same_counts)], slow [$(echo $slow_counts)], want $runs and $((runs / 2))+$((runs / 2)))"
  fi
  pct=$(total_pct "$OUT/bench-slow.txt")
  if ! awk -v x="${pct:-x}" -v m="$MIN_SLOWDOWN" 'BEGIN { exit !(x + 0 == x && x >= m) }'; then
    unmeasured=$((unmeasured + 1))
    echo "iteration $i: live ${SLOWDOWN}% slowdown measured ${pct:-nothing}% (below ${MIN_SLOWDOWN}%; evidence only)"
  fi

  # Evidence only: sequential sets on the same host.
  if record_set a && record_set b && record_set seq-slow --env PD_CBURN_SLOWDOWN_PERCENT=$SLOWDOWN; then
    "$GSTRACE" diff "$OUT/a.gstrace" "$OUT/b.gstrace" --fail-above "$FAIL_ABOVE" >"$OUT/seq-same-$i.txt" 2>&1
    seq_same=$?
    "$GSTRACE" diff "$OUT/a.gstrace" "$OUT/seq-slow.gstrace" --fail-above "$FAIL_ABOVE" >"$OUT/seq-slow-$i.txt" 2>&1
    seq_slow=$?
    echo "iteration $i: sequential sets (evidence, not gated): same exit=$seq_same ($(total "$OUT/seq-same-$i.txt"));" \
         "slowdown exit=$seq_slow ($(total "$OUT/seq-slow-$i.txt"))"
  else
    errors=$((errors + 1)); echo "iteration $i: recording a sequential set failed (see *.record.log)"
  fi
done
echo "live statistical observations (not gated): false positives: $false_pos/$N; slowdowns missed: $missed/$N; slowdowns measured under ${MIN_SLOWDOWN}%: $unmeasured/$N;" \
     "slowdown not delivered: $undelivered/$N; errors: $errors"
echo "deterministic CPU gate failures: $gate_failures/$N"
[ "$gate_failures" = 0 ] && [ "$undelivered" = 0 ] && [ "$errors" = 0 ]
