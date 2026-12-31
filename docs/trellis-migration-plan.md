# Dashboard migration to shared Trellis features

Planning only, 2026-12-31. Inventory source: reviewed `feature/v0119` at
`7070c3b38f1b4c385736f7e19558ea8fd2e094e6`. No application code, dependency
pin, resources or release inputs change in this plan. The lead owns sequencing
and passes the general gaps below to gnustep-tools-lead / gnustep-cssbox.

## Baseline and availability

The current consumer is Performance Dashboard's welcome window:
`Dashboard/PDWelcomeWindowController.{h,m}` and
`Dashboard/Resources/WelcomeWindow.trellis`, linked by `Dashboard/GNUmakefile`.
Its process table and recent-entry buttons are still native views built by the
controller. The other Dashboard windows use programmatic AppKit.

`packaging/release-inputs.json` pins Trellis to
`f8834a27305721d3e8373b4d06242ee2c8c90122` (git describe:
`v0.9.0-6-gf8834a27`). Do not assume that today's shared capabilities are
available to this consumer. The latest tag returned by the read-only tag query
is [v0.14.4](https://github.com/danjboyd/gnustep-trellis/tree/v0.14.4), peeled
commit `67e2484764fb92cfcdec892ecd913b6f99a432d4`; its annotated tag object is
`1ec5f8f9f1dbd72a472f86ce2935efd7e3645046`. The release/latest endpoint returned
404, so this is a verified tag, not a claim about a GitHub Release.

PR states and commit ancestry were checked on 2026-12-31. In particular:

- State/binding PRs #5–14 are merged, but their merge commits are not ancestors
  of v0.14.4. They must not be silently treated as part of that tag.
- Animation #16–17 and #19–22, layout #25–29, interaction #32–40, drag/drop #47,
  controls #49–52, #54–60, conditional bindings #66, visibility/scroll #69,
  menu placement #71 and window height #73 remain open. #36 is a platform
  dependency, not a Dashboard feature. #40 is a preservation fix, not a reason
  to introduce hot reload.
- #18, #30, #48, #63–65, #67–68, #72 and #76–79 have merge commits in v0.14.4.
  #42–43 and #46 are merged outside that tag. A PR being open or having a
  synthetic `merge_commit_sha` is not proof it was merged. Conversely, absence
  of a merge commit from the tag does not exclude an independently backported
  change; verify the selected source and behavior before adoption.

Use the PR/commit register below and the guides
[#31](https://github.com/danjboyd/gnustep-trellis/pull/31),
[#41](https://github.com/danjboyd/gnustep-trellis/pull/41) and
[#60](https://github.com/danjboyd/gnustep-trellis/pull/60) as review inputs.
Those guides describe stacked work. A version number inside a guide is not
evidence that its stack was released. Select one reviewed dependency closure,
record exact source/pack/build identities and validate it before changing the
existing pin; never combine arbitrary PR heads in a consumer release.

## Feature inventory and intended boundary

The checks column names additional checks for that row; every proposed
replacement also requires the common gates in the next section. Existing
AppKit controls are fallbacks, not code to delete during this planning task.

| Local feature and source | Shared Trellis candidate / PR | Gap or application boundary | Checks before removal; fallback |
|---|---|---|---|
| Welcome mode/template/advanced-pane state, enabled buttons, summary and warnings — `PDWelcomeWindowController.m`, `PDWelcomeModel.m`, `WelcomeWindow.trellis` | State and class/enabled bindings #5, two-way values #7, custom properties #8, conditional/repeated views #10, coalescing #11, per-instance state #13–14, conditional yes/no expressions #66 | Migrate presentation synchronization after the dependency is reviewed. Target validation, process eligibility, recording options, history and argument parsing stay in the model/app. A view binding must not launch a recording or persist a half-edited value. | Launch/attach switching, disabled-template reason, invalid and partial numeric input, quoted arguments/environment, cancel/Return, per-window isolation. Keep current actions, `updateControls` and `setPane:visible:` until parity. |
| Welcome recent targets/traces — `populateRecentBox:entries:action:` and `PDWelcomeRecentButton` | Keyed `<each>` #10, list isolation #6/#9/#13, reorder work #43; tooltip #34 | The list is capped at three: use simple repetition, not virtualization. Preserve the original represented entry and stale-entry rejection; no new filesystem/history semantics in Trellis. | Reorder/remove entries while focused; duplicate display names with different paths; missing paths and whole-path tooltip. Keep native represented-entry buttons. |
| Welcome attach process table/filter and legacy attach dialog — `PDWelcomeWindowController.m`, `PDAttachPanel` in `PDRecordPanel.m` | Existing tagged `<table>` with columns, stable keys, sorting and selection; #5/#7/#11 for state; #34 for dynamic explanations | Table presentation can migrate. Process enumeration, PID identity/reuse protection, eligibility and permission checks remain app-owned. Use a stable process identity, not a row index or display name. | Process exits/refreshes, same-name processes, disabled selection reasons, selected PID preservation, keyboard/scroll behavior and long names. Keep native `NSTableView` plus provider. |
| Record/setup dialog and attach options — `PDRecordPanel.m`, `PDWelcomeArguments.m` | Shared form layout and controls; state #5–14, layout callbacks #26, container units #25; optional numeric `<stepper>` #49 | General form layout is shared. Recording templates, source paths, limits, duration/interval units and parsing remain PD behavior. A stepper cannot replace a field that must accept partial edits or sentinel zero until proven equivalent. | Default restoration, cancel with no side effect, invalid/incomplete text, units and limits, keyboard activation, narrow/tall dialog. Keep native panel and shared argument parser. |
| Main trace-window bar, target/process/run pickers, status labels and split panes — `PDTraceWindowController.m` (`buildWindow`, `layoutBar`, `resizeTargetPicker`, split delegate) | Box/grid/container queries already shared; #25/#26/#27, #69; optional tab-area APIs #18/#63–68 | Replace duplicated sizing and wrapping first; host the existing timeline/detail/inspector views. Tabs/docking are a possible later product decision, not a required substitute for split panes. Minimum pane sizes and recording lifetime remain app-owned. | Long target/run titles, simultaneous picker visibility, resize/scale, minimum sizes, divider persistence, close while loading/recording. Keep `NSSplitView` and current controller layout. |
| Continuous timeline canvas, ruler, range selection, pan/zoom, vertical track offset, follow-recording and hover readout — `PDTimelineView.{h,m}` | Existing custom-view hosting (`TRBoxView`/registered view factory, retained view); scroll #29/#69, gestures #58 and horizontal items #59 are adjacent capabilities | Keep trace-time coordinates, hit testing, scrollers, inspection-range semantics and drawing in PD. #59 virtualizes discrete items; it is not a continuous zoomable time axis. #34's per-element tooltip does not replace a time-dependent hover readout. Candidate G2 concerns only generic hosting/scroll interaction. | Same selected time range and track, wheel/Shift/modified-wheel, keyboard zoom/pan, first responder, following behavior, clipping and stable frame/render budget on large/live traces. Keep the complete `PDTimelineView` implementation. |
| CPU, hang, signpost, allocation, leak, I/O, zombie and thread-state track rendering — `PDTrackRenderer.m` | Theme tokens and generic host layout; #52 materials/gradients only if useful for surrounding chrome | Sampling/bucketing, trace interpretation, colors with semantic meaning, tooltips and drawing are app-specific. Do not move analysis/rendering into Trellis or turn each sample into a view. | Existing visual/data oracles, unknown/missing-data distinctions, theme contrast, resize/zoom and allocation/render-time baselines. Keep renderer/data-source boundary. |
| Call-tree outline and data-mining actions — `PDDetailController.m` (`setColumns`, `buildCallTree`, children/filter/sort/selection handlers) | Tree #37, sticky headers #38, context menu #33/#71, tooltip #34, state #5–14 | G1: #37 describes a one-column outline; PD needs hierarchical rows with aligned sortable metric columns, expansion and stable selection. Keep weighting, filtering, charge-to-caller, prune/focus and symbol navigation in PD. Do not flatten a tree to claim equivalence. | Lazy expansion, deep/wide trees, numeric sort/ties, stable focus/expanded keys through filters, source updates, context actions, copy/export consistency and large-trace memory. Keep `NSOutlineView` and app data source. |
| Flat detail tables, options bar and search — `PDDetailController.m` (`layoutBar`, `layoutSearch`, per-mode builders) | Tagged `<table>`/columns; container wrapping; bindings #5/#7/#11/#66, tooltips #34, menus #33 | Reuse generic table/form presentation. App-generated mode-specific metrics, sorting keys, available columns and thread/range options stay in PD. Preserve the current behavior when search becomes too narrow or hidden. | Switch all modes; numeric versus textual sort; selected row after refresh; search caret/text while resize changes wrapping; hidden controls leave no dead focus stop. Keep native table/outline and existing option actions. |
| Extended detail text and stack frames — `PDInspectorView.m` | Shared column/scroll/label layout and tagged multi-column `<table>`; tooltip #34, focus #35 | Keep symbolication, stack IDs, library/source columns, source-line preference and double-click navigation in PD. Use the native text view as a retained child where selection/copy semantics are required. | Select/copy long text, frame row order, asynchronous source-location refresh, no stale selection, source double-click and minimum width. Keep native `NSTextView` and frame table. |
| Allocation generations, growth/baseline comparison controls and metric table — `PDInvestigationWindowController.m` | Shared form and `<table>`; state #5–14, layout #25–27/#73, tooltip #34 | Candidate for layout/control migration after the welcome/form path. Generations, time parsing, baseline loaders, run identity and analysis remain in PD. No date picker is needed for trace-relative timestamps. | Long popup labels, baseline removed during load, empty/error results, narrow multi-column layouts, invalid time input, main-thread updates and close during work. Keep existing native controller. |
| Source window caption/actions/read-only source text — `PDSourceWindowController.m` | Shared layout/buttons, context menu #33/#71, focus #35, preservation #40; retained native text child | Source resolution/mappings, file access and editor launching remain PD. Trellis text display is not an assumed source-code editor. Preserve selection, scroll and initial first responder in the native text view. | Missing/relocated files, long paths and lines, selected source line, copy, external editor action, repeated source navigation and resize. Keep current `NSScrollView`/`NSTextView` and controller. |
| App menus and keyboard equivalents — `PDAppController.m`; validation in `PDTraceWindowController.m`; data-mining menu in `PDDetailController.m` | Button shortcuts #32; local context menus #33 and positioning #71 | These do not replace `NSApp` menus, responder-chain target resolution or per-document `validateMenuItem:`. Keep global File/Recording/View/Analysis/Windows menus native. G3 asks for agreement only where shared context menus need equivalent validation. | Multiple windows/first responders, editing versus shortcuts, disabled commands, Escape/Return and GNUstep's key-equivalent fallback. Keep native menus and shortcuts until exact parity; never register a second competing shortcut. |
| Static/dynamic help and canvas hover — native `setToolTip:` calls, `PDStatusField`, `PDTimelineView` hover drawing | Tooltip and bind-tooltip #34; tagged tab-tooltip lifetime fix #72 | Migrate ordinary element tooltips once the shared API is pinned. Keep position/time-dependent canvas descriptions in the app. Verify disabled-control help remains discoverable. | Full long strings, offscreen edges, row reuse, stale/disappearing targets and view teardown. Keep native tooltips / canvas readout. |
| Theme colors/fonts, standard controls and layout styling — `PDTheme.{h,m}`, custom drawing and welcome CSS | Existing theme tokens/role packs; role isolation #63, tab focus styling #68, font units #76; optional materials #52 and transforms #55 | Map chrome to shared semantic tokens. Keep trace-series hues, severity palettes and thread-state names in PD, with theme-aware contrast. No hard-coded theme override or custom substitute for a standard control. | Adwaita and Sombre, active/inactive selection, disabled/read-only contrast, scaling and font metrics, runtime theme refresh. Keep `PDTheme` as adapter for native/custom views. |
| Focus, field editing and state across visibility/layout changes — welcome fields, detail search, source text and all controllers | Existing managed key-view loop / retained custom views; #35 focus, #40 edit preservation, #69 visibility | G4 is a verification requirement: hiding/rebuilding must not overwrite partial text, cursor/selection or first responder. #40's repeated IDs inside retained views are relevant only if document replacement is introduced. PD currently builds Trellis with hot reload disabled; keep it so. | Tab/Shift-Tab, Return/Escape, caret/selection, two windows with identical outlet IDs, close during asynchronous work, owner/callback release. Keep native view instances and explicit first-responder handling. |
| Reorder, navigation, animations, images and specialized controls | Drag/drop #47; navigation #39; motion #16–22/#55–57; images #54; color/date/popover #49–51; horizontal items #59 | No current PD equivalent was found for remote async images, date/color picking, animated digits, swipe actions or navigation-stack replacement. Do not add features solely to consume the PRs. Future generic tab reordering could use shared tab-area APIs; trace ordering/recording actions stay app-specific. | If later proposed: owner review, reduced-motion behavior, event ownership, async cancellation and platform checks. Current windows, native controls and static presentation remain the fallback. |

## Common acceptance gates

These are required future checks, not results of this documentation task.

1. Record the approved Trellis source revision, PR dependency closure, matching
   CSSBox/theme inputs, ABI and build options. Check guides #31/#41/#60 for
   newly reserved element/property names and behavior changes. Keep
   `hot_reload=no`, source receipts and corresponding-source packaging gates.
   Current aarch64 block-capture and Windows exception-lifetime findings also
   remain dependency/lifecycle review inputs; a UI migration does not fix them.
2. Use hosted CI with its sanctioned SDK. For GNUstep GUI tests, use private
   Xvfb displays and inspect screenshots on **Adwaita and Sombre**. Cover normal
   and narrow layouts, long/localized text, small/large font metrics and scale
   factors 1 and 2; check fractional scaling where the backend supports it.
3. Verify accessible names/roles and label associations, selected/expanded and
   enabled states, reading order and keyboard-only operation. Inspect actual
   GNUstep behavior; PR #37's macOS accessibility notes are not GNUstep proof.
   Retain standard AppKit controls if a shared replacement loses accessibility.
4. Compare focus, caret/selection, Tab order, Return/Escape/default actions,
   disabled-command validation, scrolling/selection identity and editing state
   before/after resize, filtering, model updates and two-window use. Exercise
   plain typing versus button shortcuts, including the GNUstep key fallback
   described in #41; no accidental recording or destructive action is allowed.
5. Keep model/CLI result hashes and analysis tests unchanged. Measure large
   traces, large call trees and live refresh against the same current native
   baseline for open time, memory, allocations and interaction latency. No
   numerical improvement or regression budget is asserted by this plan.
6. Run the relevant unit/e2e checks and full suite, using exit status and final
   counts. Linux x86_64 is the packaged desktop gate; keep ARM CLI/agent checks
   green without claiming ARM desktop support. Check Windows MSYS2 compilation,
   linking, resources and interactions before enabling a migrated view there;
   otherwise retain its native path. Do not claim macOS/Windows GUI validation
   from Linux screenshots or from upstream PR authors' test reports.
7. Remove one local equivalent only after its shared version passes the row's
   checks and the common gates. Keep rollback to the existing native path and
   unchanged document/recording behavior. A pin, fallback removal or release is
   a separate reviewed implementation step.

## G1 sizing and current call-tree behavior

Source answers below are from reviewed PD commit `7070c3b38f1b4c385736f7e19558ea8fd2e094e6`.
They distinguish existing behavior from the desired shared outline contract.
The real-trace sizes below were measured by the data owner with `gstrace`
at that revision, then independently recounted from the supplied reports.
They are report-derived tree rows, not observed GUI-expanded or pixel-visible
rows, and are not inferred from event or stack counts.

### Real-trace sizing ledger

Count **non-root tree nodes** (the maximum rows if all are expanded), maximum
rows at one depth, maximum siblings under one parent, and maximum depth with
first-level displayed nodes at depth 1. Also record default expanded rows
separately from pixel-visible rows: viewport height, row height and scroll
position affect visibility. Include trace identity/hash, process/epoch, time
range, CPU versus allocation view, live/all allocations, options, filter,
mining settings, model/source revision and full versus truncated export.
Thread grouping, inversion, flattening and Top Functions change tree shape.

| Real input / view | Identity and scope | Non-root report nodes (all expanded) | Top level | Maximum siblings under a displayed parent | Widest level | Maximum depth |
|---|---|---:|---:|---:|---|---:|
| `big.gstrace` / allocations by bytes | Recorded 2026-12-25; 14.01 s; process 2621278; 981.83 MiB allocated. Event stream `events-2621278.bin`, SHA256 `06c8dd66b898667931e9408ff36add0c4b0a7cb43f435b745bff31445fac4180`. Allocation-only, no CPU samples. | 1,486 | 2 | 14 | 72 at depth 11 | 52 |
| Arlen load trace / CPU | Real Arlen server under load, run 1 of a five-run set of 32-second runs; process 3230157; 16.58 s sampled CPU in 3,824 samples. Event stream `events-3230157.bin`, SHA256 `afc64c994f64975679dd67227a9a9293377706ba7244b3d93d23cb15343f0114`. | 5,196 | 112 | 52 | 521 at depth 14 | 37 |

Both complete reports use `--thread all --depth 1000 --min-percent 0 --limit
1000000`, with `--weight bytes` for allocations. Default top-down options:
no inversion, no thread grouping, system libraries included, no recursion
flattening, no search or mining filters. Depth 1 is the first displayed level;
maximum siblings excludes the hidden root (hence the separate top-level
count). The two cases are sizing examples, not a global maximum or a hard
capacity limit. No separate laptop soak-database study was performed.

Source comparison confirms the CLI builds weighted stacks into
`GSPCallTree buildFromStacks:`; the Dashboard uses the same core for its CPU
and allocation trees. Default `framesFor:cache:` expands inline symbols unless
`GSPCallTreePhysicalFrames` is set. These reports include inline rows (326 in
bigtrace and 1,038 in the Arlen report). Their exact shape depends on the
available debug info/symbolication, process/range and options. This is useful
model sizing, **not an independently measured Dashboard row-count claim**.
Actual default expanded rows, viewport-visible rows and matching GUI/debug-info
configuration remain unmeasured.

The owner-supplied reports had source-path prefixes scrubbed without changing
rows/indentation. Hashes were verified before decompression and recount:

| Report | Raw producer report SHA256 (producer record) | Supplied scrubbed text SHA256 (verified here) |
|---|---|---|
| Bigtrace | `9f83cda6150de87b3248c6c2d9251277bd7f47b60672b78b6b50126a7a9fb77a` | `131ad125e48649a6f137059a8da6f5ae80d4d000dd090c91c0c318f32db9120f` |
| Arlen | `2867a43625da8787cbfdbad75189909a81267eaedcc029c4c62131c3df63a6a0` | `75cdf0035fdb884dddf524e2d3968d5b0357d1a1b0af2cd1b19227ebf9aa088b` |

The supplied counting script SHA256 is
`24d68c3605a6f6933b62107c1d6b0248ea448f366249617ff74e97da24ef4bc5`;
an independent traversal/count of the report indentation agreed with it on
all six shape metrics in each case. The collapsed-stack exports have smaller
reported trees (1,157 and 4,158 nodes): their frame-name/locator and inline
handling differs. Do not substitute them for these report-derived counts.

Likewise, `expandHeaviest`'s limit of 24 iterations is an initial expansion
policy, not a maximum model depth or a cap on user-expandable rows. The
128-frame recording limit is not a measured deepest real tree.

### Columns required by existing views

`PDDetailController` removes and recreates native columns in `setColumns:`,
with a 40-point minimum per column. The call tree has four columns: Symbol
Name, Weight/Bytes, Self Weight/Self Bytes and Library. The same four remain
for charge-to-caller, prune/focus and restore; data mining is not a separate
outline schema. GNUstep disclosure placement makes the symbol column first.

| View at this source revision | Number of columns |
|---|---:|
| Every hierarchical call tree (CPU, system, hangs, allocations, leaks, I/O) and its data-mining state | 4 |
| Flat Threads / Hangs | 5 / 6 |
| Flat signpost Summary / Intervals | 7 / 5 |
| Flat log Messages | 5 |
| Allocation Statistics / Allocations List | 6 / 6 |
| Leaks / unavailable-leak-scan message | 6 / 1 |
| Leak Checks | 6 |
| Files or Connections summaries / I/O Events | 8 / 6 |
| Zombies | 4 |
| Investigation: generation Categories / Stacks or Allocations | 4 / 3 |
| Investigation: Growth per Cycle / baseline Comparison | 4 / 5 |
| Inspector stack-frame table / welcome attach-process table | 3 / 3 |

Thus G1 needs the existing four-column hierarchy first. Eight is the
largest **flat** detail-table column count in this inventory; it is not a
measured count of call-tree columns or a proposed new hierarchy requirement.

### Selection: today versus the desired contract

| Operation | What PD does today (source-level finding, not a new GUI run) | Desired shared contract |
|---|---|---|
| Sort | Hierarchical header clicks return without sorting. Flat-table sorting reorders `_rows` and reloads; it has no explicit keyed selection restoration. | Sibling sort in a hierarchy, or flat-table sort, preserves the selected occurrence, focus and scroll anchor by stable key while it exists. |
| Filter/search | `searchChanged:` updates the filtered child arrays, reloads the outline and calls `expandHeaviest`. The model node objects remain, but PD does not explicitly save/reselect a key; native widget behavior is not a promised preservation rule. | Keep a still-present occurrence; define a predictable ancestor/empty-selection fallback if filtered out. Never select a different recursive occurrence merely because its symbol matches. |
| Refresh while recording / range or option change | Normal `reload` replaces `_tree`, rebuilds/filter/sorts, reloads, expands the heavy path and clears the inspector; no keyed selection or expansion restoration. Live trace changes can trigger detail reload every fourth 0.5-second tick. | Preserve selection/expansion/scroll through a model refresh when identity survives; cancel stale pending work when the owner closes. This improves the current app contract rather than documenting an existing guarantee. |
| Collapse a parent | Double-click delegates expand/collapse to `NSOutlineView`; no app-defined selected-descendant fallback. | Specify selected-hidden-descendant handling, preferably its nearest visible ancestor, with keyboard/accessibility focus consistent. Confirm with the shared-library owner. |
| Charge-to-caller / prune / focus / restore | `applyDataMining` sets tree rules, calls `rebuild`, applies the filter, reloads and expands the heavy path. Restore uses normal `reload`. No selection/expansion snapshot is restored. | Preserve an unchanged occurrence; for removed/reparented nodes define an explicit fallback. A new path is not automatically the same occurrence. |
| Source-location update | Special limited restoration: save `selected.symbol.key`, rebuild/reload/re-expand, then select the **first currently visible** row with that symbol key. No path, repeated-occurrence identity or previous expansion set is restored. | Stable occurrence identity, not just symbol identity, across a symbol/source metadata refresh. Retain the selected node's path and focused row if still present. |

A candidate occurrence key should include process epoch, tree mode/options,
optional thread identity and the ancestor symbol-key path (with repeated
frames distinguished by path position). A raw row index, object pointer,
display name or symbol key alone is insufficient. This is a design input for
the library/model adapter, not an API implemented in PD today.

### Ordering and child loading

`GSPCallTreeNode.children` sorts **each parent's siblings** by descending
`totalWeight`, then ascending `name`, and caches that sorted array. It does
not globally sort all nodes. Tree-column clicks are disabled in
`outlineView:didClickTableColumn:`. Flat detail rows instead use the selected
column's numeric/string sort key, with the allocation-statistics total row
pinned at the top. Top Functions creates a different, intentionally flattened
model; it is not global sorting of an otherwise hierarchical tree.

All tree nodes/child maps are built eagerly by `GSPCallTree buildFromStacks:`.
The native outline asks for children on demand, and the sorted child array is
created on first access, but neither is lazy loading of the tree's data.
Filtering also recursively walks the built tree. There is **no per-node
asynchronous loading, progress placeholder, retry or error state** today.
Whole-trace loading and symbolication are separate controller operations.

PD would benefit from virtualized row views now; optional lazy child-data
adapters could help future large traces, but they need a separate measured
model change. A generic loading/empty/error/retry contract, cancellation and
stable parent identity are sensible future Trellis requirements, not current
PD behaviors or a reason to delay the initial eager-data four-column tree.

## General gaps for shared-library triage

| ID | General requirement to agree with gnustep-cssbox | Evidence and proposed regression | PD fallback / next actor |
|---|---|---|---|
| G1 | A virtualized **multi-column hierarchical outline** with synchronized headers/metric columns, app sorting, stable expansion/selection keys and optional lazy children. | #37 supplies a one-column outline; the existing tagged table supplies multiple flat columns. A shared regression should combine hierarchy + columns, deep/lazy expansion, refresh/sort identity, keyboard and accessibility, without PD trace types. | Keep `NSOutlineView`. Lead routes requirement and asks whether an existing API/stack already satisfies it before any library change. |
| G2 | Verify native custom-view hosting composes with scroll/focus/gesture ownership and avoids feedback when scroll bindings change from code. | Existing native hosting is available; #29/#58/#69 extend interactions. This is **not** a request for a trace timeline in Trellis. Test a generic custom canvas alongside a bound scroll, nested native scroller and focused child; ensure each action arrives once and no unwanted viewport reset. | Keep timeline's direct event handling. Treat as compatibility validation first, not a confirmed missing API. |
| G3 | Context-menu item enablement and target validation as the active child/document changes; screen-edge placement and keyboard return. | Review #33/#71 against native menu semantics. A generic two-window, two-first-responder test should verify current target, enabled state, keyboard invocation and dismissal focus. Do not conflate context menus with the application menu bar. | Keep native menus/responder chain. Lead asks library owner whether current stack already covers this before proposing a gap. |
| G4 | Preserve native child editing/selection/scroll and accessible focus through visibility/layout or document replacement, including repeated child IDs in distinct retained views. | Managed key views/retained views already exist; #35/#40/#69 are relevant. Reuse generic editing/retained-view regression rather than embedding PD models. Check GNUstep and Windows separately. | Keep live native views and hot reload disabled. Owner confirms which released revision contains the required behavior. |

No additional current consumer name was found inside Dashboard: the consumer
is **Performance Dashboard (welcome window now; candidate main/detail,
record/attach, investigation, inspector and source-window shells)**. The lead
will relay these names and gaps. Changes to Trellis/CSSBox need agreement on
general behavior and a regression there; no such contribution is authorized
or produced by this planning document.

## Suggested sequence

1. Lead reviews G1–G4 and an exact dependency/release plan with the library
   owner. Keep current PD release work and the held display integration separate.
2. In an approved implementation, upgrade/qualify the shared input first, then
   migrate welcome presentation bindings and its small recent lists. Preserve
   the existing model and parser. This is the smallest already-shared surface.
3. Migrate record/attach forms and investigation/inspector/source **shells**
   incrementally, hosting existing native tables/text where necessary.
4. Replace repeated bar/search wrapping and flat tables after measurements;
   adopt a call-tree outline only after G1 is satisfied. Leave continuous trace
   rendering and the timeline/data-source API in PD throughout.
5. Revisit optional docking, motion and gestures only for an approved user
   benefit. No fallback is removed merely because a matching PR exists.

## PR/commit register

The register below is generated from read-only PR metadata plus ancestry
checks against the peeled v0.14.4 commit. `Outside tag` refers to that merge
commit, not a semantic assertion about cherry-picks. Open PR rows identify
the exact head recorded and its API base branch; stacked dependencies in the
PR body must also be honored. No upstream test result is counted as a PD run.

| PR / capability | State at check | Head recorded | Merge in v0.14.4? | API base branch |
|---|---|---|---|---|
| [#5](https://github.com/danjboyd/gnustep-trellis/pull/5) bind-class, bind-state and bind-enabled, with :state(name) | Merged | `412acf89e007c04374068d79e4a84f9ef72b9a7f` | Outside tag | `main` |
| [#6](https://github.com/danjboyd/gnustep-trellis/pull/6) A class set on one row of a list no longer reaches the others | Merged | `6e4df71fb6f0e9a8df84295b94f2e4675d26ad54` | Yes | `release/0.14` |
| [#7](https://github.com/danjboyd/gnustep-trellis/pull/7) bind-value=: two-way bindings for controls | Merged | `302c8e807128f69bc0356b7866ba4cfb2814cd90` | Outside tag | `main` |
| [#8](https://github.com/danjboyd/gnustep-trellis/pull/8) bind-var=: custom properties from the data context | Merged | `8afc97598abb2c418bba536bada4cde9f1203fdf` | Outside tag | `main` |
| [#9](https://github.com/danjboyd/gnustep-trellis/pull/9) Rows out of sight take a class set around their list | Merged | `84251e76d84ba865c21b47ed6a6ac566caca0d70` | Yes | `release/0.14` |
| [#10](https://github.com/danjboyd/gnustep-trellis/pull/10) <if>, <else> and <each>: views that come and go with the data | Merged | `44c9b85a2636550cdbab7c5b116dadaac7c98e03` | Outside tag | `main` |
| [#11](https://github.com/danjboyd/gnustep-trellis/pull/11) Bindings' changes are taken up once per turn, and first values at load | Merged | `f15b70f4c9625c306771c7a04b2beb485f7b453c` | Outside tag | `main` |
| [#12](https://github.com/danjboyd/gnustep-trellis/pull/12) A box finds a subview's node without going through all of them | Merged | `4bec93a90acd554152b89a69a96f29e8f1ce581d` | Yes | `release/0.14` |
| [#13](https://github.com/danjboyd/gnustep-trellis/pull/13) A component in a row keeps its own bindings' values | Merged | `e7343fadf701429e538b25db880a6f3baad49fab` | Yes | `release/0.14` |
| [#14](https://github.com/danjboyd/gnustep-trellis/pull/14) <state>: values each use of a component has of its own | Merged | `990574750fd8f968a86467a84ee7883e8b697220` | Outside tag | `main` |
| [#16](https://github.com/danjboyd/gnustep-trellis/pull/16) CSS transition: from one style to the next over time | Open | `7abead173819e6241058add3040d98d9d7b8d145` | Unmerged | `main` |
| [#17](https://github.com/danjboyd/gnustep-trellis/pull/17) @starting-style: where a view that comes starts its transition | Open | `b01a76395265e61cb24b381c2c167ddea7f9b71b` | Unmerged | `main` |
| [#18](https://github.com/danjboyd/gnustep-trellis/pull/18) Tab areas: the middle of a group takes a tab, as its strip does | Merged | `bc956d405cfc082f1bfdcf5accb2b7b32f4638fb` | Yes | `pr/tab-area` |
| [#19](https://github.com/danjboyd/gnustep-trellis/pull/19) @keyframes and animation: colours, opacity and radii over time | Open | `36cd19235f5265b8baeda5abab716aec3300fd6c` | Unmerged | `main` |
| [#20](https://github.com/danjboyd/gnustep-trellis/pull/20) animate:changes:completion: one change, animated from code | Open | `39d97cf1754886efe6bb5baa0b8917f6664b7944` | Unmerged | `main` |
| [#21](https://github.com/danjboyd/gnustep-trellis/pull/21) view-transition-name: views that come, leave and grow into others | Open | `163e396476e1cbaba02411a442e2de60dcb77665` | Unmerged | `main` |
| [#22](https://github.com/danjboyd/gnustep-trellis/pull/22) Motion tokens: --tr-motion, -fast, -slow and -curve | Open | `933169150d4c7e0022347921268e09c248339804` | Unmerged | `main` |
| [#25](https://github.com/danjboyd/gnustep-trellis/pull/25) Container query units: cqw, cqh, cqi, cqb, cqmin, cqmax | Open | `8be1dfcff31dc2a0c1c718ed25ee0893c1c8a293` | Unmerged | `main` |
| [#26](https://github.com/danjboyd/gnustep-trellis/pull/26) layout-action=: the owner hears when a layout changes an element's frame | Open | `7943749683a18da3410b8d742f60ab5e9d9b2a62` | Unmerged | `main` |
| [#27](https://github.com/danjboyd/gnustep-trellis/pull/27) subgrid: a grid's child grid shares its tracks | Open | `49f962e820d77f1ad3f4717a62a1757a9a14b748` | Unmerged | `main` |
| [#28](https://github.com/danjboyd/gnustep-trellis/pull/28) Anchor positioning: an element placed by another one | Open | `f21d58f6af78ef002207ca5f0d3a8644048b2ff4` | Unmerged | `main` |
| [#29](https://github.com/danjboyd/gnustep-trellis/pull/29) scroll-action=, and where a scroll is | Open | `b6f0094c7a68b0e3ff243f2c1bd0e3d52e6d6fa9` | Unmerged | `main` |
| [#30](https://github.com/danjboyd/gnustep-trellis/pull/30) Windows: no build warnings, and trellis-gui-bench links | Merged | `00ba482a01ebe1dd1b260ee7773089d216a57689` | Yes | `release/0.14` |
| [#31](https://github.com/danjboyd/gnustep-trellis/pull/31) docs: from SwiftUI to Trellis, and the gaps | Open | `748ad1e82d41133a797629791d90c54d58d89596` | Unmerged | `main` |
| [#32](https://github.com/danjboyd/gnustep-trellis/pull/32) key= on a button: keyboard shortcuts (0.18) | Open | `8a3eddf1a3cc785d9a74393fdff03f44f50ef5be` | Unmerged | `main` |
| [#33](https://github.com/danjboyd/gnustep-trellis/pull/33) Context menus: <menu> and menu= (0.18) | Open | `c175559a7627aaba3479795bc3a9925f3cfe9c9f` | Unmerged | `main` |
| [#34](https://github.com/danjboyd/gnustep-trellis/pull/34) tooltip= and bind-tooltip= on any element (0.18) | Open | `a916f852542b71a1fcc8e35f63497a7933963913` | Unmerged | `main` |
| [#35](https://github.com/danjboyd/gnustep-trellis/pull/35) :focus, :focus-within and bind-focus= (0.18) | Open | `4db83e26113592048956689607a3fc169643ef9a` | Unmerged | `main` |
| [#36](https://github.com/danjboyd/gnustep-trellis/pull/36) macOS: build every source, and test what 0.18 does there | Open | `dc521b9e1461542ac85633e87c742d71285c9499` | Unmerged | `main` |
| [#37](https://github.com/danjboyd/gnustep-trellis/pull/37) <outline>: a tree with rows that open and close | Open | `170b85eeb645b9eb0d3305215265c89a6cf8a342` | Unmerged | `main` |
| [#38](https://github.com/danjboyd/gnustep-trellis/pull/38) position: sticky: section headers that stay, in <virtual> and <outline> | Open | `0350e3490ee8458851336511eda9c28f60f27506` | Unmerged | `main` |
| [#39](https://github.com/danjboyd/gnustep-trellis/pull/39) <nav-stack>: pages that slide over one another, from the model's path | Open | `46cdc9db73896d92d188f70a79315465e9974ac7` | Unmerged | `main` |
| [#40](https://github.com/danjboyd/gnustep-trellis/pull/40) Swap in place: a kept view keeps its own texts, cursor and keyboard, whatever ids are in it | Open | `ce3411f8caeb622afa05f1c468e2d9dd405befb3` | Unmerged | `main` |
| [#41](https://github.com/danjboyd/gnustep-trellis/pull/41) docs/upgrading.md: from 0.14 to 0.19 | Open | `567f3ca0e3f4ee621b3e8855359158a8f3db0d41` | Unmerged | `main` |
| [#42](https://github.com/danjboyd/gnustep-trellis/pull/42) A document loaded twice: each load has its own bound classes and values | Merged | `3c02890b95dd4b0b5f081e628cce9c23b43f9c12` | Outside tag | `main` |
| [#43](https://github.com/danjboyd/gnustep-trellis/pull/43) <each>: a new order takes time by the number of items, not its square | Merged | `53ee15cbbf457cc7fc6f0a5861c545edb439c0bc` | Outside tag | `main` |
| [#46](https://github.com/danjboyd/gnustep-trellis/pull/46) Restyling reaches pop-overs, dialogs, header items and hidden panes | Merged | `eb080b1609b724d69c424539a6fcdb16eb9d9d30` | Outside tag | `main` |
| [#47](https://github.com/danjboyd/gnustep-trellis/pull/47) Drag and drop: drag-action=, draggable=, drop-action= and reorder-action= | Open | `6da70ff72141d33209724a59c9dfca27cf5f0142` | Unmerged | `main` |
| [#48](https://github.com/danjboyd/gnustep-trellis/pull/48) A popup's title that fits is no longer cut under a theme with a wide arrow | Merged | `b91abe91753d437457c95579ef2c1a286c1b2fa3` | Yes | `release/0.14` |
| [#49](https://github.com/danjboyd/gnustep-trellis/pull/49) <stepper> and <color-well>, with bind-value= | Open | `219e705e5696270e29a94356901801d91e7881b6` | Unmerged | `main` |
| [#50](https://github.com/danjboyd/gnustep-trellis/pull/50) <date-picker>: NSDatePicker on macOS, Trellis's own on GNUstep | Open | `7d713a4118b1b16a05cbf9d3b343cd0606871479` | Unmerged | `main` |
| [#51](https://github.com/danjboyd/gnustep-trellis/pull/51) <popover keyboard="yes">: a pop-over with controls takes the keyboard and gives it back | Open | `77447bf95af021d709d1e6fe10c6b70cb578d1f0` | Unmerged | `main` |
| [#52](https://github.com/danjboyd/gnustep-trellis/pull/52) background: linear-gradient() and -tr-material() | Open | `62ec10b9a930a8883df62cbac6cdcede05d6f7d1` | Unmerged | `main` |
| [#53](https://github.com/danjboyd/gnustep-trellis/pull/53) speed-ids: compare a miss with a walk for the same id, by medians | Merged | `44d84ab2cc5d784fc88ff565c279a2d473776c38` | Outside tag | `main` |
| [#54](https://github.com/danjboyd/gnustep-trellis/pull/54) <image src="https://..."> and bind-src=: fetched and decoded off the main thread | Open | `6adaf1b5044197d4499249831cb6b3694da92077` | Unmerged | `main` |
| [#55](https://github.com/danjboyd/gnustep-trellis/pull/55) transform: scale() and rotate(), painted only | Open | `943e3d1185caa805c255f5444d4c2e19042fc247` | Unmerged | `main` |
| [#56](https://github.com/danjboyd/gnustep-trellis/pull/56) -tr-spring: a damped spring as a curve | Open | `0182f19c594f5b9439cd4f2ae0842794dee6ae90` | Unmerged | `main` |
| [#57](https://github.com/danjboyd/gnustep-trellis/pull/57) -tr-content-transition: numeric: digits that change roll | Open | `2d9c79e16309ac1506e3774795c7c2cd9b23a350` | Unmerged | `main` |
| [#58](https://github.com/danjboyd/gnustep-trellis/pull/58) action= on any element, long presses and swipe actions | Open | `ff0999c8af4a6326280b8a2442ddaccdd5da589a` | Unmerged | `main` |
| [#59](https://github.com/danjboyd/gnustep-trellis/pull/59) <virtual axis="horizontal">: a long list that runs from left to right | Open | `3b68e73a0e781131e245eeb2985a8b31090e5159` | Unmerged | `main` |
| [#60](https://github.com/danjboyd/gnustep-trellis/pull/60) docs: moving to 0.20 and 0.21, and three limits in api.md | Open | `1c8f8a5fc7c5babc9461da4704f81d2113d831de` | Unmerged | `main` |
| [#61](https://github.com/danjboyd/gnustep-trellis/pull/61) A header's toolbar comes and goes at once where libs-gui animates it | Merged | `d90780b60c5ae98309451bed976cb6f262b761a6` | Yes | `release/0.14` |
| [#62](https://github.com/danjboyd/gnustep-trellis/pull/62) scripts/build-old-stack.sh, and header-toolbar-overflow at a scale factor | Merged | `99572769e1d7b773f059cabb43969d842b85e644` | Yes | `release/0.14` |
| [#63](https://github.com/danjboyd/gnustep-trellis/pull/63) A role's props change its own parts, not a view the app added | Merged | `67818b784a18a32915f026e9b55be44e40d8fee0` | Yes | `release/0.14` |
| [#64](https://github.com/danjboyd/gnustep-trellis/pull/64) TRTabArea: the drop mark for a group's only tab is exactly where it lands | Merged | `443c1ca0180f67186d2ad5dc82298d62b8dcf5e5` | Yes | `release/0.14` |
| [#65](https://github.com/danjboyd/gnustep-trellis/pull/65) TRTabArea: the drop mark stays above what draws during the drag | Merged | `3e4e800323a70e65fe2abd65835a9b854d93e23f` | Yes | `release/0.14` |
| [#66](https://github.com/danjboyd/gnustep-trellis/pull/66) Conditions in the yes/no bindings | Open | `69d629d0a5cd654b01dedf6c844a35ff0520c881` | Unmerged | `stack/0.21-rel2` |
| [#67](https://github.com/danjboyd/gnustep-trellis/pull/67) TRTabAreaDelegate -tabArea:layoutForDrop:: the app's say on a drop's layout | Merged | `4fef4f33e1a18f3e3709583927a561878f5e703f` | Yes | `release/0.14` |
| [#68](https://github.com/danjboyd/gnustep-trellis/pull/68) TRTabArea: a line round the group in use, and -tabArea:didFocusGroup: | Merged | `3da3c61672b598fc24c001966c67bf0b32fd92d7` | Yes | `release/0.14` |
| [#69](https://github.com/danjboyd/gnustep-trellis/pull/69) visible-action= and bind-scroll= | Open | `7999b0d2bc6bda2bca266934a8320c4c77b0071a` | Unmerged | `features/binding-conditions` |
| [#71](https://github.com/danjboyd/gnustep-trellis/pull/71) Menus opened from code: under a view or at a point, whole on the screen | Open | `1f3c19fe9d05ea5f299988c51dad70f562be2f2c` | Unmerged | `features/visible-action` |
| [#72](https://github.com/danjboyd/gnustep-trellis/pull/72) TRTabView: a tooltip's tracking rect outlives the event that brings the pointer in | Merged | `cd1b5f9648ef0fa254e0d563cbd0c42795dcdfa1` | Yes | `release/0.14` |
| [#73](https://github.com/danjboyd/gnustep-trellis/pull/73) size-window="height": a window as tall as its content | Open | `406f41eba77be3ca236503c354d70a29dfb3886b` | Unmerged | `features/open-menu` |
| [#76](https://github.com/danjboyd/gnustep-trellis/pull/76) font-size in %, em and rem on text is relative, not points | Merged | `8175470aba91478256eee824732be7179213b8ba` | Yes | `release/0.14` |
| [#77](https://github.com/danjboyd/gnustep-trellis/pull/77) A label with an indented list no longer loses its last line | Merged | `f90954f1f5bed7de17a90973b241f5dbfc01afbe` | Yes | `release/0.14` |
| [#78](https://github.com/danjboyd/gnustep-trellis/pull/78) A hiding scroll bar no longer adds 40% to a resize step | Merged | `5a49efdb425f94adc401c867d8178b11dd955972` | Yes | `release/0.14` |
| [#79](https://github.com/danjboyd/gnustep-trellis/pull/79) Looking up a link in a label no longer leaks 10 KB | Merged | `e5573a053e1a90feaaa833dda8871588cd82a687` | Yes | `release/0.14` |
| [#81](https://github.com/danjboyd/gnustep-trellis/pull/81) reveal="yes": a button that shows what is typed in a password field | Open | `daaac9173bc6b751f6c3db67b63870e7af0870ec` | Unmerged | `stack/0.21-rel2` |

Stack verification: recorded head ancestry confirms these consecutive pairs: #16 → #17, #17 → #19, #19 → #20, #20 → #21, #21 → #22, #22 → #25, #25 → #26, #26 → #27, #27 → #28, #28 → #29, #29 → #31, #32 → #33, #33 → #34, #35 → #36, #36 → #37, #37 → #38, #38 → #39, #39 → #41, #47 → #49, #51 → #52, #52 → #54, #55 → #56, #56 → #57, #57 → #58, #58 → #59, #59 → #60. Other adjacency in the numbered list was not assumed to be ancestry; PR bodies and a reviewed integration commit remain the dependency authority.

Planning verification: source inventory at the exact PD base; live PR/tag queries; peeled-tag and merge ancestry checks; tagged API and the three guide snapshots inspected. No GUI, build, performance or migration tests ran for this document, and no dependency or fallback was changed.
