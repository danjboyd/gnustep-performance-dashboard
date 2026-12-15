#!/usr/bin/env python3
"""Native blocked-wait stream/errno/cached-ID checks, no GNUstep dependency."""
import os
from pathlib import Path
import platform
import re
import shlex
import struct
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]


def records(path):
    data = path.read_bytes()
    offset = struct.unpack_from('<I', data, 12)[0]
    stream_flags = struct.unpack_from('<I', data, 44)[0]
    result = []
    while offset + 24 <= len(data):
        kind, flags, size, time, tid, aux = struct.unpack_from('<HHIQII', data, offset)
        assert size >= 24 and size % 8 == 0 and offset + size <= len(data)
        result.append((kind, tid, aux, data[offset + 24:offset + size]))
        offset += size
    assert offset == len(data)
    return stream_flags, result


def main():
    if platform.system() != 'Linux' or platform.machine() != 'x86_64':
        print('SKIP blocked wait full-stack checks: x86_64 Linux only')
        return
    agent = ROOT / 'Runtime/obj/libgsperf-agent.so'
    needed = subprocess.check_output(['readelf', '-d', str(agent)], text=True)
    libraries = re.findall(r'NEEDED.*\[(.*?)\]', needed)
    assert 'libc.so.6' in libraries and set(libraries) <= {'libc.so.6', 'ld-linux-x86-64.so.2'}, libraries
    cc = shlex.split(os.environ.get('CC', 'cc'))
    with tempfile.TemporaryDirectory(prefix='pd-blocked-waits-') as temporary:
        work = Path(temporary)
        launcher = work / 'deny-process-vm'
        subprocess.run(cc + ['-O2', '-Wall', '-Wextra', '-Werror', '-D_GNU_SOURCE',
            str(ROOT / 'Tests/fixtures/deny-process-vm.c'), '-o', str(launcher)], check=True)
        for fp in ('omit', 'keep'):
            for loading in ('preload', 'direct'):
                exe = work / ('wait-' + fp + '-' + loading)
                command = cc + ['-O2', '-g', '-Wall', '-Wextra', '-Werror', '-D_GNU_SOURCE',
                    '-fomit-frame-pointer' if fp == 'omit' else '-fno-omit-frame-pointer',
                    '-fno-optimize-sibling-calls', '-fno-pie', '-no-pie', '-pthread',
                    str(ROOT / 'Tests/fixtures/blocked-waits.c'), '-o', str(exe)]
                if loading == 'direct':
                    command += ['-Wl,--no-as-needed', str(agent), '-Wl,-rpath,' + str(agent.parent)]
                subprocess.run(command, check=True)
                symbols = subprocess.check_output(['nm', '-S', '-n', str(exe)], text=True)
                starts = [(int(address, 16), int(size, 16), name) for address, size, name in re.findall(r'^([0-9a-f]+) ([0-9a-f]+) T (frame\d)$', symbols, re.M)]
                for case in range(1, 9):
                    out = work / f'{fp}-{loading}-{case}'
                    out.mkdir()
                    env = dict(os.environ, GSP_OUTPUT=str(out), GSP_RECORDER_PID=str(os.getpid()),
                        GSP_CPU_SAMPLING='0', GSP_WALL_SAMPLING='0', GSP_ALLOCATIONS='0',
                        GSP_FILE_IO='0', GSP_NETWORK='0')
                    if case != 6: env['GSP_WALL_THREADS'] = 'blocked'
                    else: env.pop('GSP_WALL_THREADS', None)
                    if loading == 'preload': env['LD_PRELOAD'] = str(agent)
                    command = [str(exe), str(min(case, 5))]
                    if case == 8: command[-1] = '7'
                    if case == 7:
                        env.pop('LD_PRELOAD', None)
                        command = [str(launcher), str(agent) if loading == 'preload' else '', str(exe), '1']
                    run = subprocess.run(command, env=env, text=True,
                        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=10)
                    assert run.returncode == 0, run.stdout
                    tid = int(re.search(r'worker_tid=(\d+)', run.stdout)[1])
                    stream = next(out.glob('events-*.bin'))
                    flags, rows = records(stream)
                    stacks = {0: []}
                    for kind, _, aux, payload in rows:
                        if kind == 6:
                            count = struct.unpack_from('<I', payload)[0]
                            stacks[aux] = struct.unpack_from('<' + 'Q' * count, payload, 8)
                    waits = [struct.unpack_from('<QIIIi', payload) for kind, owner, _, payload in rows
                             if kind == 24 and owner == tid]
                    if case == 6:
                        assert not (flags & 8) and not waits
                    else:
                        assert flags & 8 and len(waits) >= 3, (flags, waits, run.stdout)
                        for duration, stack, state, wait_kind, syscall_nr in waits:
                            assert 0 < duration <= 40000000
                            frames = stacks[stack]
                            if case in (5, 7):
                                assert state == 512 and len(frames) <= 1 and syscall_nr >= 0
                            else:
                                if state == 512:
                                    assert len(frames) <= 1
                                    continue  # A wake between the proc reads is legitimately partial.
                                assert state == 256, (fp, loading, case, state, frames, [p for k, _, _, p in rows if k == 22])
                                names = {name for start, size, name in starts if any(start <= ip < start + size for ip in frames)}
                                assert len(names) == 10, (names, frames)
                        full_ids = {wait[1] for wait in waits if wait[2] == 256}
                        if case not in (5, 7):
                            assert sum(wait[2] == 256 for wait in waits) >= 3 and len(full_ids) == 1, waits
                        if case == 7:
                            diagnostics = [payload for kind, _, aux, payload in rows if kind == 22 and aux == 4]
                            assert any(b'errno 1 ' in payload for payload in diagnostics), diagnostics
                            assert any(kind == 23 for kind, _, _, _ in rows), 'Proc-state fallback must remain active'
                    if case == 8:
                        ordered = [kind for kind, owner, _, _ in rows if owner == tid]
                        assert 3 in ordered and 24 not in ordered[ordered.index(3) + 1:], ordered
                        assert 'canceled=1 mutex_released=1' in run.stdout, run.stdout
                    assert any(kind == 18 for kind, _, _, _ in rows), 'Clean end required'
                    print(f'PASS {fp}/{loading}/case{case}: {len(waits)} worker waits, result/errno unchanged')
        legacy = os.environ.get('PD_TEST_LEGACY_UNWIND_DIR')
        if legacy:
            out = work / 'legacy-partial'; out.mkdir()
            env = dict(os.environ, LD_PRELOAD=str(agent), LD_LIBRARY_PATH=legacy + ':' + os.environ.get('LD_LIBRARY_PATH', ''),
                GSP_OUTPUT=str(out), GSP_RECORDER_PID=str(os.getpid()), GSP_WALL_THREADS='blocked',
                GSP_CPU_SAMPLING='0', GSP_WALL_SAMPLING='0')
            run = subprocess.run([str(work / 'wait-omit-preload'), '1'], env=env,
                text=True, capture_output=True, timeout=10)
            assert run.returncode == 0, run
            _, rows = records(next(out.glob('events-*.bin')))
            diagnostics = [payload for kind, _, aux, payload in rows if kind == 22 and aux == 4]
            assert any(b'[abi-layout]' in p and b'errno 38 ' in p for p in diagnostics), diagnostics
            waits = [struct.unpack_from('<QIIIi', p) for kind, _, _, p in rows if kind == 24]
            assert waits and all(p[2] == 512 for p in waits), waits
            print('PASS real legacy ABI: diagnostic4 reason=abi-layout; partial capture continues')
        print('PASS 32 native captures including seccomp denial and deferred cancellation; libc-only agent; full/raw-partial/off modes and cached stack IDs')


if __name__ == '__main__':
    main()
