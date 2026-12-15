# Server-target dogfood (Arlen-shaped, synthetic)

Date: 2026-12-02. Recorder: gstrace at 329ba18 (v0.1.10 recording code,
42bb4d9, plus v0.1.11 run sets). Fixture: `Tests/fixtures/httpish.m`. No
Arlen code and no real data.

## What was recorded

`httpish 3 6 8`: 6 worker threads (`http-worker-N`) share one loopback
listening socket; 8 load threads (`load-client-N`) send requests round robin
to three routes:

| Route | Work | Requests | Mean latency |
|---|---|---|---|
| `/json` | build 200 rows, `NSJSONSerialization` | ~1430 | 1.0 ms |
| `/db` | 2 ms "query" under one shared `NSLock` | ~1430 | 11.4 ms |
| `/file` | write and read back 64 KiB | ~1430 | 0.1 ms |

```sh
gstrace record --wall-threads blocked --thread-states \
  --instrument time-profiler --instrument points-of-interest \
  --env HTTPISH_SIGNPOSTS=1 --launch Tests/out/httpish 3 6 8
```

Capture complete; 15 threads, 1.97 s CPU, 4288 request signposts.

## What a server profile answers today

- **Where CPU goes, to the line:** `top --lines` names `-[Worker run:]`
  (httpish.m:97), `writeObject` in NSJSONSerialization.m:899 and
  `objc_msgSend` (18%), with file:line for our code and GNUstep.
- **Lock contention, with callers:** `calltree --kind wall-blocked` puts
  4.34 s under `query_database → -[NSLock lock]`; per worker thread it is
  81% of that thread's attributed blocked time. That is the `/db` story.
- **Request latency distribution:** `signposts --rollup` gives count, p50,
  p95 and max for all requests (4288, p95 12.5 ms, max 37.5 ms).

## Gaps (what it cannot answer)

1. **Thread names are lost.** Every thread is "httpish <tid>", although
   `/proc/<pid>/task/*/comm` shows `http-worker-0` etc. The agent reads the
   name once, at registration (`prctl(PR_GET_NAME)`, gsp_runtime.c:779), and
   `-[NSThread setName:]` renames the thread after that, inside the new
   thread. Any pool that names its threads (Arlen's will) is unreadable by
   thread. Fix idea: re-read the name at thread end and on each thread-state
   poll, and emit a rename record the reader applies.
2. **Most blocked time has no caller.** 26.5 s of 42.6 s blocked time is
   "partial leaves" with no stack: the blocked-unwind budget (4 walks per
   pass) skipped 2559 observations with 15 mostly-blocked threads. A server
   is exactly the many-blocked-threads case, so the budget needs to scale
   (per blocked thread, or adaptive), or the report should at least say
   which threads the partial time belongs to.
3. **No per-route latency.** The rollup groups by signpost *name*, which must
   be a static string; the route is in the message. Arlen's routes are
   dynamic, so p95 per route needs grouping by message (or by a key prefix
   of it) in `signposts --rollup` and in `diff --kind signposts`.
4. **No blocked time per request.** The rollup has CPU own/all columns but no
   blocked-time column, and the call trees cannot be restricted to "inside
   `Request` intervals on the same thread". The question "where do slow /db
   requests wait" needs a signpost-scoped filter (`--within <name>
   [--message <route>]`) for top/calltree/wall-blocked.
5. **Raw syscall numbers.** Partial leaves read "syscall 45 / 202 / 230";
   recvfrom, futex and clock_nanosleep would be readable without a table.
6. **Unnamed libc frames.** `libc.so.6+0x9a700` is 9.5% of CPU and the top
   blocked leaf; Debian's libc has no .symtab here. debuginfod or the
   dynamic symbol table would name most of these.
7. **Thread states lump all waiting together.** `--thread-states` shows only
   R/S/D shares; S covers lock waits, socket reads and idle `accept`
   equally. The blocked report separates them, so this is a presentation
   gap: show blocked time by wait kind (lock, socket, sleep, idle accept)
   per thread.

Gaps 1, 3 and 4 matter most for Arlen: named pools, dynamic routes, and
"which requests are slow and why".

## Re-run on v0.1.12 (before/after per gap)

Date: 2026-12-03. Recorder: gstrace at 85a5730 (feature/v0112-server), same
fixture and command as above, `httpish 3 6 8` on x86_64 Debian 13. Capture
complete: 15 threads, 2.09 s CPU, 4244 request signposts.

| Gap | Before (2026-12-02) | After (85a5730) | Commit | Left |
|---|---|---|---|---|
| 1 Thread names | every thread "httpish <tid>" | `http-worker-N`, `load-client-N` in info, thread states and partial-by-thread | 794ce27 | none |
| 2 Stackless blocked time | 26.5 s of 42.6 s (62%) partial, 2559 skipped | 2.65 s of 42.71 s (6.2%) partial, 212 skipped; each thread's partial time listed (peak budget 14/pass, 24 ms walking, 1 time-capped pass) | 51f4427 | 6.2% still has no caller (5.8% when 51f4427 was measured; same within run-to-run noise); v0.1.14's base budget 16 (was 4) brings it to 1.3% (0.8–1.5%, five blocks), `cburn` bench passes at 1% |
| 3 Per-route latency | one `Request` row | `signposts --rollup --group-by message`: `/db` p95 14.8 ms, `/json` 1.7 ms, `/file` 143 µs | 9a9942e | none |
| 4 Blocked time per request | not expressible | `top --kind wall-blocked --within Request --message /db`: 14.84 s, 82% `-[NSLock lock]` under `query_database` | ddcb17d | none |
| 5 Raw syscall numbers | "syscall 45 / 202 / 230" | "recvfrom, syscall 45", "futex, syscall 202", "clock_nanosleep, syscall 230" | 794ce27 | none: see below (102 ms read "syscall -1" at 85a5730; labelled since 5c3ebd2) |
| 6 Unnamed libc frames | `libc.so.6+0x9a700` | `~sem_trywait+0x30`: located, still unnamed | 2c6b72d | see below |
| 7 Waits lumped together | R/S/D only | S/D split per thread: workers ~82% lock, ~18% sleep; load clients ~99% socket/poll | 118f044, cfc8aad | none: idle `accept` is its own kind since v0.1.13 L5 (see below) |

**Gap 5's "syscall -1" leaves (v0.1.13 L4).** The agent reads a waiting
thread's `/proc/self/task/TID/stat`, then its `/proc/self/task/TID/syscall`.
These are two reads, and procfs has no way to make them one. When the
thread wakes between them, stat says S but the syscall file says `running`:
no syscall number and no PC. In the six v0.1.12 recordings of the v0.1.13
baseline (httpish 3 6 8), every such leaf is this case: 20.5, 61.3, 61.3,
72.2, 20.5 and 30.6 ms (median 46 ms), out of about 42.6 s of blocked time
(about 0.1%). Each sample charges its own poll interval (about 10 ms), so
these are 2 to 7 samples per run. None has a PC, so no in-kernel waits
outside a syscall occurred. The time was still a wait, since the state read
saw S. Re-reading after the wake would attach a later wait's syscall to the
earlier interval. So the leaf states what is known, and since 5c3ebd2 the
reader prints that rather than "-1". v0.1.13 words it as
`in-kernel wait, syscall unknown: woke before its syscall was read`. The
agent and the trace format are unchanged. In the S/D split by wait kind,
these samples count as `other`.

**Gap 7's idle accept (v0.1.13 L5).** A blocked observation in `accept` or
`accept4`, whether the agent walked the stack (wait kind ACCEPT) or saw only
the leaf syscall, now counts as `idle accept`, not socket/poll. Measured on
this host on 2026-12-04 with the development gstrace:

| httpish run | http-worker-N S/D by wait | load-client-N S/D by wait |
|---|---|---|
| 1.5 s, 8 workers, 2 clients (idle workers) | idle accept 80.0–83.7%, sleep 10.1–15.8%, lock 3.0–7.9%; socket/poll 0.0% | socket/poll 98.6–99.3%, other 0.7–1.4% |
| 3 s, 6 workers, 8 clients (the baseline load) | lock 80.2–83.3%, sleep 16.7–19.8%; idle accept 0.0% | socket/poll 99.6–100.0% |

With more workers than clients, most workers wait for a connection, and the
split says so. Under the baseline load, workers never wait in accept long
enough to be sampled, and the split is the same as before. The load clients'
recv waits stay socket/poll. The reader classifies at read time, so v0.1.12
traces read with v0.1.13 show the new kind too.

**What gap 6 still cannot do.** The assumption above, that the dynamic symbol
table would name most of these frames, was wrong: the hot libc frames
are in *unexported* functions. 0x9a700 is not in `sem_trywait` (0x9a6d0,
size 0x2c, ends 0x9a6fc). It is the next, unexported function, which tests
the cancel bit and issues `syscall`, the shape of glibc's
`__syscall_cancel_arch`. So one locator, `~sem_trywait+0x30`, stands for an
8.7% CPU self entry, the top blocked leaf (recvfrom, 1.38 s) and the sleep
leaf (clock_nanosleep). Likewise `~pthread_condattr_setpshared+0x2d0` under
every thread is in fact `start_thread`. The `~` and docs/profiling.md say
"located by, not is", and the syscall suffix tells the leaves apart, so
nothing is mislabelled. Still, the frames stay unnamed, offline,
without the distribution's debug symbols (`libc6-dbg`, which the
symbolicator already finds via build-id) or debuginfod (off by policy).

## v0.1.13 baseline: v0.1.11 vs v0.1.12 packaged gstrace

Date: 2026-12-04. Recorders: the published v0.1.11 and v0.1.12 x86_64
AppImages, both verified against their release `SHA256SUMS` (v0.1.12:
`00ccdb16…e0a9`, 31,742,456 B), run from `--appimage-extract` trees. Host:
x86_64 Debian 13, 6 vCPU (Ryzen 9 9950X). Same fixture and command as above,
`httpish 3 6 8`, built once per version against the CI SDK and linked to
that version's packaged `libgsperf.so.0`. All traces were read with the
v0.1.12 gstrace.

`gstrace bench` drives a single recorder, so it cannot put two recorder
versions on its two sides. The same protocol was run by hand instead: one
warm-up block, discarded, then 5 blocks. Each block holds an unrecorded run
(N), a v0.1.11 recording (A) and a v0.1.12 recording (B), in mirrored order
(N A B, then B A N, ...), so a steady drift cancels pair by pair, as with
`--order abba`. The change is the Hodges-Lehmann estimate of the per-block
differences and the spread is their MAD, as in `diff --paired`. p50 and p95
are nearest-rank values over each run's `Request` intervals, about 1415 per
route. They match `signposts --rollup --group-by message`.

Per-route latency while recorded (median of 5 runs):

| Route | v0.1.11 p50 / p95 | v0.1.12 p50 / p95 | Paired change p50 / p95 | MAD p50 / p95 |
|---|---|---|---|---|
| `/json` | 1.00 / 1.68 ms | 1.04 / 1.74 ms | +0.9% / +0.5% | 3.7% / 8.3% |
| `/db` | 11.32 / 18.80 ms | 11.26 / 18.69 ms | −0.1% / −11.3% | 0.7% / 7.6% |
| `/file` | 105 / 175 µs | 108 / 187 µs | −0.5% / +0.6% | 2.9% / 2.9% |

No route is slower under v0.1.12 beyond noise. `/db` p95 is bimodal from run
to run (13.7 to 20.5 ms, set by lock-queue order), so its −11.3% is noise and
does not show an improvement.

Recording overhead uses httpish's own per-route mean latency, against the
unrecorded run of the same block:

| Route | Unrecorded | v0.1.11 | v0.1.12 | v0.1.12 − v0.1.11 |
|---|---|---|---|---|
| `/json` | 0.98 ms | +12.2% | +14.3% | +1.8% (MAD 0.08 ms ≈ 7%) |
| `/db` | 11.55 ms | −1.0% | −0.9% | 0.0% |
| `/file` | 0.10 ms | +10% | +15% | 0.0% (below the 10 µs print resolution) |

Requests served in 3 s: unrecorded 4262, v0.1.11 4253, v0.1.12 4242 (medians).
The paired v0.1.12 − v0.1.11 difference is −0.32%, with a MAD of 10 requests
(0.24%). Recording makes `/db` slightly faster, not slower: perturbing the
workers changes the order of the shared lock's queue. The CPU routes carry
the overhead, about 0.1 ms per `/json` request.

Unattributed blocked time (`wall-blocked-partial`, no caller stack), as a
share of all blocked time:

| | Median | Range | Blocked total |
|---|---|---|---|
| v0.1.11 | 61.7% | 61.6–62.0% | 42.8 s |
| v0.1.12 | 6.7% | 6.0–6.9% | 42.6 s |

The paired change is −55.2 points (MAD 0.4). v0.1.12 matches the 6.2% of the
2026-12-03 re-run. This 6.7% is the baseline that v0.1.13 work on gap 2 is
measured against.
