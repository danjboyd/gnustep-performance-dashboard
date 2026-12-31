# aarch64 block capture retention with libobjc2 v2.3

**Internal known-issue record — no new upstream issue or comment is planned.**
The observations below were reproduced with v2.3 and were **not reproduced on
master `82affec66250e86bb204b41e1bf9a6a6aecbf022`**. Existing upstream
[#397](https://github.com/gnustep/libobjc2/issues/397) is closed, and related
[#425](https://github.com/gnustep/libobjc2/pull/425) was merged. This record does
not identify a responsible component, suggest a runtime fix or establish
that every block use is affected.

Investigated, reproduced and written up with AI assistance (OpenAI Codex).
No human verification or sign-off is claimed by that disclosure.

## Fresh source measurements

[CI run 53004532199](https://github.com/danjboyd/gnustep-performance-dashboard/actions/runs/53004532199)
built each runtime from source in its own temporary prefix. It did not replace
the cached SDK or change an AppImage. The probe linked only libobjc and the
same checkout's `Test/Test.h` / non-ARC `Test/Test.m` root support: **no
Foundation or Performance Dashboard library**. Loaded-symbol paths were
checked against the selected prefix, and binary hashes/build IDs were saved.

| Source | Exact tested commit |
|---|---|
| v2.3 | `e877e782fb965c4e870d2ecf6aff58dddc6290ae` |
| Master snapshot | `82affec66250e86bb204b41e1bf9a6a6aecbf022` |

The illustration counts deallocation of an object captured by a block accepted
by a method which calls it synchronously. All callbacks ran once. The methods
use an explicit balanced `_Block_copy` / `_Block_release`, an unannotated
parameter with no copy in the method body, or a synchronous `noescape`
parameter. There is no exception in these cases.

| Variant | aarch64 v2.3: deallocated | aarch64 master: deallocated | x86-64 v2.3 / master |
|---|---:|---:|---:|
| Explicit copy/release, after pools | 0 | 1 | 1 / 1 |
| Escaping parameter, no body copy, after pools | 0 | 1 | 1 / 1 |
| Noescape parameter, after pools | 1 | 1 | 1 / 1 |
| Explicit copy/release, after caller frame and pool | 0 | 1 | 1 / 1 |
| Escaping parameter, after caller frame and pool | 0 | 1 | 1 / 1 |
| Noescape parameter, after caller frame and pool | 1 | 1 | 1 / 1 |

The last three cases return from a **noinline literal-creating function** and
drain its caller's pool before observing the counter. Thus an active caller
frame or the two earlier pool boundaries does not explain the measured
v2.3 aarch64 retention. A count of zero is not an immortal-lifetime claim.
Both runs reported valid invocation/noescape controls.

Both architectures used Ubuntu Clang 18.1.3 (1ubuntu1), `-O2`, and the
`gnustep-2.2` ABI. `objc_getClass`, `_Block_copy` and `_Block_release` resolved to
that runtime's `libobjc.so.4.6`. The SONAME is not the libobjc2 release number.
Exact compiler output, link dependencies and provider identities are in the
review evidence. These CI binaries are not AppImage SDK artifacts.

The earlier independent Foundation-only probe gave the same architecture
comparison, including weak-observer results after caller-frame exit:
[52999540982](https://github.com/danjboyd/gnustep-performance-dashboard/actions/runs/52999540982)
and [53000243618](https://github.com/danjboyd/gnustep-performance-dashboard/actions/runs/53000243618).
That used the cached v2.3 CI recipe with Foundation `base-1_32_0`; it is not
being substituted for the fresh source measurements above.

## Effect on Performance Dashboard

The real GSPCallTree formatter path retained its captured test object on
native aarch64 with the v2.3 toolchain after normal return and after a throw.
The normal/throw tests and both direct/harness pool controls are separate.
The same tests passed on x86-64. The accepted PD change
`b6e93489a4af1b8cbd718dc6ab4d52a691ce1dd4` makes only the truly
synchronous formatter/render parameters `noescape`; it avoids the captured-
object retention observed on aarch64 when the formatter block was copied.
It leaves the rendered text unchanged. ARM validation:
[52992722886](https://github.com/danjboyd/gnustep-performance-dashboard/actions/runs/52992722886)
(221 checks passed) and the unchanged four-case pool controls in
[52998189906](https://github.com/danjboyd/gnustep-performance-dashboard/actions/runs/52998189906)
(220 checks passed). These are not full cross-platform post-change CI claims:
the old-base x86 jobs stopped at an unrelated packager guard.

Actual stored callbacks were tested separately in
[53001329193](https://github.com/danjboyd/gnustep-performance-dashboard/actions/runs/53001329193),
source `adfeaa3f2595d9728046eccc4cff3b2f7ecce617`, on private Xvfb displays with
Adwaita and Sombre. Every callback ran once and its capture was live while
stored. Observation followed a noinline fixture return and caller-pool drain.
Both themes agreed:

| Real callback | Confirmed owner release boundary | aarch64 capture | x86-64 capture |
|---|---|---|---|
| Trace-load completion | completed; stored completion slot nil | deallocated 0, weak live | deallocated 1, weak nil |
| Baseline loader | public replacement; stored loader slot nil | deallocated 0, weak live | deallocated 1, weak nil |
| History file-existence callback | history object itself weak nil | deallocated 0, weak live | deallocated 1, weak nil |

These callbacks really escape and remain declared escaping. The audit changes
no production callback code and does not apply a false `noescape` workaround.
The table does not claim the two window controllers themselves deallocated;
their callback slots were confirmed nil. The history owner was independently
observed gone.

The selected SDK will need a compatible runtime update for aarch64 packaging;
that is owner-planned work for v0.1.21+. This investigation changes no SDK pin,
release, tag or feed.

## Available release and regression check

The public releases/tags API on 2026-12-31 listed eight releases/tags; the latest
was [v2.3](https://github.com/gnustep/libobjc2/releases/tag/v2.3), published
2025-09-16. No later published tag containing the observed non-retaining
behavior was found. Master above is a measured passing snapshot, **not a
claim of the earliest passing commit**.

The additional source comparison in
[53006202300](https://github.com/danjboyd/gnustep-performance-dashboard/actions/runs/53006202300)
verified an adjacent boundary, with both the runtime-only counter probe and
original Foundation probe resolving the same selected runtime providers:

| Tested revision | aarch64 strict release gate | x86-64 strict release gate |
|---|---|---|
| Parent `aca3916553665f01550832d02462bcf137c94c39` | fails: four escaping-form captures not deallocated | passes |
| `fd475057c191ab64586679ffe5e46636776aecbe` | passes all six cases | passes |

Both programs executed with valid controls. This is a verified parent/child
passing boundary, not a whole-history bisection or a proposed explanation of
the implementation. The measured master snapshot also passes both programs.

`work/pinned-block-capture-check` provides a lean standalone CI gate which
compiles against the SDK selected by the job's GNUstep environment. It requires
all six capture cases to deallocate once and rejects missing/duplicate cases.
It does not rebuild upstream runtimes or link PD. The gate at
`4b009798f083b3814a77910dc41af082f539e93e` ran in
[53006376736](https://github.com/danjboyd/gnustep-performance-dashboard/actions/runs/53006376736):
the selected aarch64 v2.3 SDK fails the strict gate, and the selected x86 SDK
passes it. The same oracle accepts the fresh passing runtime outputs.
The current aarch64 v2.3 pin is expected to fail this gate; the gate is intended to accompany the runtime
update rather than hide the failure. The research comparison separately
records strict gate results on isolated tested runtimes.

## GCC, policy and prior reports

GCC 13.3.0 rejects `-fblocks` and `-fobjc-arc`. The exact repository
`Tests/Scripts/gcc-syntax-check.sh --files` command ran against each runtime-only
illustration and exited **1**. Its canary rejected the planted literal/block;
the illustration produced unsupported block/ARC diagnostics. The initial measured version also produced a C99 loop-declaration diagnostic
under that command's flags. The later adjacent-comparison illustration moved
that declaration and still received exit 1 for its block/ARC constructs.
Both raw checker outputs are retained. No GCC-clean reproducer, GCC lifetime run
or upstream-ready illustration is claimed.

Live searches covered open and closed issues and PRs on 2026-12-31:
`repo:gnustep/libobjc2 block` (94 complete matches), `aarch64` (38), and
`is:pr block` (47). The release/master comparison returned 71 commits. Relevant
existing items are [#397](https://github.com/gnustep/libobjc2/issues/397), related
merged [#425](https://github.com/gnustep/libobjc2/pull/425) at
`fd475057c191ab64586679ffe5e46636776aecbe`, and closed **unmerged**
[#427](https://github.com/gnustep/libobjc2/pull/427).
[#431](https://github.com/gnustep/libobjc2/issues/431) is an open pool-optimization
discussion; it is not assumed to explain these measurements.

The tested master tree had no standalone CONTRIBUTING, CODE_OF_CONDUCT, CLA
or issue-template file; README describes the MIT license. The applicable
[GNUstep AI policy](https://github.com/gnustep/apps-gorm/blob/master/POLICY_AI.md)
(blob `99564c1f2631992f3eef00d02bc7c2472bbf0708`) and our
[upstream review policy](../upstream-policy.md) were read. No upstream proposal,
issue, comment, patch or maintainer contact was made. The lead explicitly
closed the upstream-send path because the behavior was not reproduced on the
tested master. Illustrative code and binaries remain local review/CI evidence.
