#!/usr/bin/env python3
"""Peak memory of trace-result-hash at two synthetic trace sizes.

Builds a synthetic trace of each size with trace-result-synth in WORK,
then runs trace-result-hash on it in each mode and records each run's
peak RSS (wait4). The hash's own memory is a mode's peak minus the
--decode-only peak, which reads the trace and runs the same analyses
without producing text. It must stay under --limit MiB at both sizes and
not grow by more than --growth MiB from the small size to the large one.
The plain and sorted hashes must also agree between two runs.

    make -C Tests/Tools
    python3 Tests/Tools/result-hash-rss.py WORK [--sizes 1000000 4000000]

WORK must be an empty directory on a disk with room for both traces
(about 70 bytes per event); the traces are removed afterwards unless
--keep.
"""
import argparse
import os
from pathlib import Path
import shutil
import subprocess
import sys

HERE = Path(__file__).resolve().parent
parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
parser.add_argument('work', type=Path)
parser.add_argument('--sizes', type=int, nargs=2, default=[1000000, 4000000])
parser.add_argument('--limit', type=float, default=32.0)
parser.add_argument('--growth', type=float, default=8.0)
parser.add_argument('--keep', action='store_true')
args = parser.parse_args()

tool = HERE / 'obj/trace-result-hash'
synth = HERE / 'obj/trace-result-synth'
for path in (tool, synth):
    if not path.is_file():
        sys.exit('%s is missing: run make -C Tests/Tools' % path)
if not args.work.is_dir() or any(args.work.iterdir()):
    sys.exit('WORK must be an existing empty directory')


def peak(command, stdout=subprocess.DEVNULL):
    """Runs command; returns (exit status, stdout text or None, peak RSS MiB)."""
    with subprocess.Popen(command, stdout=subprocess.PIPE if stdout is None else stdout,
                          stderr=subprocess.PIPE) as p:
        out = p.stdout.read().decode() if stdout is None else None
        err = p.stderr.read().decode()
        _, status, usage = os.wait4(p.pid, 0)
        p.returncode = os.waitstatus_to_exitcode(status)
    if p.returncode != 0:
        sys.exit('%s failed (%d): %s' % (' '.join(map(str, command)), p.returncode, err.strip()))
    return out, usage.ru_maxrss / 1024.0


modes = {'plain': [], 'sorted': ['--sorted'], 'text': ['--text']}
results = {}
failures = []
for size in args.sizes:
    out, _ = peak([str(synth), str(size), str(args.work)], stdout=None)
    bundle = Path(out.strip())
    events = (bundle / 'events-6161.bin').stat().st_size
    _, base = peak([str(tool), '--decode-only', str(bundle)])
    row = {'decode-only': base}
    hashes = {}
    for mode, flags in modes.items():
        out, rss = peak([str(tool)] + flags + [str(bundle)], stdout=None)
        row[mode] = rss
        if mode != 'text':
            hashes[mode] = out.strip()
            again, _ = peak([str(tool)] + flags + [str(bundle)], stdout=None)
            if again.strip() != hashes[mode]:
                failures.append('%s hash differs between two runs at %d' % (mode, size))
    results[size] = row
    print('%9d events, stream %d bytes: decode-only %.1f MiB; overhead plain %+.1f, sorted %+.1f, text %+.1f MiB'
          % (size, events, base, row['plain'] - base, row['sorted'] - base, row['text'] - base))
    print('          plain %s\n          sorted %s' % (hashes['plain'], hashes['sorted']))
    if not args.keep:
        shutil.rmtree(bundle)

small, large = (results[s] for s in args.sizes)
for mode in modes:
    for size in args.sizes:
        over = results[size][mode] - results[size]['decode-only']
        if over > args.limit:
            failures.append('%s overhead %.1f MiB at %d is over %.1f' % (mode, over, size, args.limit))
    growth = (large[mode] - large['decode-only']) - (small[mode] - small['decode-only'])
    if growth > args.growth:
        failures.append('%s overhead grows %.1f MiB from %d to %d events' % (mode, growth, *args.sizes))
for f in failures:
    print('FAIL', f)
print('PASS' if not failures else '%d failures' % len(failures))
sys.exit(1 if failures else 0)
