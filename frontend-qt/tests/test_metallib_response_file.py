"""A metallib call with a long command line goes through a response file (WinError 206).

CreateProcess refuses a command line over 32767 characters. OpenGL shader builds pass every
compiled .air file to metallib in one call (e.g. 676 shaders in Digimon Story Cyber Sleuth),
which exceeds that limit on Windows.
"""
from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'frontend-qt'))

from nspb_qt.win import shim, xcrun_shim   # noqa: E402


class MetallibResponseFile(unittest.TestCase):
    def test_short_command_line_is_left_alone(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            rsp = Path(d) / 'metallib.rsp'
            args = ['C:/metal/metallib.exe', 'a.air', '-o', 'out.metallib']
            self.assertEqual(xcrun_shim.response_file_args(args, rsp), args)
            self.assertFalse(rsp.exists())

    def test_long_command_line_moves_into_response_file(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            rsp = Path(d) / 'metallib.rsp'
            airs = [f'C:\\Users\\player\\AppData\\Local\\Temp\\tmp123456\\{i:016x}_v.iphoneos.air' for i in range(676)]
            args = ['C:/metal/metallib.exe', *airs, '-o', 'D:\\NX2Apple\\games\\out\\gl_shaders.metallib']
            self.assertGreater(sum(len(a) + 1 for a in args), xcrun_shim.MAX_COMMAND_LINE)
            got = xcrun_shim.response_file_args(args, rsp)
            self.assertEqual(got, ['C:/metal/metallib.exe', f'@{rsp.as_posix()}'])
            lines = rsp.read_text(encoding='utf-8').splitlines()
            self.assertEqual(len(lines), len(args) - 1)
            self.assertEqual(lines[0], f'"{airs[0].replace(chr(92), "/")}"')
            self.assertEqual(lines[-2], '"-o"')
            self.assertEqual(lines[-1], '"D:/NX2Apple/games/out/gl_shaders.metallib"')

    def test_xcrun_main_uses_response_file_and_cleans_args_file(self) -> None:
        airs = [f'C:/Users/player/AppData/Local/Temp/tmp123456/{i:016x}_v.iphoneos.air' for i in range(676)]
        argv = ['-sdk', 'iphoneos', 'metallib', *airs, '-o', 'D:/out/gl_shaders.metallib']
        seen: list[list[str]] = []
        seen_rsp_lines: list[str] = []

        def fake_run(cmd, **kwargs):
            seen.append(list(cmd))
            self.assertEqual(len(cmd), 2)
            self.assertTrue(cmd[1].startswith('@'))
            rsp_path = Path(cmd[1][1:])
            self.assertTrue(rsp_path.is_file())
            seen_rsp_lines.extend(rsp_path.read_text(encoding='utf-8').splitlines())
            return subprocess.CompletedProcess(cmd, 0)

        with tempfile.TemporaryDirectory() as d:
            args_file = Path(d) / 'xcrun-args.json'
            args_file.write_text(json.dumps(argv), encoding='utf-8')
            with mock.patch.object(xcrun_shim, 'find', return_value=Path('C:/metal/metallib.exe')), \
                 mock.patch.object(xcrun_shim.subprocess, 'run', side_effect=fake_run):
                rc = xcrun_shim.main(['--args-file', str(args_file)])
            self.assertEqual(rc, 0)
            self.assertFalse(args_file.exists(), '--args-file temp file must be removed')
            self.assertEqual(len(seen), 1)
            self.assertEqual(len(seen_rsp_lines), len(airs) + 2)
            self.assertEqual(seen_rsp_lines[0], f'"{airs[0]}"')
            self.assertEqual(seen_rsp_lines[-1], '"D:/out/gl_shaders.metallib"')

    def test_sitecustomize_routes_long_metallib_via_args_file(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            sd = Path(d) / 'shim'
            shim.install(sd, python_exe=sys.executable)
            sc_path = sd / 'sitecustomize.py'
            sc = sc_path.read_text(encoding='utf-8').replace("if os.name == 'nt'", "if True", 1)
            sc_path.write_text(sc, encoding='utf-8')
            code = (
                "import json, os\n"
                "import sitecustomize\n"
                "airs = [f'C:/Users/player/AppData/Local/Temp/tmp123456/{i:016x}_v.iphoneos.air' for i in range(676)]\n"
                "rest = ['-sdk', 'iphoneos', 'metallib', *airs, '-o', 'D:/out/gl_shaders.metallib']\n"
                "assert sitecustomize._resolve(rest) is None\n"
                "mapped = sitecustomize._map(['xcrun', *rest])\n"
                "assert len(mapped) == 4 and mapped[2] == '--args-file', mapped\n"
                "try:\n"
                "    loaded = json.load(open(mapped[3], encoding='utf-8'))\n"
                "    assert loaded == rest\n"
                "finally:\n"
                "    os.unlink(mapped[3])\n"
            )
            env = {**__import__('os').environ, 'PYTHONPATH': str(sd), 'NSPB_SHIM_OFF': ''}
            r = subprocess.run([sys.executable, '-c', code], capture_output=True, text=True, env=env)
            self.assertEqual(r.returncode, 0, f'stdout={r.stdout}\nstderr={r.stderr}')


if __name__ == '__main__':
    unittest.main()
