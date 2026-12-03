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

def trace(path, image, addresses, repeats=1, caller=None):
    path.mkdir()
    data = struct.pack('<8sIIIIQQIIII256s', b'GSPTRACE', 1, 312, 4242, 0,
                       1000000000, 0, 8, 1, 1000, 10000, str(image).encode())
    data += record(4, struct.pack('<QQQ', 0, 0x400000, 0x800000) + os.fsencode(image)+b'\0')
    for i, pc in enumerate(addresses, 1):
        data += record(6, frames([pc] + ([caller] if caller else [])), i)
        data += record(7, struct.pack('<QQIIQ', i*0x10000, 40 if i == 1 else 60, i, 0, 0))
    for n in range(repeats):
        for i, pc in enumerate(addresses):
            data += record(5, frames([pc] + ([caller] if caller else []), 3 if i == 0 else 7), 1, 1000000000+n*1000+i*1000000)
    data += record(18, time=1100000000)
    (path/'events-4242.bin').write_bytes(data)
    (path/'Info.plist').write_bytes(plistlib.dumps({'TargetPID':4242,'Instruments':['time-profiler','allocations']}))

# objdump -d rows of a function: the return address of its first direct call
# to target, which is the address of the next instruction.  x86 calls with
# call (callq in older objdump), aarch64 with bl.
CALL_MNEMONICS = {'call', 'callq', 'bl'}
def return_after_call(body, target):
    rows = [(re.match(r'\s*([0-9a-f]+):\s+(\S+)', row), row) for row in body]
    rows = [(int(m.group(1), 16), m.group(2), row) for m, row in rows if m]
    calls = [i for i, (_, mnemonic, row) in enumerate(rows)
             if mnemonic in CALL_MNEMONICS and row.rstrip().endswith('<%s>' % target)]
    assert calls and calls[0] + 1 < len(rows), ('no call to %s' % target, body)
    return rows[calls[0] + 1][0]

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
# Raw caller return PC is the first instruction of the next source line.
# All displayed stack symbols carry the once-adjusted PC, also used by inspector.
caller_pc=names['pd_return_pc']
caller_locations=run(['/usr/bin/addr2line','-e',image,hex(caller_pc-1),hex(caller_pc)]).splitlines()
assert caller_locations[0] != caller_locations[1],caller_locations
call_line=caller_locations[0].split(':')[-1]
next_line=caller_locations[1].split(':')[-1]
assert call_line=='302' and next_line=='401',caller_locations
caller_trace=out/'caller.gstrace';trace(caller_trace,image,[pcs[0]],caller=caller_pc)
for kind in [('calltree','--lines'),('top','--lines'),('allocations','--by-stack','--lines'),('top','--by-line'),('allocations','--by-line')]:
    text=run([CLI,'report',caller_trace,*kind])
    assert 'line-fixture.c:'+call_line in text and 'line-fixture.c:'+next_line not in text,(kind,text)
text=run([CLI,'report',path,'top','--by-line'])
assert 'line-fixture.c:102' in text and 'line-fixture.c:202' in text,text
assert re.search(r'3\.00 ms\s+30\.0%',text) and re.search(r'7\.00 ms\s+70\.0%',text),text
text=run([CLI,'report',path,'allocations','--by-line'])
assert 'line-fixture.c:102' in text and 'line-fixture.c:202' in text,text
assert '40 B' in text and '60 B' in text,text
for args in [('logs','--lines'),('allocations','--lines'),('calltree','--by-line')]:
    p=subprocess.run([str(CLI),'report',str(path),*args],capture_output=True,text=True,timeout=10)
    assert p.returncode==2 and 'requires' in p.stderr or p.returncode==2 and 'applies' in p.stderr,(args,p.stderr)
selected=run([CLI,'report',path,'top','--by-line','--range','0-0.0005'])
assert '3.00 ms' in selected and 'line-fixture.c:102' in selected and 'line-fixture.c:202' not in selected,selected
stripped=out/'stripped-work'
run(['cp',image,stripped]);run(['strip','--strip-debug',stripped])
unknown_trace=out/'unknown.gstrace'
trace(unknown_trace,stripped,pcs)
unknown=run([CLI,'report',unknown_trace,'top','--by-line'])
assert '[source unavailable]' in unknown,unknown
# DWARF line 0 ("no source line") names its file instead of reading as
# missing debug info, and each frame of an inline chain keeps its own answer:
# the outer frame must not borrow the inner frame's line.  A scripted
# addr2line gives the exact chains (compilers emit line 0 unpredictably).
line0_tool=out/'line0-addr2line'
line0_tool.write_text('''#!/usr/bin/python3
import sys
for s in sys.stdin:
 a=int(s,16)
 if a==0xffffffffffffffff:print('0xffffffffffffffff\\n??\\n??:0',flush=True)
 elif a==%d:print(hex(a)+'\\ninner_fn\\n/src/inner.c:12\\npd_line_a\\n/src/outer.c:0',flush=True)
 else:print(hex(a)+'\\npd_line_b\\n/src/generated.c:0',flush=True)
''' % pcs[0])
line0_tool.chmod(0o700)
line0_env=dict(os.environ,GSP_ADDR2LINE=str(line0_tool))
chain_trace=out/'line0-chain.gstrace';trace(chain_trace,image,[pcs[0]])
text=run([CLI,'report',chain_trace,'calltree','--lines'],env=line0_env)
rows=[row for row in text.splitlines() if '(line-work)' in row]
assert len(rows)==2 and 'inner_fn [inline]' in rows[1] and '/src/inner.c:12' in rows[1],text
assert '[/src/outer.c: no line number]' in rows[0] and 'inner.c' not in rows[0] and '[representative]' not in rows[0],text
text=run([CLI,'report',path,'top','--by-line'],env=line0_env)
assert '[/src/generated.c: no line number]' in text and '[source unavailable]' not in text,text
# Real nested inline DWARF from an optimized executable, with exact weights.
inline_image=out/'inline-work'
run(['cc','-O2','-g','-no-pie',ROOT/'Tests/fixtures/inline-frames.c','-o',inline_image])
inline_names={row.split()[-1]:int(row.split()[0],16) for row in run(['nm','--defined-only',inline_image]).splitlines() if len(row.split())>=3}
# -O2 may move an inline instruction across the assembly label. Select a
# decoded line entry certified by the compiler's debug map for outer self.
line_rows=run(['readelf','--debug-dump=decodedline',inline_image]).splitlines()
outer_pcs=[int(row.split()[2],16) for row in line_rows if len(row.split())>=3
           and row.split()[0]=='inline-fixture.c' and row.split()[1]=='503'
           and row.split()[2].startswith('0x')]
assert outer_pcs,line_rows
outer_pc=next((pc for pc in outer_pcs if
               run(['/usr/bin/addr2line','-i','-f','-C','-e',inline_image,hex(pc)]).splitlines()
               == ['real_caller',str(ROOT/'inline-fixture.c')+':503']),None)
assert outer_pc is not None,outer_pcs
inline_pcs=[inline_names['pd_inline_leaf'],outer_pc]
chain=run(['/usr/bin/addr2line','-i','-f','-C','-e',inline_image,hex(inline_pcs[0])])
assert 'forced_inline_accessor' in chain and 'inline_middle' in chain and 'real_caller' in chain,chain
inline_trace=out/'inline.gstrace'
trace(inline_trace,inline_image,inline_pcs)
text=run([CLI,'report',inline_trace,'top','--lines'])
assert re.search(r'3\.00 ms\s+30\.0%.*forced_inline_accessor \[inline\]',text),text
assert re.search(r'7\.00 ms\s+70\.0%.*real_caller',text),text
assert 'inline_middle [inline]' in text,text
assert 'forced_inline_accessor [inline]' in run([CLI,'report',inline_trace,'top'])
text=run([CLI,'report',inline_trace,'calltree','--lines'])
assert text.index('real_caller') < text.index('inline_middle [inline]') < text.index('forced_inline_accessor [inline]'),text
text=run([CLI,'report',inline_trace,'allocations','--by-stack','--lines'])
assert re.search(r'40 B(?:ytes)?\s+40\.0%\s+40 B(?:ytes)?.*forced_inline_accessor \[inline\]',text),text
assert re.search(r'100 B(?:ytes)?\s+100\.0%\s+60 B(?:ytes)?.*real_caller',text),text
text=run([CLI,'report',inline_trace,'top','--by-line'])
assert 'inline-fixture.c:302' in text and 'inline-fixture.c:503' in text,text
# Portable traces carry no inline frames: compare physical top functions
# between the recording host (debug info present) and a name-only snapshot.
portable_dir=out/'portable';portable_dir.mkdir()
portable_image=portable_dir/inline_image.name
run(['cp',inline_image,portable_image])
portable_trace=out/'portable.gstrace';trace(portable_trace,portable_image,inline_pcs)
run([CLI,'symbolicate',portable_trace,'--embed'])
native_top={mode:json.loads(run([CLI,'export',portable_trace,'--format','json',*mode]))['topFunctions']
            for mode in [(),('--physical-frames',)]}
portable_image.unlink()
moved_top={mode:json.loads(run([CLI,'export',portable_trace,'--format','json',*mode]))['topFunctions']
           for mode in [(),('--physical-frames',)]}
assert any(row['symbol']=='forced_inline_accessor [inline]' for row in native_top[()]),native_top
assert native_top[()]!=moved_top[()],(native_top,moved_top)  # control
physical=native_top[('--physical-frames',)]
assert physical==moved_top[('--physical-frames',)],(physical,moved_top)
assert not any('[inline]' in row['symbol'] for row in physical),physical
assert [(r['symbol'],r['self'],r['total']) for r in physical]==[('real_caller',10,10)],physical
# A static inline defined in a header, inlined by clang -O2 with DWARF 5
# ranges (Trellis's TRChildStyle). binutils addr2line 2.44 drops that frame
# and names its header line after the caller; the symbolicator prefers
# llvm-addr2line, which reads the range list.
# PD_PACKAGED_ADDR2LINE names the staged runtime/bin/llvm-addr2line (the
# AppImage's static llvm-symbolizer): then this check runs against that tool
# and may not be skipped.
packaged_tool=os.environ.get('PD_PACKAGED_ADDR2LINE')
if packaged_tool:
    assert os.path.isabs(packaged_tool) and os.access(packaged_tool,os.X_OK),'PD_PACKAGED_ADDR2LINE is not an executable absolute path: '+packaged_tool
    assert os.access('/usr/bin/clang',os.X_OK),'the packaged addr2line check needs clang'
    print('header inline naming: packaged tool',packaged_tool,flush=True)
llvm_tools=[packaged_tool] if packaged_tool else [t for t in ['/usr/bin/llvm-addr2line',*sorted(Path('/usr/bin').glob('llvm-addr2line-*')),
                        *sorted(Path('/usr/lib').glob('llvm-*/bin/llvm-addr2line'))] if os.access(t,os.X_OK)]
if not llvm_tools or not os.access('/usr/bin/clang',os.X_OK):
    print('SKIP header inline naming: needs clang and llvm-addr2line', flush=True)
else:
    header_image=out/'header-inline'
    run(['/usr/bin/clang','-O2','-gdwarf-5','-no-pie',ROOT/'Tests/fixtures/header-inline/layout.c',
         ROOT/'Tests/fixtures/header-inline/storage.c','-o',header_image])
    header_names={row.split()[-1]:int(row.split()[0],16) for row in run(['nm','--defined-only',header_image]).splitlines() if len(row.split())>=3}
    body=run(['objdump','-d','--no-show-raw-insn',header_image]).split('<layout_node>:',1)[1].split('\n\n',1)[0].splitlines()
    header_return=return_after_call(body,'style_storage')
    header_trace=out/'header-inline.gstrace'
    trace(header_trace,header_image,[header_names['style_storage']],caller=header_return)
    def header_tree(tool, report=('calltree','--lines')):
        env=dict(os.environ,GSP_ADDR2LINE=str(tool))
        return run([CLI,'report',header_trace,*report],env=env)
    text=header_tree(llvm_tools[0])
    rows=[row for row in text.splitlines() if '[inline]' in row]
    assert len(rows)==2 and 'layout_flex [inline]' in rows[0] and 'layout.c:6' in rows[0],text
    assert 'child_style [inline]' in rows[1] and 'style.h:12' in rows[1],text
    assert text.index('layout_node') < text.index('layout_flex [inline]') < text.index('child_style [inline]') < text.index('style_storage'),text
    # The same chain in allocations --by-line: each line's row is named by
    # the inline function it is in, not by the physical function that
    # contains it (Trellis: TRLayout.m:871 in TRLayoutFlex [inline], shown
    # as TRLayoutNode under binutils).
    text=header_tree(llvm_tools[0],('allocations','--by-line'))
    named=[(row.split('  (header-inline)')[0].split('  ')[-1].strip(), row)
           for row in text.splitlines() if '(header-inline)' in row]
    assert any(n=='layout_flex [inline]' and 'layout.c:6' in r for n,r in named),text
    assert any(n=='child_style [inline]' and 'style.h:12' in r for n,r in named),text
    assert not any(n=='layout_node' and ('layout.c:6' in r or 'style.h' in r) for n,r in named),text
    # PD_PACKAGED_GSTRACE names the packaged gstrace wrapper (the extracted
    # AppImage's usr/runtime/bin/gstrace): run it with no GSP_ADDR2LINE, so it
    # must find the packaged tool by its own path.  The tool must sit where
    # that search looks first, beside gstrace-bin.  Where the host has no
    # llvm-addr2line (the CSD review image), the correct chain also proves
    # the packaged tool was the one used; binutils misnames it.
    packaged_gstrace=os.environ.get('PD_PACKAGED_GSTRACE')
    if packaged_gstrace:
        bin_dir=Path(packaged_gstrace).resolve().parent
        assert (bin_dir/'gstrace-bin').is_file() and os.access(bin_dir/'llvm-addr2line',os.X_OK), \
            'packaged llvm-addr2line is not beside gstrace-bin in '+str(bin_dir)
        env={k:v for k,v in os.environ.items() if k!='GSP_ADDR2LINE'}
        text=run([packaged_gstrace,'report',header_trace,'calltree','--lines'],env=env)
        rows=[row for row in text.splitlines() if '[inline]' in row]
        assert len(rows)==2 and 'layout_flex [inline]' in rows[0] and 'layout.c:6' in rows[0],text
        assert 'child_style [inline]' in rows[1] and 'style.h:12' in rows[1],text
        host_llvm=[t for t in ['/usr/bin/llvm-addr2line',*Path('/usr/bin').glob('llvm-addr2line-*'),
                               *Path('/usr/lib').glob('llvm-*/bin/llvm-addr2line')] if os.access(t,os.X_OK)]
        print('header inline naming: packaged gstrace, own lookup,',
              'host has llvm-addr2line too (lookup order covered by the stand-in check)' if host_llvm
              else 'no host llvm-addr2line (the packaged tool named it)', flush=True)
    # Control: binutils on the same trace, which shows the reported failure
    # while that bug lasts (printed, not asserted, so a fixed binutils passes).
    if os.access('/usr/bin/addr2line',os.X_OK):
        control=header_tree('/usr/bin/addr2line')
        print('header inline under binutils addr2line:',
              'misnamed (known binutils limit)' if 'child_style [inline]' not in control else 'named', flush=True)
        control=header_tree('/usr/bin/addr2line',('allocations','--by-line'))
        print('header inline allocations --by-line under binutils addr2line:',
              'misnamed (known binutils limit)' if 'child_style [inline]' not in control else 'named', flush=True)
# Compile a small framework consumer for protocol lifetime and timing probes.
flags=shlex.split(run(['gnustep-config','--objc-flags']))
libs=shlex.split(run(['gnustep-config','--base-libs']))
harness=out/'source-lookup'
run(['clang',*flags,'-fobjc-arc','-I'+str(ROOT),'-I'+str(ROOT/'Runtime/include'),
     ROOT/'Tests/fixtures/source-lookup.m','-o',harness,'-L'+str(ROOT/'GSPerformance/obj'),
     '-lGSPerformance','-Wl,-rpath,'+str(ROOT/'GSPerformance/obj'),*libs])
assert 'call-site line' in run([harness,'caller',caller_trace,'line-fixture.c:'+call_line])
# Tool startup, protocol framing, Windows drive colons, and unexpected exit.
for mode in ['normal','dead','malformed','stalled','slow-first','slow-later']:
    tool=out/('tool-'+mode)
    count=out/('launches-'+mode)
    body='''#!/usr/bin/python3
import sys,time
request=0
with open(%r,'a') as f:f.write('launch\\n')
for s in sys.stdin:
 a=int(s,16)
 if a == 0xffffffffffffffff:
  print('0xffffffffffffffff\\n??\\n??:0',flush=True)
 else:
  request+=1
  SLEEP_HOOK
  print(hex(a)+'\\ninner\\n/src/inner.cc:12 (discriminator 2)\\nouter\\nC:/src/caller.cc:42',flush=True)
''' % str(count)
    body=body.replace('SLEEP_HOOK', 'time.sleep(3.3) if request==1 else None' if mode=='slow-first' else 'time.sleep(3.3) if request==2 else None' if mode=='slow-later' else 'pass')
    if mode=='dead': body=body[:body.index('for s')]+"sys.exit(1)\n"
    if mode=='malformed': body=body[:body.index('for s')]+"print('malformed',flush=True)\n"
    if mode=='stalled': body=body[:body.index('for s')]+"time.sleep(60)\n"
    tool.write_text(body);tool.chmod(0o700)
    run([harness,'session',tool,'ok' if mode in ['normal','slow-first'] else 'stall' if mode=='stalled' else 'later' if mode=='slow-later' else 'fail'])
    assert count.read_text().splitlines()==['launch'],mode
    print('PASS helper mode:',mode,flush=True)
# Two persistent process failures must select the bounded one-shot path.
for mode in ['retry','one-shot','recover','async','async-invalidate']:
    tool=out/('image-tool-'+mode);count=out/('image-launches-'+mode)
    body='''#!/usr/bin/python3
import sys,time,pathlib
p=pathlib.Path(%r)
n=len(p.read_text().splitlines()) if p.exists() else 0
with p.open('a') as f:f.write('launch\\n')
MODE=%r
if not sys.argv[-1].startswith('0x'):
 if MODE in ['one-shot','recover'] or (MODE=='retry' and n==0):sys.exit(1)
 request=0
 for s in sys.stdin:
  a=int(s,16)
  if a==0xffffffffffffffff:print('0xffffffffffffffff\\n??\\n??:0',flush=True)
  else:
   request+=1
   if MODE.startswith('async') and request==1:
    pathlib.Path(str(p)+'.ready').write_text('ready')
    time.sleep(3.3)
   print(hex(a)+'\\ninner\\n/src/inner.cc:12\\nouter\\nC:/src/caller.cc:42',flush=True)
else:
 if MODE=='recover' and n==2:sys.exit(1)
 print(sys.argv[-2]+'\\ninner\\n/src/inner.cc:12\\nouter\\nC:/src/caller.cc:42\\n0xffffffffffffffff\\n??\\n??:0',flush=True)
''' % (str(count),mode)
    tool.write_text(body);tool.chmod(0o700)
    if mode=='recover':run([harness,'cache-session',tool,path])
    elif mode.startswith('async'):print(run([harness,'async-invalidate' if mode=='async-invalidate' else 'async-session',tool,path]),end='')
    else:run([harness,'image-session',tool,'ok'])
    expected={'retry':2,'one-shot':4,'recover':6,'async':1,'async-invalidate':2}[mode]
    assert len(count.read_text().splitlines())==expected,(mode,count.read_text())
    print('PASS image mode:',mode,'launches=',expected,flush=True)
# An image whose helper always times out: across repeated GUI refreshes it
# costs at most two persistent tries plus one one-shot, then is unavailable.
pie=out/'inline-work-pie'
run(['cc','-O2','-g','-fPIE','-pie',ROOT/'Tests/fixtures/inline-frames.c','-o',pie])
pie_names={row.split()[-1]:int(row.split()[0],16) for row in run(['nm','--defined-only',pie]).splitlines() if len(row.split())>=3}
pie_base=0x10000000
two=out/'two-images.gstrace';two.mkdir()
data=struct.pack('<8sIIIIQQIIII256s',b'GSPTRACE',1,312,4242,0,1000000000,0,8,1,1000,10000,str(image).encode())
data+=record(4,struct.pack('<QQQ',0,0x400000,0x800000)+os.fsencode(image)+b'\0')
data+=record(4,struct.pack('<QQQ',pie_base,pie_base,pie_base+0x800000)+os.fsencode(pie)+b'\0')
for i,pc in enumerate([*pcs,pie_base+pie_names['pd_inline_leaf']],1):
    data+=record(6,frames([pc]),i)
    data+=record(5,frames([pc],3),1,1000000000+i*1000)
data+=record(18,time=1100000000)
(two/'events-4242.bin').write_bytes(data)
(two/'Info.plist').write_bytes(plistlib.dumps({'TargetPID':4242,'Instruments':['time-profiler']}))
tool=out/'image-tool-unavailable';launches=out/'unavailable-launches'
tool.write_text('''#!/usr/bin/python3
import sys,time,pathlib
image=sys.argv[sys.argv.index('-e')+1]
name=pathlib.Path(image).name
with open(%r+'-'+name,'a') as f:f.write('launch\\n')
if name!='inline-work-pie':
 time.sleep(60);sys.exit(0)
if sys.argv[-1].startswith('0x'):
 print(sys.argv[-2]+'\\nfn\\n/src/libc.c:7\\n0xffffffffffffffff\\n??\\n??:0',flush=True);sys.exit(0)
for s in sys.stdin:
 a=int(s,16)
 if a==0xffffffffffffffff:print('0xffffffffffffffff\\n??\\n??:0',flush=True)
 else:print(hex(a)+'\\nfn\\n/src/libc.c:7',flush=True)
''' % str(launches));tool.chmod(0o700)
print(run([harness,'unavailable-gui',tool,two]),end='')
counts={p.name:len(p.read_text().splitlines()) for p in out.glob('unavailable-launches-*')}
bad=[n for p,n in counts.items() if not p.endswith('inline-work-pie')]
assert bad and all(n<=3 for n in bad),counts
print('PASS unavailable image launches:',counts,flush=True)
print('PASS source reports, line self-time/bytes, persistent helper and bounded failure paths.',flush=True)
print(json.dumps({'harness':str(harness),'trace':str(path),'out':str(out)}))
