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
| 2 Stackless blocked time | 26.5 s of 42.6 s (62%) partial, 2559 skipped | 2.65 s of 42.71 s (6.2%) partial, 212 skipped; each thread's partial time listed (peak budget 14/pass, 24 ms walking, 1 time-capped pass) | 51f4427 | 6.2% still has no caller (5.8% when 51f4427 was measured; same within run-to-run noise) |
| 3 Per-route latency | one `Request` row | `signposts --rollup --group-by message`: `/db` p95 14.8 ms, `/json` 1.7 ms, `/file` 143 µs | 9a9942e | none |
| 4 Blocked time per request | not expressible | `top --kind wall-blocked --within Request --message /db`: 14.84 s, 82% `-[NSLock lock]` under `query_database` | ddcb17d | none |
| 5 Raw syscall numbers | "syscall 45 / 202 / 230" | "recvfrom, syscall 45", "futex, syscall 202", "clock_nanosleep, syscall 230" | 794ce27 | 102 ms of leaves read "syscall -1" (no syscall known) |
| 6 Unnamed libc frames | `libc.so.6+0x9a700` | `~sem_trywait+0x30`: located, still unnamed | 2c6b72d | see below |
| 7 Waits lumped together | R/S/D only | S/D split per thread: workers ~82% lock, ~18% sleep; load clients ~99% socket/poll | 118f044, cfc8aad | idle `accept` is not its own kind; it counts as socket/poll |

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
