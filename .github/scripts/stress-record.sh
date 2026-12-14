#!/bin/bash
# Record a target many times with one or more agents; keep every failure.
#
#   stress-record.sh OUT RUNS CORE_DIR ARM=AGENT_PATH [ARM=AGENT_PATH...] -- TARGET [ARGS...]
#
# Each arm records TARGET RUNS times with the run.sh httpish options
# (--wall-threads blocked --instrument time-profiler), with GSP_AGENT_PATH
# set to that arm's agent. A run whose log reports a signal or an
# incomplete capture keeps its trace and log as OUT/<arm>-<i>.gstrace and
# OUT/<arm>-<i>.log and is listed in OUT/capture-failures.txt, the layout
# crash-evidence.sh reads; its core stays in CORE_DIR for that script.
# OUT/summary.txt gets one line per arm: "<arm>: <failures>/<runs>".
# A recording times out after 120 seconds (STRESS_RECORD_TIMEOUT can override
# this for harness tests). Preserve live diagnostics before killing its group.
# Nonzero recorder/target exits also count as failures, even without a signal
# or incomplete-capture message. Exits 0 unless setup is wrong: counts are results.
set -u
[ $# -ge 5 ] || { echo "stress-record: missing arguments" >&2; exit 2; }
out=$1 runs=$2 cores=$3
shift 3
arms=()
while [ $# -gt 0 ] && [ "$1" != -- ]; do arms+=("$1"); shift; done
[ "${1:-}" = -- ] || { echo "usage: $0 OUT RUNS CORE_DIR ARM=AGENT... -- TARGET [ARGS...]" >&2; exit 2; }
shift
[ ${#arms[@]} -gt 0 ] && [ $# -gt 0 ] || { echo "stress-record: no arm or no target" >&2; exit 2; }
gstrace=${GSTRACE:-Tools/gstrace/obj/gstrace}
capture=$(dirname "$0")/stress-capture.py
python3 -c 'import os; t = float(os.environ.get("STRESS_RECORD_TIMEOUT", "120")); assert 0 < t < float("inf")' \
  || { echo "stress-record: timeout must be a positive finite number" >&2; exit 2; }
case $runs in ''|*[!0-9]*) echo "stress-record: runs must be a number" >&2; exit 2 ;; esac
mkdir -p "$out" "$cores"
: >"$out/summary.txt"
: >"$out/capture-failures.txt"
: >"$out/crash-executables.tsv"
ulimit -c unlimited
for arm in "${arms[@]}"; do
  name=${arm%%=*} agent=${arm#*=}
  [ -f "$agent" ] || { echo "stress-record: $name: no agent at $agent" >&2; exit 2; }
  fails=0
  for i in $(seq 1 "$runs"); do
    trace="$out/$name-$i.gstrace" log="$out/$name-$i.log"
    rm -rf "$trace"
    echo "stress-record: $name-$i/$runs starting"
    GSP_AGENT_PATH="$agent" python3 "$capture" "$out" "$name-$i" "$cores" -- \
      "$gstrace" record --output "$trace" --wall-threads blocked \
      --instrument time-profiler --launch "$@" >"$log" 2>&1
    status=$?
    if [ "$status" -ne 0 ] || grep -q -E 'signal|capture incomplete' "$log"; then
      fails=$((fails + 1))
      # The watchdog registers a timeout BEFORE collecting diagnostics.
      grep -Fqx -- "$name-$i" "$out/capture-failures.txt" \
        || echo "$name-$i" >>"$out/capture-failures.txt"
      echo "stress-record: $name-$i/$runs failed (exit $status)"
    else
      rm -rf "$trace" "$log"
      echo "stress-record: $name-$i/$runs complete"
    fi
  done
  echo "$name: $fails/$runs" | tee -a "$out/summary.txt"
done
exit 0
