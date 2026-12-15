#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""End-to-end display counts, event-to-paint timing, disablement and hook cost."""
from pathlib import Path
import json
import os, re, shutil, statistics, struct, subprocess
ROOT=Path(__file__).resolve().parents[1]
OUT=ROOT/'Tests/out/display-cycle';OUT.mkdir(exist_ok=True)
CLI=ROOT/'Tools/gstrace/obj/gstrace'
FIXTURE=Path(os.environ.get('PD_DISPLAY_FIXTURE',ROOT/'Tests/out/display-cycle-fixture'))

def run(*args,env=None,check=True):
    # Bounded like the L6 welcome checks: a GUI fixture must never block the suite.
    try:
        p=subprocess.run([str(x) for x in args],text=True,stdout=subprocess.PIPE,
                         stderr=subprocess.STDOUT,timeout=90,env=env)
    except subprocess.TimeoutExpired as e:
        raise AssertionError((args,'timed out after 90 s',e.stdout))
    if check and p.returncode: raise AssertionError((args,p.returncode,p.stdout))
    return p.stdout if check else (p.returncode,p.stdout)

def capture(name,enabled,*args,theme='Adwaita'):
    path=OUT/(name+'.gstrace')
    if path.exists():shutil.rmtree(path)
    # --instrument verifies addable display support; template path is tested too.
    options=['--template','Display Cycle'] if enabled and name=='Adwaita' else ['--template','Blank']
    if enabled and name!='Adwaita':options+=['--instrument','display']
    output=run(CLI,'record','--output',path,'--min-free','0',*options,'--launch',FIXTURE,*args,'-GSTheme',theme)
    (OUT/(name+'.log')).write_text(output)
    assert 'capture complete' in output,output
    return path,output

def records(path):
    names={}; rows=[]; dropped=0
    for stream in path.glob('events-*.bin'):
        data=stream.read_bytes();position=struct.unpack_from('<I',data,12)[0]
        while position<len(data):
            kind,flags,size,time,tid,aux=struct.unpack_from('<HHIQII',data,position)
            assert size>=24 and position+size<=len(data)
            payload=data[position+24:position+size]
            if kind==1:names[aux]=payload.split(b'\0')[0].decode()
            if kind==11:
                ident,sub,cat,name,length=struct.unpack_from('<QIIII',payload)
                rows.append((time,tid,aux,ident,sub,cat,name,payload[24:24+length].decode()))
            if kind==17:dropped+=struct.unpack_from('<Q',payload)[0]
            position+=size
    return names,rows,dropped

def parse_line(line):
    return dict(re.findall(r'(\w+)=([^\s]+)',line))

def report(path,*args):
    return run(CLI,'report',path,'display',*args)

# A theme activating after install replaces the hooked sendEvent: IMP. The
# writer must reinstall the hook; a wrapper that saved the hook as its
# original must not loop or count twice. Exactly one interval per event.
path,log=capture('theme-race',True,'--theme-race')
assert 'theme-race a_calls=3 b_calls=3' in log,log
names,rows,dropped=records(path)
assert not dropped,dropped
markers=[r for r in rows if r[2]==1 and names.get(r[5])=='event-handling' and r[7]=='v1 type=15']
assert len(markers)==6,(len(markers),log)
reinstalled=[r for r in rows if names.get(r[6])=='hooks-reinstalled']
assert len(reinstalled)>=2,reinstalled
print('theme race: hook reinstalled after replacement; 6 marker events, one interval each',flush=True)

# A packaged recorder copies the agent out of the AppImage mount before the
# target loads it (stableAgentPath), and the agent loads the display
# companion from beside itself. Record the Display Cycle the same way from a
# source build: a stand-in mount, APPDIR pointing at it, and a private cache.
RUNTIME=ROOT/'Runtime/obj'
def relocated(name,companion):
    mount=OUT/(name+'-mount');cache=OUT/(name+'-cache')
    for d in (mount,cache):
        if d.exists():shutil.rmtree(d)
    lib=mount/'usr/lib';lib.mkdir(parents=True);cache.mkdir(mode=0o700)
    libs=['libgsperf-agent.so']+(['libgsperf-display.so'] if companion else [])
    for f in libs:shutil.copy2(RUNTIME/f,lib/f)
    env=dict(os.environ,APPDIR=str(mount),GSP_AGENT_PATH=str(lib/'libgsperf-agent.so'),
             XDG_RUNTIME_DIR=str(cache))
    path=OUT/(name+'.gstrace')
    if path.exists():shutil.rmtree(path)
    code,output=run(CLI,'record','--output',path,'--min-free','0','--template','Display Cycle',
                    '--launch',FIXTURE,OUT/(name+'.png'),env=env,check=False)
    (OUT/(name+'.log')).write_text(output)
    copied=sorted(p.name for p in cache.glob('performance-dashboard/*/*') if not p.name.startswith('.'))
    names,rows,dropped=records(path) if path.exists() else ({},[],0)
    unavailable=[r for r in rows if names.get(r[6])=='hooks-unavailable']
    display=[r for r in rows if r[2]==1 and names.get(r[4])=='gsperf.display' and names.get(r[5])=='view-display'
             and names.get(r[6]) in ('PDStormView','PDSlowView')]
    return code,output,copied,unavailable,display

code,output,copied,unavailable,display=relocated('relocated',True)
assert code==0 and 'capture complete' in output,(code,output)
assert copied==['libgsperf-agent.so','libgsperf-display.so'],copied
assert not unavailable and len(display)>=5,(len(unavailable),len(display),output)
shown=len(display)
# Negative control: the same recording with no companion to copy loses the
# hooks exactly as the packaged v0.1.10 failure did.
code,output,copied,unavailable,display=relocated('relocated-nocompanion',False)
assert copied==['libgsperf-agent.so'],copied
assert unavailable,(code,output)
print(f'relocated agent: companion copied beside the agent, hooks installed, {shown} fixture view displays; '
      'control without the companion reports hooks-unavailable',flush=True)

for theme in ['Adwaita','Sombre']:
    path,log=capture(theme,True,OUT/(theme+'.png'),theme=theme)
    names,rows,dropped=records(path)
    assert not dropped,(theme,dropped)
    assert 'exception recovery attempts=2' in log,log
    begins={r[3] for r in rows if r[2]==1}
    ends={r[3] for r in rows if r[2]==2}
    assert begins==ends,(theme,begins-ends,ends-begins)
    wall,begin,end=map(int,re.search(r'wall_ns=(\d+) begin_ns=(\d+) end_ns=(\d+)',log).groups())
    stream=next(path.glob('events-*.bin')).read_bytes()
    start=struct.unpack_from('<Q',stream,24)[0]
    selection=f'{(begin-start)/1e9:.9f}-{(end-start)/1e9:.9f}'
    text=report(path,'--range',selection)
    (OUT/(theme+'-report.txt')).write_text(text)
    leaves=[r for r in rows if begin<=r[0]<end and names[r[4]]=='gsperf.display' and names[r[6]] in ['PDStormView','PDSlowView']]
    for cls,count in [('PDStormView',4),('PDSlowView',1)]:
        assert sum(r[2]==1 and names[r[5]]=='view-display' and names[r[6]]==cls for r in leaves)==count
        assert sum(r[2]==0 and names[r[5]]=='invalidation' and names[r[6]]==cls for r in leaves)==count*7
    latency=[parse_line(l) for l in text.splitlines() if l.startswith('latency ')]
    assert len(latency)==1,text
    assert wall-5_000_000<=int(latency[0]['duration_ns'])<=wall,text
    assert int(latency[0]['event_ns'])>=90_000_000,text # native button's highlight delay
    views=[parse_line(l) for l in text.splitlines() if l.startswith('view ')]
    fixture_views=[r for r in views if r['class'] in ['PDStormView','PDSlowView']]
    assert fixture_views[0]['class']=='PDSlowView',fixture_views
    slow=fixture_views[0]
    assert 4_000_000<=int(slow['exclusive_ns'])<100_000_000,slow
    assert float(slow['requested_area'])==11200,slow
    assert int(slow['invalidations'])==7,slow
    fast=next(v for v in views if v['class']=='PDStormView')
    assert int(fast['display_calls'])==4 and int(fast['invalidations'])==28,fast
    whole=report(path);(OUT/(theme+'-whole.txt')).write_text(whole)
    count=int(re.search(r'unattributed_display_passes count=(\d+)',whole)[1]);assert count>=2,whole
    assert int(re.search(r'loaded_view_display_overrides=(\d+)',whole)[1])>=1
    print(f'{theme}: exact 4+1 display/draw calls, 28+7 invalidations, slow class first; latency {latency[0]["duration_ns"]} ns vs fixture {wall} ns')

# Each process verifies the base IMP belongs to the companion iff enabled,
# and the disabled process verifies that the companion was not loaded.
measurements={False:[],True:[]}
for i in range(3):
    for enabled in [False,True]:
        path,log=capture(f'cost-{i}-{int(enabled)}',enabled,'benchmark')
        names,rows,dropped=records(path);assert not dropped,(path,dropped)
        if not enabled:assert not any(names[r[4]]=='gsperf.display' for r in rows)
        else:
            for cat,kind,count in [('view-display',1,20001),('invalidation',0,20000)]:
                actual=sum(r[2]==kind and names[r[5]]==cat and names[r[6]]=='PDBenchmarkView' for r in rows)
                assert actual==count,(cat,actual,count)
        m=re.search(r'benchmark enabled=\d count=20000 display_ns=([\d.]+) invalidation_ns=([\d.]+)',log)
        assert m,log
        measurements[enabled].append(tuple(map(float,m.groups())))
medians={str(k):[statistics.median(v[i] for v in values) for i in range(2)] for k,values in measurements.items()}
delta=[medians['True'][i]-medians['False'][i] for i in range(2)]
assert all(d<1000 for d in delta),(medians,delta)
(OUT/'cost.json').write_text(json.dumps({'runs':{str(k):v for k,v in measurements.items()},'median_ns':medians,'added_ns':delta},indent=2))
print(f'added median per call: view display {delta[0]:.3f} ns; invalidation {delta[1]:.3f} ns (3 processes x 20000 calls; no drops)')
print('Display Cycle checks passed')
