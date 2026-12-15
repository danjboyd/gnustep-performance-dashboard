#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""libgsperf for targets, end to end: the AppImage's libgsperf-only
directory, `gstrace env`, and both ways a target uses signposts.

    libgsperf-link-checks.py [--usr USR --gstrace GSTRACE] [--appkit] [--require]

With --usr, USR is a real AppImage tree (package-stage.sh's stage, or an
extracted AppImage's usr) and GSTRACE its packaged gstrace.  Without it a
synthetic tree is staged here by scripts/stage-libgsperf.sh, with this
build's Runtime/obj and a copy of Tools/gstrace/obj/gstrace in
usr/runtime/bin; its recordings use the tree's agent (GSP_AGENT_PATH),
with APPDIR at the tree so the recorder copies the agent and its companions
out of it first, as it does from a mounted AppImage.

  layout   check-csd-package.py libgsperf passes on the tree; on the
           synthetic tree it also refuses a copied library, an extra
           library in runtime/libgsperf/lib, a missing Resources link and
           an edited header
  env      gstrace env from the tree's gstrace points into
           usr/runtime/libgsperf
  linked   built with GSPERF_CFLAGS/GSPERF_LIBS: libgsperf.so.0 is NEEDED,
           a bare run with GSPERF_LIBRARY_PATH exits 0, and under gstrace
           (--env LD_LIBRARY_PATH=GSPERF_LIBRARY_PATH) its signposts appear
  dynamic  built with GSPERF_DYNAMIC_CFLAGS and no -lgsperf: no libgsperf
           NEEDED, a bare run exits 0 with no loader output, and under
           gstrace its signposts and os_log line appear, with the agent in
           usr/runtime/lib and with the app Resources' agent
  appkit   (--appkit, needs DISPLAY) the AppKit fixture, linked and
           dynamic, loads its GNUstep backend and records its signposts

Exits 77 when a compiler or readelf is missing (with --require, 1).
"""
import argparse
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
RESULTS = []


def check(name, ok, detail=''):
    ok = bool(ok)
    RESULTS.append(ok)
    print(('ok   - ' if ok else 'FAIL - ') + name + ('' if ok or not detail else ': ' + detail))
    return ok


def run(argv, env=None, timeout=120, cwd=None):
    return subprocess.run([str(a) for a in argv], env=env, cwd=cwd, capture_output=True,
                          text=True, timeout=timeout)


def needed(binary):
    out = run(['readelf', '-d', '-W', binary]).stdout
    return re.findall(r'\(NEEDED\).*?\[([^]]+)\]', out)


def gate(usr):
    return run([sys.executable, ROOT / 'scripts/check-csd-package.py', 'libgsperf', usr])


def synthetic_tree(work):
    usr = work / 'usr'
    lib = usr / 'runtime/lib'
    resources = usr / 'app/PerformanceDashboard.app/Resources'
    for d in (lib, usr / 'runtime/bin', resources):
        d.mkdir(parents=True)
    for name in ('libgsperf.so.0', 'libgsperf-agent.so', 'libgsperf-display.so', 'gsp-launch'):
        shutil.copy2(ROOT / 'Runtime/obj' / name, lib / name)
    shutil.copy2(ROOT / 'Runtime/obj/libgsperf-agent.so', resources / 'libgsperf-agent.so')
    shutil.copy2(ROOT / 'Tools/gstrace/obj/gstrace', usr / 'runtime/bin/gstrace')
    staged = run(['bash', ROOT / 'scripts/stage-libgsperf.sh', usr, ROOT])
    if staged.returncode != 0:
        raise SystemExit('stage-libgsperf.sh failed: ' + staged.stderr)
    return usr


def layout_refusals(usr, work):
    cases = []

    def variant(name, change):
        tree = work / ('bad-' + name)
        shutil.copytree(usr, tree, symlinks=True)
        change(tree)
        cases.append((name, gate(tree)))

    def copied(tree):
        link = tree / 'runtime/libgsperf/lib/libgsperf.so.0'
        link.unlink()
        shutil.copy2(tree / 'runtime/lib/libgsperf.so.0', link)

    def extra(tree):
        (tree / 'runtime/libgsperf/lib/libgnustep-base.so.1.31').write_bytes(b'\x7fELF')

    def no_resources(tree):
        (tree / 'app/PerformanceDashboard.app/Resources/libgsperf.so.0').unlink()

    def edited(tree):
        header = tree / 'runtime/libgsperf/include/os/signpost.h'
        header.write_text(header.read_text() + '\n')

    variant('copied library', copied)
    variant('extra library', extra)
    variant('no Resources link', no_resources)
    variant('edited header', edited)
    for name, result in cases:
        check('layout gate refuses: ' + name, result.returncode != 0, result.stdout[-300:])


def env_vars(gstrace, env):
    result = run([gstrace, 'env'], env=env)
    if result.returncode != 0:
        return None, result.stderr
    values = {}
    for line in result.stdout.splitlines():
        m = re.fullmatch(r"(GSPERF_[A-Z_]+)=(.*)", line)
        if m:
            values[m[1]] = shlex.split(m[2])[0]
    return values, result.stdout


def record(gstrace, env, out, target, extra=()):
    shutil.rmtree(out, ignore_errors=True)
    result = run([gstrace, 'record', '--output', out, *extra, '--launch', target], env=env, timeout=180)
    report = run([gstrace, 'report', out, 'signposts'], env=env).stdout if result.returncode == 0 else ''
    return result, report


def signpost_count(report, name):
    m = re.search(r'^' + re.escape(name) + r'\s+PointsOfInterest\s+(\d+)', report, re.M)
    return int(m[1]) if m else 0


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--usr')
    parser.add_argument('--gstrace')
    parser.add_argument('--appkit', action='store_true')
    parser.add_argument('--require', action='store_true')
    args = parser.parse_args()
    if bool(args.usr) != bool(args.gstrace):
        parser.error('--usr and --gstrace go together')
    cc = shutil.which('cc') or shutil.which('gcc') or shutil.which('clang')
    if cc is None or shutil.which('readelf') is None:
        print('skip: no C compiler or readelf')
        return 1 if args.require else 77

    with tempfile.TemporaryDirectory(prefix='pd-libgsperf-') as tmp:
        work = Path(tmp)
        env = dict(os.environ)
        env.pop('GSP_AGENT_PATH', None)
        if args.usr:
            usr = Path(args.usr).resolve()
            gstrace = Path(args.gstrace).resolve()
            agent = usr / 'runtime/lib/libgsperf-agent.so'
        else:
            usr = synthetic_tree(work)
            gstrace = usr / 'runtime/bin/gstrace'
            env['LD_LIBRARY_PATH'] = ':'.join(filter(None, [str(ROOT / 'GSPerformance/obj'),
                                                            env.get('LD_LIBRARY_PATH')]))
            agent = usr / 'runtime/lib/libgsperf-agent.so'
            env['GSP_AGENT_PATH'] = str(agent)
            # As from the AppImage: the recorder copies the agent and its
            # companions out of APPDIR into a private cache before the
            # target loads it, so "beside the agent" is that copy.
            cache = work / 'runtime-dir'
            cache.mkdir(mode=0o700)
            env['APPDIR'] = str(usr.parent)
            env['XDG_RUNTIME_DIR'] = str(cache)

        # layout
        result = gate(usr)
        check('layout gate passes on the tree', result.returncode == 0, result.stderr[-300:])
        if not args.usr:
            layout_refusals(usr, work)

        # env
        values, text = env_vars(gstrace, env)
        lib = usr / 'runtime/libgsperf/lib'
        include = usr / 'runtime/libgsperf/include'
        ok = values is not None and values.get('GSPERF_LIBRARY_PATH') == str(lib) \
            and values.get('GSPERF_CFLAGS') == '-I' + str(include)
        check('gstrace env points into usr/runtime/libgsperf', ok, text[-300:])
        if not ok:
            return 1
        library_path = run([gstrace, 'env', '--library-path'], env=env).stdout.strip()
        check('gstrace env --library-path prints the directory alone', library_path == str(lib), library_path)
        cflags = shlex.split(values['GSPERF_CFLAGS'])
        libs = shlex.split(values['GSPERF_LIBS'])
        dynamic_cflags = shlex.split(values['GSPERF_DYNAMIC_CFLAGS'])
        bare = {k: v for k, v in env.items() if k not in ('LD_LIBRARY_PATH', 'LD_PRELOAD')}
        if not args.usr:
            bare['LD_LIBRARY_PATH'] = str(ROOT / 'GSPerformance/obj')  # the copied gstrace's own library

        # linked
        source = ROOT / 'Tests/fixtures/signpost-link.c'
        linked = work / 'signpost-linked'
        built = run([cc, '-Wall', '-Wextra', '-Werror', *cflags, '-o', linked, source, *libs])
        check('linked: builds with GSPERF_CFLAGS and GSPERF_LIBS', built.returncode == 0, built.stderr[-400:])
        if built.returncode == 0:
            check('linked: libgsperf.so.0 is NEEDED', 'libgsperf.so.0' in needed(linked))
            plain = run([linked], env=dict(bare, LD_LIBRARY_PATH=str(lib)))
            check('linked: runs bare with GSPERF_LIBRARY_PATH',
                  plain.returncode == 0 and 'prepared=1 recording=0' in plain.stdout,
                  plain.stdout + plain.stderr)
            result, report = record(gstrace, env, work / 'linked.gstrace', linked,
                                    ['--env', 'LD_LIBRARY_PATH=' + str(lib)])
            check('linked: signposts recorded under gstrace (--env LD_LIBRARY_PATH)',
                  result.returncode == 0 and signpost_count(report, 'Request') == 3
                  and signpost_count(report, 'Checkpoint') == 1, (result.stderr + report)[-500:])

        # dynamic
        dynamic = work / 'signpost-dynamic'
        built = run([cc, '-Wall', '-Wextra', '-Werror', *dynamic_cflags, '-o', dynamic, source])
        check('dynamic: builds with GSPERF_DYNAMIC_CFLAGS and no -lgsperf', built.returncode == 0,
              built.stderr[-400:])
        if built.returncode == 0:
            deps = needed(dynamic)
            check('dynamic: no libgsperf NEEDED', not any('gsperf' in d for d in deps), str(deps))
            plain = run([dynamic], env=dict(bare, GSP_SIGNPOST_DEBUG='1'))
            check('dynamic: runs bare, signposts off, no loader output',
                  plain.returncode == 0 and 'prepared=0 recording=0' in plain.stdout and plain.stderr == '',
                  plain.stdout + plain.stderr)
            for label, agent_path in (('usr/runtime/lib agent', agent),
                                      ('app Resources agent',
                                       usr / 'app/PerformanceDashboard.app/Resources/libgsperf-agent.so')):
                renv = dict(env, GSP_AGENT_PATH=str(agent_path))
                if args.usr and agent_path == agent:
                    renv.pop('GSP_AGENT_PATH')  # the packaged gstrace finds its own agent
                result, report = record(gstrace, renv, work / 'dynamic.gstrace', dynamic)
                logs = run([gstrace, 'report', work / 'dynamic.gstrace', 'logs'], env=renv).stdout
                if not args.usr:
                    copied = sorted(p.name for p in (work / 'runtime-dir').glob('performance-dashboard/*/*'))
                    check('dynamic: libgsperf.so.0 travels with the copied agent (%s)' % label,
                          'libgsperf.so.0' in copied and 'libgsperf-agent.so' in copied, str(copied))
                check('dynamic: signposts and os_log recorded under gstrace (%s)' % label,
                      result.returncode == 0 and 'prepared=1 recording=1' in result.stdout
                      and signpost_count(report, 'Request') == 3 and signpost_count(report, 'Checkpoint') == 1
                      and 'signpost-link done' in logs, (result.stdout + result.stderr + report)[-500:])

        # appkit
        if args.appkit:
            clang = shutil.which('clang')
            config = shutil.which('gnustep-config')
            if not os.environ.get('DISPLAY') or clang is None or config is None:
                check('appkit: DISPLAY, clang and gnustep-config available', False)
            else:
                objc = shlex.split(run([config, '--objc-flags']).stdout)
                gui = shlex.split(run([config, '--gui-libs']).stdout)
                app_source = ROOT / 'Tests/fixtures/signpost-appkit.m'
                for mode, flags, link in (('linked', cflags, libs), ('dynamic', dynamic_cflags, [])):
                    binary = work / ('signpost-appkit-' + mode)
                    built = run([clang, *objc, '-Wall', '-Wextra', '-Wno-unused-parameter', *flags,
                                 '-o', binary, app_source, *gui, *link], timeout=300)
                    if not check('appkit %s: builds' % mode, built.returncode == 0, built.stderr[-400:]):
                        continue
                    extra = ['--env', 'LD_LIBRARY_PATH=' + ':'.join(
                        filter(None, [str(lib), os.environ.get('LD_LIBRARY_PATH')]))] if mode == 'linked' else []
                    result, report = record(gstrace, env, work / ('appkit-%s.gstrace' % mode), binary, extra)
                    check('appkit %s: backend loads and signposts are recorded' % mode,
                          result.returncode == 0 and re.search(r'^backend \S+ prepared=1 recording=1', result.stdout, re.M)
                          and 'Unable to find backend' not in result.stdout + result.stderr
                          and signpost_count(report, 'Window') == 1 and signpost_count(report, 'Ready') == 1,
                          (result.stdout + result.stderr + report)[-600:])

    failed = RESULTS.count(False)
    print('%d of %d libgsperf link checks failed.' % (failed, len(RESULTS)) if failed
          else 'All %d libgsperf link checks passed.' % len(RESULTS))
    return 1 if failed else 0


if __name__ == '__main__':
    raise SystemExit(main())
