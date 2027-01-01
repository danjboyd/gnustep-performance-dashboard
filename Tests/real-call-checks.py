#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""The agent's real calls are charged to the target; its own work is overhead.

From v0.1.19 every interposer marks the call it forwards to (the real malloc,
write, pthread_mutex_lock and so on): a CPU sample taken inside that call has
the gsp_real_call marker at frame 1 and the interposer's caller at frame 2,
and readers keep the real call's frames under the caller. A sample anywhere
else in the agent (its bookkeeping, its unwinding, or the allocator and
timed I/O bookkeeping that the gsp_agent_work marker labels) is recording
overhead.

Checks, none of them timing marks:
1. The agent exports exactly the interposers in INTERPOSERS below, so a new
   interposer cannot arrive without a decision about its real call.
2. overhead-mix with time-profiler + allocations, release agent:
   - M1: libunwind self in the report under 1% of CPU time;
   - M2: at least 99% of raw samples with a libunwind leaf carry an agent
     frame within frames 1-6, n >= 100;
   - at least 99% of raw samples with the marker at frame 1 resolve, at the
     first frame after the agent's, to alloc_loop, n >= 50 (a 4 s run
     sampled every 250 us, as the real allocator is a small part of it).
   Sample counts are weighted (a sample's weight counts missed ticks).
3. io-mix with time-profiler + file-activity, release agent and a control
   agent rebuilt with the test-only GSP_TEST_NO_REAL_CALL_FRAME switch:
   - raw samples with a libc leaf in the write interposer's work: its real
     call (gsp_real_call at frame 1, the write interposer at frame 2), its
     labelled bookkeeping (gsp_agent_work at frame 1, io_loop at frame 2:
     the clock reads and errno save and restore around the real call) and
     anything still unlabelled (the write interposer at frame 1). At least
     95% are marked or labelled (release), with n >= 100 marked real calls;
   - the control agent leaves io_loop under half the share it has with
     File Activity off, so the fixture still reaches the case.
   io_loop's share with File Activity off and on is printed for information;
   the 10-run measurement script, not make check, judges it.
x86_64 only, like the allocation unwinding this accounts for.
"""
import bisect
import os
from pathlib import Path
import re
import shlex
import shutil
import struct
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / 'Tests/out/real-call'
OUT.mkdir(parents=True, exist_ok=True)
out = Path(tempfile.mkdtemp(prefix='run-', dir=OUT))
print('Artifacts:', out, flush=True)
GSTRACE = str(ROOT / 'Tools/gstrace/obj/gstrace')
AGENT = ROOT / 'Runtime/obj/libgsperf-agent.so'

# Every exported interposer and the call it marks.  The exit family does not
# return, so it has no marker: it flushes the recording and leaves.
ALLOC = 'the real allocator (__libc_* or the next definition)'
IO = 'the real libc function (next definition)'
WAIT = 'the real wait (next definition)'
OBJC = 'the real runtime function (next definition)'
INTERPOSERS = {
    **{n: ALLOC for n in ('malloc', 'calloc', 'realloc', 'reallocarray', 'free', 'memalign',
                          'posix_memalign', 'aligned_alloc', 'valloc', 'pvalloc')},
    **{n: IO for n in ('open', 'open64', 'openat', 'openat64', '__open_2', '__open64_2',
                       '__openat_2', 'creat', 'close', 'dup', 'dup2', 'dup3', 'read', '__read_chk',
                       'readv', 'pread', 'pread64', '__pread_chk', '__pread64_chk', 'write',
                       'writev', 'pwrite', 'pwrite64', 'fsync', 'fdatasync', 'fopen', 'fopen64',
                       'fclose', 'fread', 'fwrite', 'socket', 'connect', 'accept', 'accept4',
                       'send', 'sendto', 'sendmsg', 'recv', '__recv_chk', 'recvfrom',
                       '__recvfrom_chk', 'recvmsg')},
    **{n: WAIT for n in ('poll', 'ppoll', 'select', 'pselect', 'epoll_wait', 'epoll_pwait',
                         'nanosleep', 'clock_nanosleep', 'usleep', 'waitpid', 'sem_wait',
                         'sem_timedwait', 'pthread_cond_wait', 'pthread_cond_timedwait')},
    'pthread_mutex_lock': 'the real lock (and its trylock probe); spinning in it is app time',
    'pthread_create': 'the real pthread_create',
    **{n: OBJC for n in ('class_createInstance', 'objc_alloc', 'objc_allocWithZone',
                         'objc_alloc_init', 'objc_retain', 'objc_release', 'objc_autorelease',
                         'GSLogZombie')},
    **{n: 'none: does not return' for n in ('exit', '_exit', '_Exit')},
}


def run(command, **kwargs):
    return subprocess.run(command, check=True, timeout=180, **kwargs)


def symbols(path, dynamic=False):
    args = ['nm', '--defined-only'] + (['-D'] if dynamic else []) + [str(path)]
    table = []
    for line in run(args, capture_output=True, text=True).stdout.splitlines():
        parts = line.split(None, 2)
        if len(parts) == 3 and parts[1] in 'tTwWi':
            table.append((int(parts[0], 16), parts[2]))
    table.sort()
    return table


failures = []

# 1. The interposer list.
# gsp_real_call is the marker, exported so a stripped agent keeps it (see 4.).
markers = {'gsp_real_call'}
dynamic = {name for _, name in symbols(AGENT, dynamic=True)}
if not markers <= dynamic:
    failures.append('agent does not export the marker(s) %s' % sorted(markers - dynamic))
exported = {name for name in dynamic if not name.startswith('gsp_agent_')} - markers
if exported != set(INTERPOSERS):
    failures.append('agent exports differ from the interposer table: new %s, gone %s'
                    % (sorted(exported - set(INTERPOSERS)), sorted(set(INTERPOSERS) - exported)))
print('interposers: %d exported, %d in the table' % (len(exported), len(INTERPOSERS)))

# The control agent: the release agent's objects with gsp_unwind.c rebuilt
# under the test-only switch.  Never a release build.
printed = run(['make', '-s', '--no-print-directory', '-C', str(ROOT / 'Runtime'), 'print-agent-flags'],
              capture_output=True, text=True).stdout
build = dict(line.split('=', 1) for line in printed.splitlines() if '=' in line)
cc = shlex.split(build['CC'])
unwind_obj = out / 'gsp_unwind-no-real-call.o'
run([*cc, *shlex.split(build['CFLAGS']), '-DGSP_TEST_NO_REAL_CALL_FRAME', '-c', 'gsp_unwind.c',
     '-o', str(unwind_obj)], cwd=str(ROOT / 'Runtime'))
objects = [str(p) for p in sorted((ROOT / 'Runtime/obj').glob('gsp_*.o'))
           if p.name not in ('gsp_signpost_api.o', 'gsp_unwind.o')]
control = out / 'libgsperf-agent-no-real-call.so'
run([*cc, '-shared', *objects, str(unwind_obj), '-o', str(control), *shlex.split(build['LDFLAGS'])])
fixtures = {}
for name in ('overhead-mix', 'io-mix'):
    fixtures[name] = out / name
    run([*cc, '-O2', '-g', '-fno-omit-frame-pointer', str(ROOT / 'Tests/fixtures' / (name + '.c')),
         '-o', str(fixtures[name])])


def record(name, target, args, instruments, agent=None, interval=None, legacy_control=False):
    trace = out / (name + '.gstrace')
    env = dict(os.environ)
    if agent:
        env['GSP_AGENT_PATH'] = str(agent)
    command = [GSTRACE, 'record', '--output', str(trace)]
    for instrument in instruments:
        command += ['--instrument', instrument]
    if interval:
        command += ['--sample-interval', interval]
    result = subprocess.run(command + ['--launch', str(target), *args], env=env,
                            capture_output=True, text=True, timeout=180)
    (out / (name + '.log')).write_text(result.stdout + result.stderr)
    assert result.returncode == 0, result.stderr
    if legacy_control:
        assert agent == control, 'legacy mode is only for the disabled-marker control'
        # This negative control measures the pre-attribution reader's reliance
        # on physical real-call markers. Capable readers deliberately retain
        # unmarked calls rather than guessing from an available agent file.
        # Clear only the capability in the disposable control trace; release
        # recordings and their native portability checks stay untouched.
        for stream in trace.glob('events-*.bin'):
            data = bytearray(stream.read_bytes())
            flags_offset = struct.calcsize('<8sIIIIQQI')
            flags = struct.unpack_from('<I', data, flags_offset)[0]
            assert flags & 128
            struct.pack_into('<I', data, flags_offset, flags & ~128)
            stream.write_bytes(data)
        print('negative control: legacy stream without persisted sample attribution')
    if agent is None and len(instruments) > 1:
        run([sys.executable, str(ROOT / 'Tests/sample-attribution-checks.py'),
             '--gstrace', GSTRACE, '--trace', str(trace), '--require-overhead'])
    top = run([GSTRACE, 'report', str(trace), 'top', '--limit', '1000'],
              capture_output=True, text=True).stdout
    (out / (name + '-top.txt')).write_text(top)
    return trace, top


ROW = re.compile(r'^\s*([\d.]+) (s|ms|µs|ns)\s+[\d.]+%\s+([\d.]+) (s|ms|µs|ns)\s+(.*?)\s+\(([^)]*)\)\s*$',
                 re.M)
MARKER_N = 50
UNIT = {'s': 1e3, 'ms': 1.0, 'µs': 1e-3, 'ns': 1e-6}


def report(top):
    """CPU ms in the header, and {(name, image): (self ms, total ms)}."""
    header = re.search(r'Time Profiler: ([\d.]+) (s|ms) of CPU time', top)
    cpu = float(header[1]) * UNIT[header[2]]
    rows = {}
    for m in ROW.finditer(top):
        rows[(m[5], m[6])] = (float(m[1]) * UNIT[m[2]], float(m[3]) * UNIT[m[4]])
    return cpu, rows


def share(top, prefix):
    """A function's total time as a share of CPU time outside the overhead."""
    cpu, rows = report(top)
    overhead = sum(s for (name, _), (s, _) in rows.items() if name == '<Recording Overhead>')
    total = sum(t for (name, _), (_, t) in rows.items() if name.split('.')[0] == prefix)
    return 100.0 * total / max(cpu - overhead, 1e-9)


REC = struct.Struct('<HHIQII')


def raw_samples(trace):
    images, samples = [], []
    for stream in trace.glob('events-*.bin'):
        data = stream.read_bytes()
        off = struct.unpack_from('<I', data, 12)[0]
        while off + REC.size <= len(data):
            kind, _, size, _, _, aux = REC.unpack_from(data, off)
            if size < REC.size or off + size > len(data):
                break
            p = off + REC.size
            if kind == 4:
                base, start, end = struct.unpack_from('<QQQ', data, p)
                path = data[p + 24:off + size].split(b'\0', 1)[0].decode(errors='replace')
                images.append((start, end, base, path))
            elif kind == 5 and aux == 1:
                count, kernel, weight = struct.unpack_from('<IHH', data, p)
                samples.append((struct.unpack_from('<%dQ' % count, data, p + 8)[kernel:], weight or 1))
            off += size
    return images, samples


class Namer:
    def __init__(self, images):
        self.images = images
        self.tables = {}

    def image(self, address):
        for start, end, base, path in self.images:
            if start <= address < end:
                return base, path
        return None, None

    def name(self, address, index):
        """(image file name, symbol or None); callers are looked up at address - 1."""
        a = address if index == 0 else address - 1
        base, path = self.image(a)
        if path is None:
            return None, None
        short = Path(path).name
        if not os.path.exists(path):
            return short, None
        if path not in self.tables:
            # A stripped library (libc) has only its dynamic symbols.
            self.tables[path] = symbols(path) or symbols(path, dynamic=True)
        table = self.tables[path]
        i = bisect.bisect_right(table, (a - base, '\U0010ffff')) - 1
        return short, table[i][1] if i >= 0 else None


def is_agent(image):
    return image is not None and image.startswith('libgsperf-agent')


# 2. Allocations on overhead-mix.
# Sampled every 250 us for 4 s: the real allocator is a small part of the
# run, and the trace's size is set by the allocations, not the samples.  At
# 2 s the marker sample count ranged 48-186 over repeats, too close to 50.
trace, top = record('alloc', fixtures['overhead-mix'], ['4', '400'], ['time-profiler', 'allocations'],
                    interval='250us')
cpu, rows = report(top)
m1 = 100.0 * sum(s for (_, image), (s, _) in rows.items() if image.startswith('libunwind')) / cpu
images, samples = raw_samples(trace)
namer = Namer(images)
leaf_unwind = marked = 0
marked_samples = to_alloc_loop = 0
for frames, weight in samples:
    if not frames:
        continue
    names = [namer.name(a, i) for i, a in enumerate(frames[:8])]
    if names[0][0] and names[0][0].startswith('libunwind'):
        leaf_unwind += weight
        marked += weight * any(is_agent(image) for image, _ in names[1:7])
    if len(names) > 2 and is_agent(names[1][0]) and names[1][1] == 'gsp_real_call':
        marked_samples += weight
        caller = next((sym for image, sym in names[2:] if not is_agent(image)), None)
        to_alloc_loop += weight * (caller is not None and caller.split('.')[0] == 'alloc_loop')
shutil.rmtree(trace)   # large; the top table and log stay
m2 = 100.0 * marked / max(leaf_unwind, 1)
resolved = 100.0 * to_alloc_loop / max(marked_samples, 1)
print('allocations: M1 libunwind self %.2f%%; M2 %d/%d = %.1f%%; marker to alloc_loop %d/%d = %.1f%%'
      % (m1, marked, leaf_unwind, m2, to_alloc_loop, marked_samples, resolved))
if m1 >= 1.0:
    failures.append('M1: libunwind self %.2f%% (limit 1%%)' % m1)
if leaf_unwind < 100 or m2 < 99.0:
    failures.append('M2: %d/%d libunwind-leaf samples carry an agent frame (need 99%%, n >= 100)'
                    % (marked, leaf_unwind))
if marked_samples < MARKER_N or resolved < 99.0:
    failures.append('marker samples: %d/%d resolve to alloc_loop (need 99%%, n >= 50)'
                    % (to_alloc_loop, marked_samples))

# 3. File Activity on io-mix.
_, off_top = record('io-off', fixtures['io-mix'], ['2'], ['time-profiler'])
trace, on_top = record('io-on', fixtures['io-mix'], ['2'], ['time-profiler', 'file-activity'])
images, samples = raw_samples(trace)
namer = Namer(images)
direct_marked = labelled = unlabelled = 0
for frames, weight in samples:
    if len(frames) < 3:
        continue
    if namer.name(frames[0], 0)[0] != 'libc.so.6':
        continue
    one, two = namer.name(frames[1], 1), namer.name(frames[2], 2)
    if is_agent(one[0]) and one[1] == 'write':
        unlabelled += weight
    elif is_agent(one[0]) and one[1] == 'gsp_real_call' and is_agent(two[0]) and two[1] == 'write':
        direct_marked += weight
    elif (is_agent(one[0]) and one[1] == 'gsp_agent_work' and not is_agent(two[0])
          and (two[1] or '').split('.')[0] == 'io_loop'):
        labelled += weight
direct = direct_marked + labelled + unlabelled
shutil.rmtree(trace)
trace, control_top = record('io-control', fixtures['io-mix'], ['2'], ['time-profiler', 'file-activity'],
                            agent=control, legacy_control=True)
shutil.rmtree(trace)
io_off, io_on, io_control = (share(t, 'io_loop') for t in (off_top, on_top, control_top))
coverage = 100.0 * (direct_marked + labelled) / max(direct, 1)
print('file activity: write real calls marked %d, bookkeeping labelled %d, unlabelled %d: '
      '%d/%d = %.1f%%; io_loop share off %.1f%%, on %.1f%%, control %.1f%%'
      % (direct_marked, labelled, unlabelled, direct_marked + labelled, direct, coverage,
         io_off, io_on, io_control))
if direct_marked < 100 or coverage < 95.0:
    failures.append('write: %d/%d libc-leaf samples in the interposer\'s work are marked or '
                    'labelled (need 95%%, n >= 100 marked real calls)'
                    % (direct_marked + labelled, direct))
if io_control >= 0.5 * io_off:
    failures.append('control agent keeps io_loop at %.1f%% (off %.1f%%): the fixture no longer '
                    'reaches the unmarked real-call case' % (io_control, io_off))

# 4. A stripped agent, as packaged.  Readers find the gsp_real_call marker
# by name; a stripped agent keeps only .dynsym, so the marker must be there,
# or every recording made with the packaged agent falls back to the earlier
# rule and shows no recording overhead.
stripped = out / 'stripped' / 'libgsperf-agent.so'
stripped.parent.mkdir()
run(['strip', '--strip-all', '-o', str(stripped), str(AGENT)])
trace, stripped_top = record('io-stripped', fixtures['io-mix'], ['2'], ['time-profiler', 'file-activity'],
                             agent=stripped)
shutil.rmtree(trace)


def overhead(top):
    return sum(s for (name, _), (s, _) in report(top)[1].items() if name == '<Recording Overhead>')


print('stripped agent: recording overhead %.1f ms (unstripped %.1f ms)' % (overhead(stripped_top), overhead(on_top)))
if overhead(on_top) <= 0 or overhead(stripped_top) <= 0:
    failures.append('stripped agent: no recording overhead (%.1f ms; unstripped %.1f ms): readers do not '
                    'find the gsp_real_call marker without .symtab' % (overhead(stripped_top), overhead(on_top)))

for failure in failures:
    print('FAIL:', failure)
sys.exit(1 if failures else 0)
