# v0.1.20 Windows test failure containment and cleanup follow-up

## Scoped containment

The high-cardinality tag-sort test sets `continueAfterFailure = NO` for its
own comparison helper and restores the prior setting in `@finally`. Its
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

Timing/CPU scaling at10,000 and50,000 issues, and Linux at250,000 issues, remain
under investigation on the throwaway branch. Keep this as its own v0.1.20
runner/runtime scalability item. The scoped test containment is not a claim
that bulk cleanup has been fixed; no runner or runtime change is included.
