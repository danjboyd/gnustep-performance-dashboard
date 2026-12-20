#!/usr/bin/env python3
"""The current reader on the trace-compatibility byte fixtures.

Tests/fixtures/compat holds fixed little-endian streams (manifest.json gives
their digests): forward-compatible ones, where records a reader does not know
come before, between and after the definitions, and must be skipped by their
encoded size with the METHOD name intact; malformed ones (truncated envelope,
truncated payload, bad size), where the reader must stop safely at the bad
record; and selector-references, a v0.1.17 stream whose compiled method is
named from the bundle's selector-names.bin pool.  Published readers were run
on the same bytes separately; this check is the current reader only.

compat-fixture-checks.py GSTRACE"""
import hashlib
import json
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
FIXTURES = HERE / 'fixtures/compat'
sys.path.insert(0, str(HERE))
from selector_names import method_names

gstrace = sys.argv[1]
manifest = json.loads((FIXTURES / 'manifest.json').read_text())
failures = []


def run(*argv):
    result = subprocess.run([gstrace, *map(str, argv)], capture_output=True, text=True,
                            timeout=60)
    return result.returncode, result.stdout + result.stderr


for name, expected in sorted(manifest.items()):
    bundle = FIXTURES / (name + '.gstrace')
    for file, digest in expected['files'].items():
        data = (bundle / file).read_bytes()
        if hashlib.sha256(data).hexdigest() != digest['sha256'] or len(data) != digest['bytes']:
            failures.append('%s/%s: bytes differ from manifest.json' % (name, file))
    rc_info, info = run('info', bundle)
    rc_top, top = run('report', bundle, 'top')
    if rc_info != 0 or rc_top != 0:
        failures.append('%s: info exit %d, top exit %d' % (name, rc_info, rc_top))
    clean = 'finished cleanly: %s' % ('yes' if expected['finishedCleanly'] else 'no')
    if clean not in info:
        failures.append('%s: info does not say "%s"' % (name, clean))
    if 'ObjC methods: %d' % len(expected['methodNames'] + expected.get('currentReaderNames', [])) not in info:
        failures.append('%s: unexpected ObjC method count' % name)
    if expected['category'] == 'forward':
        for method in expected['methodNames'] + expected.get('currentReaderNames', []):
            if method not in top:
                failures.append('%s: top does not show %s' % (name, method))
    print('%s: %s; info %d, top %d' % (name, expected['category'], rc_info, rc_top))

# The pool is the only source of the referenced name in selector-references:
# without it the method stays unnamed, counted, and shown by address.
bundle = FIXTURES / 'selector-references.gstrace'
if 'from the trace\'s name pool' not in run('info', bundle)[1]:
    failures.append('selector-references: info has no compiled method names line')
names, unresolved = method_names(bundle)
if ('-[CompatibilityProbe selectorReferenced:]' not in [n for i, n in names]) or unresolved:
    failures.append('selector-references: the reference decoder disagrees: %r' % names)
with tempfile.TemporaryDirectory(prefix='pd-compat-') as tmp:
    copy = Path(tmp) / 'no-pool.gstrace'
    shutil.copytree(bundle, copy)
    (copy / 'selector-names.bin').unlink()
    rc, info = run('info', copy)
    rc_top, top = run('report', copy, 'top')
    if rc or rc_top or '1 unresolved (no image record 1)' not in info \
       or 'selectorReferenced' in top:
        failures.append('selector-references without its pool: %d %d\n%s\n%s' % (rc, rc_top, info, top))

for failure in failures:
    print('FAIL:', failure)
sys.exit(1 if failures else 0)
