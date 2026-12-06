"""Regression tests for Windows romfs POSIX path normalization (`abspath` and `dirname`).

`uepak.inline_in_containers()` compares `os.path.dirname(t.path)` (from `romfs.os.walk` +
`romfs.os.path.join`, normalized to `/`) against `os.path.dirname(os.path.abspath(path))`.
Without patching `romfs._PathOps.abspath` and `romfs._PathOps.dirname`, Windows backslashes
make that comparison always False, routing inline IoStore UE5 games (such as DRAGON BALL:
Sparking! ZERO) into `UE shader decode` instead of `shader split`.
"""
from __future__ import annotations

import os
import subprocess
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
QT = HERE.parent
sys.path.insert(0, str(QT))

from nspb_qt.win import driver, shim  # noqa: E402


def _make_fake_upstream() -> types.ModuleType:
    mod = types.ModuleType('fake_upstream')
    mod.BuildError = RuntimeError
    mod.say = lambda *a, **k: None
    mod.run = lambda *a, **k: 0
    mod.rmtree = lambda *a, **k: None
    mod.PROG = types.SimpleNamespace(
        stage=lambda *a, **k: None,
        set=lambda *a, **k: None,
        end=lambda *a, **k: None,
        add=lambda *a, **k: None,
    )

    class _PathOps:
        sep = '\\'

        def __getattr__(self, name):
            return getattr(os.path, name)

    class _OS:
        path = _PathOps()

    mod.rfs = types.SimpleNamespace(_PathOps=_PathOps, os=_OS())
    return mod


class RomfsPosixPathOpsTest(unittest.TestCase):
    def test_shim_patches_romfs_abspath_and_dirname_to_posix_slashes(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            folder = Path(td) / 'shim'
            folder.mkdir()
            active = shim._SITECUSTOMIZE_SRC.replace("if os.name == 'nt'", "if True", 1)
            (folder / 'sitecustomize.py').write_text(active, encoding='utf-8')

            fake_romfs = Path(td) / 'romfs.py'
            fake_romfs.write_text(
                "import os as _os, stat as _stat\n"
                "class Image:\n"
                "    def find(self, rel): return rel\n"
                "def _image(path, ident): return None\n"
                "def walk(top, *a, **k): return iter(())\n"
                "class _PathOps:\n"
                "    def __getattr__(self, name): return getattr(_os.path, name)\n"
                "class _OS:\n"
                "    path = _PathOps()\n"
                "    walk = staticmethod(walk)\n"
                "os = _OS()\n",
                encoding='utf-8',
            )

            probe = Path(td) / 'probe.py'
            probe.write_text(
                "import os, sys\n"
                "os.path.abspath = lambda p: 'D:\\\\Games\\\\RomFS.img\\\\Paks\\\\pak0.pak' if isinstance(p, str) else b'D:\\\\Games\\\\RomFS.img\\\\Paks\\\\pak0.pak'\n"
                "os.path.dirname = lambda p: p.rsplit('\\\\', 1)[0] if isinstance(p, str) and '\\\\' in p else (p.rsplit(b'\\\\', 1)[0] if isinstance(p, bytes) and b'\\\\' in p else p.rsplit('/', 1)[0])\n"
                "import romfs\n"
                "ab = romfs.os.path.abspath('pak0.pak')\n"
                "dn = romfs.os.path.dirname(ab)\n"
                "dn_bs = romfs.os.path.dirname('D:\\\\Games\\\\RomFS.img\\\\Paks\\\\pak0.utoc')\n"
                "ab_b = romfs.os.path.abspath(b'pak0.pak')\n"
                "dn_b = romfs.os.path.dirname(b'D:\\\\Games\\\\RomFS.img\\\\Paks\\\\pak0.utoc')\n"
                "assert ab == 'D:/Games/RomFS.img/Paks/pak0.pak', ab\n"
                "assert dn == 'D:/Games/RomFS.img/Paks', dn\n"
                "assert dn == dn_bs, (dn, dn_bs)\n"
                "assert ab_b == b'D:/Games/RomFS.img/Paks/pak0.pak', ab_b\n"
                "assert dn_b == b'D:/Games/RomFS.img/Paks', dn_b\n"
                "print('OK')\n",
                encoding='utf-8',
            )
            env = {**os.environ, 'PYTHONPATH': f'{folder}{os.pathsep}{td}', 'NSPB_SHIM_OFF': ''}
            r = subprocess.run([sys.executable, str(probe)], capture_output=True, text=True,
                               timeout=60, env=env)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(r.stdout.strip(), 'OK')

    def test_driver_patch_normalizes_rfs_abspath_and_dirname(self) -> None:
        mod = _make_fake_upstream()
        real_abspath = os.path.abspath
        real_dirname = os.path.dirname

        def fake_abspath(p):
            if p == 'pak0.pak':
                return r'D:\NX2Apple\RomFS.img\Paks\pak0.pak'
            if p == b'pak0.pak':
                return rb'D:\NX2Apple\RomFS.img\Paks\pak0.pak'
            return real_abspath(p)

        def fake_dirname(p):
            if p == r'D:\NX2Apple\RomFS.img\Paks\pak0.utoc':
                return r'D:\NX2Apple\RomFS.img\Paks'
            if p == rb'D:\NX2Apple\RomFS.img\Paks\pak0.utoc':
                return rb'D:\NX2Apple\RomFS.img\Paks'
            return real_dirname(p)

        with mock.patch.object(os.path, 'abspath', side_effect=fake_abspath), \
             mock.patch.object(os.path, 'dirname', side_effect=fake_dirname):
            driver.patch(mod, Path('.'))
            self.assertEqual(mod.rfs.os.path.abspath('pak0.pak'), 'D:/NX2Apple/RomFS.img/Paks/pak0.pak')
            self.assertEqual(mod.rfs.os.path.dirname(r'D:\NX2Apple\RomFS.img\Paks\pak0.utoc'),
                             'D:/NX2Apple/RomFS.img/Paks')
            self.assertEqual(mod.rfs.os.path.abspath(b'pak0.pak'), b'D:/NX2Apple/RomFS.img/Paks/pak0.pak')
            self.assertEqual(mod.rfs.os.path.dirname(rb'D:\NX2Apple\RomFS.img\Paks\pak0.utoc'),
                             b'D:/NX2Apple/RomFS.img/Paks')


if __name__ == '__main__':
    unittest.main()
