# Windows port

Windows packages are deferred beyond v0.1.0. The code and CI remain for
continued development; the first release is Linux-only. The v0.1.1 candidate
and its outstanding acceptance gates are tracked in
[v0.1.1-plan.md](v0.1.1-plan.md).

## Status

- **Viewer.** `libGSPerformance`, `gstrace` and PerformanceDashboard.app build with
  MSYS2 clang64 and read traces from either platform.
- **Recording** with `gsperf-agent.dll`:
  - *Time Profiler, Hangs*: a sampler thread suspends threads whose cycle
    count moved and unwinds them with `RtlVirtualUnwind`; the main thread
    is sampled every 10 ms regardless of state.
  - *Points of Interest, os_log*: `gsperf.dll` forwards to the agent.
  - *Allocations*: the UCRT heap functions and libobjc2's allocation entry
    points are hooked in every module's import table (and in modules
    loaded later, through a LoadLibrary hook); stacks come from
    `RtlCaptureStackBackTrace`.
  - *Leaks*: a live-block table and a stop-the-world conservative scan of
    writable memory and thread registers, at `exit()` (before atexit
    handlers), on stop and every leak interval.
  - *Zombies, retain/release*: `objc_retain`/`objc_release` hooks plus
    `-[NSObject retain/release/autorelease]` replaced through the runtime
    (clang on Windows sends them as messages);
    `-[NSZombie forwardInvocation:]` is replaced to catch messages to
    deallocated objects (GSLogZombie is an internal call in gnustep-base).
  - *File Activity, Network*: kernel32 file calls and winsock calls,
    hooked in import tables; the CRT's stdio is caught through ucrtbase's
    imports.
  - *Attach*: `gstrace record --attach <pid>` (or the app) injects the
    agent into a running program of the same user; the configuration is
    passed in shared memory. The program keeps running afterwards; the
    agent stays loaded and idle, so a process can be recorded once.
  - Symbolication: COFF symbol tables, exports and `.pdata` function
    bounds, plus the Objective-C method table the agent dumps.
- **CI** records C and Objective-C fixtures on `windows-latest` with every
  template and with attach (`Tests/windows-checks.sh`).
- **Not yet:** the System Time Profiler (ETW kernel sampling through a
  UAC-elevated helper), native PDB source lines, ARM64. DWARF source lines can be resolved when
  llvm-addr2line or addr2line is available on PATH; the packaged experience
  still needs validation.
- **Known issues:**
  - A rethrown Objective-C exception is not released by the end of its
    handler under MSYS2 clang64's SEH exceptions: possibly a leak of one
    exception per rethrow, found by
    `GSPerformanceTests.testRethrownExceptionSurvives` (0 releases on CI,
    where Linux has 1). The test still requires a live exception in the
    outer handler and at most one release; the cause is not yet
    investigated.

## Platform mapping and future options

The analysis framework, `gstrace` and the app are portable GNUstep code; the
platform-specific parts are the recording agent and the helper. The table
includes future options such as PDB and ETW; it is not a list of features
already implemented. The status above describes the current implementation.

| Linux | Windows equivalent |
|---|---|
| `LD_PRELOAD` injection | launch suspended (`CREATE_SUSPENDED`), inject `gsperf-agent.dll` with a remote `LoadLibraryW` thread (or Detours-style import patching), resume |
| interposing `malloc`/`free` | hook the CRT heap functions (UCRT `malloc` family) and `HeapAlloc`/`HeapFree` via IAT patching or Detours |
| per-thread CPU-time timers + signals | a sampler thread that `SuspendThread`s each thread, reads `GetThreadContext`, walks with `RtlVirtualUnwind`, resumes (Windows has no async signals) |
| libunwind | `RtlVirtualUnwind` / `StackWalk64` with PE `.pdata` |
| ELF / `.eh_frame` symbolication | PE exports, `.pdata` function bounds, DbgHelp + PDB, plus the Objective-C method dump (unchanged) |
| stop-the-world for leaks | `SuspendThread` on all threads; `GetThreadContext` for registers; `VirtualQuery` instead of `/proc/self/maps` |
| `os_signpost` / `os_log` | the same API on top of the agent; optionally also TraceLogging/ETW events so other Windows tools see them |
| `perf_event` helper via pkexec | ETW kernel sampling (`EVENT_TRACE_FLAG_PROFILE` + stack walk) in a separate UAC-manifested `gstrace-helper.exe`, elevated per operation (the packaged MSI is per-user) |

libobjc2 on Windows allocates objects with `_aligned_malloc`, so the 8-byte
object offset used for class tagging on Linux differs; tagging must look the
block up by containment instead.

Both agents write the same little-endian format-v1 records. The current
`gsp_file_header` has no platform field. Cross-platform readers use recorded
image paths and embedded symbols; native target files and symbolication tools
may not be available on the other host. Embed symbols before moving a trace
when the original executables will not accompany it. CI exchanges native
fixture recordings between Linux and Windows and compares their summaries
with `Tests/trace-portability.py`.

## Mark app phases with signposts (awaiting Windows verification)

The following example awaits Windows build and recording verification by the
Workforce colleague agent. Its C API syntax has been checked against the
shared headers on Linux; that does not qualify the Windows link or capture.

Save this as `phases.c`. A name identifies the phase across recordings; the
same generated ID pairs one interval's begin and end. Events mark a point
inside or between intervals.

```c
#include <os/signpost.h>

static void
process_items(unsigned count)
{
  volatile unsigned result = 0;
  for (unsigned i = 0; i < count; i++)
    result += i;
  (void)result;
}

int
main(void)
{
  os_log_t phases = os_log_create("com.example.workforce", "Phases");
  os_signpost_id_t load = os_signpost_id_generate(phases);
  os_signpost_interval_begin(phases, load, "Load", "items=%u", 10000u);
  process_items(10000);
  os_signpost_interval_end(phases, load, "Load");

  os_signpost_event_emit(phases, OS_SIGNPOST_ID_EXCLUSIVE, "Ready");
  os_signpost_id_t render = os_signpost_id_generate(phases);
  os_signpost_interval_begin(phases, render, "Render");
  process_items(20000);
  os_signpost_interval_end(phases, render, "Render");
  return 0;
}
```

From the Performance Dashboard source root in an MSYS2 **clang64** shell,
with the Windows runtime already built, link against the import library for
`gsperf.dll` and place the DLL beside the executable:

```sh
clang -std=gnu11 -Wall -Wextra -IRuntime/include phases.c \
  -LRuntime/obj -lgsperf -o phases.exe
cp Runtime/obj/gsperf.dll .
gstrace record --template Logging -o phases.gstrace --launch ./phases.exe
gstrace report phases.gstrace signposts --rollup --exclusive
```

`Runtime/obj/libgsperf.dll.a` is the import library selected by `-lgsperf`;
`gsperf.dll` forwards signposts to the recording agent. Keep the DLL on the
normal Windows DLL search path (beside the executable above). The Logging
template enables Points of Interest and os_log. The rollup groups named
intervals across occurrences; exclusive time subtracts nested intervals.
Use `gstrace report phases.gstrace signposts` to inspect individual intervals
and the `Ready` event, which is not a duration in the rollup.
