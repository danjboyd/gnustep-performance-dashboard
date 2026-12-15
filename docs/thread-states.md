# Linux thread states

`gstrace record --thread-states --launch ./program` opts into a state track.
Direct agent users can set `GSP_THREAD_STATES=1`. The default remains off.
The existing writer polls registered threads' `/proc/self/task/<tid>/stat` at
10 ms nominal intervals; this introduces no additional signals. Work done by
loader scans or leak snapshots can delay observations. Missed polls are not
invented. This is an observation track, not an exact scheduler trace.

`gstrace info` reports R (running or runnable), S (sleeping), D (disk wait)
and other/unknown as **share of polls**, never CPU or off-CPU time. Unreadable
or malformed proc data is unknown and remains in the denominator. A thread
that exits has a final zero-weight exited record. Threads that are still
alive when recording stops are not marked exited. The internal writer is
not registered or polled. Thread IDs reused within a recording remain subject
to the reader's existing TID-based thread grouping.

The v1 stream keeps its original 312-byte prefix and appends an optional
8-byte header suffix: `thread_state_interval_us` and `blocked_unwind_budget`
(only meaningful with `GSP_STREAM_BLOCKED_BUDGET`; otherwise zero/unspecified).
Old streams have no suffix and show `thread states: not recorded`. The
writer probes its own TID's proc stat before polling. If unavailable, it
disables the track and emits diagnostic 3. `info` then says
`thread states: unavailable` with the disable time and actual diagnostic errno.
The header retains the requested nominal interval. Earlier observations stay
visible in the poll-share summary; no user-thread exit is inferred from this
failure.
`GSP_REC_THREAD_STATE` (23) uses aux for the proc state character (`?` for
unavailable, `X` for exited). Its 16-byte payload contains `first_ns` (u64),
`polls` (u32), and reserved zero (u32). The record timestamp is the last poll
in that batch. Each actual poll occurs in exactly one batch. Changes emit
immediately; unchanged observations flush about once a second and at stop.
Readers can distinguish long observation gaps using the batch endpoints,
counts and nominal interval; they must not interpolate scheduler transitions.

In the app, a **Thread States** lane follows the instrument tracks when a
trace has thread states. It has a legend row, then one row per thread, with
running, disk wait and other states in fixed colours. Sleeping time is
coloured by wait kind where blocked observations cover it, and grey
("kind not recorded") where they do not. Hovering shows the state, the wait
kind, the leaf syscall when known, and the observed span. When zoomed out,
each pixel column shows its dominant state, so a row costs the events in view
plus the row width. On a 60 s, 57-thread httpish trace, all 58 lane rows draw
in about 2.5 ms. With many threads the tracks scroll vertically: use the
wheel over the track names, or Shift+wheel.

The state track retains events for that lane. It does not add
wchan names, a Waits view, or all-thread wall signals. R is ambiguous, and a
10 ms proc observation cannot classify a particular wall sample as blocked
or running. The separate opt-in `--wall-threads blocked` path uses cooperative wait
contexts and writer observations; it does not reinterpret main-wall samples
or add all-thread sampling signals. See [blocked stacks](v019-blocked-stacks.md).

`gstrace report trace.gstrace top --kind wall --thread worker` selects wall
samples for every thread whose recorded name is exactly `worker`. A numeric
TID selects that thread; `--thread all` selects every thread. Repeat name/TID
selectors to form a union. Unknown selectors fail instead of silently showing
an empty result. `--kind cpu` remains the default, including perf CPU samples.
Wall weights use the recorded wall interval, CPU weights the CPU interval;
wall totals sum sampled thread time and can exceed process elapsed time.
`info` gives per-thread CPU/wall weights including timer overruns.
`wall-blocked` requires a recording with the blocked-stack capability. It
separates FULL caller chains from PARTIAL syscall leaves and weights exact
elapsed observation intervals, capped at 40 ms. `wall-running` uses CPU sample
ticks and the recorded CPU interval; this is sampled running attribution.
Both modes fail clearly for older traces without the capability. Proc-state
poll shares never substitute for either report. After a nonlocal jump, deeper
raw-syscall recursion is not certified: the SP check is a sanity guard, not
proof. The fixtures cover jumps followed by shallow raw waits and wrapped
re-entry; these limits also apply to cached contexts.

The loader-state guard resolves the main executable's DT_DEBUG pointer during
normal startup, before timers are enabled. Signal handlers only read that
cached object's state. GOT `_r_debug` remains the fallback if DT_DEBUG is
absent. The non-PIE GCC regression requires a real `_r_debug` COPY relocation
and verifies both the loader pointer and the actual unwinder fallback counter.
With `PD_GLIBC239_LOADER` set to a retained Ubuntu 2.39 loader beside its libc,
the fixture additionally verifies stale-copy state 1 versus authoritative
state 0 and proves that restoring the old guard fails. No library download or
system installation is performed by the test.


## Release verification follow-up

The separately reviewed local verifier candidate accepts one combined
x86_64/aarch64 inventory and shared SHA256SUMS, with explicit distinct hosted
feed URLs for each architecture. Each staged/live feed must match its reviewed
architecture, platform and exact AppImage/zsync names, hashes and sizes.
A missing root architecture is allowed only for the historical single-x86_64
shape, with an evidence notice; combined and ARM inventories require it.
ARM signing/assembly qualification remains a separate gate. These checks do
not authorize publication or supply ARM artifacts.

## Writer budget

The nominal observation interval remains 10 ms. Cached contexts do not
consume the new-walk budget. The number of new remote walks per writer pass
adapts to demand: a pass may start as many walks as the previous pass needed
(blocked threads without a cached stack), at least the base
`GSP_BLOCKED_UNWIND_BUDGET` (default 16, `0..64`; 4 before v0.1.14) and at most
`GSP_BLOCKED_UNWIND_MAX` (default 64, up to 1024). A pass also stops starting
walks once it has spent `GSP_BLOCKED_WALK_US` walking (default 1000 µs of the
10 ms pass). A base of zero still requests partial-only observations. The
starting thread rotates each pass by that pass's budget. A changed wait over
budget becomes PARTIAL using the current syscall leaf, never a FULL stack from
an earlier generation. Diagnostic 5 records the base limit, walks attempted,
observations skipped and, after "Adaptive:", the maximum, the peak per-pass
budget, the time cap, total walking time, passes and time-capped passes; `info`
displays that evidence. The header still records the base budget.

v0.1.14 raised the base from 4 to 16. On `httpish 3 6 8` (x86_64, five
interleaved blocks), blocked time with no caller stack fell from a median
6.2% (5.8–6.9%) to 1.3% (0.8–1.5%) of 42.4 s, with no request-latency or
throughput change beyond noise; the CPU-bound `cburn` bench passes its
1% gate (−0.7%, +0.2%, +0.7% in three runs).

Blocked time is also split by what the thread waited for. A FULL
observation uses the wait the agent interposed; a PARTIAL one uses the
syscall at its leaf, looked up for the trace's architecture. There are six
categories:

- **lock**: mutual exclusion. Mutexes (so NSLock and NSRecursiveLock), and
  futex waits seen without a stack, which may also be condition variables;
- **condition wait**: condition variables and semaphores (NSCondition,
  NSConditionLock, `pthread_cond_wait`, `sem_wait`). The thread waits for a
  signal: work to arrive, a state to change, a slot to free up. That is not
  the same as being idle. A worker pool waiting for its next request is a
  condition wait, but so is a consumer waiting on a starved queue or a
  thread waiting for a result that comes late, and those can be the
  bottleneck. Look at what the thread waits for, and on whom (since
  v0.1.14; earlier readers count it as lock). Traces are unchanged: older
  traces read with this reader show the new kind;
- **socket/poll**: recv, connect, poll, select, epoll;
- **idle accept**: accept and accept4. A server thread waiting here has no
  connection to serve, so its time is kept apart from threads waiting on a
  request they are serving (since v0.1.13; earlier readers count it as
  socket/poll). Traces are unchanged: older traces read with this reader
  show the new kind;
- **sleep**: nanosleep, clock_nanosleep;
- **other**: everything else, including read and write on any file
  descriptor and any unknown syscall. Nothing is guessed.

`report threads` shows the time per category and thread. `info` adds an
"S/D by wait" line under each thread's state shares, as a share of that
thread's blocked time. Without `--wall-threads blocked` there are no blocked
observations, and `info` says the split needs that option.

PARTIAL time stays with its thread: `report threads` shows each thread's
blocked time with and without a stack, and the blocked call tree lists
partial time by thread as well as by leaf.

Measured on the Arlen-shaped `httpish 3 6 8` fixture (6 workers and 8 clients
with 2 ms lock-held queries, 3 runs each): with a fixed four-walk budget
62.3% of 43.0 s blocked time had no caller stack; with the adaptive budget,
5.8% of 42.8 s (peak budget 15 walks per pass, 24 ms walking in 3 s). Request
throughput and the cburn recorded/external CPU gate (0.985 vs 0.986) did not
change.

When threads wake and block again faster than the writer can walk them, most
blocked observations can be leaf-only (PARTIAL). The local 64-thread, 20 ms
churn measurement produced 9.2% FULL and 90.8% PARTIAL with the fixed
four-walk budget of v0.1.11 and earlier; steady waits were 100% FULL after
warmup. Reports and exports count
FULL and PARTIAL separately. These are measured fixture results, not a
coverage guarantee for other workloads. The header records the per-pass walk
budget; a separate presence flag distinguishes a recorded zero from older
traces that did not record a budget.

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
