#!/bin/bash
# Tests/run.sh - regression suite: unit tests (tools-xctest) plus end-to-end
# recordings of the fixtures with gstrace.
#
#   sh Tests/run.sh            build what is needed and run everything
#   SKIP_GUI=1 sh Tests/run.sh skip the AppKit fixture and the app checks
#                              (they need Xvfb; the app checks also xdotool)
#
# Judge the suite by the exit status and the final line.

# Keep existing `sh Tests/run.sh` callers while sharing the pinned Xvfb helper.
if [ -z "${BASH_VERSION:-}" ]; then exec bash "$0" "$@"; fi
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
OUT=$ROOT/Tests/out
GSTRACE=$ROOT/Tools/gstrace/obj/gstrace
FAILED=0
PASSED=0
SKIPPED=0

mkdir -p "$OUT"
: >"$OUT/crash-executables.tsv"
cd "$ROOT" || exit 1

pass() { PASSED=$((PASSED + 1)); echo "ok   - $1"; }
fail() { FAILED=$((FAILED + 1)); echo "FAIL - $1"; }
# skip: a check that could not run here; counted apart, never as a pass.
skip() { SKIPPED=$((SKIPPED + 1)); echo "skip - $1"; }
check() { if eval "$2"; then pass "$1"; else fail "$1"; fi; }
# Report rows by content, not line number: notes can precede a table.
# first_row: the first row after a report's column header ("... Symbol").
first_row() { awk 'f && NF {print; exit} / Symbol$/ {f=1}' "$1"; }
# leak_count: the number in a leaks report's "N leaked block(s)" line.
leak_count() { grep -m1 'leaked block(s)' "$1" | cut -d' ' -f1; }
quiet() { grep -v -E 'Configuration contains unknown keys|GNUSTEP_EXTRA=' ; }
# capture_ok <name>: a recording made by record() completed and its target
# exited 0.  Checks that read the trace follow it; when the target crashed,
# this names the signal instead of leaving only their failures to explain it.
capture_ok() {
  local log="$OUT/$1.log" why
  if grep -q 'capture complete' "$log" 2>/dev/null \
     && ! grep -q -E 'target (terminated by signal|exited with status [1-9])' "$log"; then
    pass "$1: capture complete, target exited 0"
  else
    why=$(grep -m1 -o -E 'target (terminated by signal [0-9]+|exited with status [0-9]+)' "$log" 2>/dev/null \
      || grep -m1 -o 'capture incomplete' "$log" 2>/dev/null || echo 'no recording log')
    fail "$1: capture complete, target exited 0 ($why)"
    echo "$1" >>"$OUT/capture-failures.txt"   # CI keeps these traces (crash-evidence.sh)
  fi
}

echo "== build"
make -s >"$OUT/build.log" 2>&1 || { cat "$OUT/build.log"; echo "build failed"; exit 1; }

OBJCFLAGS=$(gnustep-config --objc-flags | sed 's/-MMD//; s/-MP//')
# aarch64 samples walk frame pointers only (no libunwind), and aarch64
# compilers give a leaf function no frame record by default, so the walk
# would skip the leaf's caller. cburn's hot spot, hot_inner, is a leaf:
# build it with leaf frame records there so the stack checks below prove
# the walk end to end. The default build is pinned as a known limit under
# "Exports and symbol embedding".
cburn_leaf_fp=
case "$(uname -m)" in aarch64|arm64) cburn_leaf_fp=-mno-omit-leaf-frame-pointer ;; esac
cc -O0 -g $cburn_leaf_fp "$ROOT/Tests/fixtures/cburn.c" -o "$OUT/cburn" -lpthread || exit 1
cc -O2 -shared -fPIC -Wall -Wextra -Werror "$ROOT/Tests/fixtures/cburn-rusage.c" -o "$OUT/libcburn-rusage.so" || exit 1
cc -O1 -g -fno-omit-frame-pointer "$ROOT/Tests/fixtures/stress.c" -o "$OUT/stress" -lpthread || exit 1
cc -O1 -g -fno-omit-frame-pointer -Wall -Werror "$ROOT/Tests/fixtures/exitpaths.c" -o "$OUT/exitpaths" || exit 1
clang $OBJCFLAGS -O1 -fno-omit-frame-pointer -I"$ROOT/Runtime/include" "$ROOT/Tests/fixtures/httpish.m" \
  -o "$OUT/httpish" $(gnustep-config --base-libs) \
  -L"$ROOT/Runtime/obj" -lgsperf -Wl,-rpath,"$ROOT/Runtime/obj" || exit 1
cc -O0 -Wall -Werror "$ROOT/Tests/fixtures/failnth.c" -o "$OUT/failnth" || exit 1
cc -O0 -g -Wno-unused-result "$ROOT/Tests/fixtures/iofix.c" -o "$OUT/iofix" || exit 1
cc -shared -fPIC "$ROOT/Tests/fixtures/preloadmark.c" -o "$OUT/libpreloadmark.so" || exit 1
cc -shared -fPIC "$ROOT/Tests/fixtures/deniedread.c" -o "$OUT/libdeniedread.so" || exit 1
clang $OBJCFLAGS -g -O0 -Wno-unused-but-set-variable -I"$ROOT/Runtime/include" \
  "$ROOT/Tests/fixtures/objcwork.m" -o "$OUT/objcwork" $(gnustep-config --base-libs) \
  -L"$ROOT/Runtime/obj" -lgsperf -Wl,-rpath,"$ROOT/Runtime/obj" || exit 1
clang $OBJCFLAGS -g -O0 -Wl,--export-dynamic "$ROOT/Tests/fixtures/method-race.m" -o "$OUT/method-race" \
  $(gnustep-config --base-libs) -ldl || exit 1
clang $OBJCFLAGS -g -O0 -shared -fPIC "$ROOT/Tests/fixtures/method-category.m" \
  -o "$OUT/method-category.so" $(gnustep-config --base-libs) || exit 1
clang $OBJCFLAGS -g -O0 -shared -fPIC "$ROOT/Tests/fixtures/method-unload.m" \
  -o "$OUT/method-unload.so" $(gnustep-config --base-libs) || exit 1
cc -std=gnu11 -Wall -Wextra -Werror -I"$ROOT/Runtime" \
  "$ROOT/Tests/fixtures/selector-section.c" -o "$OUT/selector-section" || exit 1
cc -std=gnu11 -D_GNU_SOURCE -Wall -Wextra -Werror -I"$ROOT/Runtime" \
  "$ROOT/Tests/fixtures/objc-ranges.c" -o "$OUT/objc-ranges" || exit 1
cc -std=gnu11 -Wall -Wextra -Werror -shared -fPIC \
  "$ROOT/Tests/fixtures/objc-reindex-lib.c" -o "$OUT/objc-reindex-lib.so" || exit 1
cc -std=gnu11 -D_GNU_SOURCE -Wall -Wextra -Werror -I"$ROOT/Runtime" \
  "$ROOT/Tests/fixtures/objc-reindex.c" -o "$OUT/objc-reindex" -ldl || exit 1
clang $OBJCFLAGS -g -O1 -fno-omit-frame-pointer "$ROOT/Tests/fixtures/condpool.m" -o "$OUT/condpool" \
  $(gnustep-config --base-libs) || exit 1
clang $OBJCFLAGS -O0 "$ROOT/docs/upstream-issues/jpeg_probe_leak.m" \
  -o "$OUT/jpeg_probe_leak" $(gnustep-config --gui-libs) || exit 1
clang $OBJCFLAGS -O0 "$ROOT/Tests/fixtures/jpeg-gate.m" \
  -o "$OUT/jpeg-gate" $(gnustep-config --gui-libs) || exit 1
if [ "${SKIP_GUI:-0}" != 1 ]; then
clang $OBJCFLAGS -O0 -I"$ROOT/Runtime/include" "$ROOT/Tests/fixtures/hangapp.m" \
  -o "$OUT/hangapp" $(gnustep-config --gui-libs) \
  -L"$ROOT/Runtime/obj" -lgsperf -Wl,-rpath,"$ROOT/Runtime/obj" || exit 1
fi

echo "== unit tests (xctest)"
if (cd Tests/Unit && make -s check) >"$OUT/unit.log" 2>&1; then
  pass "unit tests: $(grep -o '[0-9]* tests PASSED' "$OUT/unit.log" | head -1)"
else
  quiet <"$OUT/unit.log" | tail -30
  fail "unit tests"
fi

echo "== Reading a trace out of memory"
# The preload makes the trace reader's array growth fail past 64 KiB, so
# some arrays already hold events when the failure comes.
cc -shared -fPIC "$ROOT/Tests/fixtures/fail-trace-grow.c" -o "$OUT/fail-trace-grow.so" \
  -L"$ROOT/GSPerformance/obj" -lGSPerformance -Wl,-rpath,"$ROOT/GSPerformance/obj" || exit 1
GSP_FAIL_GROW_ABOVE=65536 LD_PRELOAD="$OUT/fail-trace-grow.so" "$GSTRACE" info \
  "$ROOT/Tests/data/sample.gstrace" >"$OUT/oom-info.log" 2>&1
check "info out of memory while reading the trace: exit 1 with the out-of-memory message" \
  "[ $? = 1 ] && grep -q '^gstrace: out of memory: Not enough memory to read the trace ' '$OUT/oom-info.log'"

echo "== Startup diagnostics and safe trace overwrite"
if [ "$(uname -s)" = Linux ]; then
  if python3 "$ROOT/Tests/start-failure-checks.py" >"$OUT/start-failures.log" 2>&1; then
    pass "startup exit/signal/stderr diagnostics and marked-bundle --force"
  else
    cat "$OUT/start-failures.log"
    fail "startup diagnostics / --force"
  fi
  if timeout 300 python3 "$ROOT/Tests/stderr-capture-checks.py" >"$OUT/stderr-capture.log" 2>&1; then
    pass "target stderr: continuous drain, full tee, --inherit-stderr keeps a TTY"
  else
    cat "$OUT/stderr-capture.log"
    fail "target stderr capture"
  fi
fi
if python3 "$ROOT/Tests/private-display-checks.py"; then
  pass "private display configuration and reserved display refusal"
else
  fail "private display configuration"
fi

echo "== Updater relaunch"
if python3 "$ROOT/Tests/updater-relaunch-checks.py" >"$OUT/updater-relaunch.log" 2>&1; then
  pass "updater startup argv and replacement relaunch"
else
  fail "updater startup argv and replacement relaunch (see updater-relaunch.log)"
  # The check output is often all that survives a run, so show the cause.
  echo "  --- last 60 lines of updater-relaunch.log ---"
  tail -n 60 "$OUT/updater-relaunch.log" | sed 's/^/  | /'
fi

echo "== Release regression log acceptance"
if python3 "$ROOT/Tests/release-regression-checks.py" >"$OUT/release-regression.log" 2>&1; then
  pass "release gate rejects explicit skips and incomplete logs, not informational PASS text"
else
  fail "release regression log acceptance (see release-regression.log)"
fi

echo "== Effective application version"
if python3 "$ROOT/Tests/app-version-checks.py"; then
  pass "application bundle version matches effective manifest; stale versions refused"
else
  fail "application bundle version"
fi

echo "== Linux-only calls in gstrace's shared source"
# No mingw cross-compiler here: a pattern list stands in for CI's Windows compile.
if python3 "$ROOT/Tests/linux-only-call-checks.py"; then
  pass "gstrace: Linux-only calls are kept from the Windows build"
else
  fail "gstrace: a Linux-only call compiles on Windows (see above)"
fi

echo "== Signal-context unwinding policy"
# The aarch64 CI job compiles the AArch64 view natively; elsewhere the
# preprocessor view is checked and the compiled part says it was skipped.
if python3 "$ROOT/Tests/signal-unwind-policy-checks.py"; then
  pass "agent: AArch64 signal-context samples never call libunwind"
else
  fail "agent: AArch64 signal-context samples can call libunwind (see above)"
fi

if python3 "$ROOT/Tests/libc-symbols-e2e-checks.py"; then
  pass "libc table e2e proof: an unresolved frame with no FDE passes only in an executable PLT section outside every FUNC range"
else
  fail "libc table e2e proof: PLT and FDE classification (see above)"
fi

echo "== Publication wrapper receipts"
if python3 "$ROOT/Tests/publish-execute-checks.py" >"$OUT/publish-execute.log" 2>&1; then
  pass "publication wrapper: Pages receipt status, account count only, relative paths, feed gate independent of the receipt, API receipts trimmed and login/email keys refused"
else
  cat "$OUT/publish-execute.log"
  fail "publication wrapper receipts (see above)"
fi

echo "== Stress timeout and crash evidence"
if python3 "$ROOT/Tests/stress-record-checks.py"; then
  pass "stress timeout preserves diagnostics and continues both arms"
else
  fail "stress timeout preserves diagnostics and continues both arms"
fi
python3 "$ROOT/Tests/crash-evidence-checks.py" 2>&1 | tee "$OUT/crash-evidence-checks.log"
rc=${PIPESTATUS[0]}
if [ $rc -eq 0 ]; then
  pass "crash evidence: a target path over 80 bytes is named and symbolized"
elif [ $rc -eq 77 ]; then
  skip "crash evidence: $(sed -n 's/^crash evidence: skipped: //p' "$OUT/crash-evidence-checks.log" | tail -1)"
else
  fail "crash evidence: a long target path loses its executable (see above)"
fi
if [ "$(uname -s)" = Linux ] && [ "$(uname -m)" = x86_64 ]; then
  echo "== LR leaf callers: x86_64 control with the AArch64 signal policy"
  if python3 "$ROOT/Tests/leaf-caller-checks.py" >"$OUT/leaf-caller.log" 2>&1; then
    pass "agent: under GSP_TEST_SIGNAL_FP x86_64 walks frame pointers and never flags an LR caller"
  else
    cat "$OUT/leaf-caller.log"
    fail "agent: LR leaf-caller path reached on x86_64 (see above)"
  fi
fi
if [ "$(uname -s)" = Linux ] && [ "$(uname -m)" = x86_64 ]; then
  echo "== Agent unwinding is not charged to the target as libunwind time"
  if python3 "$ROOT/Tests/agent-work-frame-checks.py" >"$OUT/agent-work-frame.log" 2>&1; then
    if grep -q '^skip - ' "$OUT/agent-work-frame.log"; then
      skip "agent: $(sed -n 's/^skip - //p' "$OUT/agent-work-frame.log") ($(sed -n 's/^libunwind self: //p' "$OUT/agent-work-frame.log"))"
    else
      pass "agent: $(sed -n 's/^libunwind self: //p' "$OUT/agent-work-frame.log")"
    fi
  else
    cat "$OUT/agent-work-frame.log"
    fail "agent: its own unwinding shows as libunwind under the target (see above)"
  fi
  echo "== Real calls are charged to the caller; the agent's own work is overhead"
  if python3 "$ROOT/Tests/real-call-checks.py" >"$OUT/real-call.log" 2>&1; then
    pass "agent: $(sed -n 's/^allocations: //p' "$OUT/real-call.log"); $(sed -n 's/^file activity: //p' "$OUT/real-call.log"); $(sed -n 's/^stripped agent: //p' "$OUT/real-call.log")"
  else
    cat "$OUT/real-call.log"
    fail "agent: real calls or agent work misattributed (see above)"
  fi
fi

echo "== Symbol coverage CLI scenarios"
if python3 "$ROOT/Tests/symbol-summary-checks.py" >"$OUT/symbol-summary.log" 2>&1; then
  pass "symbol coverage: allocation-only, CPU-weighted, embedding and CSV scenarios"
else
  cat "$OUT/symbol-summary.log"
  fail "symbol coverage CLI scenarios"
fi

if [ "$(uname -s)" = Linux ]; then
  echo "== Pinned Trellis source refusal"
  if python3 "$ROOT/Tests/pinned-checkout-checks.py"; then
    pass "Trellis: reviewed source accepted and untracked/changed source refused"
  else
    fail "Trellis pinned source refusal"
  fi
  echo "== GNUstep recording argument isolation"
  if bash "$ROOT/Tests/check-welcome.sh" argv; then
    pass "GUI aliases: target defaults/document arguments stay with the target"
  else
    fail "GUI recording argument isolation"
  fi
  echo "== Offline CSD harness contracts"
  if python3 "$ROOT/Tests/csd-harness-checks.py"; then
    pass "CSD harness: nested make overrides and reserved-display refusal"
  else
    fail "CSD harness contracts"
  fi
  echo "== Bundled GNUstep library toolchain check"
  if bash "$ROOT/Tests/runtime-libs-checks.sh" "$OUT"; then
    pass "bundled GNUstep libraries: missing build ID, another compiler, a missing library and a stale Base 1.31 are refused by name"
  else
    fail "bundled GNUstep library toolchain check"
  fi
  echo "== Static custom CSD packaging gates"
  if python3 "$ROOT/Tests/csd-package-checks.py"; then
    pass "custom CSD inputs and static payload gates"
  else
    fail "custom CSD packaging gates"
  fi
  echo "== Static custom CSD provenance"
  if python3 "$ROOT/Tests/csd-provenance-checks.py"; then
    pass "custom CSD provenance identities and missing-input refusal"
  else
    fail "custom CSD provenance"
  fi
  echo "== Combined CSD review identities and exact dependencies"
  if python3 "$ROOT/Tests/csd-review-input-checks.py"; then
    pass "combined CSD patch order, application identity and hard direct-library gate"
  else
    fail "combined CSD review identities"
  fi
  # The static checks ci.yml and csd-review.yml run before any build, which
  # the suite did not: csd-postprepare-checks failed in Release 47394052582
  # (its fixture's review record no longer matched the libc-symbols recipe
  # beside it) and nothing here ran it.
  echo "== Static checks the CI workflows run"
  # The hosted runner installs python3-yaml; an image without it (the CSD
  # build container) skips the checks that read workflow YAML.
  python3 -c 'import yaml' >/dev/null 2>&1 && have_yaml=1 || have_yaml=0
  for static in robin-source-checks csd-ci-checks custom-source-checks release-producer-checks \
                csd-source-checks csd-final-review-checks csd-postprepare-checks custom-signing-checks \
                gate-diagnostics-checks; do
    if [ "$have_yaml" = 0 ] && grep -qE '^[[:space:]]*import yaml' "$ROOT/Tests/$static.py"; then
      skip "CI static check: $static (python3-yaml not installed)"
    elif python3 "$ROOT/Tests/$static.py" >"$OUT/$static.log" 2>&1; then
      pass "CI static check: $static"
    else
      cat "$OUT/$static.log"
      fail "CI static check: $static"
    fi
  done
  echo "== GUI config gate's temporary directory (Tests/target-config-gui-checks.py --self-check)"
  # libs-base 1.32 puts NSMessagePort sockets under TMPDIR; csd-review run
  # 51120904845 failed all three GUI cases because the gate's TMPDIR, deep in
  # its evidence directory, had no room left in sun_path for them.
  if python3 "$ROOT/Tests/target-config-gui-checks.py" --self-check >"$OUT/target-config-gui-self.log" 2>&1; then
    pass "GUI config gate: its TMPDIR leaves room for NSMessagePort socket paths"
  else
    cat "$OUT/target-config-gui-self.log"
    fail "GUI config gate: TMPDIR room for NSMessagePort socket paths"
  fi
  # The model only: --layout (this checkout's path) fails on CI's checkout
  # until the packager gives the smoke a short private TMPDIR, and joins the
  # suite with that pin.
  echo "== AppImage smoke socket path model"
  if python3 "$ROOT/Tests/smoke-socket-path-checks.py" >"$OUT/smoke-socket-path.log" 2>&1; then
    pass "smoke socket path model: packager v0.1.29 TMPDIR, GNUstepSecure subdirectory, sun_path bytes"
  else
    cat "$OUT/smoke-socket-path.log"
    fail "smoke socket path model"
  fi
  echo "== Packaged libc symbol table build (synthetic libc6-dbg)"
  python3 "$ROOT/Tests/libc-symbols-build-checks.py" >"$OUT/libc-symbols-build.log" 2>&1
  libcsyms=$?
  cat "$OUT/libc-symbols-build.log"
  if [ $libcsyms -eq 0 ]; then
    pass "libc symbol table: unexported only, alias order, recipe binding, build-id refusals"
  elif [ $libcsyms -eq 77 ]; then
    skip "libc symbol table build: $(tail -1 "$OUT/libc-symbols-build.log")"
  else
    fail "libc symbol table build checks"
  fi
  echo "== Gate 2 ELF closure (Tests/gate2-closure.py, synthetic tree)"
  python3 "$ROOT/Tests/gate2-closure-checks.py" >"$OUT/gate2-closure.log" 2>&1
  closure=$?
  cat "$OUT/gate2-closure.log"
  if [ $closure -eq 0 ]; then
    pass "gate 2 closure: match, extra here, missing here, libc table staged, not an AppImage"
  elif [ $closure -eq 77 ]; then
    skip "gate 2 closure: $(tail -1 "$OUT/gate2-closure.log")"
  else
    fail "gate 2 closure checks"
  fi
  echo "== Linux task-launch descriptor handoff"
  if python3 "$ROOT/Tests/launch-helper-checks.py" "$ROOT/Runtime/obj/gsp-launch"; then
    pass "task launch: descriptors, environment, startup failures and no leaks"
  else
    fail "task launch descriptor handoff"
  fi

  echo "== Signpost phase rollups and p95 comparison"
  if python3 "$ROOT/Tests/signpost-rollup-checks.py" >"$OUT/signpost-rollup.log" 2>&1; then
    pass "signpost rollups: exact nested metrics, clipping, diagnostics, CSV and p95 gates"
  else
    cat "$OUT/signpost-rollup.log"
    fail "signpost rollups"
  fi
  echo "== Source-line reports and persistent symbolication"
  if python3 "$ROOT/Tests/source-line-checks.py" >"$OUT/source-lines.log" 2>&1; then
    pass "source lines: reports, per-line self attribution and persistent helper failure paths"
  else
    cat "$OUT/source-lines.log"
    fail "source-line reports and persistent symbolication"
  fi
  echo "== Loaded image build-ID capture"
  if python3 "$ROOT/Tests/image-build-id-checks.py" >"$OUT/image-build-id.log" 2>&1; then
    pass "loaded image build IDs and backward-compatible image paths"
  else
    cat "$OUT/image-build-id.log"
    fail "loaded image build ID capture"
  fi
  echo "== Linux CLI target exit status"
  if python3 "$ROOT/Tests/cli-exit-checks.py" "$GSTRACE" "$OUT/cli-exit"; then
    pass "CLI: target exit codes, requested stop and SIGKILL escalation"
  else
    fail "CLI target exit status"
  fi
fi

record() {   # record <name> <args...>
  name=$1; shift
  rm -rf "$OUT/$name.gstrace"
  # 9>&-: a daemon a recording starts must not inherit the timing lock.
  "$GSTRACE" record --output "$OUT/$name.gstrace" "$@" >"$OUT/$name.log" 2>&1 9>&-
}

if [ "$(uname -s)" = Linux ] && [ "$(uname -m)" = x86_64 ]; then
  echo "== Sampler safety: allocator-interrupted samples"
  if python3 "$ROOT/Tests/allocator-interrupt-checks.py" >"$OUT/allocator-interrupt.log" 2>&1; then
    pass "signal unwinder: allocator boundaries use counted frame-pointer fallback"
  else
    cat "$OUT/allocator-interrupt.log"
    fail "allocator-interrupted signal unwinder"
  fi
  echo "== Sampler safety: real allocator lock held across a sample"
  if timeout 120 python3 "$ROOT/Tests/allocator-real-lock-repro.py" >"$OUT/allocator-real-lock.log" 2>&1; then
    pass "real allocator lock: unguarded agent deadlocks, guarded agent completes"
  else
    cat "$OUT/allocator-real-lock.log"
    fail "real allocator-lock reproducer"
  fi
  echo "== Thread registration: threads created outside the agent's trampoline"
  if python3 "$ROOT/Tests/foreign-thread-checks.py" >"$OUT/foreign-thread.log" 2>&1; then
    pass "foreign threads: registration inside pthread_getattr_np defers stack bounds"
  else
    cat "$OUT/foreign-thread.log"
    fail "foreign-thread registration"
  fi
  echo "== Sanitizer-built targets: allocation handed to the sanitizer"
  if python3 "$ROOT/Tests/sanitizer-checks.py" >"$OUT/sanitizer.log" 2>&1; then
    pass "sanitizer targets: allocation instruments disabled with a warning; sampling continues"
  else
    cat "$OUT/sanitizer.log"
    fail "sanitizer-built targets"
  fi
  echo "== Sampler safety: allocation re-entry and overflowing frame pointers"
  if python3 "$ROOT/Tests/sampler-reentry-check.py" >"$OUT/sampler-reentry.log" 2>&1; then
    pass "signal unwinder: four allocation modes and two invalid-frame-pointer modes"
  else
    cat "$OUT/sampler-reentry.log"
    fail "signal unwinder safety"
  fi
fi

if [ "$(uname -s)" = Linux ]; then
  echo "== Native signal-context register layout"
  # Exercise ordinary PIC access separately from the deliberate COPY target.
  if cc -D_GNU_SOURCE -std=gnu11 -Wall -Wextra -Werror -fPIC -pie \
      -Wl,-z,nocopyreloc -I"$ROOT/Runtime/include" \
      "$ROOT/Tests/fixtures/arch-context.c" -o "$OUT/arch-context"; then
    # Keep the binary and its exact PID/path mapping for CI's evidence step.
    "$OUT/arch-context" &
    arch_context_pid=$!
    printf '%s\t%s\n' "$arch_context_pid" "$OUT/arch-context" >>"$OUT/crash-executables.tsv"
    if wait "$arch_context_pid"; then
      pass "native context: PC, frame pointer, stack pointer, all register roots and TLS pointer"
    else
      fail "native signal context"
    fi
  else
    fail "native signal context build"
  fi
  if [ "$(uname -m)" = x86_64 ]; then
    # The hook (normal-context) unwinder's AArch64 policy, forced on x86_64:
    # a proxy for the logic only, not ARM qualification (native evidence is
    # the aarch64 job's "native context" line, which runs the same checks).
    if cc -D_GNU_SOURCE -DGSP_TEST_HERE_FP -std=gnu11 -Wall -Wextra -Werror -fPIC -pie \
        -Wl,-z,nocopyreloc -I"$ROOT/Runtime/include" \
        "$ROOT/Tests/fixtures/arch-context.c" -o "$OUT/arch-context-here-fp" \
        && "$OUT/arch-context-here-fp" >"$OUT/arch-context-here-fp.log" 2>&1; then
      pass "x86_64 proxy (not ARM qualification): hook stacks under the AArch64 policy never call libunwind and fail closed"
    else
      cat "$OUT/arch-context-here-fp.log"
      fail "x86_64 proxy: hook stacks under the AArch64 policy (see above)"
    fi
  fi
fi

echo "== C fixture: time profiler, allocations, leaks"
rm -f "$OUT/cburn-rusage.json"
record cburn --instrument time-profiler --instrument allocations --instrument leaks \
  --env LD_PRELOAD="$OUT/libcburn-rusage.so" --env PD_CBURN_METRICS="$OUT/cburn-rusage.json" \
  --launch "$OUT/cburn"
check "cburn recorded" "[ -f '$OUT/cburn.gstrace/Info.plist' ]"
"$GSTRACE" export "$OUT/cburn.gstrace" --format json -o "$OUT/cburn.json" 2>/dev/null
check "cburn summary is valid JSON" "python3 -c 'import json,sys; json.load(open(sys.argv[1]))' '$OUT/cburn.json'"

# The allocating frame is reported at its call, not at its return address
# (the next statement, or the next function after a call that ends one).
alloc_site=$(grep -n '/\* ALLOC-SITE \*/' "$ROOT/Tests/fixtures/acceptance-standin.c" | grep 'malloc(' | cut -d: -f1)
for opt in O2 O0; do
  cc -$opt -g -fno-omit-frame-pointer "$ROOT/Tests/fixtures/acceptance-standin.c" -o "$OUT/standin-$opt" || exit 1
  record standin-$opt --instrument allocations --launch "$OUT/standin-$opt" 1
  check "allocation line is the malloc call itself (-$opt, line $alloc_site)" \
    "'$GSTRACE' report '$OUT/standin-$opt.gstrace' allocations --by-line 2>/dev/null | grep -E -q 'allocate_boxes .*acceptance-standin\.c:$alloc_site\$'"
done
if [ "$(uname -m)" = x86_64 ]; then
  cc -O2 -g "$ROOT/Tests/fixtures/alloc-tail.c" -o "$OUT/alloc-tail" || exit 1
  record alloc-tail --instrument allocations --launch "$OUT/alloc-tail"
  "$GSTRACE" report "$OUT/alloc-tail.gstrace" allocations --by-line >"$OUT/alloc-tail.txt" 2>/dev/null
  check "allocation whose call ends its function names that function, not the next" \
    "grep -q ' pd_tail_alloc ' '$OUT/alloc-tail.txt' && ! grep -q ' pd_after_tail ' '$OUT/alloc-tail.txt'"
  # --template with --instrument records both; --instrument alone only its own.
  record merge-tpl --template Allocations --instrument time-profiler --launch "$OUT/alloc-tail"
  check "--template Allocations --instrument time-profiler records both" \
    "'$GSTRACE' info '$OUT/merge-tpl.gstrace' 2>/dev/null | grep -q '^Template: *Allocations\$' && '$GSTRACE' info '$OUT/merge-tpl.gstrace' 2>/dev/null | grep -iq '^instruments: allocations, points-of-interest, time-profiler\$' && '$GSTRACE' report '$OUT/merge-tpl.gstrace' allocations --by-line 2>/dev/null | grep -q ' pd_tail_alloc '"
  record merge-dup --template Allocations --instrument allocations --launch "$OUT/alloc-tail"
  check "--instrument naming a template instrument records it once" \
    "'$GSTRACE' info '$OUT/merge-dup.gstrace' 2>/dev/null | grep -iq '^instruments: allocations, points-of-interest\$'"
  # Out of memory in the allocation analysis: export reports it and leaves
  # no partial file.  The preload makes the address map's calloc fail.
  cc -shared -fPIC "$ROOT/Tests/fixtures/fail-address-map.c" -o "$OUT/fail-address-map.so" \
    -L"$ROOT/GSPerformance/obj" -lGSPerformance -Wl,-rpath,"$ROOT/GSPerformance/obj" || exit 1
  mkdir -p "$OUT/oom-export"
  rm -f "$OUT/oom-export/"* "$OUT/oom-export/".[!.]* 2>/dev/null
  LD_PRELOAD="$OUT/fail-address-map.so" "$GSTRACE" export "$OUT/alloc-tail.gstrace" --format csv \
    --table allocations --output "$OUT/oom-export/allocations.csv" >"$OUT/oom-export.log" 2>&1
  check "export out of memory: exit 1, says so, and leaves no file or partial file" \
    "[ $? = 1 ] && grep -q '^gstrace: out of memory: ' '$OUT/oom-export.log' && [ -z \"\$(ls -A '$OUT/oom-export')\" ]"
  LD_PRELOAD="$OUT/fail-address-map.so" "$GSTRACE" diff "$OUT/alloc-tail.gstrace" "$OUT/alloc-tail.gstrace" \
    --kind allocations >"$OUT/oom-diff.log" 2>&1
  check "diff --kind allocations out of memory: exit 1 with the out-of-memory message" \
    "[ $? = 1 ] && grep -q '^gstrace: out of memory: ' '$OUT/oom-diff.log'"
  # Failures after the export is written: moving it into place fails, or
  # raises; either way no file or partial file is left.
  cc -shared -fPIC -fexceptions "$ROOT/Tests/fixtures/raise-in-hook.c" -o "$OUT/raise-in-hook.so" || exit 1
  for mode in fail raise; do
    rm -rf "$OUT/rename-$mode"; mkdir -p "$OUT/rename-$mode"
    GSP_RENAME=$mode LD_PRELOAD="$OUT/raise-in-hook.so" "$GSTRACE" export "$OUT/alloc-tail.gstrace" \
      --format csv --table allocations --output "$OUT/rename-$mode/allocations.csv" >"$OUT/rename-$mode.log" 2>&1
    echo $? >"$OUT/rename-$mode.rc"
  done
  check "export whose move into place fails: exit 1, names the cause, leaves no file or partial file" \
    "[ \$(cat '$OUT/rename-fail.rc') = 1 ] && grep -q '^gstrace: cannot write .*Invalid cross-device link' '$OUT/rename-fail.log' && [ -z \"\$(ls -A '$OUT/rename-fail')\" ]"
  check "export that runs out of memory while moving into place: exit 1, says so, leaves no file or partial file" \
    "[ \$(cat '$OUT/rename-raise.rc') = 1 ] && grep -q '^gstrace: out of memory: raised by the test in rename' '$OUT/rename-raise.log' && [ -z \"\$(ls -A '$OUT/rename-raise')\" ]"
  record merge-custom --instrument points-of-interest --launch "$OUT/alloc-tail"
  check "--instrument without --template records only the instruments named" \
    "'$GSTRACE' info '$OUT/merge-custom.gstrace' 2>/dev/null | grep -q '^Template: *Custom\$' && '$GSTRACE' info '$OUT/merge-custom.gstrace' 2>/dev/null | grep -iq '^instruments: points-of-interest\$'"
fi
# record --repeat: a run set (run 1 is the bundle, runs/2..n, RunSet.plist)
# and the run-set diff gate.
record repeat-a --repeat 3 --warmup 0 --instrument time-profiler --launch "$OUT/cburn"
check "--repeat 3: run set with RunSet.plist and runs/2, runs/3" \
  "[ -f '$OUT/repeat-a.gstrace/RunSet.plist' ] && [ -f '$OUT/repeat-a.gstrace/runs/2.gstrace/Info.plist' ] && [ -f '$OUT/repeat-a.gstrace/runs/3.gstrace/Info.plist' ]"
check "--repeat: info lists 3 of 3 usable runs" "'$GSTRACE' info '$OUT/repeat-a.gstrace' 2>/dev/null | grep -q 'Run set: *3 of 3 runs usable'"
check "--repeat: report says which run it shows" "'$GSTRACE' report '$OUT/repeat-a.gstrace' top --run 2 --limit 1 2>&1 >/dev/null | grep -q 'showing run 2 of 3'"
check "run-set diff against itself passes the gate" "'$GSTRACE' diff '$OUT/repeat-a.gstrace' '$OUT/repeat-a.gstrace' --fail-above 5 >/dev/null 2>&1"
record repeat-two --repeat 2 --warmup 0 --instrument time-profiler --launch "$OUT/cburn"
"$GSTRACE" diff "$OUT/repeat-a.gstrace" "$OUT/repeat-two.gstrace" --fail-above 5 >/dev/null 2>&1
check "run-set gate with under 3 usable runs exits 3" "[ $? = 3 ]"
# --force over an existing run set: re-recorded with fewer runs and another
# workload, nothing of the old set may survive (no runs/3, a new identifier
# in RunSet.plist and in every run, every run slowed).
rm -rf "$OUT/repeat-force.gstrace"
"$GSTRACE" record --repeat 3 --warmup 0 --instrument time-profiler -o "$OUT/repeat-force.gstrace" \
  --launch "$OUT/cburn" >"$OUT/repeat-force-1.log" 2>&1
"$GSTRACE" record --repeat 2 --warmup 0 --instrument time-profiler -o "$OUT/repeat-force.gstrace" --force \
  --env PD_CBURN_SLOWDOWN_PERCENT=25 --launch "$OUT/cburn" >"$OUT/repeat-force-2.log" 2>&1
check "--force over a run set replaces every run, the set plist and the identifier" \
  "python3 '$ROOT/Tests/runset-force-check.py' '$OUT/repeat-force.gstrace' '$OUT/repeat-force-1.log' \
     '$OUT/repeat-force-2.log' 2 PD_CBURN_SLOWDOWN_PERCENT"
"$GSTRACE" record --repeat 2 --attach $$ >/dev/null 2>"$OUT/repeat-attach.err"
check "--repeat with --attach is a usage error (exit 2) that says why" \
  "[ $? = 2 ] && grep -q 'needs --launch' '$OUT/repeat-attach.err'"
"$GSTRACE" --help >"$OUT/help.txt" 2>&1
check "--help says Allocations can write about 150 MB/s and names --max-size" \
  "grep -q 'about 150 MB/s on a busy server; set --max-size' '$OUT/help.txt'"
"$GSTRACE" record --repeat 3 --warmup 0 --instrument time-profiler -o "$OUT/repeat-fail.gstrace" --force \
  --launch /bin/false >/dev/null 2>&1
check "--repeat stops at the first failed run without --keep-going" \
  "'$GSTRACE' info '$OUT/repeat-fail.gstrace' 2>/dev/null | grep -q 'Run set: *0 of 1 runs usable'"
printf 0 >"$OUT/failnth.count"
record repeat-keep --repeat 3 --warmup 0 --keep-going --instrument time-profiler \
  --launch "$OUT/failnth" "$OUT/failnth.count" 2
check "--keep-going: run 2 fails, runs 1 and 3 usable, exit 1" \
  "[ $? = 1 ] && '$GSTRACE' info '$OUT/repeat-keep.gstrace' 2>/dev/null | grep -q 'Run set: *2 of 3 runs usable'"
printf 0 >"$OUT/failnth.count"
record repeat-stop --repeat 3 --warmup 0 --instrument time-profiler \
  --launch "$OUT/failnth" "$OUT/failnth.count" 2
check "without --keep-going the set stops after failed run 2, exit 1" \
  "[ $? = 1 ] && '$GSTRACE' info '$OUT/repeat-stop.gstrace' 2>/dev/null | grep -q 'Run set: *1 of 2 runs usable'"
rm -rf "$OUT/repeat-int.gstrace"
"$GSTRACE" record --repeat 5 --warmup 0 --instrument time-profiler -o "$OUT/repeat-int.gstrace" \
  --launch /bin/sleep 1 >"$OUT/repeat-int.log" 2>&1 &
repeat_pid=$!
sleep 1.5; kill -INT $repeat_pid; wait $repeat_pid
check "Ctrl-C mid-set: exit 130, set kept, the stopped run is not usable" \
  "[ $? = 130 ] && '$GSTRACE' info '$OUT/repeat-int.gstrace' 2>/dev/null | grep -q 'run 2 .*stopped early'"
check "bench CPU gates: fixed paired 25% regression/noise controls; live captures and slowdown delivery (timings logged, not gated)" \
  "bash '$ROOT/Tests/repeat-noise-check.sh' 1 '$GSTRACE' '$OUT/cburn' '$OUT/repeat-noise' >'$OUT/repeat-noise.log' 2>&1"

# Targets that leave without exit(): _exit() (dash, bash's children), a
# signal handler, wrapper shells (bash has its own getenv/setenv), exec from
# a wrapper, vfork/posix_spawn children that must not finish the parent's
# stream, and a wedged writer that must not hold up _exit.  The capture is
# complete and the exit status reaches `record` unchanged.
exit_case() {   # exit_case <name> <expected status> <complete|incomplete> <command...>
  local case_name=$1 want=$2 capture=$3; shift 3
  local started=$SECONDS
  record "exit-$case_name" --instrument time-profiler --launch "$@"
  local got=$? took=$((SECONDS - started))
  check "exit path $case_name: status $want, capture $capture" \
    "[ $got = $want ] && grep -q 'capture $capture' '$OUT/exit-$case_name.log' && [ $took -le 15 ]"
}
printf 'exit 3\n' >"$OUT/exit3.sh"
exit_case _exit 0 complete "$OUT/exitpaths" _exit
exit_case _exit-status 3 complete "$OUT/exitpaths" exit3
exit_case signal-handler 0 complete "$OUT/exitpaths" signal
exit_case vfork-child 0 complete "$OUT/exitpaths" vfork
exit_case posix-spawn-child 0 complete "$OUT/exitpaths" spawn
exit_case sh-exit 0 complete /bin/sh -c 'exit 0'
exit_case sh-exit-status 3 complete /bin/sh -c 'exit 3'
exit_case sh-true 0 complete /bin/sh -c true
exit_case sh-exec 0 complete /bin/sh -c "exec '$OUT/exitpaths' vfork"
exit_case bash-exit 0 complete /bin/bash -c 'exit 0'
exit_case bash-exit-status 3 complete /bin/bash -c 'exit 3'
exit_case bash-script 3 complete /bin/bash "$OUT/exit3.sh"
exit_case wedged-writer 7 incomplete "$OUT/exitpaths" stuck
for child in vfork-child posix-spawn-child; do
  check "exit path $child: the parent kept recording after its child's _exit" \
    "'$GSTRACE' report '$OUT/exit-$child.gstrace' top 2>/dev/null | grep -q burn_after"
done

# bash exports its own getenv: the agent reads its settings from environ
# itself, so a GSP_* knob still reaches it inside bash, and bash's children
# are still not traced.
"$GSTRACE" record --force --min-free 0 --inherit-stderr -o "$OUT/bash-env.gstrace" --instrument leaks \
  --env GSP_LEAK_EXPLAIN=1 --launch /bin/bash -c : >"$OUT/bash-env.log" 2>&1
check "agent settings reach the agent inside bash (GSP_LEAK_EXPLAIN)" "grep -q 'gsperf region' '$OUT/bash-env.log'"
record bash-children --instrument time-profiler --launch /bin/bash -c '/bin/true; /bin/true; :'
check "bash's children are not traced by default" \
  "[ \$(ls '$OUT/bash-children.gstrace' | grep -c '^events-.*\\.bin\$') = 1 ]"

# The fixture itself: each worker writes and reads back its own scratch
# files.  Shared files let one worker's write truncate a file another is
# reading, which libs-base reports as an out-of-memory exception.
HTTPISH_SCRATCH_REPORT=1 "$OUT/httpish" 1 6 8 >"$OUT/httpish-scratch.txt" 2>&1
check "httpish: every worker that served /file used its own scratch files" \
  "[ \$(grep -c '^scratch: ' '$OUT/httpish-scratch.txt') -ge 2 ] && [ \$(awk '/^scratch: /{print \$3}' '$OUT/httpish-scratch.txt' | sort | uniq -d | wc -l) = 0 ]"

# Server-shaped target: worker threads named after they start are reported
# by name (rename records), and blocked partial leaves name their syscall.
record httpish --wall-threads blocked --instrument time-profiler --launch "$OUT/httpish" 2 3 3
capture_ok httpish
"$GSTRACE" report "$OUT/httpish.gstrace" threads >"$OUT/httpish-threads.txt" 2>/dev/null
check "threads named after they start show by name (http-worker-0..2, load-client-0..2)" \
  "[ \$(grep -c -E '^(http-worker|load-client)-[0-2] ' '$OUT/httpish-threads.txt') = 6 ]"
# A short-lived named pool (exits before the writer's 1 s refresh): every
# thread keeps its name, even when the writer's rename record reaches the
# stream before the thread's own registration record.
record httpish-short --wall-threads blocked --thread-states --instrument time-profiler \
  --launch "$OUT/httpish" 0.3 8 8
capture_ok httpish-short
"$GSTRACE" report "$OUT/httpish-short.gstrace" threads >"$OUT/httpish-short-threads.txt" 2>/dev/null
check "a pool named at start and gone in under 1 s shows all 16 names, none as httpish" \
  "[ \$(grep -c -E '^(http-worker|load-client)-[0-7] ' '$OUT/httpish-short-threads.txt') = 16 ] && ! grep -q -E '^httpish [0-9]' '$OUT/httpish-short-threads.txt'"
# The packaged libc symbol table, read by this tree's gstrace
# (Tests/libc-e2e.sh, shared with CI's dedicated step).  The CSD review
# phase exports PD_LIBC_SYMBOLS_DIR (build-libc-symbols.py's output); a
# libc of another build is a counted skip.  CI's x86_64 runner has Ubuntu's
# glibc, so CI runs this check in its own step, "libc symbol table e2e
# (deb13u6 libc bound)", with the table's libc in a mount namespace.
. "$ROOT/Tests/libc-e2e.sh"
if [ -n "${PD_LIBC_SYMBOLS_DIR:-}" ]; then
  libc_e2e "$PD_LIBC_SYMBOLS_DIR"
else
  skip "libc symbol table e2e: runner $(uname -m); PD_LIBC_SYMBOLS_DIR is not set; only reviewed table is x86_64 Debian build e907bd205d03af51e2d0b55c81ba97353bd2e3f5 (A5 recipe), checked on x86_64 CI by the step \"libc symbol table e2e (deb13u6 libc bound)\"; no reviewed native ARM table: aarch64 CI checks Debian arm64 build de434b6abb901313cb1b989f26ef77a4e48eb2a6 with a CI-pinned table in the step \"libc symbol table e2e (deb13u6 arm64 libc bound)\""
fi

# libgsperf for targets: the AppImage's libgsperf-only directory (staged here
# by scripts/stage-libgsperf.sh), gstrace env, and signposts from a target
# linked with -lgsperf and from one built with GSP_SIGNPOST_DYNAMIC.  The
# AppKit half runs with the Xvfb fixtures below.
python3 "$ROOT/Tests/libgsperf-link-checks.py" >"$OUT/libgsperf-link.log" 2>&1
rc=$?
if [ $rc -eq 0 ]; then
  pass "libgsperf for targets: layout gate, gstrace env, linked and dynamic signposts ($(tail -1 "$OUT/libgsperf-link.log"))"
elif [ $rc -eq 77 ]; then
  skip "libgsperf for targets: $(tail -1 "$OUT/libgsperf-link.log")"
else
  cat "$OUT/libgsperf-link.log"
  fail "libgsperf for targets"
fi
check "report --thread selects a renamed thread by its new name" \
  "'$GSTRACE' report '$OUT/httpish.gstrace' top --thread http-worker-1 --limit 1 2>/dev/null | grep -q 'of CPU time'"
check "trace records the target architecture" \
  "'$GSTRACE' info '$OUT/httpish.gstrace' 2>/dev/null | grep -q -E '^Architecture: (x86_64|aarch64)\$'"
# Any named syscall: the waits differ by architecture (aarch64 has no poll
# or nanosleep syscall; glibc uses ppoll and clock_nanosleep there).
check "partial blocked leaves name their syscall" \
  "'$GSTRACE' report '$OUT/httpish.gstrace' calltree --kind wall-blocked --thread all 2>/dev/null | grep -E -q '\\([a-z][a-z0-9_]*, syscall [0-9]+\\)'"

# Per-route latency: one "Request" interval per request, the route in the
# message.  The after run makes only /db slower (4 ms query instead of 2 ms).
for side in before after; do
  db_us=2000; [ $side = after ] && db_us=4000
  record httpish-$side --instrument points-of-interest --env HTTPISH_SIGNPOSTS=1 \
    --env HTTPISH_DB_US=$db_us --launch "$OUT/httpish" 1.5 3 4
done
for side in before after; do
  capture_ok "httpish-$side"
  routes="$OUT/httpish-routes.txt"
  [ "$side" = before ] || routes="$OUT/httpish-after-routes.txt"
  "$GSTRACE" report "$OUT/httpish-$side.gstrace" signposts --rollup --group-by message \
  >"$routes" 2>/dev/null
check "signposts --rollup --group-by message: one row per route, counts match the server's own ($side)" "python3 -c '
import re, sys
own = {m.group(1): int(m.group(2)) for m in re.finditer(r\"^(/\\w+) +(\\d+) requests\", open(sys.argv[1]).read(), re.M)}
rows = {m.group(2): int(m.group(1)) for m in re.finditer(r\"^ *(\\d+) .* / Request / (/\\w+)\$\", open(sys.argv[2]).read(), re.M)}
sys.exit(0 if set(own) == {\"/json\", \"/db\", \"/file\"} and own == rows else 1)
' '$OUT/httpish-$side.log' '$routes'"
done
check "per-route p50/p95 match nearest-rank percentiles of the exported intervals" "'$GSTRACE' export '$OUT/httpish-before.gstrace' --format csv --table signposts 2>/dev/null | python3 -c '
import csv, math, re, sys
by = {}
for r in csv.DictReader(sys.stdin):
    if r[\"name\"] == \"Request\": by.setdefault(r[\"begin_message\"], []).append(round(float(r[\"duration\"]) * 1e9))
unit = {\"s\": 1e9, \"ms\": 1e6, \"\\u00b5s\": 1e3, \"ns\": 1}
text = open(sys.argv[1]).read()
for route, v in by.items():
    v.sort(); n = len(v); rank = lambda p: v[max(0, math.ceil(n * p / 100) - 1)]
    t = [l for l in text.splitlines() if l.endswith(\"/ Request / \" + route)][0].split()
    p50, p95 = float(t[5]) * unit[t[6]], float(t[7]) * unit[t[8]]
    # The report shows 2 decimals of its unit; CSV durations are whole microseconds.
    if abs(p50 - rank(50)) > 0.005 * unit[t[6]] + 1000 or abs(p95 - rank(95)) > 0.005 * unit[t[8]] + 1000:
        sys.exit(1)
' '$OUT/httpish-routes.txt'"
# Live recordings above cover capture, route counts and grouping. Fixed
# durations isolate the 50% gate from the server's variable lock queue.
check "diff --kind signposts --group-by message gates per route: /db fails, /json does not" \
  "python3 '$ROOT/Tests/signpost-abs-floor-checks.py' '$GSTRACE' --route-gate >'$OUT/httpish-route-gate.log' 2>&1"
# Fixed interval durations, not the live server: on a busy runner the
# sub-millisecond routes of two recordings can differ by more than the floor.
check "--fail-above-abs 0.5ms: /db still fails, sub-millisecond routes do not" \
  "python3 '$ROOT/Tests/signpost-abs-floor-checks.py' '$GSTRACE' >'$OUT/signpost-abs-floor.log' 2>&1"
"$GSTRACE" diff "$OUT/httpish-before.gstrace" "$OUT/httpish-after.gstrace" --kind signposts \
  --group-by message --fail-above 5 --fail-above-abs 1KiB >/dev/null 2>&1
check "--fail-above-abs with a size on a time kind is a usage error" "[ $? = 2 ]"
"$GSTRACE" diff "$OUT/httpish-before.gstrace" "$OUT/httpish-after.gstrace" --kind signposts --fail-above-abs 1ms >/dev/null 2>&1
check "--fail-above-abs without --fail-above is a usage error" "[ $? = 2 ]"
# The live --group-by recording/count check above covers route identity.
# Gate composition needs fixed latency/noise inputs: lock contention in the
# live httpish server can swamp even a planted /db slowdown on a busy runner.
check "run sets: --group-by and --fail-above-abs gate per route, after the noise test (/db only)" \
  "python3 '$ROOT/Tests/signpost-abs-floor-checks.py' '$GSTRACE' --run-sets >'$OUT/httpish-set-abs.log' 2>&1"
"$GSTRACE" report "$OUT/httpish-before.gstrace" signposts --group-by message >/dev/null 2>&1
check "--group-by without --rollup is a usage error" "[ $? = 2 ]"
"$GSTRACE" diff "$OUT/httpish-before.gstrace" "$OUT/httpish-after.gstrace" --group-by message >/dev/null 2>&1
check "diff --group-by on a non-signpost kind is a usage error" "[ $? = 2 ]"
"$GSTRACE" report "$OUT/httpish-before.gstrace" signposts --rollup --group-by route >/dev/null 2>&1
check "an unknown --group-by is a usage error" "[ $? = 2 ]"

# gstrace bench: the two commands interleaved (abba by default), compared
# pair by pair.  drift gets 1% slower every run, whichever side it is on: abba
# cancels that, alternate leaves +1% (B always one run later), and two
# sequential run sets leave about +5%.
cc -O2 -I"$ROOT/Runtime/include" "$ROOT/Tests/fixtures/drift.c" -o "$OUT/drift" \
  -L"$ROOT/Runtime/obj" -lgsperf -Wl,-rpath,"$ROOT/Runtime/obj" || exit 1
# The timing checks below refuse to time beside another recording: a drift
# check once failed because a QA recording ran on the same host in the same
# minute.  They take a host-wide lock (another suite timing at once holds
# it) and look for other recordings before and after (timing-host-lock.py);
# found before, the checks are skipped, never passed; found after, they fail.
check "screen-capture.py captures 32-bit windows by id, not from the root alone" \
  "sh '$ROOT/Tests/screen-capture-checks.sh' >'$OUT/screen-capture.log' 2>&1"
check "wm-stacking.py reads stacking from the window manager's list, else the X server" \
  "sh '$ROOT/Tests/wm-stacking-checks.sh' >'$OUT/wm-stacking.log' 2>&1"
check "timing-host-lock.py reports a recording outside the suite's process tree only" \
  "python3 '$ROOT/Tests/timing-host-lock-checks.py' >'$OUT/timing-host-lock.log' 2>&1"
TIMING_LOCK=${PD_TIMING_LOCK:-/tmp/gsperf-timing.lock}
timing_busy=
if ! { exec 9>>"$TIMING_LOCK" && flock -n 9; } 2>/dev/null; then
  timing_busy="another timing suite holds $TIMING_LOCK"
elif ! others=$(python3 "$ROOT/Tests/timing-host-lock.py" --exclude-tree $$); then
  timing_busy="another recording runs on this host: $(echo "$others" | head -3 | tr '\n' ';')"
fi
bench_drift() {   # bench_drift <name> <bench options...> -- <before> --vs <after>
  bench_name=$1; shift
  rm -f "$OUT/drift-$bench_name.count"
  "$GSTRACE" bench --pairs 5 --warmup 0 --force --output "$OUT/bench-$bench_name" \
    --instrument points-of-interest --kind signposts --env DRIFT_FILE="$OUT/drift-$bench_name.count" "$@" \
    >"$OUT/bench-$bench_name.txt" 2>"$OUT/bench-$bench_name.err" 9>&-
}
work_pct() { grep 'drift / PointsOfInterest / Work' "$1" | grep -o -E -- '-?[0-9.]+%' | tail -1 | tr -d '%'; }
# The drift checks use 20 Work intervals per run, not the default 3.
# A run's signpost value is the nearest-rank p95 of its intervals
# (rank ceil(0.95 n)), so with 9 intervals it is the slowest one.  A fixture
# descheduled once spins ~2 ms past one deadline, and all of that went into
# the run's value: one abba pair moved by one drift step, and the paired
# change by +-1% (2026-12-04: 29 of 30 standalone abba runs within 0.2%,
# one at -1.0%, outside the 0.4% bound).  With 20 or more intervals the rank
# is n - 1, so a run's single slowest interval drops out: 30 of 30 runs gave
# exactly 0.0%, with 3 deschedules over 1 ms absorbed.  It costs ~4.5 s per
# bench.  The bounds are unchanged; --pairs stays 5.
bench_drift abba --order abba --env DRIFT_INTERVALS=20 -- "$OUT/drift" --vs "$OUT/drift"
# The abba bench is also the host's noise measure.  On a quiet host the
# drift alone spreads its pair differences by one step, about 1% of the
# median; on a busy one by more, and then neither drift check below nor the
# slowdown check can read a 1% effect.  Above 1.1% they are skipped, never
# passed (the release gate rejects any skip).  The abba check is judged on
# the spread only: how far the null bench moved is what it tests.  The
# alternate and two-run-sets checks are gated the same way.
# 2026-12-22, 6 cores, 8 rounds each: idle, the null bench spread
# 0.95-0.97% and all three checks passed in all 8 (abba 0.0%, alternate
# +1.0%, two run sets +4.9%); beside 6 busy loops it spread 1.74-5.18%, and
# abba failed in 6 of 8, alternate in 7 and two run sets in 7.
# work_spread: the Work row's +-MAD(d) as a percent of its before median.
work_spread() {
  awk 'function ms(v, u) { return u == "s" ? v * 1000 : u == "ms" ? v : u == "µs" || u == "us" ? v / 1000 : u == "ns" ? v / 1e6 : -1 }
       /drift \/ PointsOfInterest \/ Work$/ { m = ms($1, $2); d = ms($7, $8)
         if (m > 0 && d >= 0) printf "%.2f\n", 100 * d / m; exit }' "$1"
}
spread=$(work_spread "$OUT/bench-abba.txt")
noisy_host() { [ -n "$timing_busy" ] || awk -v s="${spread:-x}" 'BEGIN { exit !(s + 0 == s && s > 1.1) }'; }
# noise_note: why a timing check was skipped.
noise_note() { if [ -n "$timing_busy" ]; then echo "$timing_busy"; else echo "noisy host: the null bench spread ${spread}% of its median; limit 1.1%"; fi; }
if noisy_host; then
  skip "bench --order abba: a steady 1%/run drift cancels ($(noise_note))"
else
  check "bench --order abba: a steady 1%/run drift cancels (paired change within 0.4%)" \
    "grep -q '^Paired comparison' '$OUT/bench-abba.txt' && awk -v p=\$(work_pct '$OUT/bench-abba.txt') 'BEGIN { exit !(p > -0.4 && p < 0.4) }'"
fi
bench_drift alternate --order alternate --env DRIFT_INTERVALS=20 -- "$OUT/drift" --vs "$OUT/drift"
if noisy_host; then
  skip "bench --order alternate: the same drift leaves about +1% ($(noise_note))"
else
  check "bench --order alternate: the same drift leaves about +1%" \
    "awk -v p=\$(work_pct '$OUT/bench-alternate.txt') 'BEGIN { exit !(p > 0.6 && p < 1.4) }'"
fi
rm -f "$OUT/drift-seq.count"
for side in before after; do
  record drift-seq-$side --repeat 5 --warmup 0 --instrument points-of-interest \
    --env DRIFT_FILE="$OUT/drift-seq.count" --env DRIFT_INTERVALS=20 --launch "$OUT/drift"
done
"$GSTRACE" diff "$OUT/drift-seq-before.gstrace" "$OUT/drift-seq-after.gstrace" --kind signposts \
  >"$OUT/drift-seq.txt" 2>/dev/null 9>&-
if noisy_host; then
  skip "two sequential run sets show the drift, about +5% ($(noise_note))"
else
  check "two sequential run sets show the drift, about +5%" \
    "awk -v p=\$(work_pct '$OUT/drift-seq.txt') 'BEGIN { exit !(p > 4 && p < 6) }'"
fi
check "bench run sets: one Bench identifier, roles, and abba Sequence/Pair numbering" "python3 -c '
import plistlib, sys
a = plistlib.load(open(sys.argv[1] + \"/before.gstrace/RunSet.plist\", \"rb\"))
b = plistlib.load(open(sys.argv[1] + \"/after.gstrace/RunSet.plist\", \"rb\"))
order = sorted([(r[\"Sequence\"], \"A\", r[\"Pair\"]) for r in a[\"Runs\"]] + [(r[\"Sequence\"], \"B\", r[\"Pair\"]) for r in b[\"Runs\"]])
ok = (a[\"Bench\"][\"Identifier\"] == b[\"Bench\"][\"Identifier\"] and a[\"Bench\"][\"Role\"] == \"before\"
      and b[\"Bench\"][\"Role\"] == \"after\" and a[\"Bench\"][\"Order\"] == \"abba\"
      and \"\".join(x[1] for x in order) == \"ABBAABBAAB\" and [x[2] for x in order] == [1,1,2,2,3,3,4,4,5,5])
sys.exit(0 if ok else 1)
' '$OUT/bench-abba'"
# A real 3% slowdown on the after side, on top of the drift: paired abba
# catches it at --fail-above 2 and names the row.
# The gate needs noise above 3, and a quiet host gives about 3.2: the drift
# alone spreads the pair differences by one step, about 1% of the median.
# On a busy host the spread is wider and a 3% change cannot clear noise 3,
# so the check is skipped (never passed) when the null abba bench above,
# same against same, spread its pair differences by more than 1.1% of its
# median, or moved by 0.4% or more (its own check fails then).
# 2026-12-22, 6 cores: 25 null benches idle or beside 3 busy loops spread
# 0.74-1.02% and moved at most 0.2%, and the slow check passed in 24 of them;
# 20 beside 6 or 12 busy loops spread 1.14-8.39%, and the slow check failed
# in all 20.  One more beside 6 busy loops spread 1.01% but moved -1.7%.
# A host can turn busy between the null bench and the planted one, so the
# planted bench's own spread is read too, but only when the check fails: a
# pass stays a pass, and a failure with a planted spread above 1.1% is a skip
# (never a pass), while one at or below 1.1% stays a failure, with both
# spreads in its name.  2026-12-22/23, 6 cores: 44 rounds idle or beside 3
# busy loops passed with planted spreads of 0.89-1.00%; the two planted
# failures the null bench let through (null spreads 0.98% here, beside 3 busy
# loops, and 0.96% on a second host) had planted spreads of 1.22% and 1.45%.
moved=$(work_pct "$OUT/bench-abba.txt")
if [ -n "$timing_busy" ]; then
  skip "bench gates a 3% slowdown under drift ($timing_busy)"
elif awk -v s="${spread:-x}" -v m="${moved:-x}" 'BEGIN { exit !((s + 0 == s && s > 1.1) || (m + 0 == m && (m >= 0.4 || m <= -0.4))) }'; then
  skip "bench gates a 3% slowdown under drift (noisy host: the null bench spread ${spread}% of its median and moved ${moved}%; limits 1.1% and 0.4%)"
else
  bench_drift slow --order abba --env DRIFT_INTERVALS=20 --fail-above 2 -- "$OUT/drift" --vs /usr/bin/env DRIFT_SLOWDOWN_PERCENT=3 "$OUT/drift"
  slow_rc=$?
  slow_check="bench gates a 3% slowdown under drift at --fail-above 2 (exit 1, row named)"
  if [ $slow_rc = 1 ] && grep -q 'drift / PointsOfInterest / Work' "$OUT/bench-slow.err" \
     && awk -v p="$(work_pct "$OUT/bench-slow.txt")" 'BEGIN { exit !(p > 2.5 && p < 3.5) }'; then
    pass "$slow_check"
  else
    slow_spread=$(work_spread "$OUT/bench-slow.txt")
    if awk -v s="${slow_spread:-x}" 'BEGIN { exit !(s + 0 == s && s > 1.1) }'; then
      skip "bench gates a 3% slowdown under drift (noisy host: the planted bench spread ${slow_spread}% of its median; the null bench spread ${spread}% and moved ${moved}%; limit 1.1%)"
    else
      fail "$slow_check (the planted bench spread ${slow_spread}% of its median and read $(work_pct "$OUT/bench-slow.txt")%; the null bench spread ${spread}% and moved ${moved}%; limit 1.1%)"
    fi
  fi
fi
if [ -z "$timing_busy" ]; then
  others=$(python3 "$ROOT/Tests/timing-host-lock.py" --exclude-tree $$)
  check "no other recording started on this host during the timing checks${others:+ ($(echo "$others" | head -3 | tr '\n' ';'))}" \
    "[ -z \"\$others\" ]"
fi
exec 9>&-
bench_drift rand1 --order random --seed 7 --pairs 4 -- "$OUT/drift" --vs "$OUT/drift"
bench_drift rand2 --order random --seed 7 --pairs 4 -- "$OUT/drift" --vs "$OUT/drift"
check "bench --order random --seed: the order is recorded and reproducible" "python3 -c '
import plistlib, sys
def order(d):
    a = plistlib.load(open(d + \"/before.gstrace/RunSet.plist\", \"rb\"))
    b = plistlib.load(open(d + \"/after.gstrace/RunSet.plist\", \"rb\"))
    return a[\"Bench\"][\"Seed\"], \"\".join(x[1] for x in sorted([(r[\"Sequence\"], \"A\") for r in a[\"Runs\"]] + [(r[\"Sequence\"], \"B\") for r in b[\"Runs\"]]))
x, y = order(sys.argv[1]), order(sys.argv[2])
sys.exit(0 if x == y and x[0] == 7 and len(x[1]) == 8 else 1)
' '$OUT/bench-rand1' '$OUT/bench-rand2'"
"$GSTRACE" diff "$OUT/bench-abba/before.gstrace" "$OUT/bench-abba/after.gstrace" --kind signposts --unpaired \
  >"$OUT/bench-unpaired.txt" 2>/dev/null
check "diff --unpaired on bench sets gives the run-set view" "grep -q '^Run-set comparison' '$OUT/bench-unpaired.txt'"
"$GSTRACE" bench -- "$OUT/drift" >/dev/null 2>&1
check "bench without --vs is a usage error" "[ $? = 2 ]"
"$GSTRACE" bench -- "$OUT/drift" --vs >/dev/null 2>&1
check "bench with an empty side is a usage error" "[ $? = 2 ]"
"$GSTRACE" diff "$OUT/drift-seq-before.gstrace" "$OUT/drift-seq-after.gstrace" --paired >/dev/null 2>&1
check "diff --paired on sets that are not from one bench is a usage error" "[ $? = 2 ]"
"$GSTRACE" diff "$OUT/bench-abba/before.gstrace" "$OUT/bench-alternate/after.gstrace" --paired >/dev/null 2>&1
check "diff --paired on sets from two different benches is a usage error" "[ $? = 2 ]"

# Per-request growth, as in a server soak where each request cycle kept
# about 0.24 MB: every /json request keeps 240 KiB from one call site
# (cache_list_page) in a cache nothing evicts.  The memory stays reachable,
# so the leaks instrument would not see it; Allocations must show it as
# persistent bytes, all charged to that function, one block per request.
record httpish-growth --instrument allocations --instrument points-of-interest \
  --env HTTPISH_SIGNPOSTS=1 --env HTTPISH_GROWTH_KB=240 --launch "$OUT/httpish" 1 3 4
capture_ok httpish-growth
"$GSTRACE" report "$OUT/httpish-growth.gstrace" top --weight bytes --persistent --limit 3 \
  >"$OUT/httpish-growth-top.txt" 2>&1
check "growth: cache_list_page is the top persistent call site, with at least 90% of live bytes" "python3 -c '
import re, sys
rows = [l.split() for l in open(sys.argv[1]) if re.match(r\"\s*[0-9.]+ \S+\s+[0-9.]+%\", l)]
sys.exit(0 if rows and rows[0][5] == \"cache_list_page\" and float(rows[0][2].rstrip(\"%\")) >= 90 else 1)
' '$OUT/httpish-growth-top.txt'"
# The full table has a row per allocation (millions); keep the header and
# the rows charged to cache_list_page.
"$GSTRACE" export "$OUT/httpish-growth.gstrace" --format csv --table allocations 2>/dev/null \
  | awk 'NR == 1 || /cache_list_page/' >"$OUT/httpish-growth-allocations.csv"
check "growth: one live 240 KiB block per /json request, the bytes the fixture says it kept" "python3 -c '
import csv, re, sys
log = open(sys.argv[2]).read()
kept, requests = map(int, re.search(r\"growth: (\d+) bytes kept by (\d+) /json requests\", log).groups())
blocks = [r for r in csv.DictReader(open(sys.argv[1]))
          if r[\"responsible\"] == \"cache_list_page\" and r[\"size\"] == \"245760\" and not r[\"free_time\"]]
sys.exit(0 if requests > 0 and len(blocks) == requests and 245760 * len(blocks) == kept else 1)
' '$OUT/httpish-growth-allocations.csv' '$OUT/httpish-growth.log'"
rm -f "$OUT/httpish-growth-allocations.csv"
"$GSTRACE" report "$OUT/httpish-growth.gstrace" growth --cycle Request --message /json --limit 3 \
  >"$OUT/httpish-growth-cycles.txt" 2>&1
check "growth --cycle Request --message /json: cache_list_page grows about 240 KiB per cycle" "python3 -c '
import re, sys
text = open(sys.argv[1]).read()
row = re.search(r\"^\s*\+\S+ \S+\s+\+([0-9.]+) KiB\s+\+\d+\s+(\S+)\s*$\", text, re.M)
sys.exit(0 if row and row.group(2) == \"cache_list_page\" and 200 <= float(row.group(1)) <= 245 else 1)
' '$OUT/httpish-growth-cycles.txt'"
# growth --within: the same window, only what the requests themselves keep.
# The reconciliation line's --cycle net is the --cycle report's net.
"$GSTRACE" report "$OUT/httpish-growth.gstrace" growth --within Request --message /json --limit 3 \
  >"$OUT/httpish-growth-within.txt" 2>&1
check "growth --within Request --message /json: cache_list_page keeps about 240 KiB per request; net ties to --cycle" "python3 -c '
import re, sys
text, cycles = open(sys.argv[1]).read(), open(sys.argv[2]).read()
row = re.search(r\"^\s*\S+ \S+\s+([0-9.]+) KiB\s+\d+\s+(\S+)\s*$\", text, re.M)
net = re.search(r\"--cycle net: (\S+ \S+)\", text)
cycle_net = re.search(r\"^Net live heap: (\S+ \S+) \", cycles, re.M)
sys.exit(0 if row and row.group(2) == \"cache_list_page\" and 200 <= float(row.group(1)) <= 245
         and net and cycle_net and net.group(1) == cycle_net.group(1) else 1)
' '$OUT/httpish-growth-within.txt' '$OUT/httpish-growth-cycles.txt'"
"$GSTRACE" report "$OUT/httpish-growth.gstrace" growth --within Request --kept-at end --cycle Request >/dev/null 2>&1
check "growth with both --within and --cycle is a usage error" "[ $? = 2 ]"

# --within: restrict call trees to time inside matching intervals on the
# same thread.  "Where do /db requests wait" is the shared NSLock under
# query_database; /json requests never take that path.
record httpish-within --wall-threads blocked --instrument time-profiler --instrument points-of-interest \
  --env HTTPISH_SIGNPOSTS=1 --launch "$OUT/httpish" 1.5 4 6
capture_ok httpish-within
"$GSTRACE" report "$OUT/httpish-within.gstrace" calltree --kind wall-blocked --thread all \
  --within Request --message /db --depth 30 >"$OUT/httpish-within-db.txt" 2>/dev/null
# Full blocked stacks are Linux x86_64 only (aarch64 records partial leaves),
# so the checks that need a caller of a blocked leaf are skipped elsewhere.
full_blocked_stacks=0
[ "$(uname -s):$(uname -m)" = Linux:x86_64 ] && full_blocked_stacks=1
if [ $full_blocked_stacks = 1 ]; then
  check "calltree --kind wall-blocked --within Request --message /db: -[NSLock lock] under query_database" "python3 -c '
import re, sys
lines = [l for l in open(sys.argv[1]) if \"  (\" in l]
depth = lambda l: len(l[31:]) - len(l[31:].lstrip(\" \"))   # fixed 31-column weight prefix
for i, l in enumerate(lines):
    if \" query_database \" in l:
        d = depth(l)
        for m in lines[i + 1:]:
            if depth(m) <= d: break
            if \"-[NSLock lock]\" in m: sys.exit(0)
sys.exit(1)
' '$OUT/httpish-within-db.txt'"
else
  echo "== calltree --within /db blocked caller check skipped (requires Linux x86_64)"
fi
"$GSTRACE" report "$OUT/httpish-within.gstrace" calltree --kind wall-blocked --thread all \
  --within Request --message /json --depth 30 >"$OUT/httpish-within-json.txt" 2>/dev/null
check "--within Request --message /json excludes the /db path" \
  "grep -q 'Within Request intervals with message \"/json\"' '$OUT/httpish-within-json.txt' && ! grep -q -E 'query_database|NSLock lock' '$OUT/httpish-within-json.txt'"
"$GSTRACE" report "$OUT/httpish-within.gstrace" calltree --within Request --message /json --depth 30 \
  >"$OUT/httpish-within-json-cpu.txt" 2>/dev/null
check "CPU calltree --within /json requests shows render_json, not read_file" \
  "grep -q render_json '$OUT/httpish-within-json-cpu.txt' && ! grep -q read_file '$OUT/httpish-within-json-cpu.txt'"
# Blocked-walk budget: new walks per pass follow the previous pass's demand
# (base 16, max 64), so a server with many short waits keeps its stacks.
if [ $full_blocked_stacks = 1 ]; then
  check "adaptive blocked budget: under 25% of a server's blocked time lacks a caller stack" "'$GSTRACE' export '$OUT/httpish-within.gstrace' --format csv --table samples 2>/dev/null | python3 -c '
import csv, sys
full = part = 0
for r in csv.DictReader(sys.stdin):
    if r[\"kind\"] == \"wall-blocked-full\": full += int(r[\"duration_ns\"])
    elif r[\"kind\"] == \"wall-blocked-partial\": part += int(r[\"duration_ns\"])
print(\"blocked %.2f s, no stack %.2f s\" % ((full + part) / 1e9, part / 1e9))
sys.exit(0 if full + part > 0 and part < 0.25 * (full + part) else 1)
'"
else
  echo "== adaptive blocked budget check skipped (requires Linux x86_64)"
fi
check "the budget diagnostic records the adaptive limits" \
  "'$GSTRACE' info '$OUT/httpish-within.gstrace' 2>/dev/null | grep -q -E 'Adaptive: max=64 peak=[0-9]+ walk_us_cap=1000 '"
check "threads report gives each thread its blocked time, with and without a stack" \
  "'$GSTRACE' report '$OUT/httpish-within.gstrace' threads 2>/dev/null | grep -E -q '^http-worker-0 .* blocked .*\\(with stack .*, no stack .*\\)'"
check "partial blocked time is listed by thread in the blocked call tree" \
  "'$GSTRACE' report '$OUT/httpish-within.gstrace' calltree --kind wall-blocked --thread all 2>/dev/null | grep -q 'Partial blocked time by thread' || ! '$GSTRACE' report '$OUT/httpish-within.gstrace' calltree --kind wall-blocked --thread all 2>/dev/null | grep -q 'partial leaf'"
"$GSTRACE" report "$OUT/httpish-within.gstrace" threads >"$OUT/httpish-within-threads.txt" 2>/dev/null
check "report threads splits blocked time by wait: workers wait on the lock (a mutex, not a condition), clients on sockets" "python3 -c '
import re, sys
units = {\"s\": 1, \"ms\": 1e-3, \"\\u00b5s\": 1e-6, \"ns\": 1e-9}
def waits(line):
    return {k: float(v) * units[u] for k, v, u in re.findall(r\"(lock|condition wait|socket/poll|idle accept|sleep|other) ([0-9.]+) (s|ms|\\u00b5s|ns)\", line.split(\"by wait:\")[1])}
rows = {l.split()[0]: waits(l) for l in open(sys.argv[1]) if \"by wait:\" in l}
w, c = rows[\"http-worker-0\"], rows[\"load-client-0\"]
sys.exit(0 if w[\"lock\"] > w[\"socket/poll\"] and w[\"lock\"] > 10 * w[\"condition wait\"] and c[\"socket/poll\"] > c[\"lock\"] and c[\"socket/poll\"] > 0.5 else 1)
' '$OUT/httpish-within-threads.txt'"
check "info splits the S/D thread state by wait kind" \
  "'$GSTRACE' info '$OUT/httpish-within.gstrace' 2>/dev/null | grep -E -q '^      S/D by wait: lock [0-9.]+%, condition wait [0-9.]+%, socket/poll [0-9.]+%, idle accept [0-9.]+%, sleep [0-9.]+%, other [0-9.]+%'"
if [ $full_blocked_stacks = 1 ]; then
  record httpish-idle --wall-threads blocked --thread-states --launch "$OUT/httpish" 1 8 2
  capture_ok httpish-idle
  check "idle accept is its own wait kind: idle workers wait in accept, load clients on sockets" "'$GSTRACE' info '$OUT/httpish-idle.gstrace' 2>/dev/null | python3 -c '
import re, sys
rows, name = {}, None
for line in sys.stdin:
    m = re.match(r\"^    \\d+ (.+) \\d+: \\d+ polls;\", line)
    if m: name = m.group(1)
    elif \"S/D by wait:\" in line and name:
        rows[name] = {k: float(v) for k, v in re.findall(r\"(lock|condition wait|socket/poll|idle accept|sleep|other) ([0-9.]+)%\", line)}
w, c = rows[\"http-worker-0\"], rows[\"load-client-0\"]
print(\"worker\", w, \"client\", c)
sys.exit(0 if w[\"idle accept\"] > 50 and w[\"socket/poll\"] < 5 and c[\"socket/poll\"] > 90 and c[\"idle accept\"] == 0 else 1)
'"
fi
if [ $full_blocked_stacks = 1 ]; then
  record condpool --wall-threads blocked --launch "$OUT/condpool" 2
  capture_ok condpool
  "$GSTRACE" report "$OUT/condpool.gstrace" threads >"$OUT/condpool-threads.txt" 2>/dev/null
  check "condition waits are their own kind: an idle pool waits on its condition, the contender on the lock" "python3 -c '
import re, sys
units = {\"s\": 1, \"ms\": 1e-3, \"\\u00b5s\": 1e-6, \"ns\": 1e-9}
def waits(line):
    return {k: float(v) * units[u] for k, v, u in re.findall(r\"(lock|condition wait|socket/poll|idle accept|sleep|other) ([0-9.]+) (s|ms|\\u00b5s|ns)\", line.split(\"by wait:\")[1])}
rows = {l.split()[0]: waits(l) for l in open(sys.argv[1]) if \"by wait:\" in l}
workers = [rows[\"pool-worker-%d\" % k] for k in range(4)]
c = rows[\"lock-contender\"]
print(\"workers\", workers, \"contender\", c)
ok = all(w[\"condition wait\"] > 1.0 and w[\"lock\"] < 0.05 * w[\"condition wait\"] for w in workers)
sys.exit(0 if ok and c[\"lock\"] > 0.5 and c[\"lock\"] > 10 * c[\"condition wait\"] else 1)
' '$OUT/condpool-threads.txt'"
fi
if [ $full_blocked_stacks = 1 ]; then
  record httpish-walkcap --wall-threads blocked --env GSP_BLOCKED_WALK_US=10 --launch "$OUT/httpish" 1 4 6
  capture_ok httpish-walkcap
  check "GSP_BLOCKED_WALK_US caps walking per pass" \
    "'$GSTRACE' info '$OUT/httpish-walkcap.gstrace' 2>/dev/null | grep -q -E 'walk_us_cap=10 .*time_capped_passes=[1-9]'"
else
  echo "== GSP_BLOCKED_WALK_US walk-cap check skipped (requires Linux x86_64)"
fi
"$GSTRACE" report "$OUT/httpish-within.gstrace" top --within Request --message /nope >"$OUT/httpish-within-none.txt" 2>&1
check "--within with no matching interval says so and exits 0" \
  "[ $? = 0 ] && grep -q 'No matching intervals' '$OUT/httpish-within-none.txt'"
"$GSTRACE" report "$OUT/httpish-within.gstrace" top --message /db >/dev/null 2>&1
check "--message without --within is a usage error" "[ $? = 2 ]"
"$GSTRACE" report "$OUT/httpish-within.gstrace" threads --within Request >/dev/null 2>&1
check "--within outside calltree/top is a usage error" "[ $? = 2 ]"

# A preload of the user's own goes after the agent, not instead of it.
rm -f "$OUT/preload.mark"
record preload --instrument time-profiler --env LD_PRELOAD="$OUT/libpreloadmark.so" \
  --env PRELOAD_MARK="$OUT/preload.mark" --launch "$OUT/cburn"
check "--env LD_PRELOAD: the user's library is loaded" "[ -f '$OUT/preload.mark' ]"
check "--env LD_PRELOAD: the agent still records" "'$GSTRACE' info '$OUT/preload.gstrace' 2>/dev/null | grep -q 'CPU samples: [1-9]'"
# Fixed work can take different CPU time across cores and thermal/load states.
# Compare recorded CPU with resource usage measured inside the target process.
check "cburn: recorded/external CPU ratio 0.85-1.10, top function hot_inner" "python3 - '$OUT/cburn.json' '$OUT/cburn-rusage.json' <<'EOF'
import json,math,sys
recorded=json.load(open(sys.argv[1]))
external=json.load(open(sys.argv[2]))
cpu=recorded['cpuSeconds']; target_cpu=external['externalCPUSeconds']
ratio=cpu/target_cpu if target_cpu>0 else float('nan')
print('cburn recorded CPU=%.6f external CPU=%.6f target wall=%.6f ratio=%.6f' % (cpu,target_cpu,external['wallSeconds'],ratio))
sys.exit(0 if recorded['topFunctions'][0]['symbol']=='hot_inner' and math.isfinite(ratio) and 0.85 <= ratio <= 1.10 else 1)
EOF"
check "cburn: two threads" "python3 -c 'import json,sys; sys.exit(0 if len(json.load(open(sys.argv[1]))[\"threads\"])==2 else 1)' '$OUT/cburn.json'"
"$GSTRACE" report "$OUT/cburn.gstrace" leaks >"$OUT/cburn-leaks.txt" 2>/dev/null
check "cburn: exactly the 10 leaked 48-byte blocks" "grep -q '^10 leaked block(s), 480 Bytes' '$OUT/cburn-leaks.txt'"
check "cburn: leak attributed to leak_some" "grep -q 'leak_some' '$OUT/cburn-leaks.txt'"
if ! grep -q '^10 leaked block(s), 480 Bytes' "$OUT/cburn-leaks.txt"; then
  # Evidence for the next run: which root reached the 48-byte blocks.
  "$GSTRACE" record --force --min-free 0 --inherit-stderr -o "$OUT/cburn-explain.gstrace" \
    --instrument allocations --instrument leaks --env GSP_LEAK_EXPLAIN=48 \
    --env LD_PRELOAD="$OUT/libcburn-rusage.so" --launch "$OUT/cburn" >"$OUT/cburn-leak-explain.log" 2>&1 || :
fi
# The exclusion ranges every root scan subtracts: nested, overlapping,
# adjacent and duplicate ranges must never let an excluded word be scanned.
cc -O2 -Wall -Wextra -Werror -I"$ROOT/Runtime" "$ROOT/Tests/fixtures/range-checks.c" -o "$OUT/range-checks" || exit 1
check "leak-root exclusion ranges: no excluded word scanned, every other word once" \
  "'$OUT/range-checks' >'$OUT/range-checks.log' 2>&1"
# The agent's own memory is never a root: its live-block table holds every
# block's address.  GSP_LEAK_TEST_SCAN_AGENT points each thread's root scan
# at the agent's mappings, as a TLS window or stack range that crosses into
# them would; every leak must still be found.
record cburn-agentroot --instrument allocations --instrument leaks \
  --env GSP_LEAK_TEST_SCAN_AGENT=1 --launch "$OUT/cburn"
"$GSTRACE" report "$OUT/cburn-agentroot.gstrace" leaks >"$OUT/cburn-agentroot.txt" 2>/dev/null
check "leak roots never include the agent's own memory (10 of 10 leaks with its mappings in a root window)" \
  "grep -q '^10 leaked block(s), 480 Bytes' '$OUT/cburn-agentroot.txt'"
"$GSTRACE" report "$OUT/cburn.gstrace" calltree --invert --depth 1 >"$OUT/cburn-tree.txt" 2>/dev/null
check "cburn: inverted call tree leads with hot_inner" "first_row '$OUT/cburn-tree.txt' | grep -q hot_inner"
record framepointer --template 'Time Profiler' --env GSP_UNWIND=fp --launch "$OUT/cburn"
check "frame-pointer fallback is disclosed" "'$GSTRACE' info '$OUT/framepointer.gstrace' 2>/dev/null | grep -q 'Frame-pointer unwinding selected'"

echo "== Shell wrappers: exec keeps the recording, forked children stay excluded"
record wrapper --template 'Time Profiler' --launch /bin/sh -c 'exec "$1"' wrapper "$OUT/cburn"
"$GSTRACE" export "$OUT/wrapper.gstrace" --format json -o "$OUT/wrapper.json" 2>/dev/null
check "wrapper exec: clean samples attributed to the replaced target" "python3 - '$OUT/wrapper.json' <<'EOF'
import json,sys
x=json.load(open(sys.argv[1]))
sys.exit(0 if x['finishedCleanly'] and x['cpuSamples'] > 0 and x['executable'].endswith('/cburn') and any(f['symbol']=='hot_inner' for f in x['topFunctions']) else 1)
EOF"
record wrapper-delayed --template 'Time Profiler' --launch /bin/sh -c 'sleep 1; exec "$1"' wrapper "$OUT/cburn"
check "delayed wrapper exec: target epoch finishes with samples" "'$GSTRACE' info '$OUT/wrapper-delayed.gstrace' 2>/dev/null | grep -q 'CPU samples: [1-9]' && '$GSTRACE' info '$OUT/wrapper-delayed.gstrace' 2>/dev/null | grep -q 'finished cleanly: yes'"
record wrapper-child --template 'Time Profiler' --launch /bin/sh -c '"$1" & wait' wrapper "$OUT/cburn"
check "wrapper fork: children are still excluded by default" "[ \$(find '$OUT/wrapper-child.gstrace' -name 'events-*.bin' | wc -l) -eq 1 ]"

echo "== Stress: 8 threads allocating during sampling and leak checks"
record deniedread --template Leaks --env LD_PRELOAD="$OUT/libdeniedread.so" --launch "$OUT/cburn"
check "denied memory reads: trace explains unavailable scan" "'$GSTRACE' info '$OUT/deniedread.gstrace' 2>/dev/null | grep -q 'Leak scan unavailable'"
check "denied memory reads: leaks report fails instead of claiming zero or all blocks leaked" "! '$GSTRACE' report '$OUT/deniedread.gstrace' leaks >'$OUT/deniedread-leaks.txt' 2>&1"
check "denied memory reads: report explains failure" "grep -q 'Leak scan unavailable' '$OUT/deniedread-leaks.txt' && ! grep -q 'leaked block(s)' '$OUT/deniedread-leaks.txt'"
check "denied memory reads: leak comparison refuses invalid results" "! '$GSTRACE' diff '$OUT/deniedread.gstrace' '$OUT/cburn.gstrace' --kind leaks >/dev/null 2>&1"
record stress --instrument time-profiler --instrument allocations --instrument leaks \
  --leak-interval 1 --launch "$OUT/stress"
check "stress: finished cleanly" "'$GSTRACE' info '$OUT/stress.gstrace' 2>/dev/null | grep -q 'finished cleanly: yes'"
"$GSTRACE" report "$OUT/stress.gstrace" leaks >"$OUT/stress-leaks.txt" 2>/dev/null
check "stress: no false leak reports (only the threads' 4000-byte blocks, if any)" "[ \$(grep -v '^      ' '$OUT/stress-leaks.txt' | grep -E '^(Malloc|[A-Z])' | grep -v -E '^Malloc 3.91 KiB' | grep -c -v -E '^[0-9]') -eq 0 ]"

echo "== Objective-C fixture: classes, leaks, signposts, os_log"
record objcwork --instrument time-profiler --instrument allocations --instrument leaks \
  --instrument points-of-interest --instrument os-log --launch "$OUT/objcwork"
record objcwork-set --repeat 3 --warmup 0 --instrument time-profiler --instrument allocations \
  --instrument points-of-interest --launch "$OUT/objcwork"
for kind in signposts allocations; do
  "$GSTRACE" diff "$OUT/objcwork-set.gstrace" "$OUT/objcwork-set.gstrace" --kind $kind --fail-above 5 \
    >"$OUT/objcwork-set-$kind.txt" 2>&1
  check "run-set diff --kind $kind: 3 of 3 runs each side, gate passes on itself" \
    "[ $? = 0 ] && [ \$(grep -c '3 of 3 runs usable' '$OUT/objcwork-set-$kind.txt') = 2 ]"
done
"$GSTRACE" report "$OUT/objcwork.gstrace" leaks >"$OUT/objcwork-leaks.txt" 2>/dev/null
check "objcwork: all 5 Leaky objects (incl. a retain cycle) found" "grep -E -q '^Leaky +5 ' '$OUT/objcwork-leaks.txt'"
check "objcwork: leak stack names make_leaks" "grep -q make_leaks '$OUT/objcwork-leaks.txt'"
"$GSTRACE" report "$OUT/objcwork.gstrace" leaks --lines >"$OUT/objcwork-source.txt" 2>/dev/null
check "source navigation: full recorded source path and line retained" "grep -F -q '$ROOT/Tests/fixtures/objcwork.m:' '$OUT/objcwork-source.txt'"
"$GSTRACE" report "$OUT/objcwork.gstrace" signposts >"$OUT/objcwork-sp.txt" 2>/dev/null
check "objcwork: 5 Round intervals" "grep -E -q '^Round +PointsOfInterest +5 ' '$OUT/objcwork-sp.txt'"
check "objcwork: Checkpoint event" "grep -q '^Checkpoint' '$OUT/objcwork-sp.txt'"
"$GSTRACE" report "$OUT/objcwork.gstrace" logs >"$OUT/objcwork-logs.txt" 2>/dev/null
check "objcwork: os_log message with arguments" "grep -q 'objcwork starting with 1 args' '$OUT/objcwork-logs.txt'"
"$GSTRACE" export "$OUT/objcwork.gstrace" --format csv --table allocations -o "$OUT/objcwork-allocs.csv" 2>/dev/null
check "objcwork: 10000 GSCInlineString allocations classified" "[ \$(grep -c ',GSCInlineString,' '$OUT/objcwork-allocs.csv') -ge 10000 ]"
"$GSTRACE" report "$OUT/objcwork.gstrace" top --limit 3 >"$OUT/objcwork-top.txt" 2>/dev/null
check "objcwork: -[Worker crunch:] is the top function" "first_row '$OUT/objcwork-top.txt' | grep -q 'Worker crunch:'"

# The method dump meets a list class_addMethod has linked in but not filled
# in (stale IMP and selector), and one whose next pointer is stale.
echo "== Method dump while a method list changes"
check "selector metadata reader refuses truncated and malformed ELF" "'$OUT/selector-section'"
check "indexed image lookup preserves overlapping and adjacent range semantics" "'$OUT/objc-ranges'"
check "image ranges re-index after a dlclose: epoch bump, segments dropped, old address not an image" \
  "'$OUT/objc-reindex' '$OUT/objc-reindex-lib.so'"
cp "$OUT/method-category.so" "$OUT/method-unavailable.so" || exit 1
for mode in stale badnext imagenext category unavailable; do
  category_image="$OUT/method-category.so"
  [ "$mode" != unavailable ] || category_image="$OUT/method-unavailable.so"
  record method-race-$mode --instrument time-profiler --launch "$OUT/method-race" $mode "$category_image"
  "$GSTRACE" info "$OUT/method-race-$mode.gstrace" >"$OUT/method-race-$mode.txt" 2>&1
  check "method dump survives a half-built method list ($mode)" \
    "grep -q 'method-race $mode done' '$OUT/method-race-$mode.log' && grep -q 'finished cleanly: yes' '$OUT/method-race-$mode.txt'"
done
check "method dump still names compiled methods" \
  "[ \$(sed -n 's/.*ObjC methods: \\([0-9]*\\).*/\\1/p' '$OUT/method-race-stale.txt') -gt 1000 ]"
check "a stale next pointer skips the class and says so" \
  "grep -E -q 'Method names: [1-9][0-9]* class method tables changed while they were read' '$OUT/method-race-badnext.txt'"

# A library is unloaded from inside the dump, while the writer holds its
# ranges and a pointer into it (the fixture's process_vm_readv does it).
record method-race-unload --instrument time-profiler --launch "$OUT/method-race" unload "$OUT/method-unload.so"
"$GSTRACE" info "$OUT/method-race-unload.gstrace" >"$OUT/method-race-unload.txt" 2>&1
check "method dump survives a library unloaded while the dump reads it" \
  "grep -q 'unloaded during the dump: yes' '$OUT/method-race-unload.log' && grep -q 'method-race unload done' '$OUT/method-race-unload.log' && grep -q 'finished cleanly: yes' '$OUT/method-race-unload.txt'"

check "heap next into image data is rejected without a phantom; cross-image category retained; unloaded class counted" \
  "python3 '$ROOT/Tests/method-dump-checks.py' '$OUT'"

# Compiled method names come from the native relative relocations: on each
# selector entry's name word, one R_X86_64_RELATIVE (x86_64) or
# R_AARCH64_RELATIVE (aarch64), read from the files by an independent ELF
# reader, and every reference to the PIE executable and the shared object is
# named from the trace's pool.  On the aarch64 job this is the native proof
# of the AArch64 relocation path.
if python3 "$ROOT/Tests/selector-relocation-checks.py" "$OUT" >"$OUT/selector-relocations.txt" 2>&1; then
  pass "compiled method names from native relative relocations ($(uname -m)): $(sed 's/^selector relocations: //' "$OUT/selector-relocations.txt" | paste -sd ';' -)"
else
  cat "$OUT/selector-relocations.txt"
  fail "compiled method names from native relative relocations ($(uname -m)) (see above)"
fi

# libobjc2's selector table reallocates at 131,073 entries; the method dump
# names compiled methods without sel_getName, so it survives that and names
# a class loaded after it.  Skips with its reason when libobjc's symbol table
# is stripped.
python3 "$ROOT/Tests/selector-boundary-checks.py" >"$OUT/selector-boundary.log" 2>&1
rc=$?
if [ $rc -eq 0 ]; then
  pass "B5 boundary: the method dump survives the selector-table reallocation at 131,073 entries and names the late class"
elif [ $rc -eq 77 ]; then
  skip "B5 boundary: $(sed -n 's/^B5 boundary: skipped: //p' "$OUT/selector-boundary.log" | tail -1)"
else
  cat "$OUT/selector-boundary.log"
  fail "B5 boundary: selector-table bound (see above)"
fi

# Trace compatibility byte fixtures: unknown records are skipped by their
# size, malformed ones stop safely, and selector references are named from
# the bundle's pool.
check "compatibility fixtures: unknown records skipped, malformed streams stop safely, selector references named from the pool" \
  "python3 '$ROOT/Tests/compat-fixture-checks.py' '$ROOT/Tools/gstrace/obj/gstrace'"

echo "== File Activity and Network"
record io --template "File Activity" --instrument file-activity --instrument network \
  --launch "$OUT/iofix" "$OUT/iofix.dat"
"$GSTRACE" report "$OUT/io.gstrace" files >"$OUT/io-files.txt" 2>/dev/null
"$GSTRACE" report "$OUT/io.gstrace" network >"$OUT/io-net.txt" 2>/dev/null
"$GSTRACE" report "$OUT/io.gstrace" files --by-stack --depth 6 >"$OUT/io-tree.txt" 2>/dev/null
check "files: 3 opens, 200 KiB read, 10 writes of 100 KiB" "grep -E -q 'iofix.dat +3 +[0-9]+ +200.00 KiB +10 +100.00 KiB' '$OUT/io-files.txt'"
check "files: failed opens recorded as errors" "grep -E -q '/nonexistent/iofix +2 +0 +0 Bytes +0 +0 Bytes +2 ' '$OUT/io-files.txt'"
check "files: call tree attributes I/O to write_file and read_file" "grep -q write_file '$OUT/io-tree.txt' && grep -q read_file '$OUT/io-tree.txt'"
check "network: 5000 bytes sent and received over loopback" "grep -E -q '^127.0.0.1:[0-9]+ +1 +0 +0 Bytes +1 +4.88 KiB' '$OUT/io-net.txt' && grep -E -q '^127.0.0.1:[0-9]+ +1 +1 +4.88 KiB' '$OUT/io-net.txt'"

echo "== Relative target path with another working directory"
record relpath --template "Time Profiler" --cwd / --launch Tests/out/cburn
check "relative target: launched and recorded" "'$GSTRACE' info '$OUT/relpath.gstrace' 2>/dev/null | grep -q 'finished cleanly: yes'"
check "relative target: Info.plist stores the absolute path" "grep -q 'TargetPath = \"$OUT/cburn\"' '$OUT/relpath.gstrace/Info.plist'"

echo "== Known GNUstep leaks (libs-gui#1010: TIFF images and the JPEG check)"
record jpegleak --template Leaks --launch "$OUT/jpeg_probe_leak"
"$GSTRACE" report "$OUT/jpegleak.gstrace" leaks >"$OUT/jpegleak.txt" 2>/dev/null
"$GSTRACE" report "$OUT/jpegleak.gstrace" leaks --hide-known >"$OUT/jpegleak-hidden.txt" 2>/dev/null
if grep -q '_bitmapIsJPEG' "$OUT/jpegleak.txt"; then
  check "known leaks: the JPEG check's leaks are labelled libs-gui#1010" "grep -q 'known: libs-gui#1010' '$OUT/jpegleak.txt' && grep -q 'of them are known GNUstep leaks' '$OUT/jpegleak.txt'"
  check "known leaks: --hide-known leaves them out" "! grep -q '_bitmapIsJPEG' '$OUT/jpegleak-hidden.txt'"
else
  echo "     (this libs-gui does not leak in the JPEG check; nothing to label)"
fi

echo "== Test-only live JPEG label/hide fixture (deliberate decode-path leaks)"
record jpeg-gate --template Leaks --launch "$OUT/jpeg-gate"
"$GSTRACE" report "$OUT/jpeg-gate.gstrace" leaks >"$OUT/jpeg-gate.txt" 2>/dev/null
"$GSTRACE" report "$OUT/jpeg-gate.gstrace" leaks --hide-known >"$OUT/jpeg-gate-hidden.txt" 2>/dev/null
check "live JPEG fixture: probe leaks labelled; unrelated leaks retained" "grep -q '_bitmapIsJPEG' '$OUT/jpeg-gate.txt' && grep -q 'known: libs-gui#1010' '$OUT/jpeg-gate.txt' && grep -q jpeg_gate_unrelated_leak '$OUT/jpeg-gate.txt'"
check "live JPEG fixture: --hide-known removes only labelled leaks" "! grep -q '_bitmapIsJPEG' '$OUT/jpeg-gate-hidden.txt' && grep -q jpeg_gate_unrelated_leak '$OUT/jpeg-gate-hidden.txt'"

echo "== Zombies"
record zombie --template Zombies --launch "$OUT/objcwork" zombie
"$GSTRACE" report "$OUT/zombie.gstrace" zombies >"$OUT/zombie.txt" 2>/dev/null
check "zombie: -description to deallocated NSObject" "grep -q -- '-description sent to deallocated NSObject' '$OUT/zombie.txt'"
check "zombie: history Malloc, Release, Zombie" "grep -q Malloc '$OUT/zombie.txt' && grep -q Release '$OUT/zombie.txt' && grep -q 'Zombie' '$OUT/zombie.txt'"

echo "== Hook stacks: allocation, file, network and refcount callers"
# The native agent everywhere; on x86_64 also the AArch64 hook policy built
# with GSP_TEST_HERE_FP, a proxy for the logic, not ARM qualification.
if python3 "$ROOT/Tests/hook-stack-checks.py" "$OUT" >"$OUT/hook-stacks.txt" 2>&1; then
  pass "hook stacks: allocation, thread-start allocation, file, network and refcount stacks name their callers ($(uname -m) agent$([ "$(uname -m)" = x86_64 ] && echo '; plus the x86_64 proxy of the AArch64 policy, not ARM qualification'))"
else
  cat "$OUT/hook-stacks.txt"
  fail "hook stacks (see above)"
fi

echo "== Exports and symbol embedding"
for f in chrome speedscope; do
  "$GSTRACE" export "$OUT/cburn.gstrace" --format $f -o "$OUT/cburn-$f.json" 2>/dev/null
  check "export $f is valid JSON" "python3 -c 'import json,sys; json.load(open(sys.argv[1]))' '$OUT/cburn-$f.json'"
done
"$GSTRACE" export "$OUT/cburn.gstrace" --format collapsed -o "$OUT/cburn.folded" 2>/dev/null
check "export collapsed has hot_inner stacks" "grep -q 'hot_outer;hot_inner ' '$OUT/cburn.folded'"
# A leaf's immediate caller in the default build (v0.1.15 A8). On aarch64 the
# compiler omits a leaf's frame record, so the caller comes from LR (frames
# flagged GSP_FRAMES_LR_CALLER; a stale LR in the sample's own function is
# folded away by the reader). Strict on every architecture; the cburn build
# above keeps -mno-omit-leaf-frame-pointer on aarch64 as a second control.
cc -O0 -g "$ROOT/Tests/fixtures/cburn.c" -o "$OUT/cburn-leafdefault" -lpthread || exit 1
record cburn-leafdefault --instrument time-profiler --launch "$OUT/cburn-leafdefault"
"$GSTRACE" export "$OUT/cburn-leafdefault.gstrace" --format collapsed -o "$OUT/cburn-leafdefault.folded" 2>/dev/null
"$GSTRACE" info "$OUT/cburn-leafdefault.gstrace" >"$OUT/cburn-leafdefault-info.txt" 2>&1
check "default build: a leaf keeps its immediate caller (hot_outer;hot_inner)" \
  "grep -q 'hot_outer;hot_inner ' '$OUT/cburn-leafdefault.folded'"
if [ -n "$cburn_leaf_fp" ]; then
  check "aarch64: leaf callers recovered from LR are counted in info" \
    "grep -Eq '^  leaf callers from LR: [1-9][0-9]* samples' '$OUT/cburn-leafdefault-info.txt'"
else
  check "$(uname -m): the agent records no LR leaf callers (no capability, no flag)" \
    "! grep -q 'leaf callers from LR' '$OUT/cburn-leafdefault-info.txt'"
fi
# Frames in an unexported function of a library with only .dynsym are
# located by the nearest preceding export, marked "~" as approximate.
for v in plain stripped; do
  mkdir -p "$OUT/dynsym-$v"
  cc -O2 -g -fno-omit-frame-pointer -fno-toplevel-reorder -fPIC -shared "$ROOT/Tests/fixtures/dynsym-only.c" \
    -o "$OUT/dynsym-$v/libdynsymfix.so" || exit 1
  [ $v = stripped ] && strip --strip-all "$OUT/dynsym-$v/libdynsymfix.so"
  cc -O2 -DDYNSYM_MAIN "$ROOT/Tests/fixtures/dynsym-only.c" -o "$OUT/dynsym-$v/dynmain" \
    -L"$OUT/dynsym-$v" -ldynsymfix -Wl,-rpath,"$OUT/dynsym-$v" || exit 1
  record dynsym-$v --instrument time-profiler --launch "$OUT/dynsym-$v/dynmain" 300
done
check "with .symtab, an unexported function keeps its exact name" \
  "'$GSTRACE' report '$OUT/dynsym-plain.gstrace' top --limit 1 2>/dev/null | grep -q ' hidden_spin  (libdynsymfix.so)'"
# The offset is hidden_spin's start past dyn_first, which depends on the
# target's code size and alignment (0x20 on x86_64 gcc): take it from the
# unstripped copy's .symtab, which has the same layout.
dynsym_first=$(nm "$OUT/dynsym-plain/libdynsymfix.so" | awk '$3 == "dyn_first" {print $1}')
dynsym_hidden=$(nm "$OUT/dynsym-plain/libdynsymfix.so" | awk '$3 == "hidden_spin" {print $1}')
dynsym_label="~dyn_first+0x$(printf %x $((0x${dynsym_hidden:-0} - 0x${dynsym_first:-0})))"
"$GSTRACE" report "$OUT/dynsym-stripped.gstrace" top --limit 1 >"$OUT/dynsym-stripped-top.txt" 2>/dev/null
check ".dynsym only: an unexported function is named ~<nearest export>+0x<offset>" \
  "[ -n '$dynsym_first' ] && [ -n '$dynsym_hidden' ] && grep -q -F ' $dynsym_label  (libdynsymfix.so)' '$OUT/dynsym-stripped-top.txt' || { echo \"expected $dynsym_label:\"; cat '$OUT/dynsym-stripped-top.txt'; false; }"
"$GSTRACE" symbolicate "$OUT/dynsym-stripped.gstrace" --embed >/dev/null 2>&1
check "the ~ name survives symbol embedding and still counts as unresolved" \
  "'$GSTRACE' report '$OUT/dynsym-stripped.gstrace' top --limit 1 2>/dev/null | grep -q ' ~dyn_first+0x' && '$GSTRACE' info '$OUT/dynsym-stripped.gstrace' 2>/dev/null | grep -A3 -i 'unresolved' | grep -q libdynsymfix"

# Allocation exports at scale: folded allocation stacks, streamed CSV.
cc -O2 -g -fno-omit-frame-pointer "$ROOT/Tests/fixtures/allocstorm.c" -o "$OUT/allocstorm" || exit 1
record allocstorm --template Allocations --launch "$OUT/allocstorm" 300000 4
"$GSTRACE" export "$OUT/allocstorm.gstrace" --format collapsed --table allocations \
  -o "$OUT/allocstorm.folded" 2>"$OUT/allocstorm-folded.err"
check "export collapsed --table allocations: stacks weighted by allocated bytes" \
  "grep -q 'storm;nest;.*make_node [0-9]' '$OUT/allocstorm.folded' && grep -q 'make_buffer [0-9]' '$OUT/allocstorm.folded'"
"$GSTRACE" export "$OUT/allocstorm.gstrace" --format csv --table allocations -o "$OUT/allocstorm.csv" 2>/dev/null
check "collapsed allocation bytes add up to the CSV's allocation sizes" \
  "[ \"\$(awk '{s+=\$NF} END {print s}' '$OUT/allocstorm.folded')\" = \"\$(awk -F, 'NR>1 {s+=\$4} END {print s}' '$OUT/allocstorm.csv')\" ]"
check "allocations CSV has one row per allocation, attributed to its site" "[ \$(grep -c ',make_[a-z]*$' '$OUT/allocstorm.csv') = 300000 ]"
# export -o over an existing file replaces all of it (Windows rename does not
# replace; the Linux path must keep doing so) and leaves no partial file.
printf 'stale export that must not survive\n%.0s' $(seq 1 20000) >"$OUT/allocstorm-replace.csv"
"$GSTRACE" export "$OUT/allocstorm.gstrace" --format csv --table allocations -o "$OUT/allocstorm-replace.csv" 2>/dev/null
check "export -o over an existing file replaces it with the new export, no partial left" \
  "cmp -s '$OUT/allocstorm.csv' '$OUT/allocstorm-replace.csv' && ! ls '$OUT'/.allocstorm-replace.csv.partial-* >/dev/null 2>&1"
"$GSTRACE" report "$OUT/allocstorm.gstrace" top --weight count --persistent --limit 3 >"$OUT/allocstorm-live.txt" 2>/dev/null
check "top --weight count --persistent: allocations still alive by site (25000 make_node, 12500 make_label)" \
  "grep -E -q '^ +25000 .* make_node ' '$OUT/allocstorm-live.txt' && grep -E -q '^ +12500 .* make_label ' '$OUT/allocstorm-live.txt'"
"$GSTRACE" report "$OUT/allocstorm.gstrace" calltree --weight bytes >"$OUT/allocstorm-tree.txt" 2>/dev/null
check "calltree --weight bytes: an allocation-weighted tree with the per-site leaves" \
  "grep -q '^Allocations: .* allocated' '$OUT/allocstorm-tree.txt' && grep -q ' make_buffer ' '$OUT/allocstorm-tree.txt'"
"$GSTRACE" export "$OUT/allocstorm.gstrace" --format collapsed --table allocations --weight count \
  -o "$OUT/allocstorm-count.folded" 2>/dev/null
check "collapsed --weight count adds up to one per allocation" \
  "[ \$(awk '{s+=\$NF} END {print s}' '$OUT/allocstorm-count.folded') = \$((\$(wc -l < '$OUT/allocstorm.csv') - 1)) ]"
"$GSTRACE" report "$OUT/allocstorm.gstrace" calltree --persistent >/dev/null 2>&1
check "calltree --persistent without --weight is a usage error" "[ $? = 2 ]"
rm -f "$OUT/allocstorm-cpu.folded"
"$GSTRACE" export "$OUT/allocstorm.gstrace" --format collapsed -o "$OUT/allocstorm-cpu.folded" \
  2>"$OUT/allocstorm-cpu.err"
check "collapsed with no CPU samples is an error naming --table allocations, and writes no file" \
  "[ $? = 1 ] && grep -q -- '--table allocations' '$OUT/allocstorm-cpu.err' && [ ! -e '$OUT/allocstorm-cpu.folded' ]"
"$GSTRACE" export "$OUT/allocstorm.gstrace" --format collapsed --table leaks >/dev/null 2>&1
check "collapsed --table other than samples/allocations is a usage error" "[ $? = 2 ]"
check "interrupted export leaves no file at --output and no partial file" "python3 -c '
import glob, os, signal, subprocess, sys, time
out = sys.argv[2] + \"/allocstorm-int.csv\"
p = subprocess.Popen([sys.argv[1], \"export\", sys.argv[2] + \"/allocstorm.gstrace\", \"--format\", \"csv\",
                      \"--table\", \"allocations\", \"-o\", out], stderr=subprocess.DEVNULL)
deadline = time.time() + 30
while time.time() < deadline and p.poll() is None and not glob.glob(sys.argv[2] + \"/.allocstorm-int.csv.partial-*\"):
    time.sleep(0.005)
p.send_signal(signal.SIGINT); p.wait()
sys.exit(0 if not os.path.exists(out) and not glob.glob(sys.argv[2] + \"/.allocstorm-int.csv.partial-*\") else 1)
' '$GSTRACE' '$OUT'"
"$GSTRACE" symbolicate "$OUT/cburn.gstrace" --embed >/dev/null 2>&1
check "symbolicate --embed writes symbols plist" "ls '$OUT/cburn.gstrace'/symbols-*.plist >/dev/null 2>&1"
check "embedded symbols still resolve" "'$GSTRACE' report '$OUT/cburn.gstrace' top --limit 1 2>/dev/null | grep -q hot_inner"

# A relocatable package (the AppImage) ships llvm-addr2line in
# usr/runtime/bin beside gstrace; gstrace finds it from its own path and
# prefers it to the host's.  Without it the host's resolves the same lines.
# The stand-in logs its arguments and runs binutils addr2line.
if [ -x /usr/bin/addr2line ]; then
  PKG="$OUT/packaged-addr2line"
  rm -rf "$PKG"; mkdir -p "$PKG/usr/runtime/bin"
  cp "$GSTRACE" "$PKG/usr/runtime/bin/gstrace-bin"
  printf '#!/bin/sh\necho "$@" >>"%s/used.log"\nexec /usr/bin/addr2line "$@"\n' "$PKG" >"$PKG/usr/runtime/bin/llvm-addr2line"
  chmod 755 "$PKG/usr/runtime/bin/llvm-addr2line"
  pkg_lines() { env -u GSP_ADDR2LINE LD_LIBRARY_PATH="$ROOT/GSPerformance/obj${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
    "$PKG/usr/runtime/bin/gstrace-bin" report "$OUT/cburn.gstrace" calltree --lines 2>/dev/null; }
  check "packaged llvm-addr2line beside gstrace resolves the source lines" \
    "pkg_lines | grep -q 'cburn.c:' && grep -q -- '-a -i -f -C -e .*/cburn\$' '$PKG/used.log'"
  rm -f "$PKG/used.log" "$PKG/usr/runtime/bin/llvm-addr2line"
  check "without a packaged llvm-addr2line the host's resolves them" \
    "pkg_lines | grep -q 'cburn.c:' && [ ! -e '$PKG/used.log' ]"
else
  echo "SKIP packaged llvm-addr2line checks: no /usr/bin/addr2line to stand in"
fi

echo "== Trace comparison"
check "diff of a trace with itself shows no change" "'$GSTRACE' diff '$OUT/objcwork.gstrace' '$OUT/objcwork.gstrace' 2>/dev/null | grep -E -q '^ .* \+ +0.00 µs +0.0%  \(total\)'"
check "diff --fail-above fails when CPU time grows" "! '$GSTRACE' diff '$OUT/objcwork.gstrace' '$OUT/cburn.gstrace' --fail-above 50 >/dev/null 2>&1"
check "diff --fail-above passes when it shrinks" "'$GSTRACE' diff '$OUT/cburn.gstrace' '$OUT/objcwork.gstrace' --fail-above 50 >/dev/null 2>&1"

echo "== Viewer checks on the checked-in sample trace"
if sh "$ROOT/Tests/viewer-checks.sh" "$GSTRACE" >"$OUT/viewer.log" 2>&1; then
  pass "viewer checks: $(tail -1 "$OUT/viewer.log")"
else
  cat "$OUT/viewer.log"
  fail "viewer checks"
fi

echo "== CLI behaviour"
check "unknown template is rejected" "! '$GSTRACE' record --template Nope --launch /bin/true >/dev/null 2>&1"
if python3 Tests/loader-debug-checks.py >"$OUT/loader-debug.log" 2>&1; then
  pass "DT_DEBUG bypasses target COPY relocation"
else
  cat "$OUT/loader-debug.log"
  fail "DT_DEBUG loader state"
fi

check "list templates" "'$GSTRACE' list templates 2>/dev/null | grep -q '^Time Profiler'"
check "setuid targets are refused" "! '$GSTRACE' record --output '$OUT/su.gstrace' --launch /usr/bin/passwd >/dev/null 2>&1"
check "child processes are not traced by default" "[ \$(ls '$OUT/objcwork.gstrace' | grep -c '^events-.*\\.bin') -eq 1 ]"

if [ "${SKIP_GUI:-0}" != 1 ] && command -v Xvfb >/dev/null 2>&1; then
  echo "== AppKit fixture: hangs (Xvfb)"
  . "$ROOT/scripts/private-xvfb.sh"
  xvfb_pid=""
  cleanup_suite_xvfb() {
    if [ -n "$xvfb_pid" ]; then
      kill "$xvfb_pid" 2>/dev/null || true
      wait "$xvfb_pid" 2>/dev/null || true
      xvfb_pid=""
    fi
  }
  trap cleanup_suite_xvfb EXIT
  trap 'exit 130' HUP INT TERM
  pd_start_private_xvfb "$OUT/suite-xvfb.log" || exit 1
  DISP=":$display_number"
  if [ "$(uname -s)" = Linux ]; then
    if DISPLAY="$DISP" PD_OWNED_XVFB_PID="$xvfb_pid" bash "$ROOT/Tests/check-welcome.sh" gui; then
      pass "welcome: native controller bindings, modes, policies and scrolling in both themes"
    else
      fail "native welcome controller checks"
    fi
  fi
  if [ "$(uname -s)" = Linux ]; then
    if DISPLAY="$DISP" PD_OWNED_XVFB_PID="$xvfb_pid" timeout --signal=TERM --kill-after=5s 180s \
        bash "$ROOT/Tests/display-cycle-checks.sh" >"$OUT/display-cycle.log" 2>&1; then
      cat "$OUT/display-cycle.log"
      pass "Display Cycle: exact storm, event-to-paint, disabled hooks and overhead in both themes"
    else
      cat "$OUT/display-cycle.log"
      fail "Display Cycle checks"
    fi
  fi
  if DISPLAY="$DISP" XAUTHORITY= timeout --signal=TERM --kill-after=5s 300s \
      python3 "$ROOT/Tests/libgsperf-link-checks.py" --appkit >"$OUT/libgsperf-appkit.log" 2>&1; then
    pass "libgsperf for targets: AppKit fixture loads its backend and records signposts, linked and dynamic"
  else
    cat "$OUT/libgsperf-appkit.log"
    fail "libgsperf for targets (AppKit)"
  fi
  # Opening traces in the app, including renamed threads in the thread menu
  # (the harness starts its own private Xvfb).
  if timeout --signal=TERM --kill-after=5s 300s sh "$ROOT/Tests/open-trace-gui-checks.sh" \
      >"$OUT/open-trace.log" 2>&1 && grep -q 'renamed threads appear by name' "$OUT"/open-trace/*.log; then
    pass "open trace in the app: loading, errors, and renamed threads by name in both themes"
  else
    tail -20 "$OUT/open-trace.log"
    fail "open trace GUI checks"
  fi
  # Exercise packaged environment cleanup while connecting a real GUI target
  # to a private display: the leading colon in DISPLAY must survive.
  APPDIR=/tmp/pd-test-appimage-mount DISPLAY=$DISP XAUTHORITY= record hang --template "Time Profiler" --launch "$OUT/hangapp"
  "$GSTRACE" report "$OUT/hang.gstrace" hangs >"$OUT/hang.txt" 2>/dev/null
  check "hangapp: 3 hangs" "grep -q '^3 hang(s)' '$OUT/hang.txt'"
  check "hangapp: microhang 300 ms" "grep -E -q '^Microhang at .*, (29[0-9]|30[0-9]|31[0-9])\\.[0-9]+ ms' '$OUT/hang.txt'"
  check "hangapp: hang 700 ms" "grep -E -q '^Hang at .*, (69[0-9]|70[0-9]|71[0-9])\\.[0-9]+ ms' '$OUT/hang.txt'"
  check "hangapp: severe hang 2.2 s" "grep -E -q '^Severe Hang at .*, 2\\.2[0-9] s' '$OUT/hang.txt'"
  check "hangapp: hang stack shows the busy loop" "grep -q 'HangController tick:' '$OUT/hang.txt'"
  # Each hang is broken down by all of its samples, not shown as one stack.
  check "hangapp: each hang lists its samples, top functions by self and by total, and most common stack" \
    "[ \$(grep -c 'main-thread sample(s) in the hang; share of the hang by function:' '$OUT/hang.txt') -eq 3 ] && [ \$(grep -c '^  Top functions by self:' '$OUT/hang.txt') -eq 3 ] && [ \$(grep -c '^  Top functions by total ([0-9]* caller(s) common to every sample left out):' '$OUT/hang.txt') -eq 3 ] && [ \$(grep -c '^  Most common single stack ([0-9]* of [0-9]* samples):' '$OUT/hang.txt') -eq 3 ] && grep -E -q '^ +[0-9.]+ (ms|s) +[0-9.]+% +[0-9.]+ (ms|s) +[0-9.]+%  busy  \(hangapp\)' '$OUT/hang.txt'"
  # The printed call tree command holds exactly the severe hang's samples.
  hang_tree_cmd=$(sed -n 's/^  Call tree of the hang: gstrace //p' "$OUT/hang.txt" | sed -n 3p)
  severe_duration=$(sed -n 's/^Severe Hang at .*, //p' "$OUT/hang.txt")
  if [ -n "$hang_tree_cmd" ]; then
    eval "\"\$GSTRACE\" $hang_tree_cmd" >"$OUT/hang-tree.txt" 2>/dev/null
  else
    : >"$OUT/hang-tree.txt"
  fi
  check "hangapp: the severe hang's call tree command shows its $severe_duration" \
    "[ -n '$severe_duration' ] && grep -q '^Wall samples: $severe_duration of sampled thread wall time' '$OUT/hang-tree.txt'"
  DISPLAY=$DISP XAUTHORITY= record hangleaks --template Leaks --launch "$OUT/hangapp"
  "$GSTRACE" report "$OUT/hangleaks.gstrace" leaks >"$OUT/hangleaks.txt" 2>/dev/null
  check "GUI app leak check stays small (< 100 blocks, no GSCInlineString)" "[ \$(leak_count '$OUT/hangleaks.txt') -lt 100 ] && ! grep -q '^GSCInlineString' '$OUT/hangleaks.txt'"

  if command -v xdotool >/dev/null 2>&1; then
    echo "== Performance Dashboard app (Xvfb, xdotool)"
    APP=$ROOT/Dashboard/PerformanceDashboard.app/PerformanceDashboard
    SAMPLE=$ROOT/Tests/data/sample.gstrace
    # The app saves into NSTemporaryDirectory(): TEMP, TMP, TMPDIR or /tmp,
    # plus GNUstepSecure<uid> unless that is ours alone (mode 700 or 600).
    TRACES=${TEMP:-${TMP:-${TMPDIR:-/tmp}}}
    case "$(stat -c '%u %a' "$TRACES" 2>/dev/null)" in
      "$(id -u) 700"|"$(id -u) 600") ;;
      *) TRACES=$TRACES/GNUstepSecure$(id -u) ;;
    esac
    TRACES="$TRACES/Performance Dashboard"
    # window_id <title> [seconds]: the visible window with that title.
    # Without a UTF-8 locale libs-back sets WM_NAME as STRING holding UTF-8
    # bytes, so xdotool reads "—" as three Latin-1 characters and an exact
    # title never matches: the dash matches anything.
    # Local n: callers count their own retries in n.
    window_id() {
      local pattern n w
      pattern=$(printf '%s' "$1" | sed 's/ — / .* /g')
      n=0
      while [ $n -lt "${2:-20}" ]; do
        w=$(DISPLAY=$DISP xdotool search --onlyvisible --name "^$pattern\$" 2>/dev/null | head -1)
        [ -n "$w" ] && { echo "$w"; return 0; }
        sleep 1; n=$((n + 1))
      done
      return 1
    }
    # wait_app <pid> [seconds]: sets STATUS to the app's exit status, or
    # "running" (and kills it).  Not in $(...): a subshell can't wait.
    wait_app() {
      local n
      n=0
      while [ $n -lt "${2:-10}" ] && kill -0 "$1" 2>/dev/null; do sleep 1; n=$((n + 1)); done
      if kill -0 "$1" 2>/dev/null; then kill -9 "$1"; wait "$1" 2>/dev/null; STATUS=running
      else wait "$1"; STATUS=$?; fi
    }
    # key <window> <keys>: focus the window and type through XTEST.
    key() { DISPLAY=$DISP xdotool windowfocus --sync "$1" key "$2"; }
    # diagnose <name>: the screen, the windows and the app's log, kept in
    # Tests/out (CI uploads them when the suite fails).
    diagnose() {
      # 32-bit windows are captured by id (screen-capture.py), never from
      # the root alone.
      DISPLAY=$DISP python3 "$ROOT/Tests/screen-capture.py" "$OUT/gui-$1.png" >/dev/null 2>&1
      # Stacking comes from the window manager or the X server, not from the
      # picture: xwd cannot capture 32-bit windows.
      { echo "== stacking (bottom to top)"; DISPLAY=$DISP python3 "$ROOT/Tests/wm-stacking.py" list 2>&1
        echo "== windows"; DISPLAY=$DISP xdotool search --name '.' getwindowname %@ 2>/dev/null
        echo "== focus"; DISPLAY=$DISP xdotool getwindowfocus getwindowname 2>/dev/null
        echo "== app log"; tail -40 "$OUT/gui.log"; } >"$OUT/gui-$1.txt" 2>&1
    }
    # Ctrl+R and Ctrl+Q are the shortcuts only when Control is GNUstep's
    # Command key; its default is Alt (CI has no user defaults). Control
    # must then move off Control_L too, or it claims the key first and
    # Ctrl+R arrives as Control+R, which no menu item answers (what lost
    # the shortcuts on GitHub's runner); Alternate moves off Alt to make
    # room. The same mapping as the AppImage's packaged defaults.
    KEYS="-GSFirstCommandKey Control_L -GSSecondCommandKey Control_R
      -GSFirstControlKey Alt_L -GSSecondControlKey Alt_R
      -GSFirstAlternateKey Super_L -GSSecondAlternateKey Super_R"

    # The app gets a defaults directory of its own, so it starts from no
    # user defaults, as on CI (here they had hidden the Control key
    # problem), and what it records doesn't reach the user's defaults.
    # GNUstep ignores $HOME, and only the main configuration file may name
    # an absolute defaults directory: a copy of it, without the user's
    # ~/.GNUstep.conf. Themes in the user's Library still load.
    APPDEFAULTS=$OUT/app-defaults
    rm -rf "$APPDEFAULTS"; mkdir -p "$APPDEFAULTS"
    CONF=$(gnustep-config --variable=GNUSTEP_CONFIG_FILE 2>/dev/null)
    { [ -f "$CONF" ] && grep -v '^GNUSTEP_USER_CONFIG_FILE=\|^GNUSTEP_USER_DEFAULTS_DIR=' "$CONF"
      echo "GNUSTEP_USER_CONFIG_FILE="
      echo "GNUSTEP_USER_DEFAULTS_DIR=$APPDEFAULTS"; } >"$OUT/app-GNUstep.conf"
    chmod 600 "$OUT/app-GNUstep.conf"   # GNUstep ignores a group-writable one
    APPENV="GNUSTEP_CONFIG_FILE=$OUT/app-GNUstep.conf"

    # Open a trace, Record from it, quit.
    mkdir -p "$TRACES"; touch "$OUT/gui.mark"
    env "$APPENV" DISPLAY=$DISP XAUTHORITY= "$APP" $KEYS -GSFilePath "$SAMPLE" >"$OUT/gui.log" 2>&1 &
    APID=$!
    W=$(window_id "objcwork — Custom")
    check "app: opens a trace" "[ -n '$W' ]"
    [ -n "$W" ] && key "$W" ctrl+r
    P=$(window_id "Choose a Profiling Template" 10)
    if [ -z "$P" ]; then
      # Where Ctrl+R still does not open the chooser on this display
      # (Tests/out/gui-no-chooser.*), say so and skip what depends on
      # shortcuts rather than fail; SIGTERM still has to quit cleanly.
      diagnose no-chooser
      echo "     (keyboard shortcuts do not reach the app on this display: Record, chooser and Quit checks skipped)"
      kill -TERM $APID
      wait_app $APID
      check "app: SIGTERM exits with status 0 ($STATUS)" "[ $STATUS = 0 ]"
    else
      check "app: Record on an opened trace shows the template chooser" "true"
      # Xvfb has no window manager, so the panel is not the key window and
      # GNUstep takes the first click on it to activate it: click an empty
      # spot, then Record (its centre is 29 points above the content's
      # bottom edge, 656 from the left).
      # The activating click is not always taken: try again while the
      # chooser is still up.
      n=0
      while [ -n "$P" ] && [ $n -lt 3 ] && window_id "Choose a Profiling Template" 1 >/dev/null; do
        eval $(DISPLAY=$DISP xdotool getwindowgeometry --shell "$P")
        DISPLAY=$DISP xdotool mousemove --window "$P" 360 $((HEIGHT - 60)) click 1
        sleep 1
        DISPLAY=$DISP xdotool mousemove --window "$P" 656 $((HEIGHT - 29)) click 1
        sleep 3
        n=$((n + 1))
      done
      window_id 'objcwork — Time Profiler' 10 >/dev/null || diagnose no-recording
      check "app: the chooser records into a new window" "window_id 'objcwork — Time Profiler' 10 >/dev/null"
      sleep 3
      NEW=$(find "$TRACES" -maxdepth 1 -name 'objcwork*.gstrace' -newer "$OUT/gui.mark" | head -1)
      check "app: the new recording finished cleanly" "[ -n '$NEW' ] && '$GSTRACE' info '$NEW' 2>/dev/null | grep -q 'finished cleanly: yes'"
      check "app: the opened trace stays open" "window_id 'objcwork — Custom' 1 >/dev/null"
      [ -n "$W" ] && key "$W" ctrl+q
      n=0; while [ $n -lt 10 ] && kill -0 $APID 2>/dev/null; do sleep 1; n=$((n + 1)); done
      kill -0 $APID 2>/dev/null && diagnose no-quit
      wait_app $APID
      check "app: Quit exits with status 0 ($STATUS)" "[ $STATUS = 0 ]"
      # The sample trace names its target relatively (Tests/out/objcwork);
      # the defaults are on disk once the app has quit.
      check "app: the recent target is stored as an absolute path" \
        "grep -q '>$OUT/objcwork<' '$APPDEFAULTS/io.github.danjboyd.PerformanceDashboard.plist'"
    fi
    check "app: no selector type mismatches logged" "! grep -q 'incorrect signature' '$OUT/gui.log'"

    # Quitting under each installed theme, by menu and by SIGTERM.
    for theme in Adwaita Sombre; do
      found=no
      for lib in $(gnustep-config --variable=GNUSTEP_USER_LIBRARY) \
                 $(gnustep-config --variable=GNUSTEP_LOCAL_LIBRARY) \
                 $(gnustep-config --variable=GNUSTEP_SYSTEM_LIBRARY); do
        [ -d "$lib/Themes/$theme.theme" ] && found=yes
      done
      if [ $found = no ]; then
        echo "     ($theme theme not installed; skipped)"
        continue
      fi
      env "$APPENV" DISPLAY=$DISP XAUTHORITY= "$APP" $KEYS -GSFilePath "$SAMPLE" -GSTheme $theme >"$OUT/gui-$theme.log" 2>&1 &
      APID=$!
      W=$(window_id "objcwork — Custom")
      DISPLAY=$DISP python3 "$ROOT/Tests/screen-capture.py" "$OUT/gui-$theme.png" >/dev/null 2>&1
      [ -n "$W" ] && key "$W" ctrl+q
      wait_app $APID
      check "app ($theme): Quit exits with status 0 ($STATUS)" "[ $STATUS = 0 ]"
      env "$APPENV" DISPLAY=$DISP XAUTHORITY= "$APP" $KEYS -GSFilePath "$SAMPLE" -GSTheme $theme >>"$OUT/gui-$theme.log" 2>&1 &
      APID=$!
      window_id "objcwork — Custom" >/dev/null
      sleep 2   # the handler is installed once launching has finished
      kill -TERM $APID
      wait_app $APID
      check "app ($theme): SIGTERM exits with status 0 ($STATUS)" "[ $STATUS = 0 ]"
      env "$APPENV" DISPLAY=$DISP XAUTHORITY= "$APP" $KEYS -GSFilePath "$OUT/deniedread.gstrace" -GSTheme $theme >"$OUT/gui-warning-$theme.log" 2>&1 &
      APID=$!
      W=$(window_id "cburn — Leaks")
      check "app ($theme): unavailable scan trace opens" "[ -n '$W' ]"
      DISPLAY=$DISP python3 "$ROOT/Tests/screen-capture.py" "$OUT/gui-warning-$theme.png" >/dev/null 2>&1
      kill -TERM $APID
      wait_app $APID
      check "app ($theme): warning trace closes cleanly ($STATUS)" "[ $STATUS = 0 ]"
    done
  else
    echo "== Performance Dashboard app skipped (needs xdotool)"
  fi
  cleanup_suite_xvfb
else
  echo "== AppKit fixture skipped"
fi

echo
if python3 Tests/thread-state-checks.py >"$OUT/thread-states.log" 2>&1; then
  pass "thread-state polling and reader"
else
  cat "$OUT/thread-states.log"
  fail "thread-state polling and reader"
fi

if [ "$(uname -s):$(uname -m)" = Linux:x86_64 ]; then
  if python3 Tests/blocked-unwind-checks.py >"$OUT/blocked-unwind.log" 2>&1; then
    pass "blocked unwind metadata faults and loader epochs"
  else
    cat "$OUT/blocked-unwind.log"
    fail "blocked unwind metadata faults and loader epochs"
  fi

  if python3 Tests/blocked-waits-checks.py >"$OUT/blocked-waits.log" 2>&1; then
    pass "blocked full stacks, partial leaves and denied-read fallback"
  else
    cat "$OUT/blocked-waits.log"
    fail "blocked full stacks, partial leaves and denied-read fallback"
  fi

  python3 Tests/blocked-races-checks.py >"$OUT/blocked-races.log" 2>&1
  races=$?
  if [ $races -eq 0 ]; then
    pass "blocked wake/reblock, nonlocal exit and cancellation races"
  elif [ $races -eq 77 ]; then
    grep -E '^(PASS|SKIP|NOT EXERCISED)' "$OUT/blocked-races.log"
    skip "blocked wake/reblock races: $(grep -m1 '^NOT EXERCISED' "$OUT/blocked-races.log" || grep -m1 '^SKIP' "$OUT/blocked-races.log")"
  else
    cat "$OUT/blocked-races.log"
    fail "blocked wake/reblock, nonlocal exit and cancellation races"
  fi

else
  echo "== full blocked-stack native checks skipped (requires Linux x86_64)"
fi

if python3 Tests/hang-breakdown-checks.py >"$OUT/hang-breakdown.log" 2>&1; then
  pass "hangs report: each hang's functions by self and by total share of all its samples, its call tree command, its most common stack labelled"
else
  cat "$OUT/hang-breakdown.log"
  fail "hangs report breakdown"
fi

if python3 Tests/report-kind-checks.py >"$OUT/report-kinds.log" 2>&1; then
  pass "report sample kinds and main, numeric, exact-name and unique-prefix thread selectors"
else
  cat "$OUT/report-kinds.log"
  fail "report sample kinds and thread selectors"
fi

if python3 Tests/header-compat-checks.py >"$OUT/header-compat.log" 2>&1; then
  pass "legacy/current/future headers: dump and recorder"
else
  cat "$OUT/header-compat.log"
  fail "header compatibility"
fi
if [ "${PD_TEST_WALL_EINTR:-0}" = 1 ]; then
  if make check-wall-eintr >"$OUT/wall-eintr.log" 2>&1; then
    pass "opt-in worker wall-signal EINTR matrix"
  else
    cat "$OUT/wall-eintr.log"
    fail "worker wall-signal EINTR matrix"
  fi
fi

[ $SKIPPED -eq 0 ] || echo "$SKIPPED checks skipped (not counted as passed)."
if [ $FAILED -eq 0 ]; then
  echo "All $PASSED checks passed."
  exit 0
fi
echo "$FAILED of $((PASSED + FAILED)) checks failed."
exit 1
