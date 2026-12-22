#!/usr/bin/env python3
"""Actual generated AppRun -> GUI recorder -> owned target environment checks.

Use a fresh extracted package and a private passwd home. This creates and
cleans its own Xvfb; it never connects to an existing display. No test is run
merely by preparing this source.
"""
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import time

# libs-base 1.32 takes NSTemporaryDirectory() from TMPDIR (1.31 ignored it),
# and the GUI's NSMessagePort sockets live there:
# TMPDIR[/GNUstepSecure<uid>]/NSMessagePort/ports/<pid>.<n>.  A socket path
# longer than sun_path (108 bytes with its NUL) is cut short, every port
# binds the same truncated name, services registration fails with "Address
# already in use" and libs-gui stops in a modal alert before the app starts
# recording.  So each case gets a short TMPDIR of its own, not one inside
# its evidence directory.
SUN_PATH = 108

def socket_room(tmpdir):
    """Bytes to spare in the longest NSMessagePort socket path under tmpdir."""
    longest = os.path.join(tmpdir, 'GNUstepSecure%d' % os.getuid(), 'NSMessagePort', 'ports',
                           '%d.%d' % (4194304, 999))
    return SUN_PATH - 1 - len(os.fsencode(longest))

def gui_tmpdir():
    """A new private (0700) TMPDIR with room for the GUI's sockets."""
    path = tempfile.mkdtemp(prefix='pd-gui-tmp-', dir='/tmp')
    assert socket_room(path) >= 0, 'GUI TMPDIR too long for NSMessagePort sockets: ' + path
    return Path(path)

def print_case(result):
    """The case's outcome in the gate's own log, not only under /tmp."""
    print(result['status'], result['case'], flush=True)
    if result['status'] == 'PASS':
        return
    for key in ('error', 'case_exit', 'gui_exit', 'observed_config', 'expected_config',
                'transport_markers', 'windows', 'windows_error', 'gui_tmpdir'):
        if key in result:
            print('  %s: %s' % (key, json.dumps(result[key])), flush=True)
    for name in ('gui_log', 'console_log'):
        for line in result.get(name, []):
            print('  %s | %s' % (name, line), flush=True)

def tail(path, count=15):
    try:
        return path.read_text(errors='replace').splitlines()[-count:]
    except OSError:
        return []

if len(sys.argv) == 2 and sys.argv[1] == '--self-check':
    # The release producer's gate runs this from a deep evidence directory
    # (/tmp/pd-record-check.XXXXXX/target-config-gui/gui-config-round-XXXXXXXX
    # /<case>/evidence/gui-config-XXXXXXXX): a TMPDIR inside it had no room.
    deep = '/tmp/pd-record-check.nkRObg/target-config-gui/gui-config-round-28t7256d/empty/evidence/gui-config-xsh5wjsz/tmp'
    assert socket_room(deep) < 0, 'the evidence-directory TMPDIR should be too long'
    made = gui_tmpdir()
    try:
        assert socket_room(str(made)) >= 0 and (made.stat().st_mode & 0o777) == 0o700
    finally:
        made.rmdir()
    print('ok: the GUI TMPDIR leaves %d bytes for NSMessagePort sockets; the evidence path would overflow by %d'
          % (socket_room(str(made)), -socket_room(deep)))
    raise SystemExit(0)

if len(sys.argv) not in (3, 5) or (len(sys.argv) == 5 and sys.argv[3] != '--case'):
    raise SystemExit('usage: target-config-gui-checks.py APPDIR OUTPUT_DIRECTORY [--case set|unset|empty]')
repo = Path(__file__).resolve().parents[1]
appdir = Path(sys.argv[1]).resolve()
launcher = appdir/'AppRun'
assert launcher.is_file() and 'GP_HOST_VARS' in launcher.read_text(), 'actual v0.1.10 generated AppRun required'
output = Path(sys.argv[2]).resolve()
output.mkdir(parents=True, exist_ok=True)
if len(sys.argv) == 3:
    # Each case gets a distinct passwd home, defaults, TMPDIR, fixture basename
    # and resulting GUI trace path. A prior failed case cannot collide with it.
    run = Path(tempfile.mkdtemp(prefix='gui-config-round-', dir=output))
    results = []
    for mode in ('set', 'unset', 'empty'):
        case_dir = run/mode
        case_dir.mkdir(mode=0o700)
        command = [sys.executable, str(repo/'scripts/with-private-home.py'),
                   str(case_dir/'private-home'), '--', sys.executable,
                   str(Path(__file__).resolve()), str(appdir), str(case_dir/'evidence'),
                   '--case', mode]
        with (case_dir/'case-console.log').open('w') as log:
            child = subprocess.run(command, stdout=log, stderr=log)
        files = list((case_dir/'evidence').glob('gui-config-*/results.json'))
        if len(files) == 1:
            entries = json.loads(files[0].read_text())
            assert len(entries) == 1 and entries[0]['case'] == mode
            result = entries[0]
        else:
            result = {'case': mode, 'status': 'FAIL', 'error': 'case did not produce one receipt'}
        result.update(case_exit=child.returncode, evidence=str(case_dir))
        if child.returncode != 0: result['status'] = 'FAIL'
        if result['status'] != 'PASS':
            logs = list((case_dir/'evidence').glob('gui-config-*/'+mode+'.log'))
            result['gui_log'] = tail(logs[0]) if len(logs) == 1 else []
            result['console_log'] = tail(case_dir/'case-console.log')
        results.append(result)
        print_case(result)
    (run/'results.json').write_text(json.dumps(results, indent=2)+'\n')
    print('GUI config evidence:', run)
    raise SystemExit(0 if all(x['status'] == 'PASS' for x in results) else 1)
mode_filter = sys.argv[4]
assert mode_filter in ('set', 'unset', 'empty')
subprocess.run([sys.executable, str(repo/'scripts/with-private-home.py'), '--check'], check=True)
root = Path(tempfile.mkdtemp(prefix='gui-config-', dir=output))
fixture = root/('target-'+root.name)
subprocess.run(shlex.split(os.environ.get('CC', 'cc'))+
    ['-O1', str(repo/'Tests/fixtures/exitstatus.c'), '-o', str(fixture)], check=True)
config = appdir/'usr/runtime/etc/GNUstep/GNUstep.conf'
scratch = root/'caller config.conf'
lines = []
for line in config.read_text().splitlines():
    if '=' in line and not line.lstrip().startswith('#'):
        key, value = line.split('=', 1)
        if value.startswith(('./', '../')): line = key+'='+str((config.parent/value).resolve())
    lines.append(line)
scratch.write_text('\n'.join(lines)+'\nGNUSTEP_USER_DEFAULTS_DIR='+str(root/'defaults')+'\n')
gui_tmp = gui_tmpdir()

def target_pid():
    for process in Path('/proc').iterdir():
        if not process.name.isdigit(): continue
        try:
            if str((process/'exe').readlink()) == str(fixture): return int(process.name)
        except OSError: pass
    return None

display = os.environ.get('PD_CONFIG_GUI_DISPLAY') or os.environ.get('PD_PRIVATE_X_DISPLAY', ':151')
assert re.fullmatch(r':[1-9][0-9]*', display) and display not in (':120', ':' + str(152)), 'reserved/invalid private display'
assert not Path('/tmp/.X'+display[1:]+'-lock').exists() and not Path('/tmp/.X11-unix/X'+display[1:]).exists(), 'private display already occupied'
with (root/'xvfb.log').open('w') as log:
    xvfb = subprocess.Popen(['Xvfb', display, '-screen', '0',
        '1280x800x24', '-nolisten', 'tcp'], stdout=log, stderr=log)
print('Private GUI config display', display, 'owned PID', xvfb.pid, flush=True)
results = []
try:
    import ctypes
    library = ctypes.CDLL('libX11.so.6')
    library.XOpenDisplay.argtypes = [ctypes.c_char_p]
    library.XOpenDisplay.restype = ctypes.c_void_p
    library.XCloseDisplay.argtypes = [ctypes.c_void_p]
    for _ in range(100):
        assert xvfb.poll() is None, 'owned Xvfb exited'
        connection = library.XOpenDisplay(display.encode())
        if connection:
            library.XCloseDisplay(connection)
            break
        time.sleep(.1)
    else:
        raise AssertionError('owned private Xvfb not ready')
    for mode in (mode_filter,):
        env = {k: v for k, v in os.environ.items() if not k.startswith(('GP_HOST_', 'PD_TARGET_', 'GSP_'))
               and k not in ('APPDIR', 'APPIMAGE', 'ARGV0', 'OWD', 'GNUSTEP_CONFIG_FILE', 'WAYLAND_DISPLAY')}
        env.update(DISPLAY=display, TMPDIR=str(gui_tmp), DBUS_SESSION_BUS_ADDRESS='unix:path=/nonexistent')
        if mode != 'unset': env['GNUSTEP_CONFIG_FILE'] = '' if mode == 'empty' else str(scratch)
        command = [str(launcher), '-PDRecordTarget', str(fixture), '-PDRecordArguments', 'loop',
                   '-PDRecordTemplate', 'Time Profiler', '-PDRecordTimeLimit', '2']
        case = {'case': mode, 'status': 'FAIL', 'gui_tmpdir': str(gui_tmp)}
        with (root/(mode+'.log')).open('w') as log:
            app = subprocess.Popen(command, env=env, stdout=log, stderr=log, start_new_session=True)
            try:
                deadline = time.monotonic()+10
                pid = None
                while time.monotonic() < deadline:
                    assert app.poll() is None, 'GUI exited before target environment check'
                    pid = target_pid()
                    if pid is not None: break
                    time.sleep(.02)
                # Read only known launch keys, after verifying that AppRun has
                # exec'd this package's actual GUI rather than sampling a shell.
                gui_exe = Path(f'/proc/{app.pid}/exe').readlink().resolve()
                expected_gui = (appdir/'usr/app/PerformanceDashboard.app/PerformanceDashboard').resolve()
                assert gui_exe == expected_gui, 'AppRun did not exec the expected GUI'
                gui_env = dict(x.split(b'=', 1) for x in Path(f'/proc/{app.pid}/environ').read_bytes().split(b'\0') if b'=' in x)
                case['gui_environment'] = {key: (None if key.encode() not in gui_env else os.fsdecode(gui_env[key.encode()]))
                    for key in ('APPDIR', 'GNUSTEP_CONFIG_FILE', 'GP_HOST_VARS', 'GP_HOST_UNSET', 'GP_HOST_GNUSTEP_CONFIG_FILE')}
                case['gui_executable'] = str(gui_exe)
                case['app_pid'] = app.pid
                case['private_home'] = os.environ.get('PD_PRIVATE_HOME_DIR')
                assert pid is not None, 'owned target did not start'
                actual = dict(x.split(b'=', 1) for x in Path(f'/proc/{pid}/environ').read_bytes().split(b'\0') if b'=' in x)
                expected = None if mode == 'unset' else b'' if mode == 'empty' else os.fsencode(scratch)
                observed = actual.get(b'GNUSTEP_CONFIG_FILE')
                markers = [k.decode(errors='replace') for k in actual if k.startswith((b'GP_HOST_', b'PD_TARGET_'))]
                case.update(observed_config_present=b'GNUSTEP_CONFIG_FILE' in actual,
                            observed_config=None if observed is None else os.fsdecode(observed),
                            expected_config=None if expected is None else os.fsdecode(expected),
                            transport_markers=markers)
                assert observed == expected, 'target caller configuration differs; see retained expected/observed values'
                assert not markers, 'transport markers reached target: '+', '.join(markers)
                case.update(status='PASS', target_pid=pid, config_present=b'GNUSTEP_CONFIG_FILE' in actual)
                deadline = time.monotonic()+6
                while target_pid() is not None and time.monotonic() < deadline: time.sleep(.05)
                assert target_pid() is None, 'time-limited GUI target remained alive'
            except (AssertionError, OSError) as error:
                case.update(status='FAIL', error=str(error))
                # A modal panel (for example libs-gui's services alert) holds
                # the app before it records: name the windows on the display.
                try:
                    tree = subprocess.run(['xwininfo', '-display', display, '-root', '-tree'],
                        timeout=5, capture_output=True, text=True)
                    case['windows'] = sorted({m.group(1) for m in re.finditer(r'^\s+0x[0-9a-f]+ "([^"]*)"', tree.stdout, re.M)})
                except (OSError, subprocess.TimeoutExpired) as tree_error:
                    case['windows_error'] = str(tree_error)
                try:
                    shot = subprocess.run(['import', '-display', display, '-window', 'root',
                        str(root/(mode+'-failure.png'))], timeout=5, capture_output=True)
                    case['failure_screenshot_exit'] = shot.returncode
                except (OSError, subprocess.TimeoutExpired) as shot_error:
                    case['failure_screenshot_error'] = str(shot_error)
            finally:
                if app.poll() is None:
                    os.killpg(app.pid, signal.SIGTERM)
                    try: app.wait(timeout=8)
                    except subprocess.TimeoutExpired:
                        os.killpg(app.pid, signal.SIGKILL); app.wait(timeout=3)
                        case.update(status='FAIL', error='GUI required forced cleanup')
                if app.returncode != 0: case.update(status='FAIL', gui_exit=app.returncode)
                pid = target_pid()
                if pid is not None:
                    os.kill(pid, signal.SIGKILL)
                    case.update(status='FAIL', error='owned target required forced cleanup')
        results.append(case)
        print(case['status'], mode, flush=True)
finally:
    xvfb.terminate()
    try: xvfb.wait(timeout=3)
    except subprocess.TimeoutExpired: xvfb.kill(); xvfb.wait(timeout=3)
    # Default GUI traces have the unique fixture basename; never delete another recording.
    for parent in [gui_tmp, Path('/tmp')/('GNUstepSecure'+str(os.getuid()))/'Performance Dashboard']:
        if parent.exists():
            for trace in parent.rglob(fixture.name+'*.gstrace'):
                if trace.is_dir() and not trace.is_symlink():
                    case.setdefault('trace_paths', []).append(str(trace))
                    info = trace/'Info.plist'
                    if info.is_file(): shutil.copy2(info, root/(mode+'-trace-Info.plist'))
                    shutil.rmtree(trace)
    (root/'cleanup.json').write_text(json.dumps({'xvfbPIDReaped': xvfb.pid,
        'appPIDsReaped': [] if 'app' not in locals() else [app.pid],
        'privateDisplay': locals().get('display'), 'noForeignDisplayTouched': True})+'\n')
    (root/'results.json').write_text(json.dumps(results, indent=2)+'\n')
    # Keep the GUI's own temporary files with the evidence, then remove the
    # short directory (its sockets are gone with the GUI).
    if gui_tmp.exists():
        shutil.copytree(gui_tmp, root/'gui-tmp', symlinks=True,
                        ignore=lambda d, names: [n for n in names if not (Path(d)/n).is_dir() and not (Path(d)/n).is_file()])
        shutil.rmtree(gui_tmp, ignore_errors=True)
print('GUI config evidence:', root)
raise SystemExit(0 if len(results) == 1 and all(x['status'] == 'PASS' for x in results) else 1)
