#!/usr/bin/env python3
"""Force wake/reblock, siglongjmp, exit and cancellation during remote walks."""
import os
from pathlib import Path
import platform
import re
import shlex
import struct
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]


def stream(path):
    data = path.read_bytes()
    offset = struct.unpack_from('<I', data, 12)[0]
    rows = []
    while offset + 24 <= len(data):
        kind, flags, size, time, tid, aux = struct.unpack_from('<HHIQII', data, offset)
        assert size >= 24 and size % 8 == 0 and offset + size <= len(data)
        rows.append((kind, time, tid, aux, data[offset + 24:offset + size]))
        offset += size
    assert offset == len(data)
    return rows


def main():
    if (platform.system(), platform.machine()) != ('Linux', 'x86_64'):
        print('SKIP blocked race checks: x86_64 Linux only')
        sys.exit(77)
    cc = shlex.split(os.environ.get('CC', 'cc'))
    not_exercised = []
    with tempfile.TemporaryDirectory(prefix='pd-blocked-races-') as temporary:
        work = Path(temporary)
        agent = work / 'agent.so'
        makefile = (ROOT / 'Runtime/GNUmakefile').read_text().replace('\\\n', '')
        sources = re.search(r'^AGENT_SRCS = (.*)$', makefile, re.M)[1].split()
        subprocess.run(cc + ['-O2', '-g', '-std=gnu11', '-D_GNU_SOURCE', '-DGSP_REMOTE_TEST',
            '-fPIC', '-fvisibility=hidden', '-fno-omit-frame-pointer', '-shared', '-Wl,-z,nodelete',
            '-I' + str(ROOT / 'Runtime/include'), '-o', str(agent)] +
            [str(ROOT / 'Runtime' / source) for source in sources] + ['-ldl', '-pthread', '-lrt'], check=True)
        for fp in ('omit', 'keep'):
            exe = work / ('races-' + fp)
            subprocess.run(cc + ['-O2', '-g', '-Wall', '-Wextra', '-Werror', '-D_GNU_SOURCE',
                '-fomit-frame-pointer' if fp == 'omit' else '-fno-omit-frame-pointer',
                '-fno-optimize-sibling-calls', '-fno-pie', '-no-pie', '-rdynamic', '-pthread',
                str(ROOT / 'Tests/fixtures/blocked-races.c'), '-ldl', '-o', str(exe)], check=True)
            nm = subprocess.check_output(['nm', '-S', '-n', str(exe)], text=True)
            markers = {name: (int(start, 16), int(size, 16)) for start, size, name in
                re.findall(r'^([0-9a-f]+) ([0-9a-f]+) T (wait_[ab])$', nm, re.M)}
            stress = work / ('generation-' + fp)
            subprocess.run(cc + ['-O2', '-g', '-Wall', '-Wextra', '-Werror', '-D_GNU_SOURCE',
                '-pthread', str(ROOT / 'Tests/fixtures/blocked-generation.c'), '-ldl', '-o', str(stress)], check=True)
            for mode in range(1, 10):
                out = work / f'{fp}-{mode}'; out.mkdir()
                env = dict(os.environ, LD_PRELOAD=str(agent), GSP_OUTPUT=str(out),
                    GSP_RECORDER_PID=str(os.getpid()), GSP_WALL_THREADS='blocked',
                    GSP_CPU_SAMPLING='0', GSP_WALL_SAMPLING='0', GSP_ALLOCATIONS='0',
                    GSP_FILE_IO='0', GSP_NETWORK='0')
                if mode == 8: env['GSP_BLOCKED_UNWIND_BUDGET'] = '0'
                run = subprocess.run([str(stress)] if mode == 6 else [str(exe), str(mode)], env=env, text=True,
                    capture_output=True, timeout=15)
                if mode == 6 and run.returncode == 77:
                    # The invalidator never ran inside a wait before the deadline
                    # (saturated host): the race was not exercised.  A skip, not a pass.
                    count = re.search(r'invalidated=(\d+)', run.stdout)[1]
                    not_exercised.append(f'{fp}/mode6 (invalidated={count} of 10 before the 5 s deadline)')
                    print(f'SKIP {fp}/mode6: generation race not exercised, invalidated={count}')
                    continue
                assert run.returncode == 0, (mode, run.returncode, run.stdout, run.stderr)
                if mode == 6:
                    tid = int(re.search(r'tid=(\d+)', run.stdout)[1]); fired = 0
                    assert int(re.search(r'invalidated=(\d+)', run.stdout)[1]) >= 10
                else:
                    tid, _, fired = map(int, re.search(r'tid=(\d+) mode=(\d+) fired=(\d+)', run.stdout).groups())
                intervals = [tuple(map(int, row)) for row in re.findall(r'interval=(\d+),(\d+),(\d+)', run.stdout)]
                path = next(out.glob('events-*.bin'))
                header = path.read_bytes()[:320]
                assert struct.unpack_from('<I', header, 44)[0] & 16
                assert struct.unpack_from('<I', header, 316)[0] == (0 if mode == 8 else 16)
                rows = stream(path)
                stacks = {0: ()}
                for kind, _, _, aux, payload in rows:
                    if kind == 6:
                        count = struct.unpack_from('<I', payload)[0]
                        stacks[aux] = struct.unpack_from('<' + 'Q' * count, payload, 8)
                full = {1: 0, 2: 0, 3: 0}; partial = {1: 0, 2: 0, 3: 0}
                for kind, time, owner, _, payload in rows:
                    if kind != 24 or owner != tid:
                        continue
                    duration, stack, flags, wait, nr = struct.unpack_from('<QIIIi', payload)
                    assert 0 < duration <= 40000000
                    matching = [k for k, begin, end in intervals if begin <= time <= end]
                    if flags == 512:
                        assert len(stacks[stack]) <= 1
                        for k in matching: partial[k] += 1
                        continue
                    assert flags in (256, 257) and len(matching) == 1, (mode, time, matching, intervals)
                    if mode == 7:
                        assert flags == 257 and len(stacks[stack]) == 128, (flags, len(stacks[stack]))
                    k = matching[0]
                    assert k != 3, 'A shallow raw wait after siglongjmp must never be FULL'
                    names = {name for name, (start, size) in markers.items()
                        if any(start <= ip < start + size for ip in stacks[stack])}
                    assert names == {'wait_a' if k == 1 else 'wait_b'}, (mode, k, names)
                    full[k] += 1
                assert any(kind == 18 for kind, *_ in rows), 'clean end required'
                if mode != 6:
                    assert any(kind == 3 and owner == tid for kind, _, owner, *_ in rows), 'worker exit required'
                if mode == 1:
                    assert fired == 1 and min(full[1], full[2]) >= 3, (full, run.stdout)
                elif mode == 2:
                    assert full[1] >= 3 and full[2] >= 3 and partial[3] >= 3, (full, partial, run.stdout)
                elif mode == 3:
                    assert fired == 1 and not any(full.values()), (full, run.stdout)
                elif mode in (4, 7):
                    assert full[2] >= 3, (full, run.stdout)
                elif mode == 9:
                    assert fired == 1 and full[1] == 0 and partial[1] >= 1 and full[2] >= 3, (full, partial, run.stdout)
                    diagnostics = [p for k, _, _, aux, p in rows if k == 22 and aux == 5]
                    assert any(re.search(rb'generation_downgraded=[1-9][0-9]*;', p) for p in diagnostics), diagnostics
                elif mode == 8:
                    assert not any(full.values()) and partial[2] >= 3, (full, partial)
                    diagnostics = [p for k, _, _, aux, p in rows if k == 22 and aux == 5]
                    assert any(re.search(rb'limit=0 attempted=0 skipped=[1-9][0-9]*;', p) for p in diagnostics), diagnostics
                elif mode == 6:
                    assert partial[3] >= 3 and not full[3], (full, partial, run.stdout)
                else:
                    assert fired == 1 and full[1] == 0 and full[2] >= 3 and partial[3] >= 3, (full, partial, run.stdout)
                print(f'PASS {fp}/mode{mode}: FULL={full}, PARTIAL={partial}; every FULL matches the live wait stack')
    if not_exercised:
        print('NOT EXERCISED: ' + '; '.join(not_exercised))
        sys.exit(77)


if __name__ == '__main__':
    main()
