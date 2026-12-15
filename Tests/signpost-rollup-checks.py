#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Exact signpost phase metrics, clipping, nesting, diagnostics and p95 gates."""
import csv
import io
import json
import os
from pathlib import Path
import plistlib
import struct
import subprocess
import tempfile

ROOT=Path(__file__).resolve().parents[1]
CLI=ROOT/'Tools/gstrace/obj/gstrace'
OUT=ROOT/'Tests/out/signpost-rollup';OUT.mkdir(parents=True,exist_ok=True)
out=Path(tempfile.mkdtemp(prefix='run-',dir=OUT))
START=1000000000

def record(kind,time,payload=b'',aux=0,tid=4242):
    size=(24+len(payload)+7)&~7
    return struct.pack('<HHIQII',kind,0,size,START+round(time*1000000),tid,aux)+payload+bytes(size-24-len(payload))

def fixture(path,durations=None,no_alloc=False):
    path.mkdir()
    data=struct.pack('<8sIIIIQQIIII256s',b'GSPTRACE',1,312,4242,0,START,0,8,1,1000,10000,b'/synthetic/signposts')
    names={1:'Style',2:'Phases',3:'Layout',4:'Draw',5:'Tick',6:'Paint',7:'Open',8:'Ghost',9:'trellis,perf',10:'Worker',11:'Zero',12:'Enter',13:'Exit',14:'OpenEvent',15:'Boundary'}
    data+=record(2,0,b'main\0',aux=1)+record(2,0,b'worker\0',tid=5000)
    for key,name in names.items():data+=record(1,0,name.encode()+b'\0',aux=key)
    posts=[]
    def post(t,kind,name,spid,tid=4242):
        posts.append((t,record(11,t,struct.pack('<QIIII',spid,9,2,name,0),kind,tid)))
    def interval(a,b,name,spid,tid=4242):post(a,1,name,spid,tid);post(b,2,name,spid,tid)
    if durations is not None:
        for i,d in enumerate(durations):interval(1+20*i,1+20*i+d,1,i+1)
        finish=20*len(durations)+20
    else:
        interval(1,11,1,1);interval(3,8,3,2);interval(4,6,4,3)
        interval(12,16,1,4);interval(2,9,10,5,5000)
        post(17,1,7,6);post(18,2,8,99);interval(19,19,11,7)
        for t,name,tid in [(2,5,4242),(5,5,4242),(7,6,4242),(9,5,5000),(11,15,4242),(14,5,4242),(18,14,4242),(4,12,4242),(6,13,4242)]:post(t,0,name,100+name,tid)
        for t,tid,w,kind in [(2,4242,2,1),(5,4242,3,1),(5,5000,7,1),(7,4242,5,1),(9,5000,11,1),(11,4242,13,1),(14,4242,17,1),(18,5000,19,1),(5,4242,100,2)]:
            data+=record(5,t,struct.pack('<IHHQ',1,0,w,0x1234),kind,tid)
        if not no_alloc:
            for i,(t,size) in enumerate([(2,10),(5,20),(5,30),(7,40),(9,50),(11,60),(14,70),(18,80),(20,90)]):
                data+=record(7,t,struct.pack('<QQIIQ',0x10000+i*4096,size,0,0,0),tid=4242 if i%2==0 else 5000)
            data+=record(8,5.5,struct.pack('<QII',0x10000,0,0))
        finish=20
    # Stable equal-time stream order tests the zero-duration begin/end pair.
    for _,r in sorted(posts,key=lambda x:x[0]):data+=r
    data+=record(18,finish)
    (path/'events-4242.bin').write_bytes(data)
    (path/'Info.plist').write_bytes(plistlib.dumps({'TargetPID':4242,'Instruments':['time-profiler','points-of-interest']+([] if no_alloc else ['allocations'])}))

def run(*args,code=0):
    p=subprocess.run([str(CLI),*map(str,args)],capture_output=True,text=True,timeout=30)
    assert p.returncode==code,(args,p.returncode,p.stdout,p.stderr)
    return p.stdout

path=out/'phases.gstrace';fixture(path)
text=run('report',path,'signposts','--rollup')
(out/'fixture-output.txt').write_text(text)
assert 'Clipped intervals: 0; unmatched begins: 1; unmatched ends: 1; truncated intervals: 1.' in text,text
rows={r['name']:r for r in csv.DictReader(io.StringIO(run('export',path,'--format','csv','--table','signpost-rollup')))}
def expect(name,**values):
    row=rows[name]
    for k,v in values.items():assert float(row[k])==v,(name,k,row[k],v)
expect('Style',count=2,total_ns=14000000,mean_ns=7000000,p50_ns=4000000,p95_ns=10000000,max_ns=10000000,min_ns=4000000,cpu_all_ms=45,cpu_own_ms=27,allocation_count=6,allocation_bytes=220)
expect('Layout',count=1,total_ns=5000000,cpu_all_ms=15,cpu_own_ms=8,allocation_count=3,allocation_bytes=90)
expect('Draw',count=1,total_ns=2000000,cpu_all_ms=10,cpu_own_ms=3,allocation_count=2,allocation_bytes=50)
expect('Worker',count=1,total_ns=7000000,cpu_all_ms=17,cpu_own_ms=7,allocation_count=4,allocation_bytes=100)
expect('Open',count=1,total_ns=3000000,truncated_count=1,unmatched_begin_count=1,cpu_all_ms=19,cpu_own_ms=0,allocation_count=1,allocation_bytes=80)
expect('Ghost',count=0,unmatched_end_count=1)
expect('Zero',count=1,total_ns=0,truncated_count=0)
assert rows['Style']['subsystem']=='trellis,perf'
assert json.loads(rows['Style']['events_json'])=={'Tick':4,'Paint':1,'Enter':1,'Exit':1},rows['Style']
assert json.loads(rows['Draw']['events_json'])=={'Tick':1,'Enter':1}
# Raw formatted exclusive output still exposes exact sampled ms and bytes.
def row_line(text,name):return next(l for l in text.splitlines() if l.endswith(' / '+name))
exclusive=run('report',path,'signposts','--rollup','--exclusive')
line=row_line(exclusive,'Style')
assert '9.00 ms' in line and '4.50 ms' in line and '30.000' in line and '19.000' in line and line.split('trellis,perf')[0].split()[-2:]==['3','130'],line
assert '3.00 ms' in row_line(exclusive,'Layout') and row_line(exclusive,'Layout').split('trellis,perf')[0].split()[-2:]==['1','40'],exclusive
assert 'events={Tick=3}' in exclusive,exclusive
clipped=run('report',path,'signposts','--rollup','--range','0.004-0.010')
assert 'Clipped intervals: 3;' in clipped and '26.000' in row_line(clipped,'Style') and '140' in row_line(clipped,'Style'),clipped
clipped_self=run('report',path,'signposts','--rollup','--exclusive','--range','0.004-0.010')
assert '2.00 ms' in row_line(clipped_self,'Style') and '11.000' in row_line(clipped_self,'Style'),clipped_self
worker=run('report',path,'signposts','--rollup','--thread','worker')
assert ' / Style' not in worker and ' / Worker' in worker and '17.000' in worker and '7.000' in worker,worker
main=run('report',path,'signposts','--rollup','--thread','main')
assert ' / Worker' not in main and '45.000' in row_line(main,'Style'),main
for sort in ['p95','max','total','count']:
    assert ' / Style' in run('report',path,'signposts','--rollup','--sort',sort)
for args in [('signposts','--exclusive'),('top','--rollup'),('signposts','--rollup','--sort','bad'),('signposts','--rollup','--range','0.01-0.005')]:run('report',path,*args,code=2)
unknown=out/'no-alloc.gstrace';fixture(unknown,no_alloc=True)
unknown_rows=list(csv.DictReader(io.StringIO(run('export',unknown,'--format','csv','--table','signpost-rollup'))))
assert all(r['allocations_recorded']=='0' and r['allocation_count']=='' and r['allocation_bytes']=='' for r in unknown_rows)
before=out/'before.gstrace';after=out/'after.gstrace';count=out/'count.gstrace'
fixture(before,[1]*19+[10]);fixture(after,[1]*18+[2,10]);fixture(count,[1]*20+[10])
diff=run('diff',before,after,'--kind','signposts','--fail-above','50',code=1)
assert '100.0%' in diff and 'Before count' in diff and 'Before total' in diff,diff
run('diff',before,after,'--kind','signposts','--limit','0','--fail-above','50',code=1)
run('diff',before,after,'--kind','signposts','--fail-above','100')
run('diff',before,count,'--kind','signposts','--fail-above','0')
run('diff',after,before,'--kind','signposts','--fail-above','0')
print('PASS exact nested inclusive/exclusive metrics, clipping, thread selection, unmatched/truncated/zero intervals, CSV, unavailable allocations and per-name p95 gates.')
print('Artifacts:',out)
print(text)
