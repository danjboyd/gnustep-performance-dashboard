# v0.1.20 Windows test failure containment and cleanup follow-up

## Scoped containment

The high-cardinality tag-sort test sets `continueAfterFailure = NO` for its
own comparison helper and restores the prior setting in `@finally`. It consumes
only the exact framework failure-interruption class after a failure was recorded;
skips and unexpected exceptions propagate. Its
scratch buffers also have `@finally` cleanup. One ordering mismatch therefore
retains the first diagnostic and performs normal teardown without emitting an
issue for every later lookup against the same wrong ordering.

`Tests/tag-sort-failfast-checks.py` selects that real test with a deliberate
mismatch. CI requires exit 1, exactly one assertion issue, buffer release,
restored settings, the failed-run summary and deletion of its synthetic trace
bundle by ordinary teardown. This check runs on Linux and Windows. Normal
unit runs do not enable the mismatch.

## Separate bulk-cleanup issue

Original evidence: CI53150083686, Windows job164591070969, had 235,624 assertion
failure log lines from the old unstable-qsort reference. It reached its final
failed-run summary, then remained until the 30-minute job limit. That old
post-summary phase has no stack capture, so its exact cause is not proved.

Throwaway reproduction: work/xctest-exit-probe, CI53165150194 at1c624669.
A minimal XCTest bundle and the full Performance Dashboard unit bundle each
recorded250,000 intentional issues. Both completed the fixture loop but exceeded
90seconds before a final summary. Main-thread snapshots show:

`-[XCTestCase performTest:]` (XCTestCase.m497) → `objc_autoreleasePoolPop` →
`-[GSXCTestIssue dealloc]` (GSXCTestReporting.m77) → `object_dispose` in the
packaged Objective-C runtime. The nearest exported top-frame name was
`object_getPrototype_np`; no exact internal runtime source location is claimed.

This establishes slow bulk issue disposal during the per-test pool drain,
not a generic failed-run exit failure. Original/instrumented direct runners,
the installed command, shell launch and `make check` all exited normally for
one or1,000 issues (CI53162580893 and53163976303). Diagnostic markers completed
runner return, outer-pool release and the atexit callback in those cases.

Observed diagnostic timings (different hosted runners, not a controlled OS
benchmark):

| Issues, minimal bundle | Windows wall / process CPU | Linux wall / collected child CPU |
| --- | --- | --- |
| 1,000 | 0.083 / 0.109 s | 0.064 / 0.035 s |
| 10,000 | 1.428 / 1.422 s | 0.817 / 0.776 s |
| 50,000 | 42.061 / 41.875 s | 8.335 / 8.315 s |
| 250,000 | Exceeded90 s;89.56 s CPU at deadline | Exceeded90 s;89.98 s CPU at deadline |

The full250,000-issue bundle also exceeded90seconds on each platform. The
10k-to50k points show superlinear cost in the observed range; they do not prove
an asymptotic algorithm or isolate the OS from SDK/compiler/allocator effects.
Linux sibling-process GDB attachment was denied by ptrace policy, so its exact
stack is not claimed. Evidence: Windows53167271676, Linux53167271754.
This is not Windows-only; no relationship to proposal122 is established.

Keep this as its own v0.1.20 runner/runtime scalability item. The scoped test
containment is not a claim that bulk cleanup has been fixed; no runner or
runtime change is included.

## Separate ARC finally-rethrow crash

The first scoped fail-fast attempt recorded exactly one issue and freed its
buffers/restored the setting, then crashed before teardown on Linux.
CI53168363302's debugger trace shows `objc_exception_rethrow` from the ARC
wrapper's implicit `@finally` rethrow, followed by a corrupted thrown-class
pointer in the libobjc2 personality and a `class_getSuperclass` fault.

The test-local catch consumes only the exact already-recorded failure-stop
exception so the method can return normally; the failed result and ordinary
teardown remain required by CI. The runtime/tools-xctest cause is a separate
open v0.1.20 item. A standalone MRC/ARC throw/finally/rethrow illustration is
follow-up work, with no upstream send authorized.
