# Profiling your GNUstep application on Linux

Build Performance Dashboard with Clang and libobjc2. Targets run against
their own libraries; the injected C agent does not link GNUstep or libobjc.
Linux x86_64/glibc is the v0.1.0 target platform. GCC and Clang C programs
are tested; Clang/libobjc2 GNUstep programs are tested. CPU profiling of GCC Objective-C with
Debian 13’s legacy GNU runtime passes at -O0 and -O2. Objective-C allocation
class labels and Zombies with that runtime remain unverified. Musl, static launch recording,
32-bit binaries and Windows packages are outside this release's contract.

Run GCC/legacy-runtime targets from an environment configured for their own
runtime. The managed libobjc2 toolchain uses SONAME `libobjc.so.4.6`, but also
provides a compatibility symlink `libobjc.so.4` pointing to it. If its library
directory remains on `LD_LIBRARY_PATH` after sourcing its `GNUstep.sh`, a
legacy target needing `libobjc.so.4` can load libobjc2 instead of the GNU
runtime. Before profiling, check `ldd /path/to/target` in the target's intended
environment and confirm that `libobjc.so.4` resolves to the distribution's
legacy runtime, outside the managed toolchain. The issue is the compatibility
alias and search path, not identical SONAMEs.

## Build a useful target

Keep debug information (`-g`) alongside your optimized build (`-O2`).
Install the host libunwind runtime (`libunwind8` on Debian/Ubuntu) so launch
recordings can unwind code without frame pointers. On aarch64 (from
v0.1.14) samples always follow frame pointers, because libunwind is not safe
to call from the sampling signal handler there; allocation, I/O and
reference-count stacks still use libunwind. From v0.1.15 a sample in a leaf
function without a frame record (the aarch64 default) takes the leaf's caller
from the link register, so `-mno-omit-leaf-frame-pointer` is no longer needed;
`gstrace info` counts these samples as `leaf callers from LR`. In v0.1.14 such
samples omitted the caller. Attach uses kernel
frame-pointer chains: use `-fno-omit-frame-pointer` for useful callers there.
A sample that lands while the thread is inside `malloc`, `free` or another
allocator entry point is unwound with frame pointers instead of libunwind,
because libunwind can allocate while the interrupted allocator holds its lock.
`gstrace info` shows the total as a warning,
`Allocator-interrupted signal frame-pointer fallbacks: N`, and (from v0.1.10)
always prints `allocator frame-pointer fallbacks: N of M signal samples`,
including when N is 0; each such sample is flagged in the trace. For CPU-bound code
it is usually zero; for allocation-heavy code it is roughly the share of time
spent in the allocator. Those samples keep full callers only where code is
built with `-fno-omit-frame-pointer`.
`addr2line` enables source-line lookup. On Linux the search order is:
1. A packaged `llvm-addr2line`, found from the program's own path. The
   AppImage ships one in `usr/runtime/bin`, beside `gstrace` and three
   directories above the app's executable.
2. The host's `llvm-addr2line`: `/usr/bin/llvm-addr2line`, a versioned
   `llvm-addr2line-N` or `/usr/lib/llvm-N/bin`, newest first.
3. binutils' `/usr/bin/addr2line`.
Prefer LLVM's for clang-built code: binutils `addr2line` 2.44 and earlier drops
an inlined function whose code is split into several ranges (DWARF 5, clang's
default), so a `static inline` from a header is shown under its caller's
name. `GSP_ADDR2LINE=/absolute/path` chooses the tool. Stripped binaries can
still expose Objective-C method names, but that is not a replacement for
keeping the matching executable and debug files.

## Record a repeatable operation

Choose Time Profiler, select the executable or .app bundle, and record a
specific interaction. Stop, select the relevant timeline range, and inspect
the call tree and Extended Detail. Hangs identify main-thread stalls.
Start a separate Allocations or Leaks recording for memory questions:
allocation instrumentation and stop-the-world scanning change timing.

Sanitizer-built programs (AddressSanitizer, ThreadSanitizer, MemorySanitizer,
HWAddressSanitizer) own the allocator. With one loaded, the agent forwards every
allocation call to the sanitizer and turns off Allocations, Leaks and Zombies;
the target prints a `gsperf: warning:` line and `gstrace info` shows the same
warning. Time Profiler, hangs and blocked-thread sampling still record.

Use the same inputs and interaction before and after a change. Warm up both
runs consistently, avoid competing workloads, and repeat runs rather than
treating one difference as conclusive.

```sh
gstrace record --template 'Time Profiler' -o before.gstrace -- ./MyApp.app/MyApp
gstrace record --template 'Time Profiler' -o after.gstrace -- ./MyApp.app/MyApp
gstrace diff before.gstrace after.gstrace
gstrace diff before.gstrace after.gstrace --fail-above 10
```

The threshold compares the measured workload, not a statistically established
regression. CPU samples, wall-clock hangs and allocation bytes measure different
things. Conservative leaks are candidates: hidden pointers can cause false
reports and stale pointer values can hide real leaks.

### Repeat runs and gate on noise

One run against one run cannot tell a 5% regression from scheduler,
cache and frequency noise. Record each side several times and let `diff`
compare medians:

```sh
gstrace record --repeat 5 -o before.gstrace --launch ./MyApp.app/MyApp
gstrace record --repeat 5 -o after.gstrace --launch ./MyApp.app/MyApp
gstrace diff before.gstrace after.gstrace --fail-above 5
```

`--repeat n` (1 to 50) runs the same command n times in sequence, after
`--warmup k` discarded runs (default 1 with `--repeat`). Every run gets the
same executable, arguments, `--env` additions, working directory and
instruments; `--time-limit` applies to each run. A failed run (non-zero exit
or incomplete capture) stops the set unless you pass `--keep-going`; the
command then exits with the first failure's code. Ctrl-C stops the current
run and records no more; the set is kept, the stopped run is marked
interrupted and never counts as usable (it measured only part of the
workload), and `record` exits 130. `--repeat` needs
`--launch`: an attached process is already running and can be recorded only
once, so `--repeat` with `--attach` is a usage error (exit 2).

The result is a **run set**: `before.gstrace` is an ordinary trace of run 1,
and also holds `RunSet.plist` and `runs/2.gstrace` … `runs/n.gstrace`.
`gstrace info` lists the runs and which are usable (exit 0, capture
complete, launched exactly like the set). `report` and `export` show run 1
and say so on stderr; `report --run n` shows another run.
**Versions before 0.1.11 read run 1 only**, silently.

The app opens a run set at run 1. A run menu in the control bar shows the
other runs (unusable ones are marked; the tooltip says why), and the window
title and caption say "run n of m". **Compare Runs…** (or Analysis ▸
Compare Recording…) diffs the run on show against another run of the set,
starting with the first other usable run. It compares single runs, like
`diff --run`; use `gstrace diff` for medians and noise gates over the whole
set.

`diff` on a run set uses every usable run (`--run n` compares single runs
instead). A plain bundle on one side counts as a set of one. Each row shows
the median of both sides and its spread, the raw median absolute deviation
(MAD; 3 × raw MAD is about 2σ for normally distributed noise), and
`noise` = |change| / max(MAD before, MAD after, floor). The floor is
max(one sampling quantum, 0.5% of the before median): the sample interval
for CPU time, 1 µs for signpost p95, 1 byte for bytes. Without it, identical
runs (MAD 0) would turn any one-sample change into a regression.

With run sets, `--fail-above P` fails (exit 1) only when the total (for
signposts, any interval name's p95) grew by more than P percent **and**
by more than `--noise-k k` × that spread (default 3). Gating on noise needs at
least 3 usable runs on each side; with fewer, `diff` exits 3. Two plain
bundles keep the single-run behaviour.

`--fail-above-abs <value><unit>` adds an absolute floor: a row fails only
when its change is above `--fail-above` **and** above this amount, in the
kind's own unit (a time such as `0.5ms`, `200us` or `1s` for CPU, wall and
signpost kinds; a size such as `64KiB` or `2MiB` for allocations, leaks,
files and network). It needs `--fail-above`. With run sets, all three gates
must pass: percentage, absolute floor, and noise. The floor does not change
how noise is measured. Use it for fast intervals, where a few microseconds
of real but harmless change is a large percentage, for example
`--kind signposts --group-by message --fail-above 20 --fail-above-abs 0.5ms`.
It applies to every row the percentage gate checks: each signpost row (each
group with `--group-by`) and the total for the other kinds.

Sets are recorded one after the other, not interleaved, so drift between
the two recordings (heat, page cache, other load) is not cancelled, and the
noise test does not model it: it only sees the spread within each set. On
the development host, the medians of two sets of the same workload moved by
up to ±3.8% while the spread within a set was about 1%. Set `--fail-above`
at or above the drift you measure (start at 5%). To measure it, record two
baseline sets and diff them against each other. `RunSet.plist` records each
run's start time and duration so you can look for a trend.

### Interleaved A/B: `gstrace bench`

Run sets recorded one after the other share any drift between them.
`gstrace bench` records the two commands interleaved instead and compares
them pair by pair:

```sh
gstrace bench --pairs 5 --kind signposts --fail-above 2 \
  --instrument points-of-interest -- ./server-old --vs ./server-new
```

- Everything before `--` is an option. The before command follows `--`, and
  the after command follows `--vs`. A missing `--vs` or an empty side exits 2.
- `--pairs N` (default 5) records N runs of each command, in blocks of two,
  after `--warmup K` warm-up blocks (default 1), which are discarded.
- `--order abba` (the default) alternates which command goes first in each
  block (A B, B A, A B, ...). With a steady drift, the pairs' differences
  then alternate in sign and cancel. `--order alternate` always runs A first,
  so a drift of d per run becomes a constant +d on every pair. `--order random
  --seed S` draws each block's order from S, and the seed is recorded.
- The result is two ordinary run sets, `<output>/before.gstrace` and
  `after.gstrace` (`--output`, default `bench-<date-time>`), with the same
  Bench identifier. Each run also records its `Sequence` (position in the
  combined order) and `Pair`. Record options (`--template`, `--instrument`,
  `--env`, `--cwd`, `--time-limit`, ...) apply to both commands. `--keep-going`
  carries on after a failed run, and `--force` replaces an earlier bench in
  the same directory.
- bench ends with `diff --paired`, so its exit code is the diff's: 0 pass, 1
  regression, 3 too few usable pairs.
- When the bench program itself changed between two builds, compare them
  with one bench binary: `--vs` measures the libraries only if the driver is
  held constant (see [the Trellis baseline](v0114-trellis-baseline.md)).

`gstrace diff` compares two sets from one bench pair by pair by default
(`--unpaired` gives the ordinary run-set view). For each pair, d = after -
before. The change is the Hodges-Lehmann estimate of the d values: the
median of all pairwise averages (d_i + d_j) / 2, i <= j. It is as robust as a
median, but it does not let the alternating +-d of abba blocks win just
because one sign is in the majority. The spread is the raw MAD of the d
values about that estimate (since v0.1.14; before, about their median,
which let two outlying pairs read as noise 11 on a null row), floored as
for run sets. A pair whose before or after run is
unusable is left out. `--paired` on sets that do not come from one bench
exits 2.

The floor is one sample quantum or 0.5% of the before median, whichever is
larger. Since v0.1.14 a CPU function row's floor also counts its samples:
0.6745 √n samples, about the MAD of a count that varies by sampling luck,
capped at 3 samples so large rows of steady work keep their sensitivity.
The `(total)` row, which a CPU diff gates on, keeps the plain floor. A small
row that reads noise 3 or more between two runs of the same build is still
possible; read the row's samples before acting on it.

Gate a workload that runs for a fixed time, or whose runs fall into two
modes, on signposts or on a paired bench, not on unpaired CPU run sets:
such a row's per-run values can be 1–6 ms in some runs and 12–23 ms in
others, so two sets of five runs can draw different modes and differ
beyond noise, and no floor fixes that. On two back-to-back `--repeat 5`
sets of `Tests/fixtures/httpish.m`, the CPU total read +2.8% at noise 3.4
and failed `--fail-above 2`.

On a fixture that gets 1% slower every run, whichever side it is on
(`Tests/fixtures/drift.c`, 5 pairs):

| | abba | alternate | sequential run sets |
|---|---|---|---|
| apparent change | 0.0% | +1.0% | +4.9% |

With a real 3% slowdown on top, abba bench reports +3.0% (noise 6.1) and
fails `--fail-above 2`. An unpaired diff of the same runs passes
`--fail-above 5`.

For `--kind signposts`, a run's value for each interval row is the
nearest-rank p95 of that run's intervals (rank ⌈0.95 n⌉). With fewer than
20 intervals per run, that is the run's slowest interval, so a single
interval that was descheduled carries its whole delay into the run's value
and its pair. With 20 or more, the single slowest interval drops out.
Record at least 20 intervals per run when you want a steady per-run value.

The test suite's own noise check (`Tests/repeat-noise-check.sh`) gates on
bench for this reason. cburn against itself must pass `--fail-above 10`.
cburn with a 25% busy-loop slowdown must fail and measure at least +15%. The
check also records three sequential run sets and logs their diff, without
gating on it, as a record of how much the host drifts. On a laptop on the
powersave governor, two sequential sets of the same workload differed by
19.4%, and the 25% slowdown read −10.2%.

On Linux, `gstrace record --launch` propagates a program's normal exit code.
A recorder-requested time limit or user stop remains successful when the
program exits successfully or terminates from the requested SIGTERM. If it
ignores SIGTERM for three seconds and the recorder kills it, the command
returns 137 and reports the escalation. Other signals return 128 plus the
signal number. `gstrace info` shows the raw `ExitStatus` and the `StopReason`
(`exited`, `requested-terminate`, `escalated-kill`, `signal`, or `unknown`
when a wait status is unavailable or unexpected). A complete
trace stream can survive an abnormal target exit: “finished cleanly” describes
the stream's final record, not a successful program shutdown. Attach and
Windows exit policies are unchanged.

## Read warnings and preserve evidence

Recording warnings disclose dropped samples, incomplete recordings,
unavailable leak scans and fallback to frame pointers. An unavailable scan
does not mean zero leaks. `gstrace info` shows diagnostics; `report ... leaks`
and `diff --kind leaks` fail when their latest leak result is unavailable.

Save As copies the trace bundle. Before moving it to another machine, embed
symbol names while the matching executable and libraries are still available:

```sh
gstrace symbolicate before.gstrace --embed
gstrace info before.gstrace
```

Embedding names does not bundle source or debug files. Preserve those
separately if source locations are needed. Inspect recordings before sharing:
they may contain file paths, peer addresses, log text and application data
included in signpost messages.

## Choose instruments and account for their cost

Start with Time Profiler for a CPU question, then make a separate memory
recording. Enabling more recording types changes the work done by the target.
There is no fixed overhead percentage: it depends on event volume, stack
depth, live heap size, number of threads, and scan frequency.

| Recording type | Expected cost and effect on interpretation |
|---|---|
| Time Profiler | A CPU-time timer per thread, normally every 1 ms of CPU, interrupts it to unwind a stack. More active threads and deeper stacks cost more. Libunwind and frame-pointer fallback have different coverage and cost. |
| Hangs | Main-thread wall samples, normally every 10 ms, plus run-loop observations. Distinguish main-loop stalls from CPU consumption and background loading. |
| Allocations | Hooks every allocation/free, captures allocation stacks, interns definitions, and writes events through rings. Allocation-heavy workloads can incur substantial CPU, memory and trace-size costs; sampled CPU can include work induced by these hooks. |
| Leaks | Enables allocation/live-block tracking and periodically stops threads to scan roots and the heap. Larger live heaps and more frequent scans increase memory and pause costs. A scan-induced pause is not evidence of the same pause without recording. |
| Zombies | Retains deallocated objects and records reference-count history. Memory growth is intentional and changes object lifetimes; use a short targeted reproduction. |
| File Activity / Network | Interposes I/O calls, captures stacks and emits records. Cost scales with call count, especially many tiny operations, rather than just transferred bytes. |
| Points of Interest / os_log | Emits strings and events for enabled annotations. Usually sparse, but high-volume logging still allocates/buffers/writes; unrecorded signposts are no-ops. |
| System Time Profiler | Kernel perf sampling avoids target preload hooks. Sampling frequency and stack capture still cost resources; it is a different recording mode, not a zero-cost control. |

For example, the same local Arlen API-reference workload completed 900
successful requests in each of two recordings. CPU-only sampled CPU was
1.134 s; combined CPU/allocations/leaks was 1.831 s. RSS after the third batch
was 34,324 versus 58,108 KiB. These observations explain why combined totals
should not be read as app-only cost. They are one pair, with scheduling,
background work and scans, **not a calibrated slowdown factor**. The combined
run's latest conservative scan reported zero leaked blocks; that does not
remove its tracking cost. See [the workload and limits](v0.1.3-dogfood.md).

With Allocations, File Activity or Network on, the Time Profiler shows the
recorder's own work in the target (its hooks' bookkeeping and stack walks) as
`<Recording Overhead>`, and charges the application only for the calls the
hooks forward, such as the real malloc or write. Shares of the application's
CPU time therefore stay close to a CPU-only recording; the overhead row says
how much CPU the recorder itself took.

To measure recording overhead, repeat a fixed workload unrecorded, CPU-only,
and with one additional recording type at a time. Compare externally measured
elapsed time, throughput/latency and peak resident memory; keep input, build,
warm-up, hardware and background load consistent. Repeat runs and report
variation. Preserve scan intervals, sample periods, event counts, dropped
records and exact target/recorder identities. Sample weights and a signpost
interval answer different questions from elapsed performance of an
uninstrumented application.


## Inspect unresolved function names

`gstrace info TRACE` reports how many display-frame entries remain unresolved
across distinct stacks referenced by the process's recorded events, with a
breakdown for modules containing unnamed frames. Repeated addresses in two
stacks count twice; repeating one stack in many events does not increase this
primary denominator. Unused stack definitions and transparent agent frames
are excluded. The summary is process-wide, even when requested alongside a
filtered report with `gstrace report TRACE allocations --symbol-summary`.

For traces with CPU samples, a separate CPU-sample-weighted line counts those
frame entries using each sample's overrun weight (zero means one); wall samples
are excluded. It is omitted for Allocations-only traces. CSV export and normal
report output do not acquire these extra lines.

An image can contain both named and unnamed functions. Raw image+offset labels
can reflect stripped or missing exact images/debug files; they are not a claim
of broken unwinding or missing allocations. Embedded name snapshots retain
raw fallback labels too. The summary recognizes the exact legacy raw-address
and image-name/hex-offset label forms against the recorded image/address,
including a zero return address, without treating an arbitrary function-name
`+0x` suffix as unresolved. It does not fetch symbols or rewrite trace files.

When an image has no `.symtab` and no debug file, only exported functions
are named from `.dynsym`. A frame in an unexported function (common in
Debian's libc) is then labelled with the nearest exported function that starts
before it, as `~export+0xN`, where N is the offset of the frame's function
from that export (or of the address, when function boundaries are unknown).
The `~` means "located by", not "is": the frame is in an unnamed function
somewhere after `export`, and it still counts as unresolved in
`--symbol-summary`. Exports more than 256 KiB away are not used. Nothing is
fetched over the network (no debuginfod); installing the distribution's debug
symbols gives exact names.

`gstrace diff --kind cpu` folds locator rows to `~export [image]`, adding
their time, because offsets split one row differently on each side (an
address offset where function boundaries are unknown, or a function present
in only one build). The folded row covers every unnamed function located from
that export. `--keep-locators` keeps each `~export+0xN` row apart.

A function in a native image is named from the first of these that has it:

1. the host's debug file for the image's build ID (under `/usr/lib/debug`
   or `GSP_DEBUG_ROOTS`), or the image's own `.symtab`;
2. the image's `.dynsym` (exported functions);
3. a packaged table of the image's unexported functions;
4. the `~export+0xN` locator.

The AppImage ships one such table: the libc of the Debian 13 image it is
built in, from Debian's `libc6-dbg`. Its file is
`usr/runtime/share/gsperformance/libc-symbols/<build-id>.tsv`. A table names only the
build whose build ID is in its file name and header. So on a host whose
`libc.so.6` is that exact build, frames such as `__syscall_cancel_arch` and
`start_thread` get their plain names. Any other libc keeps the locator. A
table frame counts as resolved. `gstrace info` lists how many frames each
module had named from the table, and the glibc version the table was built
from, for example
`libc.so.6: 138 of 159 named from the packaged table (glibc 2.41-12+deb13u6)`.
gstrace and the app look for tables in `GSP_LIBC_SYMBOLS` (an absolute
directory) when it is set. Otherwise they look in
`share/gsperformance/libc-symbols` and `runtime/share/gsperformance/libc-symbols`
under each of the first three ancestors of their own executable's directory:
gstrace (`usr/runtime/bin`) reaches the AppImage's table through the first,
the app (`usr/app/PerformanceDashboard.app`) through the second. A trace's embedded `~` names are replaced from a
matching table as well.

### Objective-C method names

GNUstep's libraries are stripped, so `-[Class selector]` names come from the
recorder's dump of the method tables. It names the methods the compiler
emitted. Methods added at run time with `class_addMethod` are not named
under their own entry. GNUstep's behaviours copy implementations that the
source class already names, so on the test fixtures and the Dashboard app
no names are lost. If a class's method table changes while it is being
read, that class is skipped, and `gstrace info` warns: "Method names: N class
method tables changed while they were read and were skipped".

On libobjc2 the agent does not read compiled method names in the target.
It records each method's selector entry (its image, build ID and offset),
and at the end of the recording the recorder reads the names from the image
files, checking each file's build ID and selector section first, and keeps
them in the trace as `selector-names.bin`. A trace opened later uses those
names first and the image file only if it is still there with the same build
ID. A method whose name cannot be read that way stays unnamed, and `gstrace
info` counts it under "compiled method names" with the reason: for example
an image without a build ID, a relocation type the reader does not handle,
or an image file that has been replaced. Traces from v0.1.18 opened in
v0.1.17 or earlier show these methods by address.

**Known limitation.** libobjc2 2.3's `sel_getName` reads its selector-table
entry after releasing the table's lock, and the table's vector is
reallocated when it fills (at 65,536 registered selectors beyond 65,536
reserved slots, then at each doubling). Up to v0.1.17 the method dump named
compiled methods through `sel_getName` and was exposed to that; from v0.1.18
it is not, and `Tests/selector-boundary-checks.py` records a process across
the reallocation. In zombie mode the agent still calls `sel_getName` for the
selector sent to a zombie, with the same exposure. Selectors registered only
at run time (not in an image's selector section) are not named by the
method dump.

## Blocked Linux wall attribution (development)

Opt-in x86_64 cooperative caller stacks and explicit partial syscall leaves
are documented in [the blocked stack design](v019-blocked-stacks.md). Use
`--wall-threads blocked` for launch recording and `--kind wall-blocked` for
reports. `wall-running` uses CPU weights at one millisecond per tick. This
local development feature has not passed the ARM64 or server rerun gates.

## Source lines in reports

`report TRACE top --lines`, `calltree --lines`, and
`allocations --by-stack --lines` annotate each displayed function with a
representative source location. A function can cover several source lines;
that annotation is a navigation aid, not a claim that every sample belongs
to the displayed line. Missing debug information is shown as unavailable.
Use `top --by-line` for self time by function and source line, or
`allocations --by-line` for self and inclusive allocated bytes by function
and line. Allocation categories have no stack location; `allocations --lines`
without `--by-stack` or `--by-line` is rejected. Reports without stacks reject
`--lines` rather than silently ignoring it.

Line grouping preserves the report's sample interval, range, thread selectors
and call-tree filters. Each sample or allocation contributes self weight only
to its leaf after those filters. Unknown locations remain explicit buckets;
no source line is guessed from a nearby symbol. Optimized builds can move or
combine instructions, so line attribution follows their DWARF mappings.
Instructions the compiler maps to line 0 (code merged from several lines,
common at `-O2`; about a fifth of the line rows in a clang `-O2` build) have no
source line. Their samples name the file and say so, as
`[TRLayoutNode.m: no line number]`: the debug information is present, and
`[source unavailable]` is kept for frames with no usable debug information.
In an inline chain each frame shows its own location or label; a frame
without a line never borrows the line of the function inlined into it.

Source lookup uses a persistent `addr2line -a -i -f -C` session per image
(either tool),
with at most 32 persistent helpers, and caches answers by recorded image
identity, verified local debug-file identity and offset. Helpers have bounded
response size and read time; missing tools/debug information or broken helpers
leave source locations unavailable. A failed or timed-out address is not
asked again, and an image whose helper fails twice and whose one-shot
fallback then also fails is marked unavailable: further lookups for it start
no process, and `gstrace` prints `source lines unavailable for <image>` once.
Process image updates, a reload, or a changed image or debug file clear these
marks and the caches. This changes analysis only; trace records remain
unchanged.

Inline DWARF chains expand into synthetic frames labelled `[inline]` in
call trees, top functions and displayed allocation stacks. The outer frame
remains the real function. Self time or bytes belong to the innermost inline
frame and its source line; outer inline/physical frames receive inclusive
weight. Per-line mode retains each chain entry's own location, including the
call site for outer frames. This happens at analysis time; saved stacks,
addresses, trace format and physical-stack exporters are unchanged. Missing
or invalid debug information keeps the physical frame rather than inventing
inline attribution. Inline annotations require the matching local debug file
and are not part of the portable name-only embedded symbol snapshot.
So the JSON summary's `topFunctions` from the recording host can differ from
the same trace read elsewhere whenever a sample lands in inlined code;
`gstrace export --format json --physical-frames` leaves the expansion out,
keeping self time with the physical function, and gives the same rows on
both hosts. The other export formats always use physical frames.

A local synthetic benchmark with 300,000 samples and 3,000 distinct optimized
addresses resolved every address in three fresh-process runs per version.
Median source-lookup time was 62.707 seconds with per-address subprocesses and
0.617 seconds with persistent sessions (101.7 times faster). These numbers
exclude trace parsing and fixture build time and do not predict whole-app
speed. `Tests/source-line-benchmark.py --baseline-framework PATH` reproduces
that comparison using a separately built baseline framework.

Persistent helpers allow 30 seconds for their first DWARF query and 3 seconds
for subsequent queries. A failed process is evicted and respawned once for
that image; after a second failure, bounded one-shot queries use address
markers to delimit their result. Failed lookups are not cached. Images beyond
the persistent helper limit also use one-shot queries. A verified image/debug
file stamp pair bypasses repeated ELF/build-ID checks on cache hits; a changed
stamp forces verification again.

The app resolves source/inline cache misses in the background. Its inspector
and call trees initially keep physical frames, then refresh after a coalesced
main-thread notification. No symbolicator map lock spans subprocess I/O;
requests for the same image are serialized independently. CLI and existing
background analysis workers use synchronous lookup. Stale worker results are
discarded after image invalidation, and failed queries do not create an
automatic GUI retry loop. Windows pipe I/O still requires native validation.

## Thread selectors

Reports accept `--thread main` to select the thread marked main in the trace,
or a numeric thread ID. Raw names and displayed names (such as
`Main Thread 42`) use an exact match first; otherwise, raw names use a unique
case-insensitive prefix. Unknown or ambiguous selectors fail with a listing
of every recorded thread ID and displayed name. Repeat `--thread` for an
explicit union, or use `--thread all` alone.

## Convert clock checkpoints to trace ranges

`gstrace info trace.gstrace` prints each process's recorded `start_ns`
(CLOCK_MONOTONIC) and `start_realtime_ns` (CLOCK_REALTIME) header values.
`gstrace export trace.gstrace --format json` includes the same integer fields
for the selected process. For a single-process trace, origin = `start_ns`:
a CLOCK_MONOTONIC checkpoint `t` becomes `seconds = (t - start_ns) / 1e9`
for `--range`. In a multi-process trace, ranges are relative to the earliest
`start_ns` among all recorded processes. Real-time origins are for wall-clock
correlation; do not subtract one from a monotonic checkpoint.


## Measure phases with signposts

Give phases stable names so recordings can be compared across builds. A
Trellis-style render pass can mark a containing `Frame` and its `Style`,
`Layout` and `Draw` phases:

```objc
os_log_t phases = os_log_create("com.example.renderer", "Phases");
os_signpost_id_t frame = os_signpost_id_generate(phases);
os_signpost_interval_begin(phases, frame, "Frame", "");
os_signpost_id_t style = os_signpost_id_generate(phases);
os_signpost_interval_begin(phases, style, "Style", "");
updateStyles();
os_signpost_interval_end(phases, style, "Style", "");
os_signpost_id_t layout = os_signpost_id_generate(phases);
os_signpost_interval_begin(phases, layout, "Layout", "");
layoutTree();
os_signpost_interval_end(phases, layout, "Layout", "");
os_signpost_id_t draw = os_signpost_id_generate(phases);
os_signpost_interval_begin(phases, draw, "Draw", "");
drawTree();
os_signpost_interval_end(phases, draw, "Draw", "");
os_signpost_interval_end(phases, frame, "Frame", "");
```

Record Points of Interest together with Time Profiler and Allocations to
correlate phases with CPU and allocation events:

```sh
gstrace record --instrument points-of-interest --instrument time-profiler \
  --instrument allocations --launch ./renderer
gstrace report run.gstrace signposts --rollup --sort p95
gstrace report run.gstrace signposts --rollup --exclusive --thread main --range 1.0-2.0
gstrace export run.gstrace --format csv --table signpost-rollup -o phases.csv
gstrace diff before.gstrace after.gstrace --kind signposts --fail-above 10
```

Each `(subsystem, category, name)` row contains interval count, total, mean,
p50, p95, maximum and minimum duration. Percentiles use nearest rank:
`ceil(count * percentile / 100)`, counting from one. For small groups p95
can therefore equal the maximum. Zero-duration intervals remain in the
count and distribution. `--sort` accepts `total` (default), `p95`, `max`
and `count`. `--limit` limits displayed rows.

`--group-by` splits rows by the interval's message, for servers that name
one interval per request and put the route in the message:

```sh
gstrace report srv.gstrace signposts --rollup --group-by message            # "/json", "/db", ...
gstrace report srv.gstrace signposts --rollup --group-by 'message-prefix:?' # "GET /db?id=4" -> "GET /db"
gstrace diff before.gstrace after.gstrace --kind signposts --group-by message-prefix:/ --fail-above 10
```

`name` (the default) keys rows by subsystem, category and name only.
`message` adds the begin message (the end message if the begin has none).
`message-prefix:<sep>` adds the message up to the first `<sep>` after its
first character, so `/db/users/3` with `/` is `/db`; a message without
`<sep>` is used whole. Intervals with no message are grouped as
`(no message)`. In `diff --kind signposts`, each group is a separate row,
and `--fail-above` gates each one.

`--within <name> [--message <m>]` restricts `report calltree` and `report
top` (CPU, `--kind wall`, `wall-blocked`, `wall-running`, or allocation
stacks with `--weight`) to samples taken inside intervals of that name, on
the interval's own (begin) thread. `--message` keeps only intervals whose
begin message (or end message, when the begin has none) is exactly `<m>`.
Overlapping intervals on a thread are merged, so nested ones are not
counted twice. A sample belongs to an interval when its timestamp is in
`[begin, end)`; a CPU sample covers the sampling interval before its
timestamp, so CPU near an interval edge is attributed by that timestamp.

```sh
# where do /db requests wait?
gstrace report srv.gstrace calltree --kind wall-blocked --thread all --within Request --message /db
gstrace report srv.gstrace top --within Request --message /json
```

Intervals use half-open windows `[begin, end)`. An allocation, CPU sample or
event exactly at the begin belongs to the interval; one exactly at the end
does not. The recording's final zero-duration intervals are still counted.
`--range` clips overlapping intervals before duration statistics and work
metrics are calculated, and reports the number clipped. `--thread` selects
intervals by their begin thread; the own-thread CPU column uses that thread.
See [Thread selectors](#thread-selectors) for selector syntax.
The all-thread column continues to include other recorded threads in the
selected intervals. Cross-thread begin/end pairs keep the begin thread as
their owner.

CPU columns are sampled milliseconds: CPU sample weights multiplied by the
recorded CPU interval. Wall samples are excluded. Weights belong to their
sample timestamps and are not prorated at range edges. Parallel CPU time can
exceed wall duration. Allocation count and bytes count allocation events,
including reallocations at their new size; they are not live-heap growth,
and frees do not subtract from them. CPU and allocation fields are marked
unavailable when the recording cannot establish that they were captured.
Known recorded zero work is shown as zero.

Inclusive rollups count nested work in each containing interval.
`--exclusive` subtracts the union of strictly contained intervals on the
same begin thread from duration, CPU, allocations and event counts. Two
levels of nesting are subtracted once, and overlapping child windows are
merged. Equal-boundary intervals are peers; partially crossing spans are
not parent/child. Named signpost events from all threads are counted in
the remaining windows. All-thread CPU, allocations and events are temporal
correlations, so unrelated concurrent work can appear in a phase.

Unmatched end markers are retained and reported, including rows with no
matched interval. Unmatched begins are truncated at the process's last
recorded timestamp and counted as truncated intervals. Their observed
durations enter the distribution; their true duration remains unknown.
The rollup header and CSV include clipped, unmatched-begin, unmatched-end
and truncated counts. The CSV table exports whole-process inclusive
rollups, integer duration nanoseconds, sampled CPU milliseconds, recorded
capability flags, allocation fields and an `events_json` name/count object.

`diff --kind signposts` now compares **per-name p95**, replacing its earlier
mean-duration comparison. Count and total duration appear alongside p95.
`--fail-above` checks every name's p95 even when `--limit` hides a row; a
new name with positive p95 also fails a finite threshold. A count or total
increase alone does not fail this gate. The framework's whole-trace
signpost comparison value is the pooled interval p95, not a sum of phase
percentiles. Phase rollups do not change the trace format or the recording
agent. The optional in-app rollup table is deferred; existing Points of
Interest views remain available.

### Build a target with libgsperf

Signposts come from `libgsperf`, which needs only libc. `gstrace env` prints
where its headers and library are, found from gstrace's own path: in the
AppImage, `usr/runtime/libgsperf`, which holds `libgsperf` and nothing else.
`gstrace env` is available on Linux only.
Do not put `usr/runtime/lib` on a target's `LD_LIBRARY_PATH`: it also holds
the AppImage's GNUstep libraries, and a target that loads them instead of its
own can fail to load its backend ("Unable to find backend back").

```sh
eval "$(gstrace env)"   # GSPERF_CFLAGS, GSPERF_LIBS, GSPERF_LIBRARY_PATH, GSPERF_DYNAMIC_CFLAGS
gstrace env --library-path
```

A running AppImage is mounted at a new path every time it starts, so those
paths last only while it runs. For a lasting setup, extract it once
(`./PerformanceDashboard-*.AppImage --appimage-extract`) and use
`squashfs-root/usr/runtime/bin/gstrace env`, or install `Runtime/` from a
source build (`make -C Runtime install`).

There are two ways to build:

- **Linked.** `cc $GSPERF_CFLAGS app.c $GSPERF_LIBS`. The program then needs
  `libgsperf.so.0` to start: put `$GSPERF_LIBRARY_PATH` on its
  `LD_LIBRARY_PATH`. gstrace removes the AppImage's own paths from a
  target's environment, so pass it when recording:
  `gstrace record --env LD_LIBRARY_PATH=$GSPERF_LIBRARY_PATH --launch ./app`.
  (`--env` sets the whole variable: add the target's other entries to it.)
- **No link dependency** (Linux). `cc $GSPERF_DYNAMIC_CFLAGS app.c`, with no
  `-lgsperf`: defining `GSP_SIGNPOST_DYNAMIC` to 1 before including
  `<os/signpost.h>` makes the API resolve at run time, once per executable
  or shared library. The program has no `libgsperf` entry in its `DT_NEEDED`
  and runs unchanged where `libgsperf` is absent; its signpost calls then do
  nothing. Resolution uses `libgsperf` if something in the process already
  loaded it; otherwise, if gstrace's recording agent is in the process,
  `libgsperf.so.0` from the agent's own directory, by full path (gstrace
  copies it with the agent); otherwise nothing. `LD_LIBRARY_PATH` is never
  searched. After that, a call costs one load and one branch. Call
  `gsp_signpost_prepare()` early: without it, the first signpost call loads
  the library, possibly inside your first request and while your program
  holds its own locks. Record with `--env GSP_SIGNPOST_DEBUG=1` to have a
  failed load print one line to stderr. On glibc older than 2.34, add `-ldl`.
  Windows targets link the `gsperf.dll` import library as before.

`gsp_signpost_prepare()` also exists in the linked build, where it does
nothing, so the call can stay in both builds.

An Arlen-style server prepares at startup, emits one interval per request
with the route as the message, and names its worker threads so
`--thread` and the thread lanes read by pool:

```objc
#define GSP_SIGNPOST_DYNAMIC 1
#include <os/signpost.h>
#include <pthread.h>

static os_log_t requests;

void ServerStart(void)
{
  gsp_signpost_prepare();               /* load now, not in the first request */
  requests = os_log_create("com.example.server", "Requests");
}

void WorkerMain(void *pool)             /* each worker thread, once */
{
  pthread_setname_np(pthread_self(), "http-worker");   /* at most 15 bytes */
}

void HandleRequest(Request *r)
{
  os_signpost_id_t spid = os_signpost_id_generate(requests);
  os_signpost_interval_begin(requests, spid, "Request", "%s", r.route);
  Dispatch(r);
  os_signpost_interval_end(requests, spid, "Request");
}
```

```sh
gstrace record --thread-states --launch ./server
gstrace report server.gstrace signposts --rollup --group-by message
```

### Inspect event-to-paint latency and redraw storms

On 64-bit GNUstep/Linux, launch with the **Display Cycle** template or add
`--instrument display`. For example:

```sh
gstrace record --template 'Display Cycle' --output ui.gstrace --launch ./MyApp
gstrace report ui.gstrace display --limit 20
gstrace report ui.gstrace signposts --rollup --exclusive
```

The headline latency runs from main-thread `NSApplication sendEvent:` entry
through the end of the first `NSWindow displayIfNeeded` pass whose entry
follows that event handler's return. Each pending event gets that next pass;
several events may share one pass. A synchronous paint inside an event
handler is included in event handling time, but does not consume the next
pass. A pass can be an inexpensive no-op. These are application display
boundaries, not compositor presentation or proof that a pixel changed.
Events without a subsequent complete pass are counted separately and do not
enter latency percentiles. Main-thread passes without a pending completed
event have separate unattributed-pass statistics. When the recording has no
main-thread event handling at all, as in a headless loop that drives layout
and display itself, the report header says
`unattributed: no event-dispatch hook in this run`: every pass is then
unattributed by design, not because events went missing. No idle wait is
called a stall, and no backend wait or run-loop observer is interposed.

Invalidations count outermost `setNeedsDisplay:YES` and
`setNeedsDisplayInRect:` requests on each thread. Calls with `NO` are not
redraw requests; forwarding and ancestor propagation inside another request
are suppressed. The optional companion closes intervals and restores its
recursion state even when a draw throws an Objective-C exception.

The report lists worst latencies with event type, event handling and display
time, view display calls, invalidations and requested area. Per-class totals
include inclusive and exclusive display time; passes show their redraw work.
A pass's invalidations are the requests on its thread since the previous
pass on that thread ended (or the selection start), through its own end:
views are usually invalidated during layout between passes, and the next pass
redraws them. Requests after a thread's last pass, or on a thread with no
pass, are reported as `invalidations_without_pass`.
These are **view display calls**, a proxy for draw work, not exact isolated
`drawRect:` calls. The hooked base method is
`NSView displayRectIgnoringOpacity:inContext:`: its duration includes focus,
drawing, and traversal of descendants. Exclusive time subtracts nested view
display intervals on the same thread. Empty rectangles or views that cannot
draw may still enter the method. Requested area is the supplied positive
width times height, before internal clipping; overlapping and repeated areas
are counted again. It is not a count of unique painted pixels.

Invalidations count outermost `setNeedsDisplay:YES` and
`setNeedsDisplayInRect:` calls by receiver class. Calls to clear the flag are
ignored; propagation and forwarding nested inside an invalidation are
suppressed, so one caller request counts once. Zero/empty rect requests are
still requests. View totals include selected threads; event-to-paint metrics
use only the process main thread. `--thread` restricts the selection and
`--range` includes only complete intervals fully contained in the half-open
selection, without clipping their durations. Percentiles use nearest rank.

Records reuse ordinary signposts in subsystem `gsperf.display`, categories
`event-handling`, `display-pass`, `view-display`, `invalidation`, and
`diagnostic`. Interval names are receiver classes. Rect messages contain
`v1 ` followed by four fixed-width hexadecimal IEEE754 binary64 bit patterns
(x, y, width, height), separated by commas; event messages contain
`v1 type=N`. No trace-format addition is required. Existing signpost rollups
also work; their exclusive mode subtracts all contained signpost intervals,
whereas the display report subtracts only descendant view display work.

When disabled, no display IMP is replaced and the optional display companion
is not loaded. When enabled, the writer installs base-method hooks once GUI
classes are registered; the `hooks-installed` diagnostic marks the start of
coverage. Early startup work before that marker is not covered. The preload
agent stays libc-only; the optional `libgsperf-display.so` uses the platform
unwind runtime to close scopes and restore nesting after exceptions. Both
libraries must be installed together. Failure to load the companion is shown
as `hooks-unavailable` / `hook_status=unavailable` in the report.

Subclasses overriding the base display method can bypass its hook (unless
they call `super`). Loaded direct overrides are counted once at installation,
without replacing them; later dynamic classes and later method replacements
are not rescanned. The same base-hook limitation applies to overrides of the
other hooked selectors. The instrument does not enumerate and swizzle view
subclasses or filter message dispatch. Attach, 32-bit recording and Windows
recording are unsupported; existing display traces can still be analyzed.
Caller-stack sampling and a dedicated GUI track are deferred.

A GNUstep theme can replace one of the hooked methods when it activates
(Adwaita overrides `-[NSApplication sendEvent:]`). The agent checks the hooks
on every writer poll (at most 20 ms apart) and reinstalls a replaced one in
front of the theme's implementation, recording a `hooks-reinstalled`
diagnostic; events in that short window are not recorded. A theme override
that calls the hook it replaced is forwarded to the original implementation,
so each event is still recorded once.

If launch recording fails before the agent creates a process stream,
`gstrace record` reports the target's exit code or signal and repeats up to
20 stderr lines (at most 16 KiB). Stderr still appears live; this diagnostic
tail stays in memory and is not saved in the trace. Recognized loader,
missing-executable and permission failures include a likely cause.

To keep that tail, a launched target's stderr is a pipe under `gstrace`, so
`isatty(2)` is false in the target (color and progress output may change).
A dedicated reader drains it continuously and copies it to `gstrace`'s own
stderr, so a chatty target does not stall on a full pipe. Pass
`--inherit-stderr` when the target needs the real terminal: its stderr is then
`gstrace`'s own, and the start-failure tail is unavailable.

Use `gstrace record -o existing.gstrace --force --launch ./MyApp` to replace
an existing recording. Replacement requires a directory with a regular
`Info.plist`, `FormatVersion = 1`, and the Performance Dashboard
`TraceBundleKind` marker. Symlinks, arbitrary directories, and older bundles
without that marker are refused. Bundles recorded before v0.1.10 have no
marker and must be removed by hand if you intend to reuse their path.

## Focused call trees

`gstrace report run.gstrace calltree --focus SYM` roots the tree at the
focused symbol and keeps its subtree (callees). With `--invert --focus SYM`,
the tree instead roots at that symbol with its callers beneath it, including
when the focused symbol is a leaf. Samples whose stack does not contain the
exact symbol name are excluded. Dashboard's Focus on Symbol uses the same
call-tree implementation and follows the selected orientation.

## Hangs in exports

`gstrace report hangs` breaks each hang down by all of its busy main-thread
samples. The exports carry the same numbers, from the same computation:

```sh
gstrace export run.gstrace --format csv --table hangs -o hangs.csv
gstrace export run.gstrace --format csv --table hang-functions -o hang-functions.csv
gstrace export run.gstrace --format json -o summary.json
```

The `hangs` table has one row per hang. Its first four columns are as
before (`start`, `duration`, `severity`, and `stack`, the most common single
stack); then `hang` (its number, 1 for the first), `samples` (its busy
main-thread samples), `breakdown` (`recorded`, or `not recorded` when it
has no such samples), and `thread`, `range_from` and `range_to`: the values
for `gstrace report run.gstrace calltree --kind wall --thread <thread>
--range <range_from>-<range_to>`, which shows the same samples as a call
tree.

The `hang-functions` table has one row per function per hang: `hang`,
`hang_start`, `function`, `image`, `self_samples`, `self_pct`,
`total_samples`, `total_pct`, `self_rank` and `total_rank`. A share is of
the hang's samples, so each hang's `self_pct` adds up to 100. The rows are
in self-rank order; `total_rank` is empty for the callers that every sample
of the hang passes through (main, the run loop), which the report's
by-total list also leaves out. It is a separate table, not top-N columns in
`hangs`, so that every function is there and a spreadsheet can filter and
sort it; join it to `hangs` on `hang`.

In the JSON summary each hang adds `samples`, `breakdown`, `thread`,
`callTreeRange` (`from`, `to`), `commonCallers`, and `topBySelf` and
`topByTotal`: the report's default top five, each with `symbol`, `image`,
`selfSamples`, `totalSamples`, `selfPercent` and `totalPercent`. A hang
whose breakdown is not recorded has no top lists.
