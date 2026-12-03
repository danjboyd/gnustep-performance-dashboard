#!/usr/bin/env python3
"""v0.1.10 Trellis acceptance pre-check: three properties of a recorded profile.

  1. inline   an inlined function appears as "<fn> [inline]" in
              `report calltree --lines` under the given chain of callers
              (innermost first), optionally with a given frame directly
              below it.  --caller and --callee name functions: "X" matches
              the frame "X" and the inlined frame "X [inline]";
  2. alloc    `report allocations --by-line` attributes allocated bytes to an
              exact source file:line (the malloc/alloc call's own line);
  3. storm    `report display` shows a redraw storm: at least P passes
              (default 2) that each redraw N or more views, and the view
              class among them with at least P x N display calls.  A
              healthy build redraws everything once, in its first pass,
              so whole-trace class totals alone cannot tell them apart.

Run against real traces (gnustep-cssbox against Trellis):

  trellis-acceptance-precheck.py check --gstrace PATH \\
      --cpu-trace T.gstrace --inline FUNC --caller CALLER [--caller ...] \\
          [--callee FUNC] \\
      --alloc-trace T.gstrace --alloc-site FILE:LINE \\
      --display-trace T.gstrace --storm-class CLASS \\
          --min-display-calls N [--min-passes P]

Each group is optional; give at least one. FILE may be a basename.

The v0.1.10 plan's acceptance text, and invocations for it (names from the
plan; the trace paths and file:line are cssbox's to fill in):

  "TRChildStyle [inline] under TRLayoutFlex [inline] under TRLayoutNode,
   with TRStyleStorageForDirection below it" (TRChildStyle is the static
   inline in TRNode+Internal.h; TRStyleStorageForDirection is an extern
   function, not inlined)
    check --cpu-trace trellis-cpu.gstrace --inline TRChildStyle \
          --caller 'TRLayoutFlex [inline]' --caller TRLayoutNode \
          --callee TRStyleStorageForDirection
  "the 221 MiB "TRLayoutNode" allocation resolves to file:line"
    check --alloc-trace trellis-alloc.gstrace --alloc-site <File.m>:<line>
  "the 67-redraws-per-pass storm is visible directly in `report display`"
    check --display-trace trellis-display.gstrace \
          --storm-class TRBoxView --min-display-calls 67 --min-passes 10

Or check the checker on stand-ins (Tests/fixtures/acceptance-standin.c for
1 and 2; Tests/fixtures/trellis-storm.m built against $TRELLIS_ROOT, default
out/gnustep-trellis, for 3), including negative controls that must fail.
The healthy-build control is the report shape from the v0.1.10 retest:

  trellis-acceptance-precheck.py self-test [--gstrace PATH] [--no-display]

The storm stand-in needs an X display; Tests/trellis-acceptance-precheck.sh
starts a private Xvfb for it.  Prints PASS/FAIL lines; exits 0 only if every
check passes.  --json FILE writes the same results as a receipt.
"""
import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
VALUE = r"[\d.]+ \S+"
ROW = re.compile(rf"^\s*({VALUE})\s+(\S+%)\s+({VALUE})  ( *)(\S.*)$")


def report(gstrace, trace, *args):
    result = subprocess.run([str(gstrace), "report", str(trace), *args], capture_output=True, text=True)
    if result.returncode:
        raise RuntimeError(f"gstrace report {' '.join(args)} failed: {result.stderr.strip()}")
    return result.stdout


def tree_rows(text):
    """(depth, symbol, location, self_text) per call-tree row."""
    rows = []
    for line in text.splitlines():
        m = ROW.match(line)
        if not m:
            continue
        rest = m.group(5)
        symbol, _, tail = rest.partition("  (")
        location = tail.split(")  ", 1)[1] if ")  " in tail else ""
        rows.append((len(m.group(4)) // 2, symbol.strip(), location.replace(" [representative]", "").strip(),
                     m.group(3)))
    return rows


INLINE = " [inline]"


def frame_name(symbol):
    """A frame's function name: "X [inline]" and "X" are the same function."""
    return symbol[:-len(INLINE)] if symbol.endswith(INLINE) else symbol


def check_inline(gstrace, trace, function, callers, callee=None):
    return check_inline_text(report(gstrace, trace, "calltree", "--lines"), function, callers, callee)


def check_inline_text(text, function, callers, callee=None):
    """--caller and --callee match a frame by function name, so "X" also
    matches "X [inline]": a static caller is often itself inlined."""
    rows = tree_rows(text)
    want = " > ".join(callers)
    stack, wrong = [], []
    for i, (depth, symbol, location, _) in enumerate(rows):
        del stack[depth:]
        stack.append(symbol)
        if symbol != f"{function} [inline]":
            continue
        ancestors = stack[-2::-1][:len(callers)]
        if [frame_name(a) for a in ancestors] != [frame_name(c) for c in callers]:
            wrong.append(f"under {' > '.join(ancestors) or 'the root'}")
            continue
        detail = f"{function} [inline] under {want} ({location})"
        if callee:
            children = []
            for d, s, _, _ in rows[i + 1:]:
                if d <= depth:
                    break
                if d == depth + 1:
                    children.append(s)
            if frame_name(callee) not in [frame_name(c) for c in children]:
                wrong.append(f"under {want} but with {', '.join(children) or 'nothing'} below it, "
                             f"not {callee}")
                continue
            detail += f", {callee} below it"
        return True, detail
    if wrong:
        return False, f"'{function} [inline]' is {wrong[0]}; expected under {want}" + (
            f" with {callee} below it" if callee else "")
    named = sorted({s for _, s, _, _ in rows if s == function or s.startswith(function + " ")})
    if named:
        return False, f"'{function}' is in the call tree only as {', '.join(named)}, never as an inline frame"
    return False, f"no '{function} [inline]' frame in the call tree"


def check_alloc(gstrace, trace, site):
    file, _, line = site.rpartition(":")
    rows = tree_rows(report(gstrace, trace, "allocations", "--by-line"))
    allocating = [(s, loc) for _, s, loc, self_text in rows
                  if not self_text.startswith("0 ") and loc]
    for symbol, loc in allocating:
        if re.search(rf"(^|/){re.escape(file)}:{re.escape(line)}$", loc):
            return True, f"{symbol} allocates at {loc}"
    near = [loc for _, loc in allocating if re.search(rf"(^|/){re.escape(file)}:\d+$", loc)]
    if near:
        return False, (f"allocations in {file} are attributed to {', '.join(sorted(set(near)))}, "
                       f"not line {line} (a line after the call means the allocating frame was "
                       f"resolved at its return address)")
    return False, f"no allocation attributed to {file}"


def check_storm_text(text, cls, min_calls, min_passes):
    def fields(line):
        return dict(f.split("=", 1) for f in line.split()[1:] if "=" in f)
    passes = [int(fields(l).get("view_display_calls", 0)) for l in text.splitlines() if l.startswith("pass ")]
    storming = sum(calls >= min_calls for calls in passes)
    view = next((fields(l) for l in text.splitlines() if l.startswith("view ") and fields(l).get("class") == cls), None)
    if view is None:
        return False, f"no view of class {cls} in report display"
    calls = int(view.get("display_calls", 0))
    detail = (f"{storming} of {len(passes)} passes redraw >= {min_calls} views (need >= {min_passes}); "
              f"{cls}: display_calls={calls} invalidations={view.get('invalidations')} "
              f"(need >= {min_passes * min_calls})")
    return storming >= min_passes and calls >= min_passes * min_calls, detail


def check_storm(gstrace, trace, cls, min_calls, min_passes):
    return check_storm_text(report(gstrace, trace, "display"), cls, min_calls, min_passes)


def run_checks(args, expect=True, label=""):
    results = []

    def record(name, outcome):
        ok, detail = outcome
        passed = ok == expect
        results.append({"check": label + name, "passed": passed, "detail": detail})
        print(f"{'PASS' if passed else 'FAIL'} {label}{name}: {detail}", flush=True)

    if args.cpu_trace:
        record("inline frame under its real caller",
               check_inline(args.gstrace, args.cpu_trace, args.inline, args.caller, args.callee))
    if args.alloc_trace:
        record("allocation at exact file:line", check_alloc(args.gstrace, args.alloc_trace, args.alloc_site))
    if args.display_trace:
        record("redraw storm in report display",
               check_storm(args.gstrace, args.display_trace, args.storm_class, args.min_display_calls,
                           args.min_passes))
    return results


def record_trace(gstrace, out, *args):
    result = subprocess.run([str(gstrace), "record", "--force", "--min-free", "0", "-o", str(out), *map(str, args)],
                            capture_output=True, text=True, timeout=300)
    if result.returncode or "capture complete" not in result.stderr:
        raise RuntimeError(f"recording {out.name} failed: {result.stderr[-1500:]}")
    return out


def self_test(args):
    work = Path(tempfile.mkdtemp(prefix="trellis-precheck-", dir=ROOT / "Tests/out"))
    results = []
    for opt in ("O2", "O0"):
        exe = work / f"standin-{opt}"
        subprocess.run(["cc", f"-{opt}", "-g", "-fno-omit-frame-pointer",
                        ROOT / "Tests/fixtures/acceptance-standin.c", "-o", exe], check=True)
        site = next(i for i, l in enumerate((ROOT / "Tests/fixtures/acceptance-standin.c").read_text().splitlines(), 1)
                    if "/* ALLOC-SITE */" in l and "malloc(" in l)
        cpu = record_trace(args.gstrace, work / f"cpu-{opt}.gstrace", "--instrument", "time-profiler", "--launch", exe)
        alloc = record_trace(args.gstrace, work / f"alloc-{opt}.gstrace", "--instrument", "allocations", "--launch", exe, "1")
        ns = argparse.Namespace(gstrace=args.gstrace, cpu_trace=cpu if opt == "O2" else None,
                                inline="layout_glyph_run", caller=["layout_line"], callee=None,
                                alloc_trace=alloc, alloc_site=f"acceptance-standin.c:{site}",
                                display_trace=None)
        results += run_checks(ns, label=f"[-{opt}] ")
        if opt == "O2":
            # Negative controls: the checker must notice a wrong caller or line.
            bad = argparse.Namespace(**{**vars(ns), "caller": ["main"], "alloc_site": f"acceptance-standin.c:{site + 1}"})
            results += run_checks(bad, expect=False, label="[control] ")
            # A function present only as a physical frame fails with a reason.
            results += run_checks(argparse.Namespace(**{**vars(ns), "inline": "layout_line", "caller": ["main"],
                                                        "alloc_trace": None}),
                                  expect=False, label="[control: never inline] ")
    trellis = Path(os.environ.get("TRELLIS_ROOT", ROOT / "out/gnustep-trellis"))
    if args.no_display or not os.environ.get("DISPLAY"):
        print("SKIP redraw storm stand-in: no display (use Tests/trellis-acceptance-precheck.sh)", flush=True)
    elif not (trellis / "obj/libTrellis.so").exists():
        print(f"SKIP redraw storm stand-in: no built Trellis at {trellis}", flush=True)
    else:
        # cssbox's storm repro against the pinned Trellis, which still
        # redraws every box on each unchanged pass (68 views in ~60 passes).
        flags = subprocess.run(["gnustep-config", "--objc-flags"], capture_output=True, text=True, check=True).stdout.split()
        libs = subprocess.run(["gnustep-config", "--gui-libs"], capture_output=True, text=True, check=True).stdout.split()
        storm = work / "trellis-storm"
        subprocess.run(["clang", *flags, "-fobjc-arc", "-fblocks", "-g", f"-I{trellis}/Source/View",
                        f"-I{trellis}/Source/Engine", ROOT / "Tests/fixtures/trellis-storm.m", "-o", storm,
                        f"-L{trellis}/obj", f"-Wl,-rpath,{trellis}/obj", "-lTrellis", "-lTrellisEngine", *libs],
                       check=True)
        display = record_trace(args.gstrace, work / "trellis-storm.gstrace", "--template", "Display Cycle",
                               "--time-limit", "60s", "--launch", storm)
        ns = argparse.Namespace(gstrace=args.gstrace, cpu_trace=None, alloc_trace=None, display_trace=display,
                                storm_class="TRBoxView", min_display_calls=67, min_passes=10)
        results += run_checks(ns, label="[pinned Trellis] ")
        results += run_checks(argparse.Namespace(**{**vars(ns), "storm_class": "PDNoSuchView"}), expect=False,
                              label="[control] ")
    # --caller/--callee match by function name, with or without " [inline]"
    # (cssbox's v0.1.11 recheck: TRLayoutFlex is static and inlined, so the
    # real parent is "TRLayoutFlex [inline]").
    def tree(*frames):
        return "".join(f"  10.00 ms  100.0%   1.00 ms  {'  ' * d}{name}  (Trellis)  TRLayout.m:{800 + d}\n"
                       for d, name in frames)
    nested = tree((0, "TRLayoutNode"), (1, "TRLayoutFlex [inline]"), (2, "TRChildStyle [inline]"),
                  (3, "TRStyleStorageForDirection"))
    callee_inlined = tree((0, "TRLayoutNode"), (1, "TRLayoutFlex"), (2, "TRChildStyle [inline]"),
                          (3, "TRStyleStorageForDirection [inline]"))
    both = tree((0, "TRLayoutNode"), (1, "TRLayoutFlex [inline]"), (2, "TRChildStyle [inline]"),
                (3, "TRStyleStorageForDirection [inline]"))
    cases = (
        ("inline chain: caller inlined, plain --caller", nested, ["TRLayoutFlex"], "TRStyleStorageForDirection", True),
        ("inline chain: caller inlined, two callers", nested, ["TRLayoutFlex", "TRLayoutNode"], None, True),
        ("inline chain: caller given as [inline]", nested, ["TRLayoutFlex [inline]"], None, True),
        ("inline chain: callee inlined", callee_inlined, ["TRLayoutFlex"], "TRStyleStorageForDirection", True),
        ("inline chain: both inlined", both, ["TRLayoutFlex", "TRLayoutNode"], "TRStyleStorageForDirection", True),
        ("[control] inline chain: other caller", nested, ["TRLayoutGrid"], None, False),
        ("[control] inline chain: caller name is only a prefix", nested, ["TRLayout"], None, False),
        ("[control] inline chain: other callee", both, ["TRLayoutFlex"], "TRStyleStorage", False),
    )
    for label, text, callers, callee, expect in cases:
        ok, detail = check_inline_text(text, "TRChildStyle", callers, callee)
        results.append({"check": label, "passed": ok == expect, "detail": detail})
        print(f"{'PASS' if ok == expect else 'FAIL'} {label}: {detail}", flush=True)
    # The checker itself, on the report shapes from the v0.1.10 retest: the
    # storming build passes; the healthy one, whose class total alone
    # (201 display calls, 266 invalidations) clears 67, must fail.
    storm_text = "".join(["pass begin_ns=0 view_display_calls=68 invalidations=0\n"] * 60
                         + ["view class=TRBoxView display_calls=4154 invalidations=5627\n"])
    healthy_text = "".join(["pass begin_ns=0 view_display_calls=68 invalidations=0\n"]
                           + ["pass begin_ns=0 view_display_calls=0 invalidations=0\n"] * 20
                           + ["view class=TRBoxView display_calls=201 invalidations=266\n"])
    for label, text, expect in (("storm shape", storm_text, True), ("[control] healthy shape", healthy_text, False)):
        ok, detail = check_storm_text(text, "TRBoxView", 67, 10)
        results.append({"check": label, "passed": ok == expect, "detail": detail})
        print(f"{'PASS' if ok == expect else 'FAIL'} {label}: {detail}", flush=True)
    return results


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("mode", choices=["check", "self-test"])
    parser.add_argument("--gstrace", type=Path, default=ROOT / "Tools/gstrace/obj/gstrace")
    parser.add_argument("--cpu-trace", type=Path)
    parser.add_argument("--inline")
    parser.add_argument("--caller", action="append",
                        help="a caller of the inline frame; repeat for the chain, innermost first")
    parser.add_argument("--callee", help="a function that must sit directly below the inline frame (\"X\" also matches \"X [inline]\")")
    parser.add_argument("--alloc-trace", type=Path)
    parser.add_argument("--alloc-site", help="FILE:LINE of the allocating call")
    parser.add_argument("--display-trace", type=Path)
    parser.add_argument("--storm-class")
    parser.add_argument("--min-display-calls", "--min-invalidations", type=int, default=10,
                        help="views a pass must redraw to count as storming (--min-invalidations is the old name)")
    parser.add_argument("--min-passes", type=int, default=2, help="storming passes needed")
    parser.add_argument("--no-display", action="store_true", help="self-test: skip the display stand-in")
    parser.add_argument("--json", type=Path, help="write a JSON receipt")
    args = parser.parse_args()
    if args.mode == "check":
        if args.cpu_trace and not (args.inline and args.caller):
            parser.error("--cpu-trace needs --inline and --caller")
        if args.alloc_trace and not (args.alloc_site and ":" in args.alloc_site):
            parser.error("--alloc-trace needs --alloc-site FILE:LINE")
        if args.display_trace and not args.storm_class:
            parser.error("--display-trace needs --storm-class")
        if not (args.cpu_trace or args.alloc_trace or args.display_trace):
            parser.error("give at least one of --cpu-trace, --alloc-trace, --display-trace")
        results = run_checks(args)
    else:
        results = self_test(args)
    failed = sum(not r["passed"] for r in results)
    print(f"{len(results) - failed} of {len(results)} acceptance pre-checks passed")
    if args.json:
        args.json.write_text(json.dumps({"mode": args.mode, "results": results}, indent=2) + "\n")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
