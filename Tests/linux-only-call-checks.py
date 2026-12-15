#!/usr/bin/env python3
"""Linux-only calls in gstrace's shared source must not compile on Windows.

gstrace's main.m builds on Linux and on Windows (MSYS2 clang64). There is no
mingw cross-compiler on the Linux hosts, so this is the local stand-in for the
Windows CI compile: it flags a known Linux-only call (readlink, /proc, ...)
on a line that no enclosing preprocessor branch keeps from Windows
(#if defined(__linux__), #if !defined(_WIN32), or the #else of
#if defined(_WIN32)). It is a list of
patterns, not a compiler: a call it does not know about is still caught only
by CI's Windows job.
"""
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
FILES = [ROOT / "Tools/gstrace/main.m"]
LINUX_ONLY = re.compile(
    r'"/proc/|\breadlink\s*\(|\bprctl\s*\(|\bptrace\s*\(|\bepoll_\w+\s*\(|'
    r'\binotify_\w+\s*\(|\bsignalfd\s*\(|\bprocess_vm_readv\s*\(')
LINUX = re.compile(r'^\s*defined\s*\(?\s*__linux__\s*\)?\s*$')
WIN32 = re.compile(r'^\s*defined\s*\(?\s*_WIN32\s*\)?\s*$')
NOT_WIN32 = re.compile(r'^\s*!\s*defined\s*\(?\s*_WIN32\s*\)?\s*$')


def excludes_windows(cond):
    """A branch condition Windows never takes: defined(__linux__) or !defined(_WIN32)."""
    return bool(LINUX.match(cond) or NOT_WIN32.match(cond))


def check(path):
    # Each frame: [this branch excludes Windows, the #if tested defined(_WIN32)].
    stack, bad = [], []
    for n, line in enumerate(path.read_text().splitlines(), 1):
        d = line.strip()
        if d.startswith("#ifdef"):
            name = d[6:].strip()
            stack.append([name == "__linux__", name == "_WIN32"])
        elif d.startswith("#ifndef"):
            stack.append([d[7:].strip() == "_WIN32", False])
        elif d.startswith("#if"):
            cond = d[3:]
            stack.append([excludes_windows(cond), bool(WIN32.match(cond))])
        elif d.startswith("#elif"):
            if stack:
                stack[-1] = [excludes_windows(d[5:]), False]
        elif d.startswith("#else"):
            if stack:
                stack[-1] = [stack[-1][1], False]
        elif d.startswith("#endif"):
            if stack:
                stack.pop()
        elif LINUX_ONLY.search(line) and not any(f[0] for f in stack) \
                and not d.startswith(("//", "/*", "*")):
            bad.append(f"{path.relative_to(ROOT)}:{n}: {d}")
    return bad


def main():
    bad = [b for f in FILES for b in check(f)]
    for b in bad:
        print("Linux-only call that Windows compiles: " + b)
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
