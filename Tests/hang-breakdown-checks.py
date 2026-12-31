#!/usr/bin/env python3
"""The hangs report breaks each hang down by every sample inside it.

A synthetic recording has two 300 ms hangs on the main thread, all under one
caller.  In the first, 120 ms is in one leaf function and the other 180 ms is
spread over six; its most common stack stands for 12 of the 30 samples.  In
the second, 120 ms is under one mid-stack function that has no self time,
spread over six leaves, and the rest is in three other leaves: ranked by self
time it is not in the top five, so the report must also rank by total time,
leaving out the callers every sample passes through.  The report must give
each function's share of the hang, say that the stack it shows is one stack
and how many samples it covers, and print a calltree command whose range
holds exactly the hang's samples.

The CSV and JSON exports carry the same breakdown: the hangs table keeps its
first four columns exactly as before and adds the hang number, its samples
and call-tree range; the hang-functions table has every function of every
hang with both shares; the JSON hangs carry the top five by self and total.
"""
import csv
import io
import json
import plistlib
from pathlib import Path
import shlex
import struct
import subprocess
import tempfile
ROOT = Path(__file__).resolve().parents[1]
CLI = ROOT / 'Tools/gstrace/obj/gstrace'
MS = 1000000
START = 1000000000

with tempfile.TemporaryDirectory(prefix='pd-hang-breakdown-') as tmp:
    # A space in the path: the printed command must quote it.
    trace = Path(tmp) / 'hang breakdown.gstrace'
    trace.mkdir()
    header = struct.pack('<8sIIIIQQIIII256s', b'GSPTRACE', 1, 312, 42, 0, START, 0, 8, 0, 1000, 10000,
                         b'/synthetic')
    records = []

    def emit(kind, tid, aux=0, payload=b'', time=START):
        size = (24 + len(payload) + 7) & ~7
        records.append(struct.pack('<HHIQII', kind, 0, size, time, tid, aux) + payload
                       + bytes(size - 24 - len(payload)))

    emit(2, 42, 1, b'main\0')
    emit(2, 43, 0, b'worker\0')
    names = {0x1000: 'main', 0x2000: '-[NSRunLoop runMode:beforeDate:]', 0x3000: 'epoll_wait',
             0x4000: '-[Controller tick:]', 0x5000: 'parseHot', 0x20000: '-[Palette layout]'}
    spread = [0x6000 + 0x1000 * i for i in range(6)]
    for i, pc in enumerate(spread):
        names[pc] = 'format%d' % i
    measure = [0x30000 + 0x1000 * i for i in range(6)]
    for i, pc in enumerate(measure):
        names[pc] = 'measure%d' % i
    draw = [0x40000 + 0x1000 * i for i in range(3)]
    for i, pc in enumerate(draw):
        names[pc] = 'draw' + 'ABC'[i]
    for pc, name in names.items():
        emit(15, 0, payload=struct.pack('<Q', pc) + name.encode() + b'\0')

    def wall(t, tid, frames):
        emit(5, tid, 2, struct.pack('<IHH', len(frames), 0, 1)
             + b''.join(struct.pack('<Q', f + 0x10) for f in frames), time=t)

    idle = [0x3000, 0x2000, 0x1000]
    t = START + 10 * MS
    for _ in range(10):
        wall(t, 42, idle)
        t += 10 * MS
    hang_start = t
    # 30 samples: parseHot 12 times, each of the six formatters 3 times.
    order = ['hot', 0, 'hot', 1, 'hot', 2, 'hot', 3, 'hot', 4, 'hot', 5] * 2 + list(range(6))
    assert len(order) == 30 and order.count('hot') == 12, order
    for leaf in order:
        wall(t, 42, [0x5000 if leaf == 'hot' else spread[leaf], 0x4000, 0x2000, 0x1000])
        t += 10 * MS
    # Another thread busy inside the hang, and the main thread's CPU sample:
    # neither is the hang's.
    wall(hang_start + 5 * MS, 43, [0x5000, 0x4000, 0x1000])
    emit(5, 42, 1, struct.pack('<IHH', 1, 0, 50) + struct.pack('<Q', 0x6010), time=hang_start + 5 * MS)
    for _ in range(10):
        wall(t, 42, idle)
        t += 10 * MS
    # The second hang: -[Palette layout] in 12 samples, over six leaves of 2
    # samples each; drawA, drawB and drawC 6 samples each.
    for i in range(30):
        if i % 5 in (0, 2):
            k = (i // 5) * 2 + (i % 5 == 2)
            frames = [measure[k % 6], 0x20000, 0x4000, 0x2000, 0x1000]
        else:
            frames = [draw[i % 3], 0x4000, 0x2000, 0x1000]
        wall(t, 42, frames)
        t += 10 * MS
    for _ in range(10):
        wall(t, 42, idle)
        t += 10 * MS
    emit(18, 42, time=t)
    (trace / 'events-42.bin').write_bytes(header + b''.join(records))
    (trace / 'Info.plist').write_bytes(plistlib.dumps({'TargetPID': 42, 'Template': 'Synthetic'}))

    def run(*args, code=0):
        p = subprocess.run([str(CLI), *map(str, args)], text=True, capture_output=True)
        assert p.returncode == code, (p.returncode, p.stdout, p.stderr)
        return p.stdout

    out = run('report', trace, 'hangs')
    print(out)
    blocks = out.split('\n\n')
    assert blocks[0] == '2 hang(s) of 250 ms or longer', out
    first, second = blocks[1], blocks[2]

    def tables(block):
        assert '  Top functions by self:\n' in block, block
        head, rest = block.split('  Top functions by self:\n')
        by_self, rest = rest.split('  Top functions by total (')
        by_total, rest = rest.split('  Call tree of the hang: ')
        return by_self, by_total

    def row(symbol, table):
        found = [l for l in table.splitlines() if l.endswith('  %s  (?)' % symbol)]
        assert len(found) == 1, (symbol, table)
        return found[0].split()

    # The first hang: a leaf has the most self time.
    assert first.startswith('Microhang at 0.110s, 300.00 ms\n'
                            '  30 main-thread sample(s) in the hang; share of the hang by function:\n'), first
    by_self, by_total = tables(first)
    # Self time and share, then total time and share.
    assert row('parseHot', by_self)[:6] == ['120.00', 'ms', '40.0%', '120.00', 'ms', '40.0%'], first
    for i in range(4):
        assert row('format%d' % i, by_self)[:6] == ['30.00', 'ms', '10.0%', '30.00', 'ms', '10.0%'], first
    # Five rows by default, by self time and then name: parseHot and four
    # formatters; the rest (format5, the tick, the run loop, main) counted.
    assert '    ... 5 more (--limit n shows more)' in by_self, first
    assert 'format5' not in by_self and 'epoll_wait' not in first, first
    # By total: the three callers in every sample are left out and counted.
    assert by_total.startswith('3 caller(s) common to every sample left out):\n'), first
    assert row('parseHot', by_total)[3:6] == ['120.00', 'ms', '40.0%'], first
    assert '-[Controller tick:]' not in by_total and 'main  (?)' not in by_total, first
    assert '    ... 2 more (--limit n shows more)' in by_total, first
    assert '  Most common single stack (12 of 30 samples):' in first, first
    stack = first.split('Most common single stack (12 of 30 samples):\n')[1].splitlines()
    assert stack[0].strip() == 'parseHot  (?)' and stack[1].strip() == '-[Controller tick:]  (?)', first

    # The second hang: the cause is a caller with no self time.
    assert second.startswith('Microhang at 0.510s, 300.00 ms\n'), second
    by_self, by_total = tables(second)
    assert '-[Palette layout]' not in by_self, second
    for name in ('drawA', 'drawB', 'drawC'):
        assert row(name, by_self)[:3] == ['60.00', 'ms', '20.0%'], second
    by_total_rows = [l.split('  (?)')[0].split('%  ')[-1] for l in by_total.splitlines()[2:7]]
    assert by_total_rows[0] == '-[Palette layout]', (by_total_rows, second)
    assert row('-[Palette layout]', by_total)[:6] == ['0.00', 'µs', '0.0%', '120.00', 'ms', '40.0%'], second
    assert by_total_rows[1:4] == ['drawA', 'drawB', 'drawC'], (by_total_rows, second)
    assert by_total.startswith('3 caller(s) common to every sample left out):\n'), second
    assert '-[Controller tick:]' not in by_total, second
    # Its most common stack is one of the draw leaves', a fifth of the hang.
    assert '  Most common single stack (6 of 30 samples):' in second, second
    stack = second.split('Most common single stack (6 of 30 samples):\n')[1].splitlines()
    assert stack[0].strip() in ('drawA  (?)', 'drawB  (?)', 'drawC  (?)'), second

    cmd = [l for l in out.splitlines() if l.startswith('  Call tree of the hang: ')]
    assert len(cmd) == 2, out
    for line, expect in zip(cmd, ('0.110000-0.405000', '0.510000-0.805000')):
        text = line[len('  Call tree of the hang: '):]
        assert text.startswith("gstrace report '%s' calltree --kind wall --thread 42 --range " % trace), text
        argv = shlex.split(text)
        assert argv[2] == str(trace), argv
        assert argv[-1] == expect, argv
        tree = run(*argv[1:])
        print(tree)
        # Exactly the hang's 30 samples: no run-loop wait, no other thread.
        assert 'Wall samples: 300.00 ms of sampled thread wall time' in tree, tree
        assert 'epoll_wait' not in tree and 'worker' not in tree, tree

    more = run('report', trace, 'hangs', '--limit', '10').split('\n\n')[1]
    by_self, by_total = tables(more)
    assert 'more (--limit n shows more)' not in by_self, more
    assert row('format5', by_self)[:3] == ['30.00', 'ms', '10.0%'], more
    # The caller every sample passes through: no self time, all of the hang.
    assert row('-[Controller tick:]', by_self)[:6] == ['0.00', 'µs', '0.0%', '300.00', 'ms', '100.0%'], more
    assert row('format5', by_total)[3:6] == ['30.00', 'ms', '10.0%'], more

    # CSV hangs: the four columns of v0.1.20 (its exporter's output for this
    # recording, byte for byte), then the new ones.
    rows = list(csv.reader(io.StringIO(run('export', trace, '--format', 'csv', '--table', 'hangs'))))
    old = [['start', 'duration', 'severity', 'stack'],
           ['0.110000', '0.300000', 'Microhang',
            'parseHot <- -[Controller tick:] <- -[NSRunLoop runMode:beforeDate:] <- main'],
           ['0.510000', '0.300000', 'Microhang', None]]
    assert [r[:4] for r in rows][:2] == old[:2], rows
    assert rows[2][:3] == old[2][:3] and rows[2][3].endswith(
        ' <- -[Controller tick:] <- -[NSRunLoop runMode:beforeDate:] <- main'), rows
    assert rows[0][4:] == ['hang', 'samples', 'breakdown', 'thread', 'range_from', 'range_to'], rows
    assert rows[1][4:] == ['1', '30', 'recorded', '42', '0.110000', '0.405000'], rows
    assert rows[2][4:] == ['2', '30', 'recorded', '42', '0.510000', '0.805000'], rows

    # CSV hang-functions: every function once per hang; self shares add up
    # to the whole hang, and the callers in every sample have no total rank.
    rows = list(csv.DictReader(io.StringIO(run('export', trace, '--format', 'csv', '--table', 'hang-functions'))))
    for hang in ('1', '2'):
        mine = [r for r in rows if r['hang'] == hang]
        assert sum(int(r['self_samples']) for r in mine) == 30, mine
        assert abs(sum(float(r['self_pct']) for r in mine) - 100.0) < 0.01, mine
        assert [int(r['self_rank']) for r in mine] == list(range(1, len(mine) + 1)), mine
        common = sorted(r['function'] for r in mine if r['total_rank'] == '')
        assert common == ['-[Controller tick:]', '-[NSRunLoop runMode:beforeDate:]', 'main'], common
    first = {r['function']: r for r in rows if r['hang'] == '1'}
    assert (first['parseHot']['self_pct'], first['parseHot']['total_pct']) == ('40.000', '40.000'), first
    second = {r['function']: r for r in rows if r['hang'] == '2'}
    palette = second['-[Palette layout]']
    assert (palette['self_samples'], palette['total_pct'], palette['total_rank']) == ('0', '40.000', '1'), palette

    # JSON: the same numbers as the report, after each hang's old fields.
    summary = json.loads(run('export', trace, '--format', 'json'))
    hangs = summary['hangs'] if 'hangs' in summary else summary['processes'][0]['hangs']
    assert len(hangs) == 2, hangs
    h1, h2 = hangs
    assert {'start', 'duration', 'severity'} <= set(h1), h1
    assert (h1['samples'], h1['breakdown'], h1['thread'], h1['commonCallers']) == (30, 'recorded', 42, 3), h1
    assert h1['callTreeRange'] == {'from': 0.11, 'to': 0.405}, h1
    assert [e['symbol'] for e in h1['topBySelf']][:1] == ['parseHot'] and len(h1['topBySelf']) == 5, h1
    assert h1['topBySelf'][0]['selfPercent'] == 40.0, h1
    assert h2['topByTotal'][0]['symbol'] == '-[Palette layout]', h2
    assert h2['topByTotal'][0]['totalPercent'] == 40.0 and h2['topByTotal'][0]['selfSamples'] == 0, h2
print('hang breakdown checks passed')
