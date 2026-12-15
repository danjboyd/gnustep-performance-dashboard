#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Bound one stress recording, preserving diagnostics before terminating it.

The recorder and its target get a private process group. Only that group is
signalled. Diagnostic tools have their own deadlines so a failed attach cannot
prevent the next recording or arm from running. stdout/stderr belong to the
recording's retained log, including unavailable-tool and ptrace errors.
"""
import os
from pathlib import Path
import signal
import subprocess
import sys


def diagnostic(command):
    print("stress timeout diagnostic:", command, flush=True)
    try:
        # timeout also kills descendants of an unresponsive gdb/gcore.
        result = subprocess.run(["timeout", "--kill-after=2", "15", *command])
        print("diagnostic exit:", result.returncode, flush=True)
    except OSError as error:
        print("diagnostic unavailable:", error, flush=True)


def children(pid):
    # gstrace launches its target as a direct child. Inspect all task child
    # lists: the spawning thread need not be the recorder's main thread.
    found = set()
    for task in Path(f"/proc/{pid}/task").glob("*/children"):
        try:
            found.update(int(value) for value in task.read_text().split())
        except (OSError, ValueError):
            pass
    return sorted(found)


def stop_group(process):
    try:
        os.killpg(process.pid, signal.SIGTERM)
    except ProcessLookupError:
        pass
    try:
        process.wait(timeout=2)
    except subprocess.TimeoutExpired:
        pass
    # The recorder can exit before an unresponsive target. Kill the owned
    # group even when wait() has already reaped the recorder.
    try:
        os.killpg(process.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    process.wait()


def main():
    out, name, cores = Path(sys.argv[1]), sys.argv[2], Path(sys.argv[3])
    assert sys.argv[4] == "--"
    seconds = float(os.environ.get("STRESS_RECORD_TIMEOUT", "120"))
    process = subprocess.Popen(sys.argv[5:], start_new_session=True)
    try:
        return process.wait(timeout=seconds)
    except subprocess.TimeoutExpired:
        # Register first, so crash-evidence.sh retains even a partial dump.
        with (out / "capture-failures.txt").open("a") as failures:
            failures.write(name + "\n")
        print(f"stress-record: {name} timed out after {seconds:g}s; "
              f"recorder PID {process.pid}", flush=True)
        try:
            targets = children(process.pid)
            print("recorder children (target/helper PIDs):", targets, flush=True)
            for pid in targets:
                try:
                    executable = os.readlink(f"/proc/{pid}/exe")
                    with (out / "crash-executables.tsv").open("a") as manifest:
                        manifest.write(f"{pid}\t{executable}\n")
                except OSError as error:
                    print("target executable unavailable:", error, flush=True)
                diagnostic(["gcore", "-o", str(cores / f"core.timeout-{name}"), str(pid)])
            diagnostic(["gdb", "-batch", "-nx", "-ex", "set pagination off",
                        "-ex", "thread apply all bt", "-p", str(process.pid)])
        finally:
            stop_group(process)
        return 124
    finally:
        if process.poll() is None:
            stop_group(process)


if __name__ == "__main__":
    # A signal death is a failure too; map it to a conventional shell status.
    status = main()
    sys.exit(status if status >= 0 else 128 - status)
