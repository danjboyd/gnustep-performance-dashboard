# Performance Dashboard design

Performance Dashboard helps GNUstep developers find and fix real time, memory
and responsiveness problems in their applications. A recording must explain
what was observed, what it cost to collect, and what remains unknown. The app
and `gstrace` offer two ways to inspect the same evidence.

This page sets the design boundaries for contributions. See
[architecture](architecture.md) for implementation details,
[trace format](trace-format.md) for the recording contract and
[profiling](profiling.md) for usage and limitations. The component owner is
`performancedashboard-lead`; discuss changes to these boundaries with the owner
before implementation.

## Keep collection small and independent

- The Linux recording agent is plain C and depends only on libc. Never link
  GNUstep, libobjc or a C++ runtime into an arbitrary target process. Resolve
  Objective-C runtime entry points with `dlsym`; optional unwinding support is
  loaded dynamically.
- Signal handlers must not allocate or lock. Agent-owned storage uses
  `gsp_map`; preserve the separate signal and normal-context producer rings.
  Expensive analysis and presentation belong outside the target process.
- Recording changes must account for their overhead and dropped data. Keep
  CPU-time sampling, elapsed wall attribution and event-to-paint latency
  distinct; one is not a substitute for another.
- The privileged helper remains a small, defensive C component. Recording a
  launched application must not acquire privilege just to add an analysis.

## Preserve the recording contract

The shared definition in
[`gsp_format.h`](../Runtime/include/GSPerformance/gsp_format.h) is authoritative.
Change producers, readers and format documentation together.

- Preserve the meaning and layout of existing records. Additive extensions
  need explicit sizes and compatibility behavior; an incompatible change needs
  an explicit format-version decision. Do not silently reinterpret old data.
- Readers honor declared header and record sizes, validate bounds and skip
  unknown optional records. Definitions may follow their uses, records may
  arrive out of timestamp order, and the last record may be incomplete during
  live recording.
- A marker or END record alone does not prove successful capture completion.
  Keep capture status, writer errors, dropped samples and missing observations
  visible. Older recordings without new metadata must retain an honest
  fallback rather than acquire invented evidence.
- Symbol names must agree with the recorded image identity where that evidence
  exists. Keep missing symbols and partial stacks explicit; a path alone does
  not establish that a local binary matches an old recording.

## Share analysis, respect the desktop

Put trace reading, symbolication and reusable analyses in `GSPerformance`.
Keep CLI formatting in `Tools/gstrace` and AppKit presentation in `Dashboard`;
the two front ends should agree on units, time origins, filters and results.
Use standard controls and theme colors through `PDTheme`. Theme or toolkit
defects belong in their own layer, not in application-specific workarounds.

Use the product name **Performance Dashboard**, the app name
`PerformanceDashboard.app` and the CLI name `gstrace`. Never name the product,
an app, a bundle or a file "Instruments". The lowercase word "instrument"
remains a generic name for a recording type.

## Recordings stay private

Recording and analysis are local operations. Do not add automatic uploads of
recordings, target output or diagnostic logs. Treat trace bundles, embedded
symbols and exports as private data: they can contain executable paths,
arguments, file names, network addresses, application log messages and captured
stdout/stderr. Exporting a report does not make it anonymous. Inspect the actual
files before explicitly sharing them; use synthetic fixtures for public tests
and examples. Local symbol lookup must not quietly become a network download.

## Fix problems in the layer that owns them

Profiler-specific capture, trace interpretation and reporting belong here.
General GNUstep runtime, base, GUI or backend defects belong upstream, backed
by a minimal reproducer and the target project's tests. Changes to our shared
libraries and themes go through their owners. Do not conceal a general toolkit
bug with a profiler-only behavior change.

Follow [the upstream policy](upstream-policy.md) before sending any issue,
patch or comment to another project: Daniel reviews the exact content first.
For libobjc2, send bug reports rather than patches or proposed fixes.

## Evidence required for a change

Analysis changes need unit coverage; agent and CLI behavior changes need an
end-to-end check. Use synthetic traces to pin units, missing-data behavior and
compatibility. Run the applicable checks and report their actual results;
`make check` passes only when its exit status and final check count say so.
GUI changes need screenshots on a private Xvfb display in Adwaita and Sombre.
Performance claims need repeatable workloads and recorded comparison evidence,
with measurement noise and profiler overhead stated.
