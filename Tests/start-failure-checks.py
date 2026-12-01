#!/usr/bin/env python3
"""Startup diagnostics, bounded ephemeral stderr and guarded trace replacement."""
from pathlib import Path
import os, re, subprocess, tempfile
ROOT=Path(__file__).resolve().parents[1]
CLI=ROOT/'Tools/gstrace/obj/gstrace'
OUT=ROOT/'Tests/out/start-failures';OUT.mkdir(parents=True,exist_ok=True)
work=Path(tempfile.mkdtemp(prefix='run-',dir=OUT))

def command(*args,code=0):
 p=subprocess.run([str(a) for a in args],text=True,capture_output=True,timeout=30)
 assert p.returncode==code,(args,p.returncode,p.stdout,p.stderr)
 return p

def record(name,target,*args,code=0,options=()):
 path=work/(name+'.gstrace')
 p=command(CLI,'record','--template','Blank','--min-free','0','-o',path,*options,'--launch',target,*args,code=code)
 (work/(name+'.log')).write_text(p.stdout+p.stderr)
 return path,p

(work/'missing.c').write_text('int missing(void) { return 5; }\n')
command('cc','-shared','-fPIC',work/'missing.c','-Wl,-soname,libpd-missing.so','-o',work/'libpd-missing.so')
(work/'target.c').write_text('extern int missing(void); int main(void) { return missing(); }\n')
command('cc',work/'target.c','-L'+str(work),'-lpd-missing','-Wl,-rpath,'+str(work),'-o',work/'missing-target')
(work/'libpd-missing.so').unlink()
path,p=record('missing-lib',work/'missing-target',code=127)
assert 'target exited with status 127' in p.stderr and 'required shared library' in p.stderr,p.stderr
assert 'libpd-missing.so' in p.stderr.split('Target stderr tail (',1)[1]
assert not (path/'output.txt').exists()
path,p=record('nonexistent',work/'not-here',code=1)
assert 'ENOENT' in p.stderr,p.stderr
(work/'denied').write_text('#!/bin/sh\nexit 0\n');(work/'denied').chmod(0o600)
path,p=record('permission',work/'denied',code=1)
assert 'EACCES' in p.stderr,p.stderr
(work/'no-record.c').write_text('#include <stdio.h>\n#include <signal.h>\nint main(int n,char**v) { if(n>1) raise(SIGKILL); puts("STDOUT_MARK"); for(int i=0;i<200;i++) fprintf(stderr,"tail-line-%03d %0120d\\n",i,0); return 127; }\n')
command('cc',work/'no-record.c','-o',work/'no-record')
path,p=record('signal',work/'no-record','kill',code=137,options=('--env','GSP_OUTPUT='))
assert 'target terminated by signal 9' in p.stderr,p.stderr
path,p=record('tail',work/'no-record',code=127,options=('--env','GSP_OUTPUT='))
assert 'STDOUT_MARK' in p.stdout
final=p.stderr.split('Target stderr tail (',1)[1].split('\n',1)[1].split('gstrace:',1)[0]
assert 'tail-line-180' in final and 'tail-line-199' in final and 'tail-line-179' not in final,final
assert len(final.encode())<16385
assert not (path/'output.txt').exists()
# A real, marked bundle is replaceable. Unmarked directories and symlinks survive.
path,p=record('replace','/bin/true')
(path/'sentinel').write_text('old')
p=command(CLI,'record','--template','Blank','--min-free','0','-o',path,'--launch','/bin/true',code=1)
assert '--force' in p.stderr and (path/'sentinel').exists()
command(CLI,'record','--template','Blank','--min-free','0','-o',path,'--force','--launch','/bin/true')
assert not (path/'sentinel').exists()
for name,info in [('arbitrary',None),('fake-info','{ FormatVersion = 1; RecorderVersion = "test"; }')]:
 target=work/(name+'.gstrace');target.mkdir();(target/'keep').write_text('keep')
 if info:(target/'Info.plist').write_text(info)
 p=command(CLI,'record','--force','-o',target,'--launch','/bin/true',code=1)
 assert '--force refused' in p.stderr and (target/'keep').read_text()=='keep',p.stderr
link=work/'linked.gstrace';link.symlink_to(path,target_is_directory=True)
p=command(CLI,'record','--force','-o',link,'--launch','/bin/true',code=1)
assert '--force refused' in p.stderr and link.is_symlink(),p.stderr
print('startup diagnostics and guarded --force checks passed; evidence',work)
