# Linux blocked wall stacks (local development)

`gstrace record --wall-threads blocked --launch ./program` opts into a 10 ms
writer-side observation of registered Linux threads. The default capture does
not enable these wrappers or records. This development implementation can
recover cooperative blocked stacks on x86_64 with the optional libunwind
SONAME 8 remote API. AArch64 currently records partial leaves; full AArch64
unwinding and PAC validation require the later architecture work.

Use `report TRACE top --kind wall-blocked` or `calltree` with the same kind.
Full caller stacks and partial single-PC leaves are reported separately.
Partial leaves carry no caller-chain claim; a missing PC remains unavailable.
Thread and range selectors apply to both, while call-tree filters apply to
full stacks. `info` reports full and partial elapsed totals. The existing CPU
views and CPU-only exporters exclude blocked wall records. Extended sample
CPU/legacy samples retain their 24-byte model; blocked metadata lives in a
separate array, with stable indices through sample sorting. FULL/PARTIAL use
bits 8/9, distinct from frame TRUNCATED and KERNEL_SPLIT bits.
CSV identifies `wall-blocked-full` and `wall-blocked-partial`, with exact
`duration_ns`, flags, wait kind and syscall number. No syscall argument values
are stored. Existing trace CSV retains its original columns when the blocked
stream capability is absent.

`--kind wall-running` uses CPU sample weights multiplied by the recorded CPU interval. This is sampled running attribution, not a scheduler's wall-time
accounting. Main-thread wall sampling and Hangs keep their original semantics;
blocked records are separate and do not become Hangs observations. Older
traces without the blocked capability continue to refuse the two new report
kinds. Attach/perf recording does not implement this option.

## Wait publication and cache

Only registered non-agent threads publish contexts. Wrappers cover `poll`,
`ppoll`, `select`, `pselect`, `epoll_wait`, `epoll_pwait`, `nanosleep`,
`clock_nanosleep`, `usleep`, condition waits, contended mutex locks,
semaphore waits, `waitpid`, and read/receive/connect/accept entry points.
The existing File Activity and Network hooks share the capture path.
Mutex locks first try the real trylock and publish only for `EBUSY`.
The wrappers preserve the real return value and errno. They introduce no
sampling signals, ptrace, helper or privilege prompts. Normal deferred
cancellation invalidates publication through a cleanup handler.

The context capture occurs in a wrapper frame that stays live until the real
call returns. Atomic register words are copied before publishing an odd
monotonic generation; exit makes it even. A reader checks the generation
before and after walking. Owner leave and writer invalidation both CAS the
same observed odd generation to the next even value; neither increments an
already invalidated generation. A compiler signal fence follows the depth
guard before copying context. Slot reuse does not reset this counter. All
preserved x86_64 GPRs are provided; R10/R11 are unavailable because this
libunwind capture does not initialize them. Floating-point registers are not
used for caller reconstruction.

The writer uses a cached stack ID only for the same live odd generation and
image epoch. Every FULL observation, including cache hits, checks the live
syscall SP against the saved wrapper SP and registered stack bounds. An SP
above the wrapper invalidates the generation. A cache-miss walk rechecks SP
after walking too, rejecting the qualified shallow nonlocal-exit cases.
This is a sanity check, subject to the deeper-call-stack limit below. The single cache-hit proc read also supplies any partial fallback.
Loader epochs are checked around each writer pass; samples are buffered until
the final check, with changed generations and images reduced to partial
leaves for active threads. Every mismatch invalidates the cache. It never carries a full
stack from one wait generation into another. Repeated observations in the
same wait retain the stack ID and receive a new elapsed weight. Each weight
is the actual per-thread observation interval, capped at four nominal
intervals (40 ms). State polls are observations; they do not prove precisely
when a wait started or ended.

## Fault containment and limits

The optional remote address space has 32 zero-padded callback slots and
its own initialized accessors. At startup a no-dereference binary layout
probe rejects pre-1.6 remote-table layouts despite the shared SONAME, then a
known live local frame and caller must unwind through the remote path.
Missing APIs, a silent/wrong-address probe or a failed self-test refuse full
stacks with a short reason code in diagnostic 4. It does
not copy local-AS callbacks or delegate metadata lookup to local unwinding.
All target stack, instruction, index and CFI word reads use bounded
`process_vm_readv`. An initial probe failure disables full stacks and emits
`GSP_DIAGNOSTIC_BLOCKED_STACKS_UNAVAILABLE` (4), including errno. Diagnostic 3
already means unavailable thread-state polling and is unchanged. Partial
leaf mode remains available when proc reads work.

The writer owns numeric image ranges and GNU unwind-table descriptors,
enumerated under the loader lock without retaining borrowed loader pointers.
Loader additions or removals invalidate the epoch and any in-flight walk.
Unmapped metadata returns a read error; failed, budget-exhausted or unsupported walks become partial leaves.
A valid prefix reaching the 128-frame capacity is FULL with TRUNCATED, subject
to the same generation/image checks. Read-budget exhaustion remains partial;
it is not treated as a capacity truncation. The bridge uses the optional
exported `dwarf_search_unwind_table` entry point and the x86_64 SONAME 8
remote-table ABI. It accepts the common GNU `.eh_frame_hdr` v1 encodings and
limits a walk to 4096 word reads. Remote CFI caching is per writer thread,
with a mandatory flush on every loader epoch change. Libunwind can retain
numeric DWARF expression addresses in those rules; evaluation still uses
our bounded accessors, rather than directly dereferencing target metadata. The runtime keeps its libc-only link
boundary; libunwind is resolved dynamically. Unsupported APIs, encodings,
JIT CFI and `.debug_frame` do not authorize a full-stack claim.

Raw syscalls, static libc, libc-internal futex waits such as stdio or malloc
locks, and io_uring cannot publish cooperative contexts. Their fallback is
`/proc/self/task/TID/syscall`: the syscall number and at most one PC, explicitly
marked PARTIAL. When that file gives no syscall number, reports say why
instead of "syscall -1": with a PC, the kernel listed the thread as blocked
outside any syscall (`in-kernel wait outside a syscall, e.g. a page fault`);
without one, the thread had woken between the state poll and this read, when
the kernel reports it `running`
(`in-kernel wait, syscall unknown: woke before its syscall was read`). The
state and the syscall are two procfs reads, and nothing reads them
atomically. Retrying would attach a later wait's syscall to the earlier
interval, so the label states what is known instead. The sample's time was
still a wait: the state read saw S or D.
A `/proc/self/task/TID/syscall` that cannot be opened or read also gives no
syscall and no PC, so it shows the same label; the label covers both cases.
If proc state itself is unavailable, its existing diagnostic
disables the observation track. Fortified poll/ppoll entry points,
`epoll_pwait2` and `pthread_cond_clockwait` are not wrapped and remain partial-only.
The nonlocal-exit fixtures cover uncached and cached `siglongjmp` followed by
a shallow raw wait, then re-entry into a wrapped wait. After a nonlocal jump,
deeper raw-syscall recursion is not certified: the SP check is a sanity guard,
not proof. Asynchronous cancellation, arbitrary application remapping of
loaded text/metadata and
malformed third-party CFI are not certified by the current local fixtures.
This is a local development feature, not a published release guarantee.

## Local validation

The standalone metadata checks run ten-deep caller stacks with and without
frame pointers, remove access to the unwind-table page, restore it, and
verify loader add/remove epoch invalidation and initial stack bounds.
Native capture checks use preload and direct loading, validate all ten
callers, exact FULL/PARTIAL records, cached IDs, result/errno, raw syscall
fallback and a no-new-privileges seccomp denial of `process_vm_readv`.
Reader/report checks cover late stack definitions, exact weights, malformed
partial rejection, CPU exclusion, legacy traces and partial-leaf labels.
Forced race checks change from an A stack to a different B stack during a
walk, unmap a thread stack after exit during a read, enter a second wrapped
wait from cancellation cleanup before the thread exits, and race 100,000
owner enter/leave cycles against writer-style CAS invalidation. Every FULL
record is checked against the live wait's timestamp interval and stack marker.
ASan, full ARM64 CI and the server dogfood rerun are later gates. No server
rerun or remote publication follows from these local checks.

## Writer budget

The nominal observation interval remains 10 ms. New remote walks are capped
at four per writer pass by default; `GSP_BLOCKED_UNWIND_BUDGET=0..64` changes
that cap (zero requests partial-only observations). Cached contexts do not
consume the new-walk budget. The starting thread rotates each pass. A changed
wait over budget becomes PARTIAL using the current syscall leaf, never a FULL
stack from an earlier generation. Diagnostic 5 records the configured limit,
walks attempted and observations skipped; `info` displays that evidence.
Heavy churn can therefore reduce FULL coverage while retaining observations.

### Known nonlocal-exit limit

After `siglongjmp` into a deeper call stack, the next wrapped wait can be
mistaken for a nested call. An earlier cached caller chain can then still
appear FULL. Deeper raw-syscall recursion after a nonlocal exit is also not
certified. The SP sanity check does not prove that every saved wrapper is
still live; the qualified fixtures cover jumps into shallow raw waits and
subsequent wrapped re-entry. Full caller attribution should not be relied on
for applications that leave wait wrappers through nonlocal jumps.

When the generation changes before the writer finishes its pass, an active
thread's observation is downgraded to PARTIAL using the leaf from that same
proc read. Its timestamp and elapsed weight are retained; no old caller chain
is emitted. Diagnostic 5 counts these as `generation_downgraded`. Inactive
thread slots remain omitted because the owner has exited.

## Signal sampler allocator backstop

The CPU and main-thread wall signal samplers use a separate initial-exec TLS
allocator depth, independent of allocation recording being enabled. A sample
interrupting any malloc-family wrapper or the agent's direct libc trampoline
allocation uses frame pointers instead of entering libunwind. A normal writer
finalization emits diagnostic 2 with the allocator fallback count; omitted
frame pointers can reduce caller depth. This protects against our sampler
re-entering malloc while the interrupted call holds an allocator lock. It
does not certify libc-internal calls bypassing interposition, replacement
allocators or all other libunwind locks. Blocked writer walks retain their
existing behavior.

`Tests/allocator-interrupt-checks.py` links a test-only allocator boundary
fixture into a separate agent. It delivers a CPU or wall sample during a
simulated allocator critical section and fails immediately on recursive
allocation. Ten malloc-family entry points run with allocation recording on
and off. With Leaks recording, two more samples land while `live_mutex` is
held from `gsp_alloc_tag` and from the leak scan's `gsp_live_lock` section; a
signal-context re-lock of that mutex exits immediately instead of hanging. Every boundary must complete, fallback counts must be present, and
samples outside the allocator must still enter libunwind. Nested delegation
and early-error paths check depth restoration. This is deterministic boundary
coverage, not a reproduction of every application hang or proof that warmed
libunwind is generally signal-safe.
