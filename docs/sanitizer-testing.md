# Running the agent's checks under ASan/UBSan

Last updated: 2026-12-01

The v0.1.9 release gate ran the agent's native checks with GCC 14
`-fsanitize=address,undefined -fno-sanitize-recover=undefined`. This records
how to repeat that and what cannot be covered.

## Build

- Build every agent source with the sanitizer flags **except
  `Runtime/gsp_alloc.c`**. ASan's own initialization calls `dlsym`, which
  allocates through the agent's `malloc` before ASan's shadow memory exists,
  so an instrumented interposer crashes at startup.
- For checks that preload the agent into ASan-built fixtures, leave the agent
  unlinked from libasan (`make -C Runtime all CFLAGS="... -fsanitize=..."`
  does this, because the link step does not use `CFLAGS`). The agent's
  `__asan_*` references then resolve from the fixture's runtime, and the
  checks' "libc-only agent" assertion still holds.
- For checks that launch uninstrumented targets through `gstrace`, link a
  second copy with `-fsanitize=address,undefined` so it pulls in libasan, and
  point `GSP_AGENT_PATH` at it. Set
  `ASAN_OPTIONS=verify_asan_link_order=0:detect_leaks=0`.

## What runs

blocked-unwind, blocked-waits (preload mode), blocked-races, thread-state
(apart from the case below), sampler re-entry (CPU mode), foreign-thread and
sanitizer checks.

## What cannot run, and why

- **The allocation interposer itself.** See Build. Since v0.1.10 the agent
  also hands allocation to any loaded sanitizer, so allocator-interrupt and
  the allocation modes of sampler re-entry exercise the sanitizer's
  allocator, not the interposer.
- **Direct-link (non-preload) mode.** The agent creates its writer thread
  through the next `pthread_create` after itself. When libasan comes first,
  that skips ASan's interceptor, and ASan's `pthread_timedjoin_np` interceptor
  aborts on the unknown thread at exit
  (`sanitizer_thread_arg_retval.cpp:56`). This is an ordering artifact, not a
  memory error.
- **The thread-state no-proc case.** It mounts an empty `/proc`. ASan reads
  `ASAN_OPTIONS` from `/proc/self/environ`, so it cannot see
  `verify_asan_link_order=0` and refuses to start when the agent is preloaded
  first. Preloading libasan first instead hits the direct-link join abort
  above. Neither order works, so this case is not run under ASan.
