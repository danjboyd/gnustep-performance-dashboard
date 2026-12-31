#!/usr/bin/env python3
"""Compile and exercise startup capture and the real generated replacement script."""
import json, os, shlex, subprocess, tempfile, time, unittest
from pathlib import Path
ROOT = Path(__file__).resolve().parents[1]
class Relaunch(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory(prefix='gp-argv-')
        cls.probe = Path(cls.tmp.name)/'probe'
        cfg = os.environ.get('GNUSTEP_CONFIG', 'gnustep-config')
        flags = shlex.split(subprocess.check_output([cfg, '--objc-flags'], text=True))
        libs = shlex.split(subprocess.check_output([cfg, '--base-libs'], text=True))
        subprocess.run(['make', '-s', '-C', str(ROOT/'third_party/gnustep-packager-updater/objc/GPUpdaterCore')], check=True)
        subprocess.run(['clang', *flags, '-I'+str(ROOT/'third_party/gnustep-packager-updater/objc/GPUpdaterCore/Headers'),
            str(ROOT/'Tests/fixtures/updater-relaunch-probe.m'),
            str(ROOT/'third_party/gnustep-packager-updater/objc/GPUpdaterCore/libGPUpdaterCore.a'),
            str(ROOT/'third_party/gnustep-packager-updater/objc/gp-update-helper/Source/monocypher/monocypher.c'),
            str(ROOT/'third_party/gnustep-packager-updater/objc/gp-update-helper/Source/monocypher/monocypher-ed25519.c'),
            *libs, '-o', str(cls.probe)], check=True)
    @classmethod
    def tearDownClass(cls): cls.tmp.cleanup()
    def probe_run(self, *args):
        return subprocess.run([str(self.probe), *args], capture_output=True, text=True)
    def test_empty_arguments(self):
        p=self.probe_run('capture'); self.assertEqual(p.returncode,0); self.assertEqual(json.loads(p.stdout),[])
    def test_original_vector(self):
        args=['-GSTheme','Sombre','two words',"a'b",'"quoted"','-leading','','$(touch SHOULD_NOT_EXIST)','λ']
        p=self.probe_run('capture',*args);self.assertEqual(p.returncode,0);self.assertEqual(json.loads(p.stdout),args)
    def test_oversized_argument(self):
        p=self.probe_run('capture','x'*32769);self.assertEqual(p.returncode,2);self.assertEqual(p.stdout,'');self.assertNotIn('xxxx',p.stderr)
    def test_capture_failure_continues_with_empty_plan(self):
        p=self.probe_run("fallback", "x"*32769)
        self.assertEqual(p.returncode,0)
        self.assertEqual(json.loads(p.stdout)["execution"]["relaunchArguments"],[])
        self.assertEqual(len(p.stderr.splitlines()),1)
        self.assertNotIn("xxxx",p.stderr)
    def test_private_plan_write(self):
        with tempfile.TemporaryDirectory() as d:
            f=Path(d)/"update-plan.json"
            f.write_text("old"); f.chmod(0o666)
            p=self.probe_run("private",str(f));self.assertEqual(p.returncode,0)
            self.assertEqual(f.stat().st_mode & 0o777,0o600)
            self.assertEqual(f.read_text(),"secret")
    def test_invalid_vectors(self): self.assertEqual(self.probe_run('invalid').returncode,0)
    def test_replacement_and_exact_relaunch(self):
        with tempfile.TemporaryDirectory(prefix='gp-apply-') as d:
            d=Path(d); current=d/'installed app'; downloaded=d/'download'; output=d/'argv.json'
            args=['-GSTheme','Sombre','two words',"a'b",'"quoted"','-leading','','$(touch SHOULD_NOT_EXIST)','λ']
            current.write_text('old'); current.chmod(0o755)
            downloaded.write_text('#!/usr/bin/python3\nimport json,sys\njson.dump(sys.argv[1:],open('+repr(str(output))+',"w"))\n')
            p=self.probe_run('script',str(d),str(current),str(downloaded),*args);self.assertEqual(p.returncode,0,p.stderr)
            self.assertEqual((d/'apply-appimage.sh').stat().st_mode & 0o777,0o600)
            plan=d/'update-plan.json';plan.write_text('private plan')
            sleeper=subprocess.Popen(['sleep','1'])
            try:
                apply=subprocess.Popen(['sh',str(d/'apply-appimage.sh'),str(sleeper.pid)])
                time.sleep(.15);self.assertIsNone(apply.poll());self.assertFalse(output.exists())
                sleeper.wait();self.assertEqual(apply.wait(timeout=10),0)
                # The relaunched app writes its argv after apply exits; allow
                # about 10 s for a loaded host.
                for _ in range(500):
                    if output.exists(): break
                    time.sleep(.02)
                self.assertEqual(json.loads(output.read_text()),args)
                self.assertEqual(json.loads((d/'state.json').read_text())['status'],'completed')
                self.assertFalse((d/'SHOULD_NOT_EXIST').exists())
                # The script and plan stay in this run's own folder; the
                # restarted app clears that folder when it starts.
                self.assertTrue((d/'apply-appimage.sh').exists())
            finally:
                if sleeper.poll() is None: sleeper.terminate();sleeper.wait()
if __name__=='__main__': unittest.main(verbosity=2)
