#!/usr/bin/env python3
"""v0.1.10 Trellis acceptance pre-check: three properties of a recorded profile.

  1. inline   an inlined function appears as "<fn> [inline]" directly under
              its real (non-inlined) caller in `report calltree --lines`;
  2. alloc    `report allocations --by-line` attributes allocated bytes to an
              exact source file:line (the malloc/alloc call's own line);
  3. storm    `report display` shows a view class with at least N
              invalidations (a redraw storm).

Run against real traces (gnustep-cssbox against Trellis):

  trellis-acceptance-precheck.py check --gstrace PATH \\
      --cpu-trace T.gstrace --inline FUNC --caller CALLER \\
      --alloc-trace T.gstrace --alloc-site FILE:LINE \\
      --display-trace T.gstrace --storm-class CLASS --min-invalidations N

Each group is optional; give at least one. FILE may be a basename.

The v0.1.10 plan's acceptance text, and invocations for it (names from the
plan; the trace paths and file:line are cssbox's to fill in):

  "TRStyleStorageForDirection shows as an inline frame under its real caller"
    check --cpu-trace trellis-cpu.gstrace \
          --inline TRStyleStorageForDirection --caller <its real caller>
  "the 221 MiB "TRLayoutNode" allocation resolves to file:line"
    check --alloc-trace trellis-alloc.gstrace --alloc-site <File.m>:<line>
  "the 67-redraws-per-pass storm is visible directly in `report display`"
    check --display-trace trellis-display.gstrace \
          --storm-class <the storming view class> --min-invalidations 67

Or check the checker on synthetic stand-ins (Tests/fixtures/acceptance-standin.c
for 1 and 2, Tests/fixtures/display-cycle.m for 3), including negative
controls that must fail:

  trellis-acceptance-precheck.py self-test [--gstrace PATH] [--no-display]

The display stand-in needs an X display; Tests/trellis-acceptance-precheck.sh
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


def check_inline(gstrace, trace, function, caller):
    rows = tree_rows(report(gstrace, trace, "calltree", "--lines"))
    stack = []
    for depth, symbol, location, _ in rows:
        del stack[depth:]
        stack.append(symbol)
        if symbol == f"{function} [inline]":
            parent = stack[depth - 1] if depth else None
            if parent == caller:
                return True, f"{function} [inline] under {caller} ({location})"
            seen = parent
    found = [s for _, s, _, _ in rows if s.startswith(function)]
    if not found:
        return False, f"no '{function} [inline]' frame in the call tree"
    return False, f"'{function} [inline]' is under {seen!r}, not {caller!r}"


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


def check_storm(gstrace, trace, cls, minimum):
    for line in report(gstrace, trace, "display").splitlines():
        if not line.startswith("view "):
            continue
        fields = dict(f.split("=", 1) for f in line.split()[1:] if "=" in f)
        if fields.get("class") == cls:
            count = int(fields.get("invalidations", 0))
            return count >= minimum, (f"{cls}: invalidations={count} display_calls="
                                      f"{fields.get('display_calls')} (need >= {minimum})")
    return False, f"no view of class {cls} in report display"


def run_checks(args, expect=True, label=""):
    results = []

    def record(name, outcome):
        ok, detail = outcome
        passed = ok == expect
        results.append({"check": label + name, "passed": passed, "detail": detail})
        print(f"{'PASS' if passed else 'FAIL'} {label}{name}: {detail}", flush=True)

    if args.cpu_trace:
        record("inline frame under its real caller", check_inline(args.gstrace, args.cpu_trace, args.inline, args.caller))
    if args.alloc_trace:
        record("allocation at exact file:line", check_alloc(args.gstrace, args.alloc_trace, args.alloc_site))
    if args.display_trace:
        record("redraw storm in report display",
               check_storm(args.gstrace, args.display_trace, args.storm_class, args.min_invalidations))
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
                                inline="layout_glyph_run", caller="layout_line",
                                alloc_trace=alloc, alloc_site=f"acceptance-standin.c:{site}",
                                display_trace=None)
        results += run_checks(ns, label=f"[-{opt}] ")
        if opt == "O2":
            # Negative controls: the checker must notice a wrong caller or line.
            bad = argparse.Namespace(**{**vars(ns), "caller": "main", "alloc_site": f"acceptance-standin.c:{site + 1}"})
            results += run_checks(bad, expect=False, label="[control] ")
    if args.no_display or not os.environ.get("DISPLAY"):
        print("SKIP redraw storm stand-in: no display (use Tests/trellis-acceptance-precheck.sh)", flush=True)
    else:
        fixture = work / "display-cycle"
        flags = subprocess.run(["gnustep-config", "--objc-flags"], capture_output=True, text=True, check=True).stdout.split()
        libs = subprocess.run(["gnustep-config", "--gui-libs"], capture_output=True, text=True, check=True).stdout.split()
        subprocess.run(["clang", *flags, "-fobjc-arc", "-O2", "-D_GNU_SOURCE", ROOT / "Tests/fixtures/display-cycle.m",
                        "-o", fixture, *libs, "-ldl"], check=True)
        display = record_trace(args.gstrace, work / "display.gstrace", "--template", "Display Cycle",
                               "--launch", fixture, work / "display.png", "-GSTheme", "Adwaita")
        ns = argparse.Namespace(gstrace=args.gstrace, cpu_trace=None, alloc_trace=None, display_trace=display,
                                storm_class="PDStormView", min_invalidations=28)
        results += run_checks(ns)
        results += run_checks(argparse.Namespace(**{**vars(ns), "storm_class": "PDNoSuchView"}), expect=False,
                              label="[control] ")
    return results


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("mode", choices=["check", "self-test"])
    parser.add_argument("--gstrace", type=Path, default=ROOT / "Tools/gstrace/obj/gstrace")
    parser.add_argument("--cpu-trace", type=Path)
    parser.add_argument("--inline")
    parser.add_argument("--caller")
    parser.add_argument("--alloc-trace", type=Path)
    parser.add_argument("--alloc-site", help="FILE:LINE of the allocating call")
    parser.add_argument("--display-trace", type=Path)
    parser.add_argument("--storm-class")
    parser.add_argument("--min-invalidations", type=int, default=10)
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
