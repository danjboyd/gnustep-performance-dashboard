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
# Exits 0 unless the setup is wrong: the counts are the result.
set -u
out=$1 runs=$2 cores=$3
shift 3
arms=()
while [ $# -gt 0 ] && [ "$1" != -- ]; do arms+=("$1"); shift; done
[ "${1:-}" = -- ] || { echo "usage: $0 OUT RUNS CORE_DIR ARM=AGENT... -- TARGET [ARGS...]" >&2; exit 2; }
shift
[ ${#arms[@]} -gt 0 ] && [ $# -gt 0 ] || { echo "stress-record: no arm or no target" >&2; exit 2; }
gstrace=${GSTRACE:-Tools/gstrace/obj/gstrace}
mkdir -p "$out" "$cores"
: >"$out/summary.txt"
ulimit -c unlimited
for arm in "${arms[@]}"; do
  name=${arm%%=*} agent=${arm#*=}
  [ -f "$agent" ] || { echo "stress-record: $name: no agent at $agent" >&2; exit 2; }
  fails=0
  for i in $(seq 1 "$runs"); do
    trace="$out/$name-$i.gstrace" log="$out/$name-$i.log"
    rm -rf "$trace"
    GSP_AGENT_PATH="$agent" "$gstrace" record --output "$trace" --wall-threads blocked \
      --instrument time-profiler --launch "$@" >"$log" 2>&1
    if grep -q -E 'signal|capture incomplete' "$log"; then
      fails=$((fails + 1))
      echo "$name-$i" >>"$out/capture-failures.txt"
    else
      rm -rf "$trace" "$log"
    fi
  done
  echo "$name: $fails/$runs" | tee -a "$out/summary.txt"
done
exit 0
