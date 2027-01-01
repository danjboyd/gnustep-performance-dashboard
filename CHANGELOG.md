# Changelog

## Unreleased

- The Time Profiler's summary no longer speaks of "missed timer ticks",
  which read like lost data: it gives how far apart the samples are and
  the timer intervals they carry, as in "2.13 s of CPU time in 508
  samples (one per 4.20 ms, weighted by the 2135 timer intervals of
  1.00 ms they carry)". The kernel checks a thread's CPU timer on its
  scheduler tick (every 4 ms at 250 Hz), so a 1 ms timer delivers
  several intervals per signal; each sample is weighted by them, and
  nothing is lost. `gstrace info`'s CPU sample line says the same.

- Allocation events take a third less memory: each is 32 bytes instead
  of 48, with a realloc's source address in a small side table (few
  events have one). On a 2.6 GB trace the process's peak RSS falls from
  2.88 GB to 2.15 GB, and opens take 6% (cold) to 11% (warm) less time,
  with the same results. The trace file format is unchanged. For code built
  against libGSPerformance: `GSPAllocationEvent` no longer has
  `oldAddress` (use `-reallocSourceOfAllocationEvent:` or
  `reallocSources`), its `stack` and `isFree` are bit-fields, and a
  trace whose stack table reaches 2^30 stacks fails to read.

- Opening a trace sends fewer Objective-C messages: the reader handles
  each record and allocation stack without a message per event, and the
  passes over every allocation read the event count once. On a 2.6 GB
  trace, warm opens take about 4% less time and cold opens about 3%
  less, with the same results.

- Reading a large trace keeps less of its file resident: each 256 MiB
  already parsed is released from the process (Linux and other
  mmap platforms; Windows reads as before). The pages stay in the page
  cache, so this changes resident-set accounting (RSS, peak RSS) rather
  than freeing memory the system couldn't reclaim. On a 2.6 GB trace the
  process's peak RSS falls from 5.37 GB to 2.88 GB, with open times warm
  and cold unchanged within 1% and the same results.

- Opening a finished trace's allocations needs less memory: the
  allocation analysis builds its 16-byte rows directly, instead of first
  building a 48-byte record for every allocation and copying it. On a
  trace with 23.5 million allocations the process's anonymous memory
  peak falls from 3.96 GB to 2.86 GB and the analysis takes about 40%
  less time, with the same results. An unfinished trace still builds
  full records.

- The packaging driver and bundled updater move to gnustep-packager v0.1.36.
  This adopts its Windows helper argument/path fixes and handles an update
  asset whose optional kind is absent without losing the update plan. Install
  errors say "Update Not Installed", and Windows download-path errors use
  consistent backslashes. Failed installs restart the installed app; automatic
  checks remember policy-refused versions while manual checks still explain
  and offer them. MSI validation now checks shortcut, file association and
  URL-scheme launch behavior and uninstall cleanup.

- `gstrace report hangs` breaks each hang down by all of its main-thread
  samples: the top functions (`--limit`, default 5) by self time and by
  total time, each with its self and total share of the hang (the total
  list leaves out the callers every sample passes through, such as main
  and the run loop, and says how many), and a `gstrace report calltree
  --kind wall --range` command that shows the same samples as a call
  tree. The stack it then shows is labelled as the most common single
  stack, with the number of the hang's samples it stands for, which can
  be a small part of the hang.

- The bundled updater matches gnustep-packager v0.1.31, a release, with no
  separate relaunch commits. The restart after an update keeps the app's
  launch arguments, as since 0.1.14, now with the packager's own code. When
  two windows have each prepared an update, restarting one installs only
  the update it prepared; the other says so (an alert titled "Update Check
  Failed", whose text gives the reason) and stays open.

- Every library in the AppImage is named by a licence notice: the
  GSPerformance, Trellis, GNUstep Base and GUI, libobjc2 and libdispatch
  notices list their libraries (gnustep-packager v0.1.28's `libraries`),
  libBlocksRuntime is covered by libdispatch's notice, which it is built
  with, and the GNUstep tools' notice adds the GPL version 2 text for
  `gdnc`. The packager pin moves from v0.1.12 to v0.1.29, and
  `scripts/package-linux.sh` fails when the packager reports a library
  without a licence text.

- Packaged (stripped) agent: recording overhead and libc frame names are
  kept. Readers found the agent's real-call marker only in its full symbol
  table, which the packaged agent does not have; the marker is now
  exported.

- The release publishes the app icon
  (`PerformanceDashboard-<version>-x86_64.icon.png`) that the packager
  writes and the update feed links as `package.icon`; the release checks
  require the feed's link to name it with matching bytes and size.

- File exports remove temporary output if writing or finalizing the file
  fails, including out-of-memory exceptions during close-error or rename
  handling. Failed exports do not replace the destination.

- Exception cleanup now releases temporary objects in the framework,
  Dashboard and gstrace during recovery. Rethrown exceptions are kept alive
  through the affected handlers on the tested GNUstep toolchain.
  Executable code size increases by about 11% for the framework and
  Dashboard and 18% for gstrace; this is code size, not download size.
  On the measured workload, execution time and peak memory use were
  unchanged within measurement noise.

- Out of memory in an allocation analysis after a trace is open now shows
  an error. Allocation Generations and Comparison say so in their status
  line, and Export shows Export Failed. `gstrace report`, `export`, `diff`
  and `bench` print "out of memory" and exit 1.

- Opening a trace that runs out of memory while it is read now reports the
  error instead of crashing: `gstrace info` and `gstrace symbolicate`
  print "out of memory" and exit 1, and the Dashboard shows Cannot Open
  Trace. A trace that is already open and runs out of memory while it
  reloads is not covered yet.

- In a very small detail pane, the call tree options stop wrapping before
  they cover the table.

- If memory runs out while analyzing allocations, the analysis now fails
  with an out-of-memory error, and frees what it had allocated. Before, it
  could leave a block untracked and report wrong survival, peak and growth
  figures without saying so.

- `gstrace report growth --within <interval>` shows what the intervals'
  own work keeps, over the same window as --cycle, which runs from just
  after the end of the baseline interval to the end of the last one. A
  block counts if it was allocated on an interval's begin thread, at or
  after the interval's begin and before its end, and is still live at the
  window end. With `--kept-at interval`, it counts if it outlives its own
  interval; where intervals overlap, that is the latest one to begin. A
  block allocated exactly at the end of the baseline interval counts as
  the baseline's. It also prints
  how many intervals are near the end of the window and may be
  over-counted, and a line that ties the result to the --cycle net.

- `gstrace record --template T --instrument I` now records the template's
  instruments plus I. Before, --instrument silently replaced the
  template's instruments, so `--template Allocations --instrument
  time-profiler` recorded no allocations. --instrument without --template
  still records only the instruments named, as template Custom.

- Allocation Generations drops the Allocated Bytes column in Surviving
  Stacks and Surviving Allocations, where it was always empty. The space
  goes to the call-site names. Categories keeps the column.

- A long status line under a detail table now ends in an ellipsis instead
  of being cut off mid-word, and its tooltip shows the whole line.

- In a narrow trace window, the call tree's option checkboxes wrap onto a
  second row instead of running off the edge of the pane. "Hide Known
  GNUstep Leaks" moves with them.

- The Hangs list says "not recorded" for CPU Estimate when the recording
  had no CPU sampling, and for I/O Calls when it had no file or network
  activity. Before, these showed 0.00 µs and 0, which read as a hang that
  used no CPU and made no I/O. The Hangs template records CPU but not I/O,
  so its I/O Calls column now says "not recorded" instead of 0.

- Allocation views on a large trace are ready sooner. The address map behind
  every allocation analysis now holds only the blocks that are still alive,
  and grows as needed. Before, it was sized for every event in the trace
  and kept freed entries, which made it about 2 GB for a server trace. On
  a 2.7 GB trace with 47.9 million allocation events, building the analysis
  went from 2.1–2.6 s to 0.9–1.0 s once the trace was in memory. The
  results are unchanged.

- In a narrow trace window (a 1024-pixel screen, say), the call tree's
  Filter symbols field no longer covers the thread menu. It now starts
  after the menu and gets narrower, and it hides when there is no room
  for it.

- A trace with tens of millions of allocation events opens faster and with
  less memory. The reader merges each thread's already sorted runs of
  events in one pass, instead of merge-sorting every event. On a 2.1 GB
  server trace (37.9 million allocation events), the Dashboard went from
  about 10 s (9.9 to 12.4 s over three runs) to 6.8 s to open it, and its
  peak memory dropped by about 300 MB (4.82 to 4.53 GB); `gstrace info`
  went from 8.7 s to 5.5 s. The sorted order is unchanged.

- Growth per cycle: `gstrace report <trace> growth --cycle <interval>`
  and a Growth per Cycle mode in Allocation Generations show how much each
  call site added to the live heap between the end of the first interval
  of a repeated signpost (one per request, say) and the end of the last,
  and how much that is per cycle. A server that keeps memory on every
  request without leaking it, such as an unpaged list route that memoizes
  its rows, now names the function that keeps it: "+240.00 KiB per cycle"
  for the call site, where the leaks instrument reports nothing.
  `--message` picks one route's intervals, `--skip` leaves out warm-up
  cycles, and `growth --range a-b` compares two moments directly. The
  intervals only mark the moments: growth counts every thread's
  allocations between them, not just those made inside the intervals.

- The New Recording window and `gstrace --help` now warn that
  Allocations (also part of the Leaks and Zombies templates) can write about
  150 MB/s on a busy server: a web server under load wrote 1.02 GB in 6.9 s.
  The window suggests a duration; the command line suggests `--max-size`.

- With Allocations, File Activity or Network on, the Time Profiler now
  shows the recorder's own work as Recording Overhead, and charges the
  application only for the calls it made. Before, samples taken while the
  allocation hook ran libunwind showed as libunwind time under the
  allocating function (about a third of the CPU time in an
  allocation-heavy test, 7% in a web server), and samples in the hooks'
  bookkeeping were charged to the function that called malloc or write.
  In a test with a fixed workload, the allocating function's share of the
  application's CPU time went from 1% to 17% with Allocations on; it now
  moves about half a point (-0.5 points between the medians of 10 runs
  with Allocations off and 10 with it on), inside the run-to-run noise
  (0.7 points between two sets with Allocations off). Time spent in the
  real malloc, write, lock or wait is still charged to the caller. The
  agent marks those calls in the sample's frames; traces recorded with
  earlier versions keep the earlier attribution, and earlier readers show a
  v0.1.19 trace as before, except that samples in the agent's own
  unwinding are charged to the allocating function.

- A separate debug file (from a `.build-id` directory, a debug link or
  `GSP_DEBUG_ROOTS`) is now mapped rather than read into memory, as the
  image itself already was. A debug file of 2 GiB or more used to cost its
  full size in memory while symbols were loaded. In a synthetic test
  using a matching debug file extended sparsely to 2.2 GB, peak memory
  growth fell from about 2.1 GB to less than 512 MiB.

- In a trace window, dragging the divider down no longer squeezes the detail
  pane until its controls are clipped (Adwaita) or hidden (Sombre): the pane
  keeps 160 px, room for its view menus, options and a few rows. Tracks below
  the timeline, such as the Thread States lanes, scroll into view with the
  wheel over the track names.

- The call tree's footer now says how many timer ticks its samples carry
  beyond one each: "7.63 s of CPU time in 1918 samples, which also count
  5711 missed timer ticks". A busy thread's late timer signal carries the
  ticks it missed, so the CPU time could look larger than the sample count
  allows.

- `gstrace report` prints the same wording in its Time Profiler header, and
  `gstrace info` now counts CPU samples rather than their timer ticks:
  "CPU samples: 1918 (7.63 s CPU, which also counts 5711 missed timer
  ticks)" where it used to say "CPU samples: 7629".

## 0.1.18

- Carries v0.1.17's bundled updater, which matches gnustep-packager
  v0.1.21.

- The publication wrapper's receipts no longer carry GitHub account
  fields. `publish-execute.py` trims the step 2 release JSON and the
  step 5 workflow-runs fallback to the identities the receipts need (no
  author, uploader, actor, owner or commit email), and refuses to write any
  receipt with a login or email key; the v0.1.16 receipts still held them.

- On libobjc2, compiled methods are named without `sel_getName`: the agent
  records each method's selector entry (records 26 and 27), and the
  recorder reads the names from the image files at the end of the recording
  into the trace's `selector-names.bin`, so the 131,072-entry selector-table
  bound no longer applies to the method dump. The name pool counts toward
  `--max-size`: when it would not fit, it is withheld and the names come
  from the image files when the trace is read.
- Older readers (v0.1.17 and earlier) skip the new records and show such
  traces with "ObjC methods: 0". In a trace that also has METHOD records,
  they credit a method named only by reference to the nearest named method
  below its address; open those traces with v0.1.18 or later.

- Reading a file that is truncated while it is read now returns empty data
  instead of raising NSMallocException (libs-base b00e5aa28).
  The SDK's libs-base moves from d898f703 (1.31.1) to the base-1_32_0
  release (15dd3752): its library is now `libgnustep-base.so.1.32`, Base's
  eight carry patches are upstream there and are dropped from
  `packaging/linux`, and hosted CI builds the same release. Local packages
  refuse a stale `libgnustep-base.so.1.31` beside or instead of it.

- Event streams, image and debug files of 2 GiB or more are mapped instead
  of read into memory: libs-base up to 1.32.0 cannot map such a file (fixed
  on libs-base master, not yet released), so on Linux the recorder and
  reader map them themselves. Writing the selector-name pool for a 3 GiB
  stream had raised the recorder's peak memory to 3.1 GB.

- The symbolicator no longer looks for embedded symbols of a process that
  has no event stream, which made libs-base 1.31 log "Open ((null)) attempt
  failed" in the unit tests.

## 0.1.17

- The bundled updater now matches gnustep-packager v0.1.21. The
  update-chain check builds its fixture feeds the way current feeds are
  signed.

## 0.1.16

- Local packages refuse a bundled GNUstep library that was rebuilt or
  replaced outside the gnustep-cli toolchain: `package-linux.sh` now
  requires a build ID on libgnustep-base, libgnustep-gui, libobjc,
  libdispatch and the libs-back bundle, and the same compiler in each one's
  `.comment` as in libgnustep-base, and names the file otherwise. A
  replaced libgnustep-gui was the cause of the crash under Sombre seen on
  locally built AppImages.

- The method dump survives a library unloaded while it runs: image memory
  is copied with `process_vm_readv` instead of read directly, so a class
  whose image a `dlclose` removed is skipped and counted, and a dump that
  sees the loader's image set change stops and leaves the rest to the next
  dump, which re-indexes. Previously this could crash the target.

- The method dump's limit with libobjc2's selector table is stated exactly
  and tested at the boundary: the dump is safe while a process has
  registered at most 65,536 selectors beyond libobjc2's 65,536 reserved
  slots, and is exposed past that only while selectors are still being
  registered during a dump that names new compiled methods.

- The publication wrapper is in the repository as
  `.github/scripts/publish-execute.py`, with every per-release value in a
  plan file. Its step 5 no longer fails writing the Pages receipt (the
  v0.1.15 publication stopped there before its live feed check ran), the
  receipt and the live feed gate no longer depend on each other, and its
  receipts keep only the configured account count and paths relative to
  their roots. `--dry-run` rehearses step 5 read-only against a live feed.

- aarch64 allocation, file, network and reference-count stacks walk the
  agent's frame records within the thread's published stack bounds instead
  of calling libunwind, as sample stacks already did. A thread whose bounds
  are not known yet keeps no caller frames. x86_64 is unchanged.

- Release checks: the libc symbol table is checked end to end in CI on
  both architectures against a pinned Debian glibc (the packaged table's on
  x86_64, a CI-pinned arm64 table on aarch64); crash evidence keeps an
  aborted target's exception and map pressure, and its check counts as
  skipped when it cannot run; the x86_64 gate diagnostics keep the live
  per-route rollups; the httpish fixture's workers use their own scratch
  files and are counted after they finish.

## 0.1.15

- Hang analysis recognizes direct win32u message waits as idle when their stack includes the Windows GNUstep run loop.
- Reports accept `--thread main`, thread names and unique prefixes, and list
  available threads for unknown or ambiguous selectors.
- Call trees focused with `--focus` and `--invert` retain the focused symbol
  and its callers.
- `gstrace info` and JSON summaries expose each process's recorded monotonic
  and real-time clock origins in nanoseconds.
- Method dumping validates compiler selector-table membership before naming
  methods reached through changing runtime lists, and reports withheld names
  when image metadata is unavailable.
- aarch64 samples recover a leaf's immediate caller: a sample in a leaf
  function without a frame record (the default build) takes the caller from
  the link register, so `-mno-omit-leaf-frame-pointer` is no longer needed.
  When the link register is stale (the function has already made a call),
  readers drop that frame. `gstrace info` counts both.
- Release builds (Linux): the CSD builder installs Debian packages from one
  pinned snapshot.debian.org serial instead of the live archive, so Debian
  updates, glibc included, reach the product only when the serial is bumped
  together with the libc symbol table. The first serial still serves the
  glibc (2.41-12+deb13u6) that v0.1.14 shipped.
- Release checks: the aarch64 recording stress run bounds each recording and
  keeps its diagnostics before ending a hung one; crash evidence decodes a
  core's mapped-file note without readelf; the suite's CPU and route
  regression gates use fixed inputs for their controls.
- The release regression check reads skipped and not-applicable checks from
  explicit records.

## 0.1.14

- Thread States: waits on a condition variable or semaphore are now their
  own kind, "condition wait", instead of "lock". A worker pool waiting for
  its next request (Arlen's boomhauer: all of its 229 s of "lock" was
  `-[NSCondition waitUntilDate:]`) no longer looks lock-bound. "lock" keeps
  mutexes (NSLock) and futex waits seen without a stack. A condition wait is
  not automatically idle: a consumer on a starved queue waits the same way.
  Traces are unchanged; older traces show the new kind when opened.
- Recording (aarch64): a sample could crash the target with SIGSEGV inside
  libunwind, which the sampler called from its signal handler; libunwind's
  aarch64 unwinder reads memory unchecked while it steps and 1.6 cannot
  follow pointer-authentication frames. aarch64 samples now walk frame
  pointers within the thread's stack. Seen once in aarch64 CI; x86_64 is
  unchanged. A suite check proves the aarch64 handler never calls libunwind.
  A sample in an aarch64 leaf function without a frame record now omits the
  leaf's caller; build with `-mno-omit-leaf-frame-pointer` for full stacks.
- Recording: any GNUstep app recorded with v0.1.13 or earlier could, rarely,
  crash with SIGSEGV soon after start. The agent's Objective-C method dump
  read a method list that libobjc2's `class_addMethod` had linked in but not
  yet filled in. GNUstep's behaviours do this from `+initialize`, for example
  for NSMutableArray. The dump now names only the methods the compiler
  emitted. It checks every list link before following it, and skips, and
  reports, a class whose table is changing. Measured locally on x86_64:
  1 crash in 500 recordings of the `httpish` fixture and 1 in 300 of
  `objcwork` (with the CPU pinned and loaded) before this change. Method
  names are unchanged on those fixtures and on the Dashboard app.
- Tests: the bundled sample trace is re-recorded with a build tree outside
  any home directory, so no symbol, image or source path in it names a
  user's home folder. The viewer checks that pin its content still pass.
- Thread states: the base blocked-unwind budget (`GSP_BLOCKED_UNWIND_BUDGET`)
  now defaults to 16 new caller walks per writer pass instead of 4; the range
  `0..64` and the adaptive maximum are unchanged. On the `httpish` server
  fixture, blocked time with no caller stack falls from 6.2% to 1.3%, at no
  measurable cost to request latency, and the `cburn` bench passes its 1% gate.
  Set `GSP_BLOCKED_UNWIND_BUDGET=4` for the old behaviour.
- Diff: a paired row's spread is the MAD of its per-pair differences about
  the Hodges-Lehmann change, not about their median. Before, two outlying
  pairs could pull the change while three pairs near zero kept the MAD
  tiny: a row with no real change read noise 11 on a null bench.
- Diff: CPU function rows get a noise floor that counts their samples,
  0.6745 √n samples capped at 3, so a row of a few samples no longer reads
  sampling luck as noise 4–8. The `(total)` row, which CPU diffs gate on,
  keeps the plain floor. On a null CPU bench of the httpish fixture, rows
  reading as a regression fell from 6 to 2 with both changes.
- Docs: gate time-bounded or bimodal workloads on signposts or a paired
  bench, not on unpaired CPU run sets.
- Signposts without a link dependency (Linux): define `GSP_SIGNPOST_DYNAMIC`
  to 1 before including `<os/signpost.h>` and do not link `-lgsperf`. The
  program has no `libgsperf` in its `DT_NEEDED`, runs unchanged without it,
  and under gstrace loads `libgsperf.so.0` from beside the recording agent
  (by full path, never through `LD_LIBRARY_PATH`), which gstrace now copies
  along with the agent. `gsp_signpost_prepare()` loads it at startup.
  libgsperf adds `gsp_log_emitv`.
- AppImage: `usr/runtime/libgsperf` holds `libgsperf` and its headers and
  nothing else, so a target can use it without the AppImage's GNUstep
  libraries in `usr/runtime/lib`, which broke a target's backend load.
  `gstrace env` prints the compiler flags, the link flags and the one
  `LD_LIBRARY_PATH` entry. The app's Resources carry a link to
  `libgsperf.so.0` beside its copy of the agent. A gate checks the layout on
  every stage and on the final AppImage in the CSD review.
- AppImage: the libc symbol table is rebuilt for Debian 13's glibc security
  update 2.41-12+deb13u6 (amd64, build ID e907bd20…e3f5), which the
  builder image now installs; v0.1.13's table was for deb13u5. Its recipe
  pins the new `libc6-dbg` and glibc source files.
- `gstrace env` is Linux only. On other platforms it prints "gstrace env is
  not available on this platform" and exits 2; the Windows build compiled
  the Linux-only lookup before and failed. A suite check flags known
  Linux-only calls in gstrace's shared source that Windows would compile.
- Updates: a relaunch after an in-app update keeps the app's original
  command line: its theme, the documents it was opened with, and arguments
  with spaces, quotes, shell characters or Unicode. Before, the relaunched
  app lost them. The Dashboard captures its launch arguments at startup
  (the vendored gnustep-packager updater at c74947f), and the update helper
  passes them through a file only the user can read (0600, in a 0700
  directory). If they cannot be captured, the app still starts and a
  relaunch gets no arguments. Checked on Linux on 14 update cases with a
  test-only signing key; on a bad feed the installed image is untouched.
  The Windows relaunch path is not qualified.
- `<os/signpost.h>`: a signpost call with no format no longer warns under
  GCC's `-Wall` (zero-length format).
- Diff: CPU and call-path rows fold `~export+0xN` locators to `~export`,
  so offsets that differ between the two sides no longer split one row into
  a "gone" row and a "new" row. `--keep-locators` keeps them apart. On a
  null httpish bench, locator rows fell from 15 to 9.
- Diff: a value below zero keeps its minus sign. A paired After of -1.5 ms
  printed as `1.50 ms` before; a value that rounds to zero prints unsigned.

## 0.1.13

- Thread states: a thread blocked in `accept` or `accept4` is reported as
  **idle accept**, a wait kind of its own, in `info`'s "S/D by wait",
  `report threads` and the app's Thread States lane (light blue), instead of
  counting as socket/poll. A server's idle workers no longer look like
  threads reading requests. Reader only; traces are unchanged.
- Reports: a partial blocked leaf with no syscall now reads `in-kernel wait,
  syscall unknown: woke before its syscall was read` (the thread was waiting
  when its state was read and had woken before the separate syscall read).
  With a PC, it reads `in-kernel wait outside a syscall, e.g. a page fault`.
  Reader only; traces are unchanged.
- Symbols: frames in libc's unexported functions, such as
  `__syscall_cancel_arch` and `start_thread`, get plain names from a
  packaged table when the host's `libc.so.6` is the exact build the table
  was made for, instead of `~export+0xN`. The table holds names, offsets and
  sizes from Debian's `libc6-dbg`; it is keyed by build ID and found through
  `GSP_LIBC_SYMBOLS` or `share/gsperformance/libc-symbols` (or
  `runtime/share/gsperformance/libc-symbols`) under the executable's first
  three ancestors; the AppImage stages it in `usr/runtime/share`, since the
  packager writes `usr/share` itself. Any other libc keeps the locator. `gstrace info` counts these
  frames as resolved and names the table's glibc version. Packaging:
  `packaging/linux/build-libc-symbols.py` builds the table from its recipe
  `packaging/linux/libc-symbols.json`; `check-csd-package.py libc-symbols`
  gates it; the glibc source package goes into the corresponding-source
  archive. The table covers Debian 13's libc6 2.41-12+deb13u5 (amd64,
  build ID 93f70d1a…f871). The glibc source files (20,854,088 bytes,
  already compressed) make the sources archive about 20.9 MB larger than
  v0.1.12's.
- Symbols: an exported function split across several unwind entries is
  named by its symbol's size wherever the address falls inside it. glibc's
  clone gives its child entry unwind entries of its own, so where threads
  start through `clone` rather than `clone3` (a container whose seccomp
  policy has no `clone3`), the frame under every `start_thread` read
  `~clone+0x3a`; it now reads `clone`.
- Thread names recorded during one writer pass were applied in stream
  order, so a thread could keep its pre-rename name; the reader now orders
  names by record time. Traces from any version read correctly with this
  reader; v0.1.11 and v0.1.12 readers may still show the old name for such
  threads.
- App: the Thread States legend keeps an 8-point right margin before
  wrapping an entry.
- Packaging checks: `Tests/gate2-closure.py` measures gate 2's ELF closure
  with the review job's own function, runs end to end in the suite, and
  counts a skipped run as a skip. With the libc table staged, the closure is
  unchanged (76 ELF files).
- Tests: the bench drift checks use 20 intervals per run. A run's signpost
  value is the nearest-rank p95 of its intervals, which at 9 intervals is
  the slowest one, so one descheduled interval could fail the abba check.
  The generation-race check keeps running until the race happens, or
  reports a skip.
  The suite now also runs the static checks the CI workflows run before
  any build (including `csd-postprepare-checks`), and that check's fixture
  stages the libc symbol table with a review record that matches its recipe.
  Where `python3-yaml` is not installed, the checks that read workflow YAML
  count as skips.
  The libc table e2e accepts an unresolved libc frame only when its unwind
  entry overlaps no FUNC range of the table or `.dynsym` (a leaf sample in
  `.plt`, which nothing can name); it used to require none at all.
- Docs: the v0.1.11 vs v0.1.12 recorder baseline on httpish (no route
  slower beyond noise) is in `docs/v0112-server-dogfood.md`.

## 0.1.12

- Packaging: the AppImage ships a static `llvm-symbolizer` in `runtime/bin`,
  with an `llvm-addr2line` link, so inline names from clang's DWARF 5 are
  correct without installing LLVM. `scripts/build-llvm-symbolizer.py` builds a static
  `llvm-symbolizer` (LLVM 19.1.7, libc/libm/ld.so only, GLIBC_2.38 at most)
  from the signed release tarball, to its recipe
  `packaging/linux/llvm-symbolizer.json`, and writes a build receipt.
  `check-csd-package.py symbolizer` gates the staged tool, its symlink and
  notices against the recipe and receipt. The corresponding-source collector
  and verifier reference its tarball instead of copying it: only for an
  allowlisted licence, and only at the SHA-256 the receipt verified. They add
  Debian zlib and zstd sources for its static libraries. The CSD review job
  builds it (cached by the recipe's digest), requires it to be the build the
  review manifest records, and stages it through `package-stage.sh`. The job
  then gates it again in the extracted final AppImage and checks header
  inline names through it. The v0.1.12 review manifest binds its recipe,
  signer key, notices, receipt digests, licence allowlist and staged files.

- Source lines on Linux prefer an `llvm-addr2line` that ships with the
  program, found from the program's own path. It sits beside `gstrace` or
  in the `runtime/bin` of the package around the app. Next come the host's
  tools, as before. `GSP_ADDR2LINE` still overrides both. Nothing is
  exported into the environment, so profiled targets don't inherit the
  choice.

- Tests: the repeat-noise check now gates on `gstrace bench` (abba,
  paired) instead of sequential run sets. Its sequential-set diff is still
  logged, but drift between sets does not fail it. On a laptop, two sets
  of one workload drifted 19.4% and hid a 25% slowdown. The bench drift
  checks take 9 intervals per run, so one descheduled interval no longer
  moves a run's mean by a percent.
- Tests: the Trellis acceptance pre-check's `--caller` and `--callee` name
  functions, so `X` also matches an inlined `X [inline]` frame.

- `report display`: each pass counts the invalidations on its thread since
  the previous pass ended, which it redraws; before, it counted only those
  during the pass, so passes driven by layout between them all showed 0. A
  headless Trellis loop now shows 67 per storming pass. Invalidations after
  the last pass are `invalidations_without_pass`. Without any main-thread
  event handling the header says `unattributed: no event-dispatch hook in
  this run`.
- Source lines: a frame whose debug information gives line 0 (code the
  compiler merged or generated, common at `-O2`) shows
  `[file.m: no line number]` instead of `[source unavailable]`, which now
  means no usable debug information. In an inline chain, a frame without a
  line no longer shows the line of the function inlined into it, marked
  `[representative]`; it shows its own label. Inline frames are expanded
  with or without `--lines`, so an expanded frame with no line now says why
  in every report, where it used to show nothing beside the frames that
  resolved.
- The app shows every run of a run set: a run menu in the control bar picks
  the run (unusable runs are marked), the window title says "run n of m",
  and **Compare Runs…** diffs it against another run of the set.
- `gstrace bench [options] -- <before...> --vs <after...>` records two
  commands interleaved (abba by default; alternate or seeded random) into
  two run sets that share a Bench identifier, then diffs them pair by pair.
  The paired change is the Hodges-Lehmann estimate of the per-pair
  differences. A steady drift cancels: on a fixture drifting 1% per run,
  abba shows 0.0%, alternate +1.0%, and sequential run sets +4.9%.
  `diff --paired`/`--unpaired` choose the comparison for bench sets.
- The app has a Thread States lane: one row per thread, with sleeping time
  coloured by wait kind (lock, socket/poll, sleep, other) where blocked
  observations exist, plus a legend and hover details. The timeline's tracks
  now scroll vertically (wheel over the track names, or Shift+wheel), so
  traces with many threads keep every row reachable.
- Frames in unexported functions of libraries with only `.dynsym`, such as
  Debian's libc without debug symbols, are labelled `~export+0xN` after the
  nearest preceding exported function instead of `libc.so.6+0x9a700`. The `~`
  marks the name as approximate, and such frames still count as unresolved.
  There is no network lookup.
- With `--wall-threads blocked`, a thread's blocked time is split by what it
  waited for: lock, socket/poll, sleep, or other (anything unknown, including
  plain read/write). This uses the interposed wait or the leaf syscall. It
  appears in `report threads` and, as shares of the S/D state, in `info`.
- `gstrace diff --fail-above-abs <value><unit>` (for example `0.5ms` or
  `64KiB`) also requires each gated change to exceed an absolute amount, so
  sub-millisecond routes do not fail on large percentages of tiny changes.
  It works for single traces and run sets, where the noise test still
  applies, and the gate's error names the rows that failed.
- Blocked stacks (`--wall-threads blocked`): the per-pass budget of new
  stack walks now follows demand (`GSP_BLOCKED_UNWIND_BUDGET` is the base,
  `GSP_BLOCKED_UNWIND_MAX` the ceiling, default 64), and each pass stops
  starting walks after `GSP_BLOCKED_WALK_US` (default 1000 µs). On a server
  fixture, blocked time with no caller stack fell from 62% to 6% with no
  throughput change. `report threads` gives each thread's blocked time with
  and without a stack, and the blocked call tree lists stackless time by
  thread.
- Partial blocked leaves without a syscall number say why instead of
  `syscall -1`: `no syscall: in-kernel wait, e.g. a page fault` when the
  kernel had the thread blocked outside any syscall, and `no syscall: thread
  had woken when read` when it had woken before its syscall was read (so no
  PC either). The trace format is unchanged.
- `report calltree` and `report top` take `--within <interval name>
  [--message <m>]`, keeping only samples (or, with `--weight`, allocations)
  taken inside those intervals on the interval's own thread. For example,
  this finds where a server's `/db` requests wait, excluding its other routes.
- `report calltree` and `report top` take `--weight bytes|count
  [--persistent]` to weigh allocation stacks instead of samples (count
  allocations or their bytes; `--persistent` keeps those still alive at the
  end of the range). `export --format collapsed --table allocations` takes
  the same `--weight` and `--persistent`; its default stays total allocated
  bytes.
- `report signposts --rollup` and `diff --kind signposts` take
  `--group-by name|message|message-prefix:<sep>`, giving one row per
  interval message, such as a server's route, or per message prefix
  (`/db/users/3` with `/` is `/db`). In the diff, `--fail-above` gates each
  route separately and the error names the routes that failed.

## 0.1.11

- `gstrace record --repeat n [--warmup k] [--keep-going]` records the same
  command n times into one run set (run 1 is the bundle; runs 2..n are in
  `runs/`, described by `RunSet.plist`). A run counts as usable only when it
  exited 0, captured completely, was not stopped by Ctrl-C/SIGTERM and matches
  the set's launch. `gstrace diff` compares run sets by median and raw MAD,
  lists a row only when its median moves, and `--fail-above` then also
  requires the change to exceed `--noise-k` (default 3) times the noise,
  floored at one sampling quantum or 0.5% of the median. Fewer than 3 usable
  runs a side exits 3. `report --run n` and `diff --run n` pick single runs.
  Versions before 0.1.11 read only run 1 of a run set.
- Threads named after they start (`-[NSThread setName:]`, as thread pools
  do) are reported under their names in `report threads`, `--thread <name>`
  and the app's thread list, through a new rename record that older readers
  skip. Partial blocked leaves name their syscall (`futex, syscall 202`),
  using the target's architecture, now recorded as `TargetArchitecture` from
  its ELF header and shown by `gstrace info`.
- The agent reads its settings straight from the environment, so settings
  such as `GSP_LEAK_EXPLAIN` also take effect inside a bash target.
- Source lines on Linux use `llvm-addr2line` when installed (override with
  `GSP_ADDR2LINE`): binutils `addr2line` 2.44 misnames a header `static inline`
  in clang DWARF 5 builds after its caller. `make -C Runtime` with no target
  builds the runtime instead of only creating `obj/`.
- `gstrace export --format collapsed --table allocations` folds allocation
  stacks weighted by total allocated bytes (every allocation in the
  recording, freed or not).
- CSV and collapsed exports stream to the output as they are produced, so
  memory no longer grows with the number of rows (5.6 M allocation rows:
  28.9 s and 2.8 GB before, 4.1 s and the trace's own 1.27 GB after). With
  `--output`, the export is written beside the destination and renamed at
  the end, so an interrupted export leaves no partial file.

Changes:

- An unknown `--table` for a CSV export exits 2 (usage error) instead of 1.
  `--table` with another format, which was ignored, also exits 2.
- A collapsed export with nothing to fold, such as the default CPU table of
  an Allocations-only trace, is an error (exit 1) instead of an empty file.

Known limits: run sets are recorded one after the other, so drift between
sets (heat, page cache, other load) is not modelled; use `--fail-above` of
5% or more. See [the v0.1.11 release notes](docs/releases/v0.1.11.md).

## 0.1.10

- Add source-line self time/bytes and inline-frame expansion, with persistent
  batched addr2line sessions and bounded failure handling.
  `gstrace export --format json --physical-frames` gives top functions
  without the expansion, which a trace moved to another host can reproduce.
- Add signpost rollups, exclusive intervals, CSV output and p95 comparisons.
- Add the opt-in Linux Display Cycle instrument and `report display`, including
  class attribution, invalidation counts and event-to-paint latency.
- Explain launch failures with a bounded in-memory stderr tail; restrict
  `--force` to marked, supported trace bundles.
- Attribute allocations to the allocating call; finish captures for sh/bash
  wrappers and `_exit`; reinstall display hooks replaced by GNUstep themes.
- Preserve allocator/sanitizer and foreign-thread sampling safety, and disclose
  frame-pointer fallback counts. A replaced hook can lose up to 20 ms of events.
- Leak scans never treat the agent's own memory as a root. A thread's TLS
  window or stack range that crossed into one of its mappings made every
  block look referenced, so a leak check could report no leaks.
- "source lines unavailable" notes appear only for reports that ask for
  `--lines`, on stderr.
- Display Cycle recordings from the AppImage work: the recorder copied only
  the agent out of the AppImage mount, so the agent could not find its
  display companion beside it and reported "hooks-unavailable". The
  companion is now copied into the same directory, atomically.

## 0.1.9

- Add opt-in Linux blocked-thread stacks with `--wall-threads blocked`,
  separate FULL/PARTIAL attribution, and a bounded rotating unwind budget.
  Deeper waits after `siglongjmp` can retain stale FULL attribution; deeper
  raw-syscall recursion remains uncertified.
- Add Linux thread-state poll observations and thread selectors. Attribute
  sampled running and observed blocked work to server threads; retain the
  existing main-thread Hangs semantics.
- Resolve authoritative DT_DEBUG loader state in affected non-PIE targets
  and avoid sampler allocator/live-mutex deadlocks with counted fallbacks.
- Support the Linux aarch64 CLI and recording agent. No aarch64 AppImage is
  included in this release's Linux x86_64 asset set.
- Verify hosted inventories and feeds against explicit architecture, platform,
  hashes and payload identities; retain the seven-file x86_64 release set.
- Avoid sampler re-entry into allocator and live-mutex critical sections with
  counted frame-pointer fallbacks. See the release notes for remaining limits.
- Known limit: With Allocations recorded, threads created through another
  pthread_create interposer (e.g. sanitizers) can deadlock on their first
  allocation; fixed in v0.1.10.

See [the v0.1.9 release notes](docs/releases/v0.1.9.md) for scope, limitations
and planned assets. Release integration does not authorize publication.

## 0.1.0

The first binary release supports Debian 13 amd64. Windows code and CI are
experimental and do not constitute a supported Windows binary release.

Since the first implementation:

- Leaks: leaks GNUstep itself is known to have, recognised by their
  allocation stack, are labelled with the upstream issue or fix
  (libs-gui#1010, TIFF images and the JPEG check; libs-gui 0664f51,
  segmented controls in 0.32.0) and can be hidden: a
  Known Issue column and a Hide Known GNUstep Leaks check box in the app,
  `--hide-known` in `gstrace report leaks`, `knownIssue` in JSON exports.
- Quitting under the Sombre theme no longer crashes; quitting stops
  running recordings so their traces are complete; SIGTERM quits the
  app safely.
- Standardized the product name as Performance Dashboard: the app
  is `PerformanceDashboard.app`, the bundle id
  `io.github.danjboyd.PerformanceDashboard`, the polkit policy
  `org.gnustep.performancedashboard.policy` (installing or removing the
  helper also removes the old policy file). Trace bundles are unchanged.
- Record on an opened trace shows the template chooser, filled in from
  the trace, and records into a new window.
- Windows recording: `gsperf-agent.dll` injected at launch or into a
  running program (no elevation for the user's own programs). Time
  Profiler and Hangs (thread suspension + `RtlVirtualUnwind`), Points of
  Interest and os_log, Allocations, Leaks, Zombies and retain/release
  history (import-table hooks on the UCRT heap, libobjc2 and NSObject
  methods), File Activity and Network (kernel32 and winsock hooks). PE
  symbolication from COFF symbols, exports and `.pdata`. CI records the
  fixtures on `windows-latest`.
- Trace comparison (`gstrace diff`, Compare in the app).
- File Activity and Network instruments (agent hooks, analysis, CLI
  reports, timeline tracks and detail views, CSV/JSON export).
- Leak scanner: heap blocks scanned at a 4-byte stride (GSInlineArray
  stores objects 4-byte aligned; GUI apps reported ~1,900 false leaks);
  robustness fixes from a code review; per-thread CPU tracks; call tree
  data mining in the app; GitHub Actions CI.

First implementation (phases 0–3):

- Recording agent: CPU and main-thread wall-clock sampling, allocations with
  stacks and Objective-C classes, retain/release history, zombies,
  conservative leak checks, signposts and os_log; flushes on stop, exit and
  termination signals.
- `os_signpost` / `os_log` API (`libgsperf`).
- `libGSPerformance`: trace reader, symbolication (ELF, `.eh_frame`, ObjC
  method tables, debug files), call trees with Apple Instruments' options and data
  mining, Hangs / Allocations / Leaks / signpost analyses, recorder,
  exporters (JSON, Chrome/Perfetto, speedscope, folded stacks, CSV).
- `gstrace` command-line tool (record, info, report, export, symbolicate,
  list, install-helper).
- `gstrace-helper`: perf_event sampling of running processes through pkexec
  (polkit policy) or without privileges when perf_event_paranoid allows.
- PerformanceDashboard.app: template chooser, live recording, timeline with
  per-instrument tracks, inspection ranges, detail views, extended detail,
  attach to process, helper installation, save/export.
- Regression suite: tools-xctest unit tests and end-to-end recordings.
