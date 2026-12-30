#!/usr/bin/env python3
"""The hangs report breaks each hang down by every sample inside it.

A synthetic recording has one 300 ms hang on the main thread: 120 ms in one
function and the other 180 ms spread over six, all under one caller.  Its
most common stack stands for 12 of the 30 samples, so the report must give
each function's share of the hang, say that the stack it shows is one stack
and how many samples it covers, and print a calltree command whose range
holds exactly the hang's samples.
"""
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
             0x4000: '-[Controller tick:]', 0x5000: 'parseHot'}
    spread = [0x6000 + 0x1000 * i for i in range(6)]
    for i, pc in enumerate(spread):
        names[pc] = 'format%d' % i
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
    emit(18, 42, time=t)
    (trace / 'events-42.bin').write_bytes(header + b''.join(records))
    (trace / 'Info.plist').write_bytes(plistlib.dumps({'TargetPID': 42, 'Template': 'Synthetic'}))

    def run(*args, code=0):
        p = subprocess.run([str(CLI), *map(str, args)], text=True, capture_output=True)
        assert p.returncode == code, (p.returncode, p.stdout, p.stderr)
        return p.stdout

    out = run('report', trace, 'hangs')
    print(out)
    lines = out.splitlines()
    assert lines[0] == '1 hang(s) of 250 ms or longer', out
    assert 'Microhang at 0.110s, 300.00 ms' in out, out
    assert '  30 main-thread sample(s) in the hang; top functions, share of the hang:' in out, out

    def row(symbol, text=out):
        table = text.split('  Call tree of the hang: ')[0].splitlines()
        found = [l for l in table if l.endswith('  %s  (?)' % symbol)]
        assert len(found) == 1, (symbol, text)
        return found[0].split()

    # Self time and share, then total time and share.
    assert row('parseHot')[:6] == ['120.00', 'ms', '40.0%', '120.00', 'ms', '40.0%'], out
    for i in range(4):
        assert row('format%d' % i)[:6] == ['30.00', 'ms', '10.0%', '30.00', 'ms', '10.0%'], out
    # Five rows by default, by self time and then name: parseHot and four
    # formatters; the rest (format5, the tick, the run loop, main) counted.
    assert '    ... 5 more (--limit n shows more)' in out, out
    assert 'format5' not in out.split('Call tree')[0], out
    assert 'epoll_wait' not in out.split('Call tree')[0], out
    assert '  Most common single stack (12 of 30 samples):' in out, out
    stack = out.split('Most common single stack (12 of 30 samples):\n')[1].splitlines()
    assert stack[0].strip() == 'parseHot  (?)' and stack[1].strip() == '-[Controller tick:]  (?)', out

    cmd = [l for l in lines if l.startswith('  Call tree of the hang: ')]
    assert len(cmd) == 1, out
    text = cmd[0][len('  Call tree of the hang: '):]
    assert text.startswith("gstrace report '%s' calltree --kind wall --thread 42 --range " % trace), text
    argv = shlex.split(text)
    assert argv[2] == str(trace), argv
    assert argv[-1] == '0.110000-0.405000', argv
    tree = run(*argv[1:])
    print(tree)
    # Exactly the hang's 30 samples: no run-loop wait, no other thread.
    assert 'Wall samples: 300.00 ms of sampled thread wall time' in tree, tree
    assert 'epoll_wait' not in tree and 'worker' not in tree, tree

    more = run('report', trace, 'hangs', '--limit', '10')
    assert 'more (--limit n shows more)' not in more, more
    assert row('format5', more)[:3] == ['30.00', 'ms', '10.0%'], more
    # The caller every sample passes through: no self time, all of the hang.
    assert row('-[Controller tick:]', more)[:6] == ['0.00', 'µs', '0.0%', '300.00', 'ms', '100.0%'], more
print('hang breakdown checks passed')
