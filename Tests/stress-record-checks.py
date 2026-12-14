#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""A stuck before arm must retain evidence and let every after run finish."""
import os
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]


def executable(path, text):
    path.write_text(text)
    path.chmod(0o755)


with tempfile.TemporaryDirectory(prefix="pd-stress-check-") as temp:
    root = Path(temp)
    out, cores, tools = root / "out", root / "cores", root / "tools"
    tools.mkdir()
    for arm in ("before", "after"):
        (root / arm).touch()
    executable(tools / "recorder", '''#!/usr/bin/env python3
import os, pathlib, signal, subprocess, sys, time
trace = pathlib.Path(sys.argv[sys.argv.index('--output') + 1]); trace.mkdir()
(trace / 'partial').write_text('retained trace')
if 'before-' not in trace.name: sys.exit(0)
if trace.name == 'before-1.gstrace':
    child = subprocess.Popen(['sleep', '300'])
    (trace / 'pids').write_text(f'{os.getpid()} {child.pid}')
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    time.sleep(300)
elif trace.name == 'before-2.gstrace': sys.exit(7)
else: print('capture incomplete')
''')
    # The tools verify ordering and that processes are still live when the
    # diagnostics run. No ptrace permission is needed for this regression.
    executable(tools / "gcore", '''#!/usr/bin/env python3
import os, pathlib, sys
out = pathlib.Path(os.environ['CHECK_OUT'])
assert 'before-1' in (out / 'capture-failures.txt').read_text().splitlines()
os.kill(int(sys.argv[-1]), 0)
pathlib.Path(sys.argv[2] + '.' + sys.argv[-1]).write_text('target core')
print('target diagnostic collected')
''')
    executable(tools / "gdb", '''#!/usr/bin/env python3
import os, sys
os.kill(int(sys.argv[-1]), 0)
print('recorder threads collected')
''')
    env = dict(os.environ, PATH=str(tools) + os.pathsep + os.environ["PATH"],
               GSTRACE=str(tools / "recorder"), STRESS_RECORD_TIMEOUT="1",
               CHECK_OUT=str(out))
    result = subprocess.run([str(ROOT / ".github/scripts/stress-record.sh"),
                             str(out), "3", str(cores),
                             "before=" + str(root / "before"),
                             "after=" + str(root / "after"), "--", "/unused"],
                            env=env, capture_output=True, text=True, timeout=60)
    assert result.returncode == 0, (result.stdout, result.stderr)
    assert (out / "summary.txt").read_text() == "before: 3/3\nafter: 0/3\n"
    assert (out / "capture-failures.txt").read_text().splitlines() == [
        "before-1", "before-2", "before-3"]
    log = (out / "before-1.log").read_text()
    assert "timed out after 1s" in log and "target diagnostic collected" in log
    assert "recorder threads collected" in log
    assert len(list(cores.glob("core.timeout-before-1.*"))) == 1
    assert "\t" in (out / "crash-executables.tsv").read_text()
    for i in range(1, 4):
        assert (out / f"before-{i}.gstrace/partial").is_file()
        assert (out / f"before-{i}.log").is_file()
        assert not (out / f"after-{i}.gstrace").exists()
        assert f"after-{i}/3 complete" in result.stdout
    # Killed children may briefly be zombies until their adopter reaps them.
    for pid in (out / "before-1.gstrace/pids").read_text().split():
        stat = Path(f"/proc/{pid}/stat")
        assert not stat.exists() or stat.read_text().split(") ", 1)[1][0] == "Z"
    # Unavailable/denied diagnostic tools must not strand the after arm.
    for tool in ("gcore", "gdb"):
        executable(tools / tool, "#!/bin/sh\necho diagnostic denied >&2\nexit 23\n")
    denied = subprocess.run([str(ROOT / ".github/scripts/stress-record.sh"),
                             str(out), "1", str(cores),
                             "before=" + str(root / "before"),
                             "after=" + str(root / "after"), "--", "/unused"],
                            env=env, capture_output=True, text=True, timeout=60)
    assert denied.returncode == 0, (denied.stdout, denied.stderr)
    assert (out / "summary.txt").read_text() == "before: 1/1\nafter: 0/1\n"
    assert (out / "capture-failures.txt").read_text().splitlines() == ["before-1"]
    assert "diagnostic exit: 23" in (out / "before-1.log").read_text()
    print("PASS stress harness: timeout evidence precedes kill; 3 before failures; "
          "all 3 after recordings complete; nonzero/incomplete captures retained; "
          "owned group stopped; denied diagnostics still continue")
