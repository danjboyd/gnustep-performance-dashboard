#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Gate 2's ELF closure, measured the way CI measures it.

Usage: gate2-closure.py ARTIFACT_DIR TREE [--output FILE]

ARTIFACT_DIR is the unzipped producer artifact (it holds CI's
payload-closure.json); TREE is the squashfs-root that
`PerformanceDashboard-*.AppImage --appimage-extract` made from that
artifact's AppImage.  The closure is computed by the repository's own
csd-review-state.py payload_closure(), the function the CSD review job runs
on its extraction, so the figures are the same kind of figures on any host:
elfCount (dynamic ELF files, the static symbolizer included because it
needs libc) and notFound (always 0 when it succeeds; any unresolved
dependency or unreviewed host library fails it, as in CI).

Writes ARTIFACT_DIR/gate2-closure.json (or --output) beside the artifact's
receipts: this host's elfCount and notFound, CI's elfCount, and the ELF
paths only one side has.  Exits 0 only when this host resolves the whole
closure and finds exactly CI's set of ELF files.
"""
import argparse
import importlib.util
import json
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('csd_state', ROOT / '.github/scripts/csd-review-state.py')
policy = importlib.util.module_from_spec(spec)
spec.loader.exec_module(policy)

parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
parser.add_argument('artifact', type=Path)
parser.add_argument('tree', type=Path)
parser.add_argument('--output', type=Path)
args = parser.parse_args()
tree = args.tree.resolve()
if not ((tree / 'AppRun').is_file() and (tree / 'usr').is_dir()):
    parser.exit(2, f'gate2-closure: {tree} is not an extracted AppImage (no AppRun and usr)\n')
ci = json.loads((args.artifact / 'payload-closure.json').read_text())['closure']

try:
    local = policy.payload_closure(ROOT, tree)
    error = None
except (ValueError, OSError) as failure:   # policy.require raises ValueError
    local, error = None, str(failure)

ci_paths = sorted(r['path'] for r in ci['records'])
local_paths = sorted(r['path'] for r in local['records']) if local else []
result = dict(
    schemaVersion=1, kind='pd-gate2-closure',
    method='.github/scripts/csd-review-state.py payload_closure() on the extracted final AppImage',
    tree=str(tree),
    elfCount=local['elfCount'] if local else None,
    notFound=0 if local else None,
    error=error,
    ciElfCount=ci['elfCount'],
    onlyHere=sorted(set(local_paths) - set(ci_paths)),
    onlyInCI=sorted(set(ci_paths) - set(local_paths)))
result['match'] = bool(local) and not result['onlyHere'] and not result['onlyInCI'] and local['elfCount'] == ci['elfCount']
output = args.output or args.artifact / 'gate2-closure.json'
output.write_text(json.dumps(result, indent=2) + '\n')
print(f"gate2-closure: elfCount {result['elfCount']} (CI {result['ciElfCount']}), notFound {result['notFound']}, "
      f"match {result['match']}; written to {output}" + (f"; error: {error}" if error else ''))
sys.exit(0 if result['match'] else 1)
