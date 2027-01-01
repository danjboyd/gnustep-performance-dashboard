#!/usr/bin/env python3
"""Mixed synthetic samples: selection, timer weights, old v1 compatibility."""
import platform
import plistlib
from pathlib import Path
import struct
import subprocess
import tempfile
ROOT = Path(__file__).resolve().parents[1]
CLI = ROOT / 'Tools/gstrace/obj/gstrace'
with tempfile.TemporaryDirectory(prefix='pd-report-kind-') as tmp:
    trace = Path(tmp) / 'mixed.gstrace'
    trace.mkdir()
    header = struct.pack('<8sIIIIQQIIII256s', b'GSPTRACE', 1, 312, 42, 0, 1000000000, 0, 8, 1, 1000, 10000, b'/synthetic')
    records = []
    def emit(kind, tid, aux=0, payload=b''):
        size = (24 + len(payload) + 7) & ~7
        records.append(struct.pack('<HHIQII', kind, 0, size, 1001000000, tid, aux) + payload + bytes(size - 24 - len(payload)))
    for tid, name in ((42, b'EventLoop'), (43, b'worker'), (44, b'workerPeer')):
        emit(2, tid, int(tid == 42), name + b'\0')
    for pc, name in ((0x1000, b'cpu_only'), (0x2000, b'wall_only'), (0x3000, b'other_worker')):
        emit(15, 0, payload=struct.pack('<Q', pc) + name + b'\0')
    for tid, kind, weight, pc in ((42, 1, 3, 0x1000), (43, 2, 7, 0x2000), (44, 2, 2, 0x3000)):
        emit(5, tid, kind, struct.pack('<IHHQ', 1, 0, weight, pc))
    emit(18, 42)
    (trace / 'events-42.bin').write_bytes(header + b''.join(records))
    (trace / 'Info.plist').write_bytes(plistlib.dumps({'TargetPID': 42, 'Template': 'Synthetic'}))
    def run(*args, code=0):
        p = subprocess.run([str(CLI), *map(str, args)], text=True, capture_output=True)
        assert p.returncode == code, (p.returncode, p.stdout, p.stderr)
        return p.stdout + p.stderr
    cpu = run('report', trace, 'top')
    assert 'cpu_only' in cpu and 'wall_only' not in cpu and 'other_worker' not in cpu, cpu
    # One CPU sample of weight 3: the header counts samples and gives their
    # spacing and the timer intervals they carry, as the Dashboard footer does.
    assert ('Time Profiler: 3.00 ms of CPU time in 1 sample (one per 3.00 ms, '
            'weighted by the 3 timer intervals of 1.00 ms it carries)') in cpu, cpu
    wall = run('report', trace, 'top', '--kind', 'wall', '--thread', '43', '--thread', '44')
    assert 'wall_only' in wall and 'other_worker' in wall and 'cpu_only' not in wall, wall
    assert '90' in wall and 'sampled thread wall time' in wall, wall
    one = run('report', trace, 'top', '--kind', 'wall', '--thread', '43')
    assert 'wall_only' in one and 'other_worker' not in one, one
    assert 'other_worker' in run('report', trace, 'top', '--kind', 'wall', '--thread', 'all')
    # Main is metadata, not a thread literally named "main".
    assert run('report', trace, 'top', '--thread', 'main') == run('report', trace, 'top', '--thread', '42')
    assert run('report', trace, 'top', '--thread', '00042') == run('report', trace, 'top', '--thread', '42')
    assert run('report', trace, 'top', '--thread', 'Main Thread 42') == run('report', trace, 'top', '--thread', '42')
    assert run('report', trace, 'top', '--thread', 'EventLoop') == run('report', trace, 'top', '--thread', '42')
    assert run('report', trace, 'top', '--kind', 'wall', '--thread', 'workerPeer 44') == run('report', trace, 'top', '--kind', 'wall', '--thread', '44')
    exact = run('report', trace, 'top', '--kind', 'wall', '--thread', 'worker')
    assert 'wall_only' in exact and 'other_worker' not in exact, exact
    prefix = run('report', trace, 'top', '--kind', 'wall', '--thread', 'WORKERP')
    assert 'other_worker' in prefix and 'wall_only' not in prefix, prefix
    for selector in ('no-such-thread', 'wor', '4294967296', '99999999999999999999999', ''):
        error = run('report', trace, 'top', '--thread', selector, code=2)
        assert 'Available threads:' in error and '42  Main Thread 42' in error, error
        assert '43  worker 43' in error and '44  workerPeer 44' in error, error
        if selector == 'wor': assert 'ambiguous thread selector' in error, error
    # Duplicate exact names are ambiguous too, not an implicit union.
    duplicate = (trace / 'events-42.bin').read_bytes().replace(
        b'workerPeer\0', b'worker\0' + bytes(4))
    (trace / 'events-42.bin').write_bytes(duplicate)
    assert 'ambiguous thread selector' in run('report', trace, 'top', '--thread', 'worker', code=2)
    # Restore the original fixture for remaining kind/weight assertions.
    (trace / 'events-42.bin').write_bytes(header + b''.join(records))
    for kind in ('wall-blocked', 'wall-running'):
        assert 'this trace has no blocked/running flags' in run('report', trace, 'top', '--kind', kind, code=1)
    run('report', trace, 'top', '--kind', 'wat', code=2)
    run('report', trace, 'top', '--thread', 'nope', code=2)
    run('report', trace, 'top', '--thread', 'all', '--thread', '43', code=2)
    info = run('info', trace)
    assert 'cpu 3; wall 0;' in info and 'cpu 0; wall 7;' in info and 'thread states: not recorded' in info, info
    prefix = struct.pack('<8sIIIIQQIIII256sII', b'GSPTRACE', 1, 320, 42, 0, 1000000000, 0, 8, 1, 1000, 10000, b'/synthetic', 10000, 4)
    records = []
    emit(2, 43, payload=b'worker\0')
    emit(23, 43, ord('S'), struct.pack('<QII', 1000000000, 80, 0))
    emit(23, 43, ord('R'), struct.pack('<QII', 1000000000, 20, 0))
    emit(22, 42, 3, b'Thread-state polling disabled: errno 24 (Too many open files).\0')
    emit(18, 42)
    (trace / 'events-42.bin').write_bytes(prefix + b''.join(records))
    info = run('info', trace)
    assert 'disabled at 0.001s' in info and 'errno 24 (Too many open files)' in info, info
    assert '100 polls' in info and 'S 80.0%' in info and 'runnable) 20.0%' in info, info
    assert 'no /proc' not in info, info
    # New records coexist with legacy CPU/main-wall samples. Exact elapsed
    # weights and PARTIAL labels must not leak into CPU or Hangs views.
    records = []
    header = struct.pack('<8sIIIIQQIIII256sII', b'GSPTRACE', 1, 320, 42, 0,
        1000000000, 0, 8, 25, 2000, 10000, b'/synthetic', 10000, 4)
    emit(2, 42, 1, b'main\0')
    emit(2, 43, 0, b'worker\0')
    for pc, name in ((0x1000, b'cpu_only'), (0x2000, b'wall_only'),
                     (0x3000, b'blocked_full'), (0x4000, b'partial_pc')):
        emit(15, 0, payload=struct.pack('<Q', pc) + name + b'\0')
    emit(5, 42, 1, struct.pack('<IHHQ', 1, 0, 3, 0x1000))
    emit(5, 42, 2, struct.pack('<IHHQ', 1, 0, 7, 0x2000))
    emit(24, 43, payload=struct.pack('<QIIIi', 12345678, 1, 257, 1, -1))
    emit(24, 43, payload=struct.pack('<QIIIi', 9876543, 2, 512, 0, 7))
    emit(6, 0, 1, struct.pack('<IHHQ', 1, 0, 0, 0x3000))
    emit(6, 0, 2, struct.pack('<IHHQ', 1, 0, 0, 0x4000))
    emit(18, 42)
    (trace / 'events-42.bin').write_bytes(header + b''.join(records))
    cpu = run('report', trace, 'top')
    assert 'cpu_only' in cpu and 'blocked_full' not in cpu and 'partial_pc' not in cpu, cpu
    blocked = run('report', trace, 'calltree', '--kind', 'wall-blocked', '--thread', 'worker')
    assert 'blocked_full' in blocked and '[partial leaf] partial_pc (syscall 7)' in blocked, blocked
    assert '12.35 ms' in blocked and '9.88 ms' in blocked, blocked
    assert 'cpu_only' not in blocked and 'wall_only' not in blocked, blocked
    running = run('report', trace, 'top', '--kind', 'wall-running')
    assert '6.0' in running and 'recorded CPU interval' in running and 'cpu_only' in running, running
    assert 'wall_only' not in running and 'partial_pc' not in running, running
    info = run('info', trace)
    assert ('CPU samples: 1 (6.00 ms CPU; one per 6.00 ms, '
            'weighted by the 3 timer intervals of 2.00 ms it carries)') in info, info
    assert 'partial leaves' in info, info
    assert 'blocked unwind budget: 4 new walks/pass' in info, info
    stream = trace / 'events-42.bin'
    data = bytearray(stream.read_bytes())
    struct.pack_into('<I', data, 316, 0)
    stream.write_bytes(data)
    assert 'blocked unwind budget: 0 new walks/pass' in run('info', trace)
    struct.pack_into('<I', data, 44, 9)  # Historical blocked trace: no budget presence flag.
    struct.pack_into('<I', data, 316, 4)  # Ignore suffix bytes without that flag.
    stream.write_bytes(data)
    assert 'blocked unwind budget: not recorded' in run('info', trace)
    run('record', '--wall-threads', 'all', '--launch', '/bin/true', code=2)
    run('record', '--wall-threads', 'blocked', '--attach', '1', code=2)
    # Full blocked caller unwinding is implemented only on Linux x86_64.
    # Keep the synthetic reader/report and CLI argument checks above portable.
    if platform.system() == 'Linux' and platform.machine() == 'x86_64':
        native = Path(tmp) / 'real-wait'
        subprocess.run(['cc', '-O2', '-g', '-D_GNU_SOURCE', '-fno-pie', '-no-pie',
            '-pthread', str(ROOT / 'Tests/fixtures/blocked-waits.c'), '-o', str(native)], check=True)
        recorded = Path(tmp) / 'recorded.gstrace'
        run('record', '--wall-threads', 'blocked', '--output', recorded, '--launch', native, '1')
        report = run('report', recorded, 'calltree', '--kind', 'wall-blocked', '--depth', '24')
        assert 'Full blocked caller stacks' in report and 'frame9' in report, report
        assert 'blocked wall:' in run('info', recorded)
        assert 'blocked unwind budget: 16 new walks/pass' in run('info', recorded)
    else:
        print('Real blocked CLI capture skipped (requires Linux x86_64)')
print('Report kind/thread checks passed (legacy, exact weights and partial labels)')
