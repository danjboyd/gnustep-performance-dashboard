#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Compare source lookup against an explicitly selected baseline framework."""
import argparse
import json
import os
from pathlib import Path
import plistlib
import shlex
import struct
import subprocess
import tempfile

parser=argparse.ArgumentParser(description=__doc__)
parser.add_argument('--baseline-framework',type=Path,required=True)
parser.add_argument('--addresses',type=int,default=3000)
parser.add_argument('--repeats',type=int,default=100)
args=parser.parse_args()
root=Path(__file__).resolve().parents[1]
base=root/'Tests/out/source-line-benchmark';base.mkdir(parents=True,exist_ok=True)
out=Path(tempfile.mkdtemp(prefix='run-',dir=base))
def run(command,**kw):
 return subprocess.check_output(list(map(str,command)),text=True,timeout=120,**kw)
source=out/'large.c'
source.write_text('volatile unsigned value;\n'+''.join(f'__attribute__((noinline)) void work{i}(void) {{ value += {i+1}; }}\n' for i in range(args.addresses))+'int main(void) { return 0; }\n')
image=out/'large'
run(['cc','-O2','-g','-no-pie',source,'-o',image])
pcs=[int(row.split()[0],16) for row in run(['nm','--defined-only',image]).splitlines() if len(row.split())>=3 and row.split()[-1].startswith('work')]
assert len(pcs)==args.addresses
trace=out/'large.gstrace';trace.mkdir()
def record(kind,payload=b'',aux=0,time=1000000000):
 size=(24+len(payload)+7)&~7
 return struct.pack('<HHIQII',kind,0,size,time,4242,aux)+payload+bytes(size-24-len(payload))
header=struct.pack('<8sIIIIQQIIII256s',b'GSPTRACE',1,312,4242,0,1000000000,0,8,1,1000,10000,os.fsencode(image))
with (trace/'events-4242.bin').open('wb') as f:
 f.write(header);f.write(record(4,struct.pack('<QQQ',0,0x400000,0x800000)+os.fsencode(image)+b'\0'))
 for i,pc in enumerate(pcs,1):f.write(record(6,struct.pack('<IHHQ',1,0,0,pc),i))
 for n in range(args.repeats):
  for pc in pcs:f.write(record(5,struct.pack('<IHHQ',1,0,1,pc),1,1000000000+n*1000))
 f.write(record(18,time=1100000000))
(trace/'Info.plist').write_bytes(plistlib.dumps({'TargetPID':4242,'Instruments':['time-profiler']}))
flags=shlex.split(run(['gnustep-config','--objc-flags']))
libs=shlex.split(run(['gnustep-config','--base-libs']))
result={'addresses':len(pcs),'samples':len(pcs)*args.repeats,'stream_bytes':(trace/'events-4242.bin').stat().st_size,'trace':str(trace),'runs':{}}
for mode,framework in [('before',args.baseline_framework.resolve()),('after',root/'GSPerformance/obj')]:
 tool=out/mode
 run(['clang',*flags,'-fobjc-arc','-DPD_BASELINE_SYMBOLICATOR','-I'+str(root),'-I'+str(root/'Runtime/include'),root/'Tests/fixtures/source-lookup.m','-o',tool,'-L'+str(framework),'-lGSPerformance','-Wl,-rpath,'+str(framework),*libs])
 env=dict(os.environ,LD_LIBRARY_PATH=str(framework)+':'+os.environ.get('LD_LIBRARY_PATH',''))
 rows=[json.loads(run([tool,trace],env=env)) for _ in range(3)]
 assert all(r['resolved']==len(pcs) and r['frames']==len(pcs) for r in rows),rows
 result['runs'][mode]=rows
result['speedup']=sorted(r['seconds'] for r in result['runs']['before'])[1]/sorted(r['seconds'] for r in result['runs']['after'])[1]
(out/'results.json').write_text(json.dumps(result,indent=2)+'\n')
print(json.dumps(result,indent=2),flush=True)
