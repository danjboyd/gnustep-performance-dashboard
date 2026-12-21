#!/usr/bin/env python3
"""Hook stacks name their callers: allocations, file and network I/O, and
refcount history, recorded through the agent.

    hook-stack-checks.py OUT [--repeat N]

Records Tests/fixtures/hookstacks.c (built with frame records) with the
allocations, file-activity and network instruments, and requires, in each
recording: a complete capture; at least 800 allocation events (the fixture
makes 400 allocations and frees them); allocation stacks through
hook_alloc_site, including the threads' through hook_thread_site, which
allocate the moment they start; the file write under hook_file_site; the
loopback traffic under hook_net_site; and no allocator frame-pointer
fallback (the info line is printed, so the counter is visible).  It also
records OUT/objcwork (run.sh builds it) in zombie mode and requires the
refcount history's Malloc and Release under main.  Each check prints the
stack line it matched.

Agents: the native agent always.  On x86_64 also an agent built with the
test-only GSP_TEST_HERE_FP, the AArch64 hook policy: a proxy for the
walker's logic, not ARM qualification.  On aarch64 the native agent is that
policy.

--repeat N records the hook fixture N times with the native agent (the
aarch64 CI job's bounded hook stress): any crash, timeout, incomplete
capture or missing stack fails, with no retry.  It prints the agent's
SHA-256, the count and the wall time.
"""
import hashlib
import os
import platform
import re
import shlex
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
GSTRACE = str(ROOT / 'Tools/gstrace/obj/gstrace')
NATIVE_AGENT = ROOT / 'Runtime/obj/libgsperf-agent.so'
failures = []


def run(command, timeout=120, **kwargs):
    return subprocess.run([str(c) for c in command], capture_output=True, text=True,
                          timeout=timeout, **kwargs)


def build_proxy_agent(work):
    printed = run(['make', '-s', '--no-print-directory', '-C', ROOT / 'Runtime', 'print-agent-flags']).stdout
    build = dict(line.split('=', 1) for line in printed.splitlines() if '=' in line)
    cc = shlex.split(build['CC'])
    obj = work / 'gsp_unwind-here-fp.o'
    r = run([*cc, *shlex.split(build['CFLAGS']), '-DGSP_TEST_HERE_FP', '-c', 'gsp_unwind.c', '-o', obj],
            cwd=str(ROOT / 'Runtime'))
    if r.returncode:
        raise SystemExit('proxy agent build failed: ' + r.stderr[-800:])
    objects = [p for p in sorted((ROOT / 'Runtime/obj').glob('gsp_*.o'))
               if p.name not in ('gsp_signpost_api.o', 'gsp_unwind.o')]
    agent = work / 'libgsperf-agent-here-fp.so'
    r = run([*cc, '-shared', *objects, obj, '-o', agent, *shlex.split(build['LDFLAGS'])])
    if r.returncode:
        raise SystemExit('proxy agent link failed: ' + r.stderr[-800:])
    return agent


def first_line(text, pattern):
    for line in text.splitlines():
        if re.search(pattern, line):
            return line.strip()
    return None


def report(trace, *args):
    return run([GSTRACE, 'report', trace, *args]).stdout


def record_hooks(label, agent, fixture, work, index=0, quiet=False):
    """One recording; returns the list of failures (empty when it passes)."""
    problems = []
    trace = work / ('%s-%d.gstrace' % (label, index))
    home = Path(tempfile.mkdtemp(prefix='home-', dir=work))
    env = dict(os.environ, GSP_AGENT_PATH=str(agent), HOME=str(home))
    r = run([GSTRACE, 'record', '--output', trace, '--instrument', 'allocations', '--instrument', 'file-activity',
             '--instrument', 'network', '--launch', fixture, work], env=env, timeout=120)
    log = r.stdout + r.stderr
    if r.returncode != 0 or 'hookstacks done' not in log or 'terminated by signal' in log:
        return ['%s #%d: recording failed (rc %d): %s' % (label, index, r.returncode, log[-400:])]
    info = run([GSTRACE, 'info', trace]).stdout
    events = re.search(r'allocation events: (\d+)', info)
    fallback = first_line(info, r'allocator frame-pointer fallbacks')
    checks = [
        ('capture complete', first_line(info, r'finished cleanly: yes')),
        ('allocation events >= 800', events.group(0) if events and int(events.group(1)) >= 800 else None),
        ('allocation stack', first_line(report(trace, 'allocations', '--by-line'), r'\bhook_alloc_site\b')),
        ('thread allocation stack', first_line(report(trace, 'allocations', '--by-stack', '--depth', '8'),
                                               r'\bhook_thread_site\b')),
        ('file stack', first_line(report(trace, 'files', '--by-stack', '--depth', '6'), r'\bhook_file_site\b')),
        ('network stack', first_line(report(trace, 'network', '--by-stack', '--depth', '6'), r'\bhook_net_site\b')),
        ('no allocator fallback', fallback if fallback and re.search(r'fallbacks: 0 ', fallback) else None),
    ]
    for name, line in checks:
        if line is None:
            problems.append('%s #%d: no %s' % (label, index, name))
        elif not quiet:
            print('  %-24s %s' % (name + ':', line))
    for p in trace.parent.glob(trace.name):
        subprocess.run(['rm', '-rf', str(p)])
    return problems


def record_refcount(label, agent, objcwork, work):
    trace = work / ('%s-zombie.gstrace' % label)
    home = Path(tempfile.mkdtemp(prefix='home-', dir=work))
    r = run([GSTRACE, 'record', '--output', trace, '--template', 'Zombies', '--launch', objcwork, 'zombie'],
            env=dict(os.environ, GSP_AGENT_PATH=str(agent), HOME=str(home)))
    text = report(trace, 'zombies')
    problems = []
    if r.returncode != 0 and 'terminated by signal' in r.stdout + r.stderr:
        return ['%s: zombie recording crashed' % label]
    for event in ('Malloc', 'Release'):
        line = first_line(text, r'\b%s\s+main\b' % event)
        if line is None:
            problems.append('%s: refcount history has no %s under main' % (label, event))
        else:
            print('  %-24s %s' % ('refcount %s:' % event, line))
    return problems


def main():
    args = sys.argv[1:]
    if not args:
        raise SystemExit('usage: hook-stack-checks.py OUT [--repeat N]')
    out = Path(args[0]).resolve()
    repeat = int(args[2]) if len(args) >= 3 and args[1] == '--repeat' else 0
    work = Path(tempfile.mkdtemp(prefix='hook-stacks-', dir=out))
    fixture = work / 'hookstacks'
    r = run(['cc', '-O1', '-g', '-fno-omit-frame-pointer', '-Wall', '-Wextra', '-Werror',
             ROOT / 'Tests/fixtures/hookstacks.c', '-o', fixture, '-lpthread'])
    if r.returncode:
        raise SystemExit('fixture build failed: ' + r.stderr[-800:])
    arch = platform.machine()

    if repeat:
        digest = hashlib.sha256(NATIVE_AGENT.read_bytes()).hexdigest()
        start = time.monotonic()
        for i in range(1, repeat + 1):
            problems = record_hooks('stress', NATIVE_AGENT, fixture, work, i, quiet=True)
            if problems:
                failures.extend(problems)
                break
        elapsed = time.monotonic() - start
        done = i if not failures else i - 1
        print('hook stress (%s, agent sha256 %s): %d of %d recordings complete with every stack, %.1f s'
              % (arch, digest, done, repeat, elapsed))
    else:
        agents = [('native %s agent' % arch, NATIVE_AGENT)]
        if arch == 'x86_64':
            agents.append(('x86_64 proxy agent, AArch64 hook policy (not ARM qualification)',
                           build_proxy_agent(work)))
        for label, agent in agents:
            print(label + ':')
            failures.extend(record_hooks(label, agent, fixture, work))
            objcwork = out / 'objcwork'
            if objcwork.exists():
                failures.extend(record_refcount(label, agent, objcwork, work))
            else:
                failures.append('%s: %s is not built' % (label, objcwork))
    for f in failures:
        print('FAIL:', f)
    return 1 if failures else 0


if __name__ == '__main__':
    sys.exit(main())
