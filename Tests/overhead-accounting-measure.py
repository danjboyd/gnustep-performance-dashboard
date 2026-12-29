#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Measure attribution error with Allocations on, on a workload of known cost.

Records Tests/fixtures/overhead-mix (busy_a/busy_b/busy_c in a 5:3:2 ratio,
plus alloc_loop) with time-profiler alone and with time-profiler +
allocations, `--runs` times each, and prints per-run and median figures:

  M1  libunwind self share in `gstrace report top` (after overhead folding),
      over all process CPU; mark: < 1.0% with Allocations on.
      Also the raw share of CPU samples whose leaf PC is in libunwind.
  M2  of the raw libunwind-leaf samples, the share with an agent-library
      frame in frames 1-6 (pooled over runs); mark: >= 99.0%, and at least
      100 such samples, else "not enough samples".
  M3  each fixture function's Total share of application CPU (process CPU
      minus <Recording Overhead>) in the report, against its median with
      Allocations off; mark: every |delta| <= 3.0 points.
      Also a raw version: share of raw samples whose stack holds the function,
      over samples with no agent frame.
  overhead  <Recording Overhead> self share of process CPU (information).

With --aa, a second Allocations-off set is recorded (arm "aa") as an A/A
control: its deltas against the first set show the run-to-run noise.
--instrument, --funcs and --fixture-args measure another fixture and hook,
such as io-mix with file-activity (--funcs io_loop,busy --fixture-args 2).
Function names match with any compiler suffix (.constprop.0) removed.

Each trace is deleted after its numbers are taken; the top tables stay.
Usage: overhead-accounting-measure.py GSTRACE TARGET OUTDIR LABEL
       [--runs 5] [--seconds 2] [--mallocs 400] [--max-trace-mb 500] [--aa]
       [--instrument allocations] [--funcs busy_a,busy_b,busy_c,alloc_loop]
       [--fixture-args 'SECONDS MALLOCS']
"""
import argparse
import json
import re
import shutil
import statistics
import struct
import subprocess
from pathlib import Path

FUNCS = ['busy_a', 'busy_b', 'busy_c', 'alloc_loop']
REC = struct.Struct('<HHIQII')


def raw_counts(trace, target):
    """Parse SAMPLE and IMAGE records of the trace's event streams."""
    images, samples = [], []
    for stream in sorted(Path(trace).glob('events-*.bin')):
        data = stream.read_bytes()
        header_size = struct.unpack_from('<I', data, 12)[0]
        off = header_size
        while off + REC.size <= len(data):
            rtype, _flags, size, _time, _tid, aux = REC.unpack_from(data, off)
            if size < REC.size or off + size > len(data):
                break
            p = off + REC.size
            if rtype == 4:
                base, start, end = struct.unpack_from('<QQQ', data, p)
                path = data[p + 24:off + size].split(b'\0', 1)[0].decode(errors='replace')
                images.append((start, end, base, path))
            elif rtype == 5 and aux == 1:
                count, kcount, weight = struct.unpack_from('<IHH', data, p)
                frames = struct.unpack_from('<%dQ' % count, data, p + 8)
                samples.append((frames[kcount:], weight or 1))
            off += size
    images.sort()

    def image_of(addr):
        for start, end, base, path in images:
            if start <= addr < end:
                return base, path
        return None, ''

    # Fixture function ranges from the target's symbol table (nm), mapped by bias.
    syms = {}
    nm = subprocess.run(['nm', '-S', '--defined-only', str(target)], capture_output=True, text=True).stdout
    for line in nm.splitlines():
        parts = line.split()
        if len(parts) == 4 and parts[3].split('.')[0] in FUNCS:
            syms[parts[3].split('.')[0]] = (int(parts[0], 16), int(parts[1], 16))
    total = unwind_leaf = unwind_leaf_agent = 0
    app = 0
    holds = dict.fromkeys(FUNCS, 0)
    for frames, w in samples:
        total += w
        if not frames:
            continue
        paths = [image_of(a if i == 0 else a - 1) for i, a in enumerate(frames)]
        agent = any('libgsperf-agent' in p for _, p in paths[1:7])
        if 'libunwind' in paths[0][1]:
            unwind_leaf += w
            if agent:
                unwind_leaf_agent += w
        if any('libgsperf-agent' in p for _, p in paths):
            continue
        app += w
        for name, (start, length) in syms.items():
            for i, a in enumerate(frames):
                base, path = paths[i]
                if base is None or Path(path).name != Path(target).name:
                    continue
                rel = (a if i == 0 else a - 1) - base
                if start <= rel < start + length:
                    holds[name] += w
                    break
    return {'raw_total': total, 'raw_unwind_leaf': unwind_leaf, 'raw_unwind_leaf_agent': unwind_leaf_agent,
            'raw_app': app, 'raw_holds': holds}


def report_counts(top):
    m = re.search(r'Time Profiler: ([\d.]+) (ms|s) of CPU', top)
    cpu = float(m[1]) * (1000 if m[2] == 's' else 1)
    unit = {'s': 1000.0, 'ms': 1.0, 'µs': 0.001}
    rows = re.findall(r'^\s*([\d.]+) (s|ms|µs)\s+([\d.]+)%\s+([\d.]+) (s|ms|µs)\s+(.*?)\s+\(([^)]*)\)\s*$', top, re.M)
    unwind = overhead = 0.0
    totals = dict.fromkeys(FUNCS, 0.0)
    for sv, su, _pct, tv, tu, name, lib in rows:
        self_ms = float(sv) * unit[su]
        if 'libunwind' in lib:
            unwind += self_ms
        if name == '<Recording Overhead>':
            overhead += self_ms
        if name.split('.')[0] in totals:
            totals[name.split('.')[0]] += float(tv) * unit[tu]
    return {'cpu_ms': cpu, 'unwind_ms': unwind, 'overhead_ms': overhead, 'totals_ms': totals}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('gstrace')
    ap.add_argument('target')
    ap.add_argument('outdir')
    ap.add_argument('label')
    ap.add_argument('--runs', type=int, default=5)
    ap.add_argument('--seconds', default='2')
    ap.add_argument('--mallocs', default='400')
    ap.add_argument('--max-trace-mb', type=float, default=500)
    ap.add_argument('--aa', action='store_true')
    ap.add_argument('--instrument', default='allocations')
    ap.add_argument('--funcs', default=','.join(FUNCS))
    ap.add_argument('--fixture-args', default=None)
    a = ap.parse_args()
    FUNCS[:] = a.funcs.split(',')
    fixture_args = (a.fixture_args.split() if a.fixture_args is not None
                    else [a.seconds, a.mallocs])
    out = Path(a.outdir)
    out.mkdir(parents=True, exist_ok=True)
    results = []
    arms = ['off'] + (['aa'] if a.aa else []) + ['alloc']
    for arm in arms:
        alloc = arm == 'alloc'
        for run in range(1, a.runs + 1):
            name = '%s-%s-%d' % (a.label, arm, run)
            trace = out / (name + '.gstrace')
            cmd = [a.gstrace, 'record', '--output', str(trace), '--instrument', 'time-profiler']
            if alloc:
                cmd += ['--instrument', a.instrument]
            cmd += ['--launch', a.target, *fixture_args]
            r = subprocess.run(cmd, capture_output=True, text=True, timeout=300)
            (out / (name + '.log')).write_text(r.stdout + r.stderr)
            if r.returncode != 0:
                raise SystemExit('record failed: %s' % name)
            mb = sum(f.stat().st_size for f in trace.iterdir()) / 1e6
            top = subprocess.run([a.gstrace, 'report', str(trace), 'top', '--limit', '1000'],
                                 capture_output=True, text=True, check=True).stdout
            (out / (name + '-top.txt')).write_text(top)
            row = {'name': name, 'arm': arm, 'alloc': alloc, 'run': run, 'trace_mb': round(mb, 1),
                   'funcs': FUNCS, 'instrument': a.instrument}
            row.update(report_counts(top))
            row.update(raw_counts(trace, a.target))
            shutil.rmtree(trace)
            results.append(row)
            print(json.dumps(row), flush=True)
            if mb > a.max_trace_mb:
                raise SystemExit('trace %s is %.0f MB, over the %.0f MB cap' % (name, mb, a.max_trace_mb))
    (out / (a.label + '-results.json')).write_text(json.dumps(results, indent=1))


if __name__ == '__main__':
    main()
