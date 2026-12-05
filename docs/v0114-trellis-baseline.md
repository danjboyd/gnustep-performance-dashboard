# Trellis baseline under v0.1.12 (gnustep-cssbox)

Date: 2026-12-04. Measured by the gnustep-cssbox agent with the published
v0.1.12 AppImage; written up here for v0.1.14 planning. It is the first time
`gstrace report top --within` on a bench set found and fixed a real
regression in another project.

## Setup

- Recorder: `PerformanceDashboard-0.1.12-x86_64.AppImage` (sha256
  `00ccdb16…e0a9`, equal to `SHA256SUMS`), using its extracted
  `usr/runtime/bin/gstrace` (0.1.12).
- Target: `trellis-gui-bench` (default cards, list and burst scenes) from
  gnustep-trellis `draft/0.13-integration` at 3841947, compared with
  v0.12.1 (a4acb78). `TRELLIS_SIGNPOSTS=1`.
- Host: headless Xvfb on Debian 13 x86_64 (gnustep-base 1.31, gui 0.32). Each
  build ran through a wrapper that started it with its own `LD_LIBRARY_PATH`
  plus a directory that held only `libgsperf`.

The commands, run inside Trellis's `scripts/run-headless.sh`:

```sh
gstrace bench --pairs 5 --order abba --kind signposts --env TRELLIS_SIGNPOSTS=1 \
  --output null -- run-integ.sh --vs run-integ.sh
gstrace bench --pairs 5 --order abba --kind signposts --env TRELLIS_SIGNPOSTS=1 \
  --output ab -- run-v0121.sh --vs run-integ.sh
gstrace record --repeat 5 --env TRELLIS_SIGNPOSTS=1 --output set1.gstrace --launch run-integ.sh
gstrace record --repeat 5 --env TRELLIS_SIGNPOSTS=1 --output set2.gstrace --launch run-integ.sh
gstrace diff set1.gstrace set2.gstrace --kind signposts
gstrace diff set1.gstrace set2.gstrace
gstrace info set1.gstrace
```

## Null control

`bench` of 3841947 against itself (5 abba pairs, signposts): all five
intervals within ±1.0%, noise at most 1.3, exit 0.

| Interval | Change |
|---|---|
| Apply | −1.0% |
| Engine | −0.5% |
| Layout | +0.1% (2.93 ms ± 285 µs) |
| Draw | +1.0% |
| VirtualUpdate | 0.0% |

## v0.12.1 against 0.13: same workload

The first A/B ran each side's own `trellis-gui-bench`. The 0.13 bench had
gained burst scenes, so that comparison measured two different workloads and
is not used here. The result below runs v0.12.1's bench binary against both
libraries (`gstrace bench`, 5 abba pairs):

- Only **Draw** was really slower: **+8.6% (noise 2.5)**. Layout, Apply and
  Engine were within noise.
- `gstrace report top --within Draw` across the 5 runs found the cause:
  `-[TRStyle otherDeclarations]` copied a dictionary on every call (12 → 67
  ms), plus an ordering change in the child-shadow pass.
- Trellis 3ae5354 fixed it. After the fix, Draw is **20% faster** than
  v0.12.1 (noise 3.3), and the other intervals are level.

**Method:** when the bench program itself changed between two builds,
compare them with one bench binary; `bench --vs` measures the libraries only
if the driver is held constant.

## Two run sets, back to back

`record --repeat 5`, twice, then `diff` and `info`.

- `diff --kind signposts`: no row above noise 1.0 (Layout +4.3% at noise 1.0,
  Apply +8.0% at noise 0.4); exit 0.
- `info`: 5 of 5 runs usable plus 1 warm-up; 2.21–2.36 s each.
- The default CPU `diff` of the same two sets also exits 0 overall (total
  +2.4%, noise 0.5), but single rows reach noise 5–8 between two identical
  sets:

| Row | Change | Noise |
|---|---|---|
| `~__default_morecore+0x28f0` | −100% | 8.0 |
| `-[GSGState DPSrectclip::::]` | new | 7.0 |
| `RefCount::increment() [inline]` | −50% | 5.3 |
| `asWeakRef [inline]` | +1000% | 3.3 |

## Findings

1. **Per-row CPU noise on small rows.** When a row's MAD is 0, its noise
   floor is one 1 ms sample quantum, so a row of 4–8 samples reads as noise
   4–8 from sampling luck alone.
2. **Locator rows split one function.** Stripped libc symbols turn one
   function into several rows (`~__default_morecore+0x13b0`, `+0x28f0`,
   `+0x6b0`; `~__libc_malloc+0x310`) that `diff` compares separately.
3. **Bimodal or wide bench metrics; don't gate on these.** Over 24 runs:
   `burst.frame.last_shown_ms` 2.3 / 9.2 / 47.3 ms (min / median / max);
   `burst.frame.busy_ms` 33 / 47 / 74; `burst.frame.worst_tick_ms` in two
   clusters, 0.51 and about 1.0; `burst.turn.input_wait_max_ms` up to 9.6
   against a median of 2.1; `cards.resize_worst_ms` 8.3–16.0.
   `cards.text_draws` was stable (3 every run). The signpost intervals are
   the stable gate.
4. **Pre-check and symbolication were clean.** Inline names resolve
   (`TRLayoutFlex [inline]` in `libTrellisEngine`), with no line-0 or
   attribution problems. One usage trap: the AppImage's `usr/runtime/lib`
   carries its own GNUstep libraries, and putting it on the target's
   `LD_LIBRARY_PATH` (to reach `libgsperf` for signposts) broke the target's
   backend load ("Unable to find backend back").

## For v0.1.14 (not implemented)

- **A count-aware noise floor** for small CPU rows in `diff`: about √n
  samples instead of one quantum, so rows of a few samples stop being
  flagged by sampling luck (finding 1).
- **Fold `~sym+0xoff` locator rows** to `~sym` (or to the module) in diffs
  (finding 2). On Debian 13's libc, v0.1.13's packaged symbol table already
  names most of these frames.
- **A `libgsperf`-only directory** in the AppImage, or a `gstrace env`
  helper that prints the one path to add, plus a note in
  [profiling.md](profiling.md) (finding 4).
