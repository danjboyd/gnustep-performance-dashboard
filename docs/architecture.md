# Architecture

```
 target process                                   recorder (gstrace / PerformanceDashboard.app)
 ┌──────────────────────────────────────────┐     ┌──────────────────────────────────┐
 │ app code ── malloc/free ─┐                │     │ GSPRecorder                      │
 │ GNUstep ── objc_alloc ───┤ libgsperf-     │     │  posix_spawn + LD_PRELOAD        │
 │          ── retain/rel ──┤ agent.so       │     │  sigqueue(STOP / LEAK CHECK)     │
 │ timers ── SIGPROF ───────┤  per-thread    │     │  writes Info.plist               │
 │ os_signpost (libgsperf) ─┘  rings ─► writer├──►  │                                  │
 │                              thread       │ events-<pid>.bin                       │
 └──────────────────────────────────────────┘     │ GSPTrace ► analyses ► views/CLI   │
                                                  └──────────────────────────────────┘
 running process ◄── perf_event ── gstrace-helper (pkexec) ──► events-<pid>.bin
```

## Components

| Directory | Builds | Language | Depends on |
|---|---|---|---|
| `Runtime/` | `libgsperf-agent.so`, `libgsperf.so` | C | libc only (libunwind via dlopen) |
| `GSPerformance/` | `libGSPerformance` | Objective-C (ARC) | gnustep-base |
| `Tools/gstrace/` | `gstrace` | Objective-C | GSPerformance |
| `Tools/gstrace-helper/` | `gstrace-helper` | C | libc |
| `Dashboard/` | `PerformanceDashboard.app` | Objective-C (ARC) | gnustep-gui, GSPerformance |
| `Tests/` | unit tests, fixtures, `run.sh` | | tools-xctest |

## The agent (libgsperf-agent.so)

Injected with `LD_PRELOAD`; records only when `GSP_OUTPUT` names a trace
bundle. It must never link GNUstep, libobjc or a C++ runtime — it lands in
arbitrary processes — so Objective-C hooks resolve the runtime with `dlsym`.

**Threads and rings.** Every traced thread gets two single-producer rings:
one written only from signal handlers (samples), one only from normal code
(allocations, signposts, definitions). A handler that interrupts normal code
writes to the other ring, so no ring ever has two producers and handlers never
lock. One internal writer thread drains all rings to the stream every 20 ms
and also performs leak scans and finalisation. Normal-context producers wait
briefly when their ring is full; signal producers drop and count.

**Sampling.** `timer_create(CLOCK_THREAD_CPUTIME_ID)` per thread (created in
the thread: `pthread_create` is interposed, other threads register lazily on
their first allocation). CPU-time timers fire on the scheduler tick, so each
sample carries its overrun count as a weight. The main thread also has a
`CLOCK_MONOTONIC` timer whose samples feed the Hangs analysis. Stacks are
unwound with libunwind (`unw_init_local2` with `UNW_INIT_SIGNAL_FRAME`,
per-thread caching); while the thread is inside an interposed allocator,
inside libunwind, or the loader is changing the link map, frame pointers are
walked instead. An initial-exec TLS depth covers all malloc-family wrapper
paths, including tracking and nested calls, and the agent's direct libc
allocations for thread trampolines. The signal handler counts allocator
fallbacks with a lock-free atomic; the writer emits the count as an unwind
limitation diagnostic at normal finalization. These samples may have shallow
caller stacks in code built without frame pointers. The guard prevents malloc
re-entry through libunwind when a sample interrupts an allocator critical
section. It cannot cover libc-internal allocator calls that bypass the
interposed entry points, other allocator implementations, or every lock that
libunwind might acquire; it is not a general async-signal-safety guarantee.

**Opt-in blocked wall attribution.** Linux launch recordings can enable
`--wall-threads blocked`. Registered threads publish cooperative wait contexts;
the writer checks proc state and generation, then emits a separate elapsed
wall record. Generation/image-keyed stack IDs avoid repeated unwinds during
one wait. Remote CFI and stack reads use bounded `process_vm_readv`; unsupported
waits or unavailable full unwinding remain explicitly partial single-PC leaves.
CPU views and main-wall Hangs keep their original sample semantics. The current
local development implementation supports full x86_64 stacks; full AArch64
validation is a later gate. See [blocked stack design](v019-blocked-stacks.md).

**Allocations.** `malloc` and friends call glibc's `__libc_*` entry points
directly. Stacks are interned (a hash table in agent-owned `mmap` memory) so an
`ALLOC` record carries a stack id. `class_createInstance`, `objc_alloc`,
`objc_allocWithZone` and `objc_alloc_init` are interposed to label blocks with
their class (libobjc2 places objects 8 bytes into their block).

**Leaks.** The live-block table is kept from the very first allocation (before
the agent's constructor runs) so libraries' early data structures are known. A
scan locks the table, stops every registered thread with a signal (each saves
its registers, stack pointer and TLS base), then marks conservatively from
roots: writable mappings other than malloc heaps — with the agent's buffers,
thread stacks and large blocks cut out of merged regions — each thread's live
stack, saved registers and TLS. Memory is read with `process_vm_readv` so
nothing can fault. Pointers to glibc's next-chunk headers are ignored, and
self-relative offsets in block headers (fontconfig) are followed.
Uninitialised memory in live blocks is full of stale free-list pointers, so
Objective-C objects (class-tagged blocks) count as referenced only through
their start or object pointer; other blocks also accept interior pointers
(GObject instances and ld.so link maps are referenced from the inside)
unless the target looks like a stale chunk header. `GSP_LEAK_INTERIOR=0`
(start only) and `=1` (any interior pointer) select the other policies. Unmarked
blocks are leaks. The final scan runs from an interposed `exit()` before
`atexit` handlers clear the globals that keep objects alive.

**Control.** The recorder `sigqueue`s `SIGRTMIN+5` with a request (stop, leak
check, mark). On stop the writer disarms timers, drains, dumps the
Objective-C method table (GNUstep's libraries are stripped), runs the final
leak scan, writes `END` and creates `events-<pid>.done`; the recorder then
ends the target. `SIGINT`/`SIGTERM`/`SIGHUP` with default dispositions
finish the recording before the process dies.

**Method names.** GNUstep's libraries are stripped, so the writer names
Objective-C methods from the runtime: once a second when the class list has
grown, and on stop. libobjc2 gives readers of method tables no lock, and its
`class_addMethod` links a new list into a class before filling it in. On
libobjc2 the writer therefore walks `cls->methods` itself, using the
gnustep-2.x ABI layout, and names only methods in lists inside a loaded
image: what the compiler emitted, linked by the loader under its lock.
- **Heap lists** (methods added at run time) are stepped over, never named.
  Their headers are copied twice with `process_vm_readv`; defined fields
  must agree before the next link is followed, without a fixed delay.
- **`next` pointers.** Each one must be NULL, inside an image, or a heap
  header that copies and passes bounds checks before it is followed. A
  weakly ordered CPU can show a new head before its `next`, so a class
  whose walk meets anything else is skipped, and the trace says how many
  were.
- **Selectors.** A method's selector must be a complete, aligned entry in
  an allocated `__objc_selectors` section of a loaded image, including a
  different image containing a category. The writer reads bounded ELF
  metadata once per image identity and caches the section bounds. It reads
  immutable compiler selector fields after membership validation, checks
  the registered-index range, and bounds types and names by their loaded
  image segments. Names, inside images or not, use a fault-safe bounded
  copy.
  The writer indexes ranges when the loader's image set changes; overlapping
  ranges retain the previous lookup's selection order. An image
  with unavailable section metadata produces `N method names withheld:
  selector table unavailable for <image>` in `gstrace info`. Unreadable,
  deleted or section-table-free image files therefore lose method names
  explicitly; there is no fallback to treating arbitrary image data as a
  selector. Rejected entries retain the partial-method-table diagnostic.
- **Runtime-made classes** (`objc_allocateClassPair`) are skipped.
- **An image unloaded mid-walk.** The image ranges are a snapshot taken
  with `dl_iterate_phdr`, tagged with the loader's add and remove counters.
  A `dlclose` on another thread can unmap an image after the snapshot, so
  the walk never dereferences image memory: class words, method lists,
  selector entries and names are copied with `process_vm_readv`, which
  fails with `EFAULT` on an unmapped page, and a failed copy skips the class
  under the partial-method-table diagnostic. The metaclass is found as
  `object_getClass` finds it (past hidden classes), from copies. Where
  `process_vm_readv` is denied (seccomp, some containers) every class is
  skipped, and the diagnostic says so. Before each class the walk
  compares the counters with the snapshot's; on a change it stops, and the
  next walk (the one on stop at the latest) re-indexes and reads the rest.
  A final walk cut short this way says how many classes it left unread. If
  a new mapping reuses the unloaded address range within one class's walk,
  its words still have to pass the selector-table membership checks above.
- **Other runtimes**, such as GCC's libobjc, which takes its runtime lock in
  these calls, use `class_copyMethodList`.

**Children.** GNUstep caches the environment before the agent can scrub it, so
helper processes (gdnc, gpbs) inherit `LD_PRELOAD`. The agent records only when
its parent is the recorder (`GSP_RECORDER_PID`) unless children are followed.
Injection settings remain across exec so wrapper scripts can replace their
image while retaining recording. `GSP_TARGET_PID` also excludes fork/exec
children. An exec atomically replaces this PID's event-stream epoch; readers
discard the prior epoch's definitions and samples on the next reload.

## Conservative leak detection limits

The Leaks recorder treats pointer-like machine words as references. Stale
stack, register, TLS or heap words can therefore keep a semantically leaked
block reachable. A clean recording and zero dropped records do not guarantee
that every leak was detected.

The unchanged `Tests/fixtures/stress.c` uses eight workers, each performing
150,000 iterations: 1–512-byte allocations, a 200,000-byte allocation every
5,000 iterations, `realloc` every third iteration and 64 retained slots per
worker. Each worker then deliberately loses one 4,000-byte block. Built with
GCC `-O0 -g -fno-omit-frame-pointer`, two native x86_64 recordings with the
unchanged released v0.1.4 AppImage recorder, Time Profiler, Allocations and
Leaks (one-second interval) each found only two of those eight leaks: six
misses (75%). Both captured 1,600,017 allocation events, nine threads, eight
worker exits, a clean end and zero dropped records or scan diagnostics. They
had one/two scans and lasted 0.91/1.30 seconds; every reported leak was 4,000
bytes. The released agent SHA256 is
`d07b8f44d58358ead317d1a3c8caf51f814d8c112639d89e7837178f5727386d`.

The existing `GSP_LEAK_EXPLAIN=4000` diagnostic isolated the cause in two
additional runs of that same shipped recorder. Raw allocation events confirm
eight deliberate blocks, one per worker, all still allocated at the final
scan. Two/three were reported; each of the six/five missed blocks was reached
through an interior pointer-like word in another live malloc/realloc block.
Those words were 112–328 bytes into their source blocks, beyond the fixture's
initialized first 64 bytes, and pointed 128–3,232 bytes into a deliberate
4,000-byte leak. The fixture never writes object pointers into these payloads:
stale or uninitialized heap-tail contents create conservative false edges.
The final-scan diagnostic accounts for every missed block in both runs.

This evidence isolates retained-heap false edges in these recordings; it does
not establish a stack/register cause or an absent final scan. Diagnostic I/O
can change scheduling and its 2/3-of-8 counts are not pooled with the normal
runs. No detector semantics have changed. Interior C pointers can be valid in
real applications, so changing that policy requires separate design/review.

A possible future reporting improvement is to distinguish allocations that
are possibly retained by pointer-like heap words from the ordinary leak list.
This is an unimplemented idea, not a new classification or detector behavior.
It would need a measured design that preserves valid interior pointers and
explains the uncertainty to users before any implementation decision.

Two local port x86_64 runs also found two of eight, and two arm64 QEMU/TCG
runs found three/four. Runtime and scan opportunities differ, so these small
batches do not estimate comparative architecture-specific recall rates. Raw
local evidence is under `out/linux-development-20261105/x86-stress-released/`
and `x86-stress-released-explain/`, including validated root offsets. A
sandbox scan-denied pilot and an overly strict two-scan diagnostic harness
assertion are retained separately; corrected diagnostics require a completed
final scan. Treat these numbers as a reproducible general recorder limitation.

## The Windows agent (gsperf-agent.dll)

`Runtime/win/`; the trace format is the same. There is no `LD_PRELOAD` and
there are no asynchronous signals, so:

- **Injection.** The recorder starts the target suspended, loads the DLL
  with a remote `LoadLibraryW` thread, waits for `Local\gsperf-ready-<pid>`
  (set when the sampler runs) and resumes it. To attach, it puts the
  settings in shared memory (`Local\gsperf-config-<pid>`), loads the DLL
  the same way and calls the `gsp_agent_attach` export in a second remote
  thread. `Local\gsperf-stop-<pid>` stops a recording.
- **Sampling** (`gsp_agent_win.c`). One sampler thread suspends each thread
  whose cycle count moved since the last tick, reads its context, unwinds it
  with `RtlVirtualUnwind` and resumes it; the weight is the cycles used over
  the cycles of an interval (the nominal rate from the registry). While a
  thread is suspended the sampler takes no lock it could hold: function
  entries come from its own copy of the modules' `.pdata`, not
  `RtlLookupFunctionEntry` (which takes the loader's lock), and records are
  written after resuming. A second, low-priority thread records modules and
  the Objective-C method table.
- **Hooks** (`gsp_heap_win.c`, `gsp_io_win.c`). Import address tables of
  every module except the agent, kernel32 and kernelbase are patched: UCRT
  heap functions, libobjc2 allocation and reference counting, `exit`, the
  kernel32 file functions, winsock and `LoadLibrary*` (so modules loaded
  later are patched too). What does not go through an import table is
  replaced through the Objective-C runtime: `-[NSObject retain/release/
  autorelease]` (clang on Windows sends them as messages) and
  `-[NSZombie forwardInvocation:]`. A thread-local flag keeps the hooks
  from recording the agent's own work.
- **Leaks** (`gsp_leaks_win.c`). The scan suspends every other thread and
  marks from all writable committed memory that is not a tracked block,
  the agent, an agent thread's stack or a dead stack area, plus the threads'
  registers. Blocks allocated before injection are untracked and so count
  as roots.

## The privileged helper

`gstrace-helper record` opens a `perf_event` (software cpu-clock, callchains,
`CLOCK_MONOTONIC`) per thread of the target, rescans for new threads, reads
`/proc/<pid>/maps` for images and `/proc/kallsyms` for kernel symbols (written
as method-name records), and writes the same stream format. It stops at the
time limit, when the target exits, or when a `stop` file appears in the bundle
(the recorder cannot signal a root process). As root it only accepts targets
whose real, effective, saved and filesystem user and group ids are all
`PKEXEC_UID`'s (re-checked every 100 ms, together with the executable's
identity, so an exec or a credential change ends the recording), an output
directory owned by that user, and creates files with `O_NOFOLLOW|O_EXCL`,
mode 0600, before handing them to the user. Image files are inspected
through `/proc/<pid>/map_files` with `O_NONBLOCK` and a regular-file check.
Installation stages the helper and policy in a fresh `mkdtemp` directory;
the installer only accepts sources owned by root or the invoking user and
not writable by others, and the installed copy (which runs under the
`auth_admin_keep` sampling policy) refuses `install` and `uninstall`.

During a leak scan the writer allocates only with unregistered `mmap`s (a
stopped thread may hold the agent's mapping lock). A stop requested from a
signal handler skips every finalisation step that takes a lock and waits at
most five seconds; fork children turn all tracking off.

## libGSPerformance

- `GSPTrace` / `GSPProcess`: incremental parsing (live traces reload cheaply),
  definitions resolved after each pass, C arrays for samples and allocation
  events, signpost interval matching. An allocation event is 32 bytes (a
  large trace has tens of millions): its stack index has 30 bits (a trace
  whose stack table reaches 2^30 fails to read) and a realloc's source
  address is kept in a side table, `reallocSources`, one entry per event
  marked `isRealloc`, in event order. Each source follows its event
  through the event sort (its index rides in the event's size, which waits
  in the source), so no second sort is needed; a source that doesn't come
  back exactly once poisons the process.
- `GSPSymbolicator`: per-image ELF symbol tables (and debug files by build-id
  or debuglink), `.eh_frame_hdr` function starts for exact function bounds in
  stripped code, the dumped Objective-C method table, C++ demangling, an
  embedded `symbols-<pid>.plist` for traces opened elsewhere, `addr2line` for
  source lines. `-symbolsForStack:` hides the agent's frames.
- `GSPCallTree`: the call tree and its options and data mining.
- `GSPAnalysis`: Hangs, Allocations, Leaks, signpost summaries, zombie history.
- `GSPRecorder`, `GSPInstruments`, `GSPExporter`.

## PerformanceDashboard.app

The Linux welcome model uses a provider snapshot with PID and `/proc` starttime,
and rechecks that incarnation when Record creates the options. This detects
stale selections and PID reuse before dispatch. The helper currently accepts
only a PID; no process handle or expected starttime is handed through to it.
A process may therefore exit or be replaced between the final model check and
the helper's kernel operation. Closing that boundary needs a helper protocol
change; the UI check does not claim an atomic attachment guarantee.

Existing trace opens use an unpublished worker-owned reader and renderer to
parse/index records, prepare initial analyses, embedded symbols and the first
CPU tree. The main thread shows standard progress controls and then adopts
the completed model; workers do not mutate a model already used by AppKit.
Closing a loading window discards the eventual result. Live recording reloads
remain incremental and are a separate path.

Programmatic AppKit UI (no nibs), standard controls everywhere so the theme
applies; custom drawing (timeline, tracks) uses the theme's system colours
plus fixed data-series hues. `PDTimelineView` (ruler, tracks, inspection
range, pan/zoom), `PDTrackRenderer` (per-instrument drawing and shared
analyses), `PDDetailController` (per-instrument modes in one outline view),
`PDInspectorView` (Extended Detail), `PDRecordPanel` (templates, target,
attach).
