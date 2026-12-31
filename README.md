# Performance Dashboard

A performance analysis tool for GNUstep applications. Record a program, then
explore where its time and memory go on a timeline of tracks, with call trees,
allocation statistics, leak checks, signposts and hang detection.

![Time Profiler with Hangs and Points of Interest](docs/screenshots/hangs-time-profiler.png)

It has three parts:

- **Performance Dashboard** (`PerformanceDashboard.app`) — the GNUstep
  AppKit front end: choose a template and a target, record, and analyse.
  Uses standard GNUstep controls and themes; the Linux AppImage ships Adwaita.
- **gstrace** — the command-line equivalent of `xctrace`: record, report,
  export and symbolicate traces, for scripts and CI.
- **libgsperf** — `os_signpost` / `os_log` for GNUstep (`<os/signpost.h>`,
  `<os/log.h>`), so applications can mark intervals that show up as Points of
  Interest.

Download the **[latest release for Linux x86_64](https://github.com/danjboyd/gnustep-performance-dashboard/releases/latest)**
for Debian 13 with an X11 desktop (or XWayland). The desktop AppImage is
**x86_64 only**. Linux aarch64 has CLI/agent support from source; Windows
recording remains experimental and Windows packages are deferred. Other
distributions are unverified. The release page lists its tested scope,
checksums, provenance and corresponding source. See the
[release process](docs/release.md) and [Windows notes](docs/windows.md).

Alongside CPU call trees, allocation generations and recording comparisons,
the tools provide Linux thread-state views and opt-in blocked/running wall
attribution, signpost rollups, Display Cycle event-to-paint analysis, and
local debug-symbol and source-line lookup. Interleaved A/B benchmarks compare
repeatable workloads with a noise gate. The packaged app supports signed
in-app updates through **Check for Updates…**. See
[Profiling your app](docs/profiling.md) for the recording options and limits.

## Installing

Current stable: [v0.1.14](https://github.com/danjboyd/gnustep-performance-dashboard/releases/tag/v0.1.14). Download `PerformanceDashboard-0.1.14-x86_64.AppImage` (sha256 `aa74eee5d1aa2183b2da31e98165afc7d4fa52cf000fa77ab3be0e1be9c77e04`) for Debian 13 amd64 with X11 or XWayland; see [Installing](#installing). Linux aarch64 is CLI/agent from source only.

Download the `PerformanceDashboard-*-x86_64.AppImage` asset from the
[latest release](https://github.com/danjboyd/gnustep-performance-dashboard/releases/latest).
It bundles an application-owned GNUstep runtime and the Adwaita theme.
The supported desktop host is Debian 13 amd64 with X11 (or XWayland).
For a minimal installation, install the desktop runtime and recording tools:

```sh
sudo apt install libxft2 libxt6t64 libcairo2 libglib2.0-0t64 \
  libdbus-1-3 libunwind8 binutils fonts-dejavu-core
```

Make the AppImage executable and run it:

```sh
chmod +x PerformanceDashboard-*-x86_64.AppImage
./PerformanceDashboard-*-x86_64.AppImage
```

If FUSE is unavailable, run with `APPIMAGE_EXTRACT_AND_RUN=1` in the
environment, or extract the AppImage with `--appimage-extract`.

Recording optimized programs requires the host's libunwind runtime
(`libunwind8` on Debian/Ubuntu); source-line lookup requires `addr2line`
(from `binutils`). Without libunwind, recording falls back to frame pointers
and displays a warning. These target-side facilities are not supplied merely
by bundling GNUstep in the AppImage.

Recording programs you launch needs no privileges. To attach to running
processes, use **Performance Dashboard ▸ Install Profiling Helper…** once
(see [Privileges](#privileges)). The command-line recorder is inside the
AppImage: after `--appimage-extract`, run
`squashfs-root/usr/runtime/bin/gstrace`. This launcher sets up the bundled CLI
while preserving the target application’s own GNUstep runtime.

See [Profiling your app](docs/profiling.md) for compiler compatibility,
symbols, repeatable recordings and sharing traces.

## Recording types

| Instrument | What it records |
|---|---|
| Time Profiler | Call stacks of running threads, sampled every 1 ms of CPU time. Call tree with Separate by Thread, Invert Call Tree, Hide System Libraries, Flatten Recursion, Top Functions, plus charge-to-caller, prune and focus. |
| Hangs | Main-thread wall-clock samples; finds periods of 250 ms or more when the run loop could not handle events (Microhang / Hang / Severe Hang) and the stack responsible. |
| Display Cycle | GNUstep Linux event-to-paint latency, display passes, view drawing and invalidations, including a report of redraw storms. |
| Points of Interest | `os_signpost` intervals and events. |
| os_log | `os_log` messages. |
| Allocations | Every `malloc`/`calloc`/`realloc`/`free` with its call stack; Objective-C instances are labelled with their class. Statistics (persistent / transient), allocation list, call trees, live-heap graph. |
| Leaks | Periodic conservative heap scans (stop-the-world) reporting unreachable blocks, including retain cycles, with their allocation stacks. Leaks GNUstep itself is known to have (reported upstream) are labelled and can be hidden. |
| Zombies | `NSZombieEnabled` plus retain/release history: which deallocated object received which message, and its malloc/retain/release history. |
| File Activity | Every open, read, write, sync and close on files (POSIX calls, their `_FORTIFY_SOURCE` variants and stdio), with duration, bytes, errors and call stack; per-file summaries and a duration-weighted call tree. |
| Network | Connections (with peer addresses) and bytes sent and received per peer, with call stacks. |
| System Time Profiler | Attach to a running process and sample it with `perf_event`, including kernel stacks (needs the profiling helper, see below). |

Templates combine them: Time Profiler, Allocations, Leaks, Zombies, Hangs,
File Activity, Network, Logging, Display Cycle, System Time Profiler and Blank
(`gstrace list templates`).

## Building

Building Dashboard, the framework and gstrace requires **Clang and libobjc2**
(they use ARC). The C agent and signpost library also build with GCC.
GCC-built Linux C targets are tested. CPU profiling of Debian’s GCC/legacy-runtime
GNUstep programs is also tested at -O0 and -O2; Objective-C allocation class
labels and Zombies with that runtime remain unverified.

In a shell where `GNUstep.sh` has been sourced:

```sh
export TRELLIS_ROOT=/path/to/gnustep-trellis
make             # runtime, framework, gstrace, gstrace-helper, PerformanceDashboard.app
make check       # unit tests (tools-xctest) and end-to-end recordings
make install     # GNUstep Local domain; honours DESTDIR
```

The Linux welcome window uses the separate Trellis libraries. Use the exact
`gnustep-trellis` revision in `packaging/release-inputs.json`; the app builds
that checkout with ARC and `hot_reload=no`. Packaging acquires and checks the
pin automatically, or accepts `TRELLIS_ROOT` pointing at that clean revision.
Trellis source is included in the Linux corresponding-source inventory.
`make install` does not install this external dependency: install Trellis's
shared libraries into the same GNUstep installation first. The Linux package
build stages both libraries automatically and rewrites their runtime paths.

The unit tests need [tools-xctest](https://github.com/danjboyd/tools-xctest);
the end-to-end suite runs the AppKit fixture under `Xvfb` when it is available
(`SKIP_GUI=1` skips it).
On Linux the suite also checks recording-argument isolation and runs the native
welcome controller probe in Adwaita and Sombre on its owned private display.
Themes can be supplied through `ADWAITA_TEST_THEME` and `SOMBRE_TEST_THEME`.

## Using the app

![Template chooser](docs/screenshots/template-chooser.png)

Launch `PerformanceDashboard.app`, pick a template, choose the program to record
(an `.app` bundle or any executable) and press **Record**. The timeline fills
in live; **Stop** ends the target. Click a track to see its details below;
drag on the timeline to set an inspection range that filters the details;
select a row to see its stack in Extended Detail.

Traces are directory bundles (`*.gstrace`). Recordings go to a temporary
folder until you **Save As…**; **Export…** writes JSON, Chrome/Perfetto
traces, speedscope profiles, folded stacks or CSV.

| | |
|---|---|
| ![Allocations](docs/screenshots/allocations.png) | ![Leaks, with known GNUstep leaks labelled (a recording of ScreenshotTool)](docs/screenshots/leaks.png) |
| ![Inspection range](docs/screenshots/inspection-range.png) | ![Sombre theme](docs/screenshots/sombre-theme.png) |

## Using gstrace

```sh
gstrace record --template "Time Profiler" --launch ./MyApp.app/MyApp
gstrace record --template Leaks --time-limit 30s -o leaks.gstrace -- ./tool --flag
gstrace record --attach 4242 --time-limit 10s         # System Time Profiler

gstrace info trace.gstrace
gstrace report trace.gstrace top                       # Top Functions
gstrace report trace.gstrace calltree --invert --hide-system --min-percent 1
gstrace report trace.gstrace hangs [--limit n] [--lines]  # each hang by function, with its call tree command
gstrace report trace.gstrace allocations [--by-stack --persistent]
# live-heap growth per call site, per request (Points of Interest intervals)
gstrace report trace.gstrace growth --cycle Request [--message /list] [--skip 1]
gstrace report trace.gstrace leaks [--by-stack] [--hide-known]
gstrace report trace.gstrace signposts --rollup --exclusive
gstrace report trace.gstrace threads                   # Linux wait/state summary
gstrace report trace.gstrace display                   # event-to-paint and redraws
gstrace report trace.gstrace zombies
gstrace report trace.gstrace files [--events | --by-stack]
gstrace report trace.gstrace network [--events]

gstrace export trace.gstrace --format chrome -o trace.json    # Perfetto UI
gstrace export trace.gstrace --format speedscope -o p.speedscope.json
gstrace export trace.gstrace --format collapsed | flamegraph.pl > fg.svg
# allocation flame graph, weighted by total allocated bytes
gstrace export trace.gstrace --format collapsed --table allocations | flamegraph.pl > alloc.svg
# bytes still alive at the end, by allocating call path
gstrace report trace.gstrace calltree --weight bytes --persistent
gstrace export trace.gstrace --format collapsed --table allocations --weight count --persistent
gstrace export trace.gstrace --format csv --table allocations
# each hang's samples and call-tree range; every function's share of each hang
gstrace export trace.gstrace --format csv --table hangs
gstrace export trace.gstrace --format csv --table hang-functions

gstrace symbolicate trace.gstrace --embed   # store symbol names in the bundle

# Interleave five pairs of repeatable workloads; gate CPU growth above 10%.
gstrace bench --pairs 5 --order abba --kind cpu --fail-above 10 \
  --output comparison -- ./baseline --vs ./candidate

gstrace diff before.gstrace after.gstrace                  # CPU per function
gstrace diff before.gstrace after.gstrace --kind allocations --fail-above 10
                         # kinds: cpu, allocations, leaks, signposts, files, network
```

`--range 1.5-3.0` (seconds from trace start) and `--thread <tid>` restrict reports.
To separate workload activity from setup or teardown, start with a time range
and inspect symbol coverage before narrowing the call tree:

```sh
gstrace report trace.gstrace top --range 1.5-3.0 --symbol-summary
gstrace report trace.gstrace calltree --focus '-[Worker render]' --hide-system
gstrace report trace.gstrace calltree --prune '-[Worker setUp]'
```

These are existing options. `--focus` keeps stacks containing the exact symbol
name; `--prune` drops matching stacks. `--hide-system` removes system-library
frames, so avoid hiding a frame you intend to focus on. Inclusive weights in
parent/child rows overlap; do not sum them. `--symbol-summary` reports whole
process coverage, even when the table uses a time range or other filters; its
CPU-weighted denominator excludes wall samples.

On Linux, optional `GSP_DEBUG_ROOTS=/path/to/debug-store:/path/to/runtime.debug`
adds local debug files or build-ID directories. Separate symbols are accepted
only when their ELF build ID matches the local image, or an ID-less image’s
.gnu_debuglink CRC32 matches. Mismatches retain the normal fallback. No symbols are downloaded automatically.
New Linux captures retain loaded GNU build IDs and require matching local
images/symbols; `gstrace info` lists capture coverage and unresolved-module
IDs. Legacy traces through v0.1.6 lack recording-time IDs; a matching local
path does not prove that the file still contains the recorded bytes.
IDs identify builds; they do not supply symbols. Obtain matching debug symbols
from the producer of that exact runtime build and verify its ID before placing
it in a local debug root. A rebuild from the same source can have a different
ID and is not a substitute. See [runtime symbol design](docs/v018-runtime-symbols.md).

Linux launch recordings have no default size or duration cap. They request
a graceful stop if available space on the trace filesystem falls below
the larger of 1 GiB and 5% of its capacity. `--min-free 2G` overrides this
floor; `--min-free 0` disables it. `--max-size 128M` adds an optional size
threshold. Bare values are bytes; uppercase K, M and G mean powers of 1024.
The size counts regular bundle files, including streams, temporary streams,
metadata and captured output, without following symlinks. Buffered data and
finalization can exceed a threshold: these settings are stop requests, not
disk reservations or strict quotas. Size thresholds with `--follow-children`
are currently refused. Explicit storage thresholds are unavailable for attach.

`gstrace info` separates the stop trigger, the child's exit disposition and
capture completion. A writer error makes the capture incomplete even when
an END record was written; recoverable data is retained. Recording failures
return 1 if the child otherwise succeeded. A nonzero child exit or signal
keeps its original exit code, including 137 after forced SIGKILL.

## Signposts

```objc
#include <os/signpost.h>

static os_log_t poi;
poi = os_log_create("com.example.app", OS_LOG_CATEGORY_POINTS_OF_INTEREST);

os_signpost_id_t spid = os_signpost_id_generate(poi);
os_signpost_interval_begin(poi, spid, "Load", "file %s", name);
...
os_signpost_interval_end(poi, spid, "Load");
os_signpost_event_emit(poi, OS_SIGNPOST_ID_EXCLUSIVE, "Checkpoint");
os_log(OS_LOG_DEFAULT, "loaded %d items", n);
```

Link with `-lgsperf`. When the program is not being recorded these calls do
nothing, so they can stay in release builds. On Linux, defining
`GSP_SIGNPOST_DYNAMIC` to 1 before the include drops the link dependency:
the program finds `libgsperf` beside gstrace's recording agent when it is
recorded, and runs unchanged without it. `gstrace env` prints the compiler
and loader settings for both ways; see
[Build a target with libgsperf](docs/profiling.md#build-a-target-with-libgsperf).

## Privileges

Recording a program you launch needs no privileges: the agent is loaded into
the target with `LD_PRELOAD` and samples it from the inside. (Set-uid and
file-capability binaries ignore `LD_PRELOAD`; Performance Dashboard says so.)

Attaching to a running process uses the kernel's `perf_event`, which Debian
restricts (`kernel.perf_event_paranoid` = 3). Either

- install the profiling helper once — **Performance Dashboard ▸ Install Profiling
  Helper…** or `gstrace install-helper` — which asks for an administrator
  password through polkit, installs `/usr/local/libexec/gstrace-helper` with a
  polkit policy, and is then used through `pkexec` on demand (kernel stacks
  included); or
- set `kernel.perf_event_paranoid` to 2 or lower to sample your own processes
  without the helper (user-space stacks only).

The helper only samples processes whose user and group ids are all the
invoking user's (so not setuid programs), stops if the target execs another
program, writes only into a trace bundle that user owns (mode 0600, since it
contains kernel addresses), and never records for more than an hour. The
installed copy cannot reinstall or remove itself; `gstrace uninstall-helper`
removes it (again through an administrator password).

## Overhead

Measured on a small Objective-C program (82 ms unrecorded; figures include
about 50 ms of `gstrace` start-up): Time Profiler 141 ms, Zombies 132 ms,
Allocations 164 ms, Leaks 199 ms. Allocation recording costs about 165 ns
per allocation (mostly stack unwinding); a leak check of a GNUstep GUI app
(145,000 live blocks) pauses it for about 0.4–1.4 s.

## How it works

See [docs/architecture.md](docs/architecture.md) for the design and
[docs/trace-format.md](docs/trace-format.md) for the on-disk format.
In short: `libgsperf-agent.so` (plain C, depends only on libc) interposes
`malloc`, `pthread_create`, `exit` and a few Objective-C runtime entry points,
samples threads with per-thread CPU-time timers and unwinds with libunwind,
and streams records into per-thread lock-free rings that a writer thread
drains to `events-<pid>.bin`. `libGSPerformance` reads traces, symbolicates
(ELF symbols, `.eh_frame` function bounds, the Objective-C method table the
agent dumps, separate debug files) and runs the analyses that both the app
and `gstrace` use.

## Limitations

- Recording is x86_64 only (Linux and Windows). On Windows the System
  Time Profiler (kernel sampling) is not available yet, and a process can
  be attached to once per run.
- Statically linked programs cannot be recorded by launching (no
  `LD_PRELOAD`); use attach.
- Leak detection is conservative: a stale pointer-sized value can keep a
  leaked block alive (a missed leak), and pointers hidden by encodings the
  scanner does not understand can produce false reports. Objective-C objects
  are matched strictly (only pointers to the object count), so leaked
  objects and retain cycles are found reliably; leaks of plain C blocks in
  programs that churn the heap may be missed, as with any conservative
  scanner. Self-relative offsets of the kind fontconfig uses are followed.
- The System Time Profiler uses frame-pointer call chains from the kernel;
  code built without frame pointers shows shallow stacks there.
- Retain/release history covers `objc_retain`/`objc_release`/
  `objc_autorelease` and the messages that reach them.

Known upstream issues found while building this are listed in
[docs/upstream-issues.md](docs/upstream-issues.md).

## License

The app and command-line tools are **GPL-3.0-or-later** ([COPYING](COPYING)).
The framework, recording agent and signpost/logging libraries are
**LGPL-2.1-or-later** ([COPYING.LIB](COPYING.LIB)). Bundled dependencies retain
their original licenses. See [the component license map](LICENSE).

Performance Dashboard is not affiliated with or endorsed by Apple Inc.
Instruments and Xcode are trademarks of Apple Inc., used here only to
describe what this tool is comparable to.
