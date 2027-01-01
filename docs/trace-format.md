# Trace format

A trace is a directory bundle, `Name.gstrace/`:

| File | Written by | Contents |
|---|---|---|
| `Info.plist` | recorder | template, instruments, target path and arguments, `TargetPID`, `TargetArchitecture`, start/end dates, exit status, host |
| `events-<pid>.bin` | agent or helper | the event stream of one process |
| `events-<pid>.done` | agent or helper | empty; writer-ready marker, not sufficient proof of capture completion |
| `output.txt` | recorder (app) | the target's stdout/stderr |
| `symbols-<pid>.plist` | `gstrace symbolicate --embed` | address (hex) → symbol name, for reading the trace elsewhere |

The authoritative definition is
[`Runtime/include/GSPerformance/gsp_format.h`](../Runtime/include/GSPerformance/gsp_format.h).

For Linux launch recordings, `Info.plist` separates `StopTrigger` (`exited`,
`time-limit`, `user`, `max-size`, `min-free`, `error`) from `StopReason`
(the child's exit disposition) and `CaptureStatus` (`complete`, `incomplete`).
The first stop trigger is retained even if a later error makes the capture
incomplete. `CaptureError` and `CaptureErrorCode` describe the first recording
failure. A trace from an older recorder may lack these fields.

A failed process wait is recorded separately as `WaitPIDErrno`, with optional
`WaitPIDErrorName` and `WaitPIDError` text. `StopTrigger` equal to `error`,
with `WaitPIDErrno` present but no `CaptureError`, means that the target's
process status was lost; the recorded stream may still be complete.
`CaptureStatus` determines capture completeness. A wait error does not supply
an exit status or establish which code reaped the child.

`MaximumTraceBytes`, `TimeLimitSeconds`, `MinimumFreeBytes` and
`AutomaticMinimumFreeSpace` record the configured/effective policy.
`ObservedTraceBytes` counts regular bundle files at the last measurement,
before the final metadata rewrite. `ObservedAvailableBytes` is the filesystem's
available-to-this-user byte count when the free-space floor is enabled.
The recorder does not follow symlinks when counting files.

The Linux agent reports its first I/O error and its successful completion
through a private inherited datagram endpoint, independently of the trace
filesystem. Completion requires a matching stream epoch and byte count,
the final END record, the writer's successful sync/close status and its marker.
An END alone does not establish that a later fsync or close succeeded.
If writing metadata itself fails, the recorder still reports the error to
its caller; retained initial metadata is not evidence of final completion.
The error protocol does not add or change on-disk trace record types.

## Run sets

`gstrace record --repeat n` writes a run set: run 1 is the bundle itself,
so older readers open it as an ordinary trace (and ignore the rest).

| Path | Contents |
|---|---|
| `RunSet.plist` | `RunSetKind` (`org.gnustep.performance-dashboard.run-set`), `FormatVersion` (1), `Identifier`, `RecorderVersion`, `Launch`, `RequestedRuns`, `WarmupRuns`, `KeepGoing`, `Runs` |
| `runs/<n>.gstrace/` | run n (n ≥ 2), an ordinary trace bundle |

`Launch` records once what every run was started with: `TargetPath`,
`Arguments`, `WorkingDirectory`, `EnvironmentAdditions` (the `--env` values
only, not the inherited environment), `Template`, `Instruments`,
`SampleIntervalMicroseconds`, `TimeLimitSeconds`. Each entry of `Runs` has
`Index` (1-based), `Path` (relative to the set; `.` for run 1), `StartDate`,
`WallSeconds`, `ExitCode`, `Capture` (`complete` or `incomplete`) and
`Interrupted` (stopped early by Ctrl-C or SIGTERM). The
recorder rewrites the file after every run, so an interrupted set stays
readable.

Each run's `Info.plist` also carries `RunSetIdentifier`, `RunSetIndex`,
`WorkingDirectory` and `EnvironmentAdditions`. A reader counts a run as
usable only when its exit code is 0, its capture is complete, it was not
interrupted, its identifier
and index match, and its target path, arguments, template, instruments,
sample interval, working directory and environment additions equal
`Launch`. Paths that leave the set are refused. A reader that does not know
the `FormatVersion` must say so rather than guess.

`TargetArchitecture` (v0.1.11+) is the architecture the target runs as,
from its executable's ELF `e_machine` (a `#!` script's interpreter is
followed): `x86_64`, `aarch64`, `i386`, `arm`, `riscv64`, or
`elf-machine-N`. Readers use it to name the raw syscall numbers of partial
blocked leaves. For older traces they fall back to the last word of `Host`
(the recording host's `uname -m`); when neither is known the number is shown
as is.

## Streams

A stream starts with `gsp_file_header` (magic `GSPTRACE`, version 1, pid,
parent pid, start time on `CLOCK_MONOTONIC` and `CLOCK_REALTIME`, sampling
intervals, executable path), followed by records. Each record starts with a
24-byte `gsp_record` header: type, flags, total size (a multiple of 8), time
(`CLOCK_MONOTONIC` ns), thread id and a type-specific `aux` word.

Record type 25, `GSP_REC_THREAD_NAME` (v0.1.11+), renames a thread after
its `GSP_REC_THREAD`: `tid` is the thread, the payload its new name
(NUL-terminated, at most 15 bytes, as in `/proc/<pid>/task/<tid>/comm`).
`-[NSThread setName:]` and `pthread_setname_np` name a pool thread once it
runs, after the agent registered it. The agent re-reads every live thread's
name once a second and at the end of the recording, and a thread re-reads
its own when it ends. Readers apply the latest name and keep the start
time; an empty name is ignored. Readers before v0.1.11 skip unknown record
types (the v0.1.8 reader shows such a trace with the registration names
and otherwise unchanged), so the format version stays 1.

The original v1 header is a 312-byte prefix. `header_size` is where records
begin; seek to it instead of assuming the reader's own header size. Accept
headers at least 312 bytes long and skip unknown suffix bytes. The optional
suffix at offset 312 adds `thread_state_interval_us` (u32) and
`blocked_unwind_budget` (u32), making the header 320 bytes. The latter is
meaningful only with the budget presence flag; older producers left it zero. A missing suffix or zero interval
means polling was not requested. A nonzero interval is its nominal cadence,
not proof of available observations. Recorder completion validation uses the
declared header size, final END and separate writer receipt/marker checks.

Records are **not** in time order (each thread's buffers are flushed
independently), and definitions may follow their uses. Readers make a second
pass to resolve ids and sort by time. A final record may be incomplete while
recording; readers stop at it.

| Type | Payload |
|---|---|
| STRING | `aux` = id; UTF-8 bytes |
| THREAD / THREAD_END | `aux` = flags (main, internal); thread name |
| IMAGE | load bias, executable range, path; optional loaded GNU build ID |
| SAMPLE | `aux` = kind (cpu, wall, perf); frame count, kernel frame count, weight; frames |
| STACK | `aux` = stack id; frames (allocation stacks are interned) |
| ALLOC / FREE | address, size, stack id, realloc source |
| OBJC_TAG | object address, class-name string id |
| REFCOUNT | `aux` = retain/release/autorelease; address, stack id |
| SIGNPOST / LOG | `aux` = begin/end/event or log level; id, subsystem, category, name, message |
| LEAK_BEGIN / LEAK / LEAK_END | snapshot summary, leaked blocks |
| METHOD | implementation address, `-[Class selector]` (or a kernel symbol) |
| ZOMBIE | object address, selector string id, stack id |
| DROPPED | samples dropped because a ring was full |
| MARK / END | recording start, user marks, clean end |
| BLOCKED_SAMPLE (24) | elapsed ns (u64), cached agent stack id (u32), FULL/PARTIAL (u32), wait kind (u32), syscall number or -1 (i32) |
| THREAD_STATE (23) | `aux` = proc state character; first poll time (u64), actual poll count (u32), reserved zero (u32) |

Frame 0 of a sample is the interrupted PC; later frames are return addresses
and are symbolicated at `address - 1`.

Record 22, `DIAGNOSTIC`, adds an optional NUL-terminated UTF-8 warning.
`aux=1` means a leak scan was unavailable; no leak snapshot is emitted for
that attempt. A later successful LEAK_END restores latest-scan availability,
while diagnostics remain in the recording history. `aux=2` means stack
unwinding is limited to frame pointers. Readers expose these in the CLI and
GUI. Version 1 is retained because unknown record types are skipped; older
readers will not display these diagnostics and should not be used to assess
recording quality for v0.1.0. `aux=3` means thread states are unavailable:
`/proc/self/task` did not expose the writer's own TID, was unreadable, or
became unavailable later. The header retains the requested nominal interval,
but later state polling is disabled. `info` reports the disable time and actual
diagnostic errno rather than inventing thread exits. Observations before the
disable remain visible in its poll-share summary.
This diagnostic is independent of CPU/wall samples and capture completion.

Record 23's timestamp is the last actual observation in its batch;
`first_ns` is the first. Each poll contributes once. State changes emit
immediately; unchanged batches emit about once a second and at stop.
Counts represent share of polls, not elapsed scheduler time. R means running
or runnable, S sleeping, D disk wait, `?` unavailable/malformed observation
(included in the denominator), and `X` a final exited event with zero polls.
The writer verifies its own proc entry before ENOENT can mean an exited TID;
ESRCH after opening a proc fd also means exit. Threads still alive at capture
stop are not marked exited. Polling gaps are not interpolated.
See [thread-states.md](thread-states.md) for CLI selection and limitations.

The `GSP_STREAM_BLOCKED_STACKS` header flag advertises opt-in blocked
observations. Record 24 is separate from legacy CPU, perf and main-wall
samples. Its weight is elapsed nanoseconds between per-thread observations,
capped at 40 ms. Stack IDs resolve through ordinary STACK definitions,
including definitions arriving later. FULL (bit 8) and PARTIAL (bit 9) are
mutually exclusive and disjoint from frame flags. FULL may also set
TRUNCATED (bit 0) for a bounded valid prefix at the frame capacity;
a PARTIAL stack has at most one PC and never represents a caller chain.
No syscall argument values are retained. Readers reject invalid flags,
weights and multi-frame partial stacks. Diagnostic `aux=4` reports unavailable
full blocked stacks (including errno); readable proc entries can still supply
partial leaves. Diagnostic `aux=5` records the configured per-pass new-walk
limit and cumulative attempted/skipped counts; skipped observations are partial.
Diagnostic `aux=6` (v0.1.10) means a sanitizer runtime (AddressSanitizer,
HWAddressSanitizer, MemorySanitizer or ThreadSanitizer) was loaded: the agent
recorded no ALLOC, FREE, leak or zombie records, and the text names the runtime.
The main-wall Hangs interpretation is unchanged. See
[blocked stack design](v019-blocked-stacks.md) for cache/lifetime constraints.

## Selector references and the name pool (from v0.1.18)

On libobjc2 the agent no longer asks the runtime for a compiled method's
selector name (`sel_getName`, whose table can be reallocated under it; see
[profiling.md](profiling.md)). It records where the selector's name is and
leaves the name to the recorder and the readers. Both records are additive:
the format version stays 1, and older readers skip them by size.

Record 26, `GSP_REC_SELECTOR_REF`, has a 40-byte payload: u16 schema (1),
u16 flags (0), u32 payload_bytes (40), u64 imp (the method's address), u64
image (a SELECTOR_IMAGE handle in the same stream), u64 selector_offset (the
`__objc_selectors` entry's address minus the load bias), u32 class_name (a
STRING id, 0 if unknown), u8 prefix (`-` or `+`) and three reserved zero
bytes.

Record 27, `GSP_REC_SELECTOR_IMAGE`, comes once per image before its first
reference: a 120-byte head (u16 schema 1, u16 flags 0, u32 payload_bytes =
120 + 24 × span_count, u64 handle (unique in the stream, never 0), u64
load_generation, u64 load_bias, u64 selectors_vaddr, u64 selectors_bytes (a
multiple of 16), u16 ELF machine (62 x86_64, 183 aarch64), u16
build_id_length (1–64), u32 span_count (1–16), 64 bytes of zero-padded
build ID), then one 24-byte span per PT_LOAD (u64 vaddr, u64 memory_bytes,
u32 p_flags, u32 reserved 0). An image without a build ID or load layout
gets no references; a DIAGNOSTIC says how many method names were withheld.
Zombie naming and the GCC-runtime method dump still use `sel_getName`.

**Embedding: option (b), a name pool.** At the end of a recording the
recorder reads each referenced selector entry's name from the image file
(its build ID, machine and selector section must match the record; PIE and
shared objects need exactly one `R_X86_64_RELATIVE` or `R_AARCH64_RELATIVE`
relocation for the entry, REL and RELR sections are refused) and writes the
names, or the reason each one could not be read, to `selector-names.bin` in
the bundle root. The rejected alternative (c) copied each image's selector
section bytes into the trace and left resolution to the reader; on the
probe fixtures it cost about 2–4 times as much per image (about 624/1,072/336
bytes against 288/288/136).

`selector-names.bin`: a 16-byte header (`GSPSELN\0`, u32 version 1, u32
image_count), then per image an 80-byte head (u16 machine, u16
build_id_length, u32 entry_count, u32 pool_bytes (a multiple of 8), u32
reserved 0, 64 bytes of build ID), entry_count 16-byte entries sorted by
offset (u64 selector_offset, u32 pool offset or reason, u32 name length; a
length of 0 means unresolved and the u32 is the reason), and the pool:
NUL-terminated UTF-8 names (at most 768 bytes each), NUL-padded to 8.
Reasons: 1 file unavailable, 2 build ID mismatch, 3 unsupported image, 4
selector section mismatch, 5 bad offset, 6 unsupported relocation, 7 missing
relocation, 8 ambiguous relocation, 9 name not file backed, 10 malformed
name, 11 no image record, 12 malformed record. A malformed pool (magic,
version, any bound, trailing bytes) is treated as absent.

Readers name a reference from the pool first, then from the live image file
if its build ID, machine and selector section match, and otherwise leave it
unresolved with the reason (`gstrace info` counts both sources and the
reasons). A METHOD name for the same address is never overridden.

The pool counts toward `gstrace record --max-size`: it is written after the
last size check, so the recorder writes it only if the bundle's files plus
the pool stay within the limit. Otherwise it is withheld (Info.plist
`SelectorNamePool` = `withheld`, a recorder warning and a line in `gstrace
info`), and readers name the references from the image files as without a
pool. The recorder rewrites `Info.plist` after this decision (to record
`SelectorNamePool` and the end of the run); that rewrite is not counted
toward the limit, as before. A trace opened while it is still being recorded finds no pool and uses
the image files; that reader does not re-read the pool once it appears.

**Older readers and mixed traces.** v0.1.17 and earlier readers skip both
records. A trace from a current agent carries no METHOD records for compiled
libobjc2 methods, so those readers show "ObjC methods: 0" and fall back to
the image's own symbol table, as for any unnamed function. In a trace that
mixes METHOD records with reference-only methods (only a synthetic fixture
does so today), the address-only lookup of those readers credits a
reference-only method to the nearest METHOD name below its address. Open
such traces with v0.1.18 or later; no marker record warns older readers.

## Optional Linux IMAGE identity suffix

The version1 stream keeps its existing IMAGE header and NUL-terminated path.
When aux bit `GSP_IMAGE_BUILD_ID_AUX`(0x80000000) is set, immediately after the
path NUL come uint32 magic0x44495347(GSID), uint16 version1, uint16 ID length,
and1..64 raw GNU build-ID bytes. Padding remains8-byte record alignment.
Legacy readers stop at the path NUL and ignore the suffix; new readers keep
legacy records without the flag as identity-unverified. Flagged malformed or
unsupported suffixes are invalid identity, never silently treated as legacy.

The agent reads mapped readable PT_NOTE data during its ordinary image scan,
not from sample handlers or from a possibly replaced disk file. Identity is
attached to that exact IMAGE record, so no separate record pairing is needed.
If a later scan observes a different identity at a previously seen mapping, it
emits another IMAGE. Conflicting overlapping images are conservatively
ambiguous for address-only lookup: samples lack lifetime IDs, so the reader
refuses local/method/snapshot attribution rather than guessing. Unload/reload
ordering that is not observed between scans cannot be reconstructed.

Version2 portable symbol snapshots contain FormatVersion2, Images(path, load
bias/range, captured ID and validity) and Symbols(address-to-name). Images
with captured IDs require an equal binding before cached names are accepted;
old flat name-only snapshots remain usable for legacy traces. Build IDs are
identity assertions, not downloaded symbol data or cryptographic attestations.

Image identity comparison work is capped at 8,388,608 comparisons per stream.
If exhausted, all image records in that stream are conservatively marked
ambiguous; readers retain module/offset fallbacks rather than infer identity.
This bounds malformed or unusually large IMAGE inventories to linear work
after the fixed comparison budget.

The 320-byte v1 header uses its final u32 for `blocked_unwind_budget` when
`GSP_STREAM_BLOCKED_BUDGET` (bit 4) is set. It is the configured maximum new
walks per pass, including zero for partial-only. Without that presence flag,
readers report the budget as not recorded, preserving older 312/320-byte
headers. Diagnostic 5's skipped counter shows whether the cap was reached.

From v0.1.10 the agent sets `GSP_STREAM_ALLOCATOR_FALLBACK` (bit 5): SAMPLE
records may then carry `GSP_FRAMES_FP_FALLBACK` (flag 4), meaning the signal
sample interrupted the allocator and was walked with frame pointers instead
of libunwind. With the stream bit, a missing flag means no fallback and the
count is known (including zero); without it, older readers and traces leave
the count unrecorded.

From v0.1.19 the agent marks where its time goes in CPU samples, with an
address inside one of three agent functions as frame 1, after the
interrupted PC. Each address is the function's start + 1, so the caller
lookup at address - 1 lands on it. No flag or stream bit marks them.

- `gsp_unwind_here`: the sample interrupted the agent's own libunwind call
  (for an allocation, I/O or refcount stack). libunwind has no frame records,
  so without it the walk went from libunwind straight to the target.
- `gsp_real_call`: the sample interrupted the real function an interposer
  forwards to (the real malloc, write, pthread_mutex_lock, a wait). Frame 2 is
  the return address of the interposer's frame and the walk continues from
  that frame's caller, so frame 2 is the application function that called the
  interposer, or the interposer itself when its real call is made in a helper.
  Every interposer marks its real call except `exit`, `_exit` and `_Exit`,
  which do not return.
- `gsp_agent_work`: the sample interrupted an allocator interposer outside its
  real call (its bookkeeping). Such samples are walked with frame pointers,
  and from a leaf without a frame record that walk would skip the
  interposer's frame.

In a CPU sample's stack, readers look at the run of agent frames that starts
within frames 0-5. When
the agent image defines `gsp_real_call` (v0.1.19 and later; the file at the
recorded path must have the recorded build ID), a run whose
leaf-most agent frame is `gsp_real_call` drops only the run, keeping the
frames below it (the real function) on top of the caller; any other run is
the agent's own work and the sample is recording overhead. For an older agent,
or when the agent file cannot be read, readers keep the earlier rule: the
run and the frames below it are dropped and the sample is charged to the
caller. That rule also stays for stacks that other samples share, such as
blocked-wait stacks, which are captured inside the wait interposer. Earlier
readers apply that rule to v0.1.19 traces too: they charge
the agent's work, including its unwinding, to the caller, and drop the real
function's frames. Traces from v0.1.18 and earlier read the same in v0.1.19:
their agent has no `gsp_real_call`, so the earlier rule applies.

From v0.1.15 AArch64 agents set `GSP_STREAM_LR_CALLER` (bit 6): SAMPLE records
may then carry `GSP_FRAMES_LR_CALLER` (flag 8), meaning frame 1 is the
interrupted function's link register (PAC-stripped), not a frame-record
return slot. It recovers the caller of a leaf that has no frame record. LR is
emitted only when the x29 record was validated (aligned and inside the
thread's known stack) and LR differs from that record's return slot; with
unknown stack bounds or an invalid x29 the sample keeps only its PC, as
before. A function that has made a call since its prologue leaves LR pointing
into itself, so readers drop frame 1 when frames 0 and 1 resolve to the same
function (same image and symbol start) and keep both otherwise, including
when either frame is unresolved. x86_64 agents set neither bit. Older readers
ignore both and show the LR frame as an ordinary caller.

### Persisted CPU sample attribution

Streams with `GSP_STREAM_SAMPLE_ATTRIBUTION` (bit 7) can set one of
`GSP_FRAMES_RECORDING_OVERHEAD` (16) or `GSP_FRAMES_REAL_CALL` (32) on a
CPU/perf `SAMPLE`. Both flags together are invalid and readers ignore them.
The flags have no meaning on wall samples or event `STACK` records, or
without the stream capability. The version, record size and physical frame
payload stay unchanged; older readers ignore the additional bits.

The overhead flag records known agent bookkeeping at capture time and reads
as `<Recording Overhead>` even when the agent binary is absent. Linux uses
its interrupted bookkeeping state and validated real-call boundary; a real
call takes precedence. Windows conservatively marks a CPU sample only when
its interrupted PC is inside the recording DLL's mapped image. Calls into
other libraries are retained. A real-call flag preserves frames above a
leading agent run without needing the marker symbol's name. Unmarked samples
in a capable stream retain normal attribution; readers do not infer overhead
from the presence of a newer agent binary. Legacy streams retain their
existing symbol-based fallback.

Attribution participates in stack identity: CPU overhead, real calls and
identical unmarked wall/event stacks stay separate. Raw physical addresses
remain available, and leaf-caller folding preserves attribution.
