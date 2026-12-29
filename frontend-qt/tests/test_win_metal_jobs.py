"""Exercise the Windows shader subprocess hook without requiring an Apple SDK."""
import io
import os
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from nspb_qt.win import metal_jobs, shim


class MetalPlatformTests(unittest.TestCase):
    def test_generated_shim_leaves_non_windows_and_opt_out_untouched(self):
        # Run the actual bootstrap in isolation, never patch the test runner's OS modules.
        with tempfile.TemporaryDirectory() as td:
            shim.install(Path(td))
            code = '''
import os, subprocess, sys
before = os.unlink, os.replace, subprocess.Popen.__init__, subprocess.run
os.name, sys.platform = sys.argv[1:3]
import sitecustomize
assert not hasattr(sitecustomize, '_patch_dmsh_pch_module')
assert 'nspb_qt.win.metal_jobs' not in sys.modules
assert before == (os.unlink, os.replace, subprocess.Popen.__init__, subprocess.run)
'''
            for system, platform in [('posix', 'darwin'), ('posix', 'linux'), ('nt', 'win32')]:
                env = dict(os.environ, PYTHONPATH=td)
                env.pop('NSPB_SHIM_OFF', None)
                if system == 'nt':
                    env['NSPB_SHIM_OFF'] = '1'
                with self.subTest(platform=platform):
                    subprocess.run([sys.executable, '-S', '-c', code, system, platform],
                                   env=env, cwd=td, check=True, timeout=15)

    def test_non_windows_wrappers_return_original_functions(self):
        with patch.object(metal_jobs, '_IS_WINDOWS', False):
            self.assertIs(metal_jobs.wrap_spawn(subprocess.run), subprocess.run)
            self.assertIs(metal_jobs.wrap_unlink(os.unlink), os.unlink)


class MetalJobsTests(unittest.TestCase):
    def setUp(self):
        windows = patch.object(metal_jobs, '_IS_WINDOWS', True)
        windows.start()
        self.addCleanup(windows.stop)
        self.original = Mock()
        self.run = metal_jobs.wrap_spawn(self.original)
        self.cmd = ['xcrun', '-sdk', 'iphoneos', 'metallib', 'a.air', '-o', 'a.metallib']

    def test_unrelated_commands_and_explicit_timeout_pass_through(self):
        self.run(['dmsh_xlate', 'job.json'], check=True)
        self.original.assert_called_once_with(['dmsh_xlate', 'job.json'], check=True)
        self.run(self.cmd, timeout=7)
        self.original.assert_called_with(self.cmd, timeout=7)

    def test_share_engine_spawn_lock_only_during_process_creation(self):
        lock = threading.Lock()
        run = metal_jobs.wrap_spawn(self.original, lock)
        proc = Mock(returncode=0)
        def launch(*args, **kwargs):
            self.assertTrue(lock.locked())
            return proc
        def finish(timeout):
            self.assertFalse(lock.locked())
            return None, None
        proc.communicate.side_effect = finish
        with patch.object(subprocess, 'Popen', launch):
            run(self.cmd)

    def test_only_temporary_shader_sharing_violations_retry(self):
        err = PermissionError('in use')
        err.winerror = 32
        for path, code in [('dmsh_xyz/f.metal', 5), ('other/f.metal', 32), ('dmsh_xyz/f.db', 32)]:
            err.winerror = code
            unlink = Mock(side_effect=err)
            with self.assertRaises(PermissionError):
                metal_jobs.wrap_unlink(unlink)(path)
            unlink.assert_called_once_with(path)
        unlink = Mock(side_effect=err)
        with patch('time.sleep'), self.assertRaises(PermissionError):
            metal_jobs.wrap_unlink(unlink)('dmsh_xyz/f.air')
        self.assertGreater(unlink.call_count, 1)
        self.assertLessEqual(unlink.call_count, 32)

    @unittest.skipUnless(sys.platform == 'win32', 'Windows sharing violation')
    def test_windows_locked_shader_cleanup(self):
        with tempfile.TemporaryDirectory(prefix='dmsh_') as td:
            path = Path(td, '648851945e064ce2_bu_ios.metal')
            path.write_bytes(b'test')
            with path.open('rb') as handle:
                with self.assertRaises(PermissionError) as caught:
                    os.unlink(path)
                self.assertEqual(caught.exception.winerror, 32)
                with patch('time.sleep', side_effect=lambda _: handle.close()) as pause:
                    metal_jobs.wrap_unlink(os.unlink)(path)
                pause.assert_called_once()
            self.assertFalse(path.exists())

    @patch.object(metal_jobs, '_kill_tree')
    @patch.object(subprocess, 'Popen')
    def test_hung_metallib_reaped_before_retry(self, popen, kill):
        first, second = Mock(pid=42), Mock(returncode=0)
        first.communicate.side_effect = subprocess.TimeoutExpired(self.cmd, 30)
        second.communicate.return_value = (b'ok', b'')
        popen.side_effect = [first, second]
        with patch('sys.stderr', new_callable=io.StringIO) as log:
            result = self.run(self.cmd, check=True, capture_output=True)
        kill.assert_called_once_with(first)
        self.assertIn('42', log.getvalue())
        self.assertIn('a.metallib', log.getvalue())
        self.assertEqual(result.stdout, b'ok')
        self.assertTrue(popen.call_args.kwargs['close_fds'])
        first.communicate.assert_called_once_with(timeout=30)

    @patch.object(metal_jobs, '_kill_tree')
    @patch.object(subprocess, 'Popen')
    def test_rewinds_msl_and_stops_after_three_retries(self, popen, kill):
        cmd = [r'C:\Metal\metal.exe', '-c', '-', '-o', 'a.air']
        with tempfile.TemporaryFile() as source:
            source.write(b'msl')
            source.seek(0)
            def hang(timeout):
                self.assertEqual(timeout, 120)
                self.assertEqual(source.read(), b'msl')
                raise subprocess.TimeoutExpired(cmd, timeout)
            popen.return_value.communicate.side_effect = hang
            with patch('sys.stderr', new_callable=io.StringIO), self.assertRaises(subprocess.TimeoutExpired):
                self.run(cmd, stdin=source)
        self.assertEqual(kill.call_count, 4)

    @patch.object(subprocess, 'Popen')
    def test_real_errors_are_not_retried(self, popen):
        child = popen.return_value
        child.communicate.return_value = ('', 'compile error')
        child.returncode = 1
        with self.assertRaises(subprocess.CalledProcessError) as err:
            self.run(self.cmd, check=True, text=True, capture_output=True)
        self.assertEqual(err.exception.stderr, 'compile error')
        self.assertEqual(popen.call_count, 1)

    @unittest.skipUnless(sys.platform == 'win32', 'Windows taskkill tree handling')
    def test_real_wrapper_and_child_timeout(self):
        # A surviving child would keep the capture pipe open and prevent a retry.
        wrapper = (
            'import subprocess, sys; '
            'subprocess.run([sys.executable, "-c", "import time; time.sleep(20)"])'
        )
        real_popen = subprocess.Popen
        commands = iter([wrapper, 'print("recovered")'])

        def launch(args, **kwargs):
            if args == self.cmd:
                args = [sys.executable, '-c', next(commands)]
            return real_popen(args, **kwargs)

        with patch.dict(metal_jobs._TIMEOUT, metallib=2), patch.object(subprocess, 'Popen', launch), \
                patch('sys.stderr', new_callable=io.StringIO) as log:
            result = self.run(self.cmd, capture_output=True, text=True, check=True)
        self.assertIn('timed out', log.getvalue())
        self.assertEqual(result.stdout.strip(), 'recovered')

    def test_kill_tree_survives_missing_systemroot_and_falls_back_to_proc_kill(self):
        proc = Mock(pid=999)
        proc.poll.return_value = None
        clean_env = {k: v for k, v in os.environ.items() if k.lower() not in ('systemroot', 'windir')}
        with patch.dict(os.environ, clean_env, clear=True), \
                patch.object(metal_jobs.shutil, 'which', return_value=None), \
                patch.object(subprocess, 'run', side_effect=FileNotFoundError('missing taskkill')) as mock_run:
            self.assertEqual(
                metal_jobs._taskkill_exe(),
                os.path.join(r'C:\Windows', 'System32', 'taskkill.exe'),
            )
            with self.assertRaises(FileNotFoundError):
                metal_jobs._kill_tree(proc)
        mock_run.assert_called_once()
        self.assertEqual(mock_run.call_args.args[0][0], os.path.join(r'C:\Windows', 'System32', 'taskkill.exe'))
        proc.kill.assert_called_once_with()
        proc.wait.assert_called_once_with(timeout=5)
