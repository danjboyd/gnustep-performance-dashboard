#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Real optimized debug lines, CLI attribution and persistent-helper failure tests."""
import json
import os
from pathlib import Path
import plistlib
import re
import shlex
import struct
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
CLI = ROOT / 'Tools/gstrace/obj/gstrace'
OUT = ROOT / 'Tests/out/source-lines'
OUT.mkdir(parents=True, exist_ok=True)
out = Path(tempfile.mkdtemp(prefix='run-', dir=OUT))
print('Artifacts:', out, flush=True)

def run(command, **kwargs):
    return subprocess.run(list(map(str, command)), check=True, capture_output=True,
                          text=True, timeout=30, **kwargs).stdout

def record(kind, payload=b'', aux=0, time=1000000000):
    size = (24 + len(payload) + 7) & ~7
    return struct.pack('<HHIQII', kind, 0, size, time, 4242, aux) + payload + bytes(size-24-len(payload))

def frames(addresses, weight=0):
    return struct.pack('<IHH', len(addresses), 0, weight) + struct.pack('<'+'Q'*len(addresses), *addresses)

def trace(path, image, addresses, repeats=1):
    path.mkdir()
    data = struct.pack('<8sIIIIQQIIII256s', b'GSPTRACE', 1, 312, 4242, 0,
                       1000000000, 0, 8, 1, 1000, 10000, str(image).encode())
    data += record(4, struct.pack('<QQQ', 0, 0x400000, 0x800000) + os.fsencode(image)+b'\0')
    for i, pc in enumerate(addresses, 1):
        data += record(6, frames([pc]), i)
        data += record(7, struct.pack('<QQIIQ', i*0x10000, 40 if i == 1 else 60, i, 0, 0))
    for n in range(repeats):
        for i, pc in enumerate(addresses):
            data += record(5, frames([pc], 3 if i == 0 else 7), 1, 1000000000+n*1000)
    data += record(18, time=1100000000)
    (path/'events-4242.bin').write_bytes(data)
    (path/'Info.plist').write_bytes(plistlib.dumps({'TargetPID':4242,'Instruments':['time-profiler','allocations']}))

image=out/'line-work'
run(['cc','-O2','-g','-no-pie',ROOT/'Tests/fixtures/source-lines.c','-o',image])
names={row.split()[-1]:int(row.split()[0],16) for row in run(['nm','--defined-only',image]).splitlines() if len(row.split())>=3}
pcs=[names['pd_line_a'],names['pd_line_b']]
locations=run(['/usr/bin/addr2line','-e',image,*map(hex,pcs)]).splitlines()
assert locations[0].endswith(':102') and locations[1].endswith(':202'), locations
path=out/'lines.gstrace'
trace(path,image,pcs)
for report in [('top',),('calltree',),('allocations','--by-stack')]:
    text=run([CLI,'report',path,*report,'--lines'])
    assert 'line-fixture.c:' in text, text
    assert '[representative]' in text, text
text=run([CLI,'report',path,'top','--by-line'])
assert 'line-fixture.c:102' in text and 'line-fixture.c:202' in text,text
assert re.search(r'3\.00 ms\s+30\.0%',text) and re.search(r'7\.00 ms\s+70\.0%',text),text
text=run([CLI,'report',path,'allocations','--by-line'])
assert 'line-fixture.c:102' in text and 'line-fixture.c:202' in text,text
assert '40 B' in text and '60 B' in text,text
for args in [('logs','--lines'),('allocations','--lines'),('calltree','--by-line')]:
    p=subprocess.run([str(CLI),'report',str(path),*args],capture_output=True,text=True,timeout=10)
    assert p.returncode==2 and 'requires' in p.stderr or p.returncode==2 and 'applies' in p.stderr,(args,p.stderr)
# Compile a small framework consumer for protocol lifetime and timing probes.
flags=shlex.split(run(['gnustep-config','--objc-flags']))
libs=shlex.split(run(['gnustep-config','--base-libs']))
harness=out/'source-lookup'
run(['clang',*flags,'-fobjc-arc','-I'+str(ROOT),'-I'+str(ROOT/'Runtime/include'),
     ROOT/'Tests/fixtures/source-lookup.m','-o',harness,'-L'+str(ROOT/'GSPerformance/obj'),
     '-lGSPerformance','-Wl,-rpath,'+str(ROOT/'GSPerformance/obj'),*libs])
# Tool startup, protocol framing, Windows drive colons, and unexpected exit.
for mode in ['normal','dead','malformed','stalled']:
    tool=out/('tool-'+mode)
    count=out/('launches-'+mode)
    body='''#!/usr/bin/python3
import sys,time
with open(%r,'a') as f:f.write('launch\\n')
for s in sys.stdin:
 a=int(s,16)
 if a == 0xffffffffffffffff:
  print('0xffffffffffffffff\\n??\\n??:0',flush=True)
 else:
  print(hex(a)+'\\ninner\\n/src/inner.cc:12 (discriminator 2)\\nouter\\nC:/src/caller.cc:42',flush=True)
''' % str(count)
    if mode=='dead': body=body[:body.index('for s')]+"sys.exit(1)\n"
    if mode=='malformed': body=body[:body.index('for s')]+"print('malformed',flush=True)\n"
    if mode=='stalled': body=body[:body.index('for s')]+"time.sleep(20)\n"
    tool.write_text(body);tool.chmod(0o700)
    run([harness,'session',tool,'ok' if mode=='normal' else 'fail'])
    assert count.read_text().splitlines()==['launch'],mode
print('PASS source reports, line self-time/bytes, persistent helper and bounded failure paths.',flush=True)
print(json.dumps({'harness':str(harness),'trace':str(path),'out':str(out)}))
