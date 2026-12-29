#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Summarize overhead-accounting-measure.py results against the pass marks.

Usage: overhead-accounting-summary.py RESULTS.json [RESULTS.json ...]
"""
import json
import statistics
import sys

FUNCS = ['busy_a', 'busy_b', 'busy_c', 'alloc_loop']


def fmt(values, digits=1):
    med = statistics.median(values)
    return '%.*f [%.*f-%.*f]' % (digits, med, digits, min(values), digits, max(values))


for path in sys.argv[1:]:
    rows = json.load(open(path))
    label = rows[0]['name'].rsplit('-', 2)[0]
    off = [r for r in rows if not r['alloc']]
    on = [r for r in rows if r['alloc']]
    print('== %s (%d off, %d on runs); median [min-max]' % (label, len(off), len(on)))

    def app_ms(r):
        return r['cpu_ms'] - r['overhead_ms']

    def share(r, f):
        return 100.0 * r['totals_ms'][f] / app_ms(r)

    def raw_share(r, f):
        return 100.0 * r['raw_holds'][f] / r['raw_app'] if r['raw_app'] else 0.0

    for name, rs in (('off', off), ('on', on)):
        print('  %-3s CPU ms %s; trace MB %s' % (name, fmt([r['cpu_ms'] for r in rs], 0),
                                                fmt([r['trace_mb'] for r in rs], 0)))
    m1 = [100.0 * r['unwind_ms'] / r['cpu_ms'] for r in on]
    m1raw = [100.0 * r['raw_unwind_leaf'] / r['raw_total'] for r in on]
    print('  M1 report libunwind self, on: %s%%  -> %s (mark < 1.0%%)'
          % (fmt(m1, 2), 'PASS' if statistics.median(m1) < 1.0 else 'FAIL'))
    print('     raw libunwind leaf, on:     %s%% (information); off: %s%%'
          % (fmt(m1raw, 2), fmt([100.0 * r['raw_unwind_leaf'] / r['raw_total'] for r in off], 2)))
    leaf = sum(r['raw_unwind_leaf'] for r in on)
    agent = sum(r['raw_unwind_leaf_agent'] for r in on)
    per = [100.0 * r['raw_unwind_leaf_agent'] / r['raw_unwind_leaf'] for r in on if r['raw_unwind_leaf']]
    if leaf < 100:
        verdict = 'NOT ENOUGH SAMPLES'
    else:
        verdict = 'PASS' if 100.0 * agent / leaf >= 99.0 else 'FAIL'
    print('  M2 agent frame on libunwind-leaf samples, pooled: %d/%d = %.1f%%  -> %s (mark >= 99.0%%, n >= 100);'
          ' per run %s%%' % (agent, leaf, 100.0 * agent / leaf if leaf else 0.0, verdict,
                            fmt(per) if per else 'n/a'))
    ovh = [100.0 * r['overhead_ms'] / r['cpu_ms'] for r in on]
    print('  overhead share (<Recording Overhead> self / process CPU), on: %s%% (information)' % fmt(ovh, 2))
    worst = 0.0
    for f in FUNCS:
        base = statistics.median([share(r, f) for r in off])
        s_on = [share(r, f) for r in on]
        d = statistics.median(s_on) - base
        rbase = statistics.median([raw_share(r, f) for r in off])
        rd = statistics.median([raw_share(r, f) for r in on]) - rbase
        worst = max(worst, abs(d))
        print('  M3 %-10s off %5.1f%%  on %s%%  delta %+5.1f  %s | raw delta %+5.1f'
              % (f, base, fmt(s_on), d, 'ok' if abs(d) <= 3.0 else 'OVER', rd))
    print('  M3 -> %s (mark every |delta| <= 3.0 points; worst %.1f)' % ('PASS' if worst <= 3.0 else 'FAIL', worst))
