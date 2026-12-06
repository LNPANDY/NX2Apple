"""Regression tests for Windows shim handling of direct metal.exe / metallib.exe calls.

Upstream `ios_metal.py` and `dmsh_build.py` resolve `xcrun -f metal` and `xcrun --show-sdk-path`
once and invoke `metal.exe -isysroot <sdk> ...` directly. On Windows, the default SDK path lives
under `NS Port Builder\\sdks\\iPhoneOS*.sdk` (spaces in path), which breaks Apple's `metal.exe`
frontend when passed via `-isysroot`. These tests verify both `_patch_ios_metal_module` and the
subprocess boundary fallback in `shim._SITECUSTOMIZE_SRC` and `xcrun_shim.metal_args`.
"""
from __future__ import annotations

import importlib.util
import os
import subprocess
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock

QT_ROOT = Path(__file__).resolve().parents[1]
REPO_ROOT = Path(__file__).resolve().parents[2]
if str(QT_ROOT) not in sys.path:
    sys.path.insert(0, str(QT_ROOT))

from nspb_qt.win import shim, xcrun_shim  # noqa: E402


def _extract_shim_helpers():
    """Compile and execute the relevant helper functions from `_SITECUSTOMIZE_SRC` in isolation."""
    src = shim._SITECUSTOMIZE_SRC
    start_patch = src.index('    def _patch_ios_metal_module(')
    end_patch = src.index('    def _split_dm_games_dir(')
    patch_block = '\n'.join(line[4:] for line in src[start_patch:end_patch].splitlines())

    start_map = src.index('    _CACHE = {}')
    end_map = src.index('    # A macOS-only Metal compile')
    map_block = '\n'.join(line[4:] for line in src[start_map:end_map].splitlines())

    start_popen = src.index('    _init = subprocess.Popen.__init__')
    end_popen = src.index('    subprocess.Popen.__init__ = _popen_init')
    popen_block = '\n'.join(line[4:] for line in src[start_popen:end_popen].splitlines())

    fake_tc = types.SimpleNamespace(
        metal_tool=lambda tool, sdk: Path(f'C:/MetalTools/bin/{tool}.exe'),
    )
    ns: dict[str, object] = {
        'os': os,
        'sys': sys,
        'shutil': __import__('shutil'),
        'subprocess': subprocess,
        '_PKG': str(QT_ROOT / 'nspb_qt' / 'win'),
        '_XCRUN': 'C:/shim/xcrun_shim.py',
        '_OODLE_EMU': 'C:/shim/oodle_emu.py',
        '_BUILD_APP': 'C:/shim/build_app.py',
        '_ascii_temp_base': lambda: tempfile.gettempdir(),
    }
    exec(compile(patch_block, '<shim_patch>', 'exec'), ns)
    exec(compile(map_block, '<shim_map>', 'exec'), ns)
    ns['_CACHE']['modules'] = (xcrun_shim, fake_tc)  # type: ignore[index]

    captured_popen: list[tuple[object, dict]] = []

    def _fake_init(self, args, *a, **k):
        captured_popen.append((args, dict(k)))

    exec(compile(popen_block, '<shim_popen>', 'exec'), ns)
    ns['_init'] = _fake_init
    ns['_captured_popen'] = captured_popen
    return ns


class WinMetalDirectShimTests(unittest.TestCase):
    def test_xcrun_shim_metal_args_strips_space_bearing_isysroot(self):
        sdk = r'C:\Users\LNP\AppData\Local\NS Port Builder\sdks\iPhoneOS27.2.sdk'
        got = xcrun_shim.metal_args(
            'iphoneos',
            ['-isysroot', sdk, '-c', '-O1', '-mios-version-min=18.0', '-fpreserve-invariance', 'a.metal'],
        )
        self.assertNotIn('-isysroot', got)
        self.assertNotIn(sdk, got)
        self.assertIn('-target', got)
        self.assertEqual(got[got.index('-target') + 1], 'air64-apple-ios18.0')

        got_attached = xcrun_shim.metal_args('iphoneos', [f'-isysroot{sdk}', '-c', 'a.metal'])
        self.assertFalse(any(tok.startswith('-isysroot') for tok in got_attached))
        self.assertIn('-target', got_attached)

    def test_patch_ios_metal_module_overrides_tools_to_xcrun_tuple(self):
        ns = _extract_shim_helpers()
        patch_fn = ns['_patch_ios_metal_module']

        mod = types.ModuleType('ios_metal')
        mod.METAL = ['xcrun', '-sdk', 'iphoneos', 'metal', '-c', '-O1', '-mios-version-min=18.0']
        mod.METALLIB = ['xcrun', '-sdk', 'iphoneos', 'metallib']
        mod.tools = lambda: (
            [r'C:\Program Files\Metal Developer Tools\bin\metal.exe', '-isysroot',
             r'C:\Users\LNP\AppData\Local\NS Port Builder\sdks\iPhoneOS27.2.sdk', '-c', '-O1'],
            [r'C:\Program Files\Metal Developer Tools\bin\metallib.exe'],
        )
        mod.compile = lambda msl, air, lib: None

        patch_fn(mod)
        got_metal, got_metallib = mod.tools()
        self.assertEqual(got_metal, mod.METAL)
        self.assertEqual(got_metallib, mod.METALLIB)

    def test_patch_ios_metal_works_against_real_engine_module_when_synced(self):
        real_ios_metal = REPO_ROOT / 'engine' / 'dm' / 'ios' / 'tools' / 'ios_metal.py'
        if not real_ios_metal.is_file():
            # Verify against the synced copy if present; otherwise verify static contract via _SITECUSTOMIZE_SRC
            self.assertIn("mod.tools = lambda: (mod.METAL, mod.METALLIB)", shim._SITECUSTOMIZE_SRC)
            return
        spec = importlib.util.spec_from_file_location('ios_metal_real_check', real_ios_metal)
        assert spec and spec.loader
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        ns = _extract_shim_helpers()
        ns['_patch_ios_metal_module'](mod)
        self.assertEqual(mod.tools(), (mod.METAL, mod.METALLIB))

    def test_map_intercepts_direct_metal_exe_with_spaced_isysroot_fast_path(self):
        ns = _extract_shim_helpers()
        _map = ns['_map']
        argv = [
            r'C:\Program Files\Metal Developer Tools\bin\metal.exe',
            '-isysroot',
            r'C:\Users\LNP\AppData\Local\NS Port Builder\sdks\iPhoneOS27.2.sdk',
            '-c', '-O1', '-mios-version-min=18.0', '-fpreserve-invariance',
            '-x', 'metal', '-', '-o', r'C:\tmp\shader.air',
        ]
        mapped = _map(argv)
        self.assertEqual(Path(mapped[0]).name.lower(), 'metal.exe')
        self.assertNotIn('-isysroot', mapped)
        self.assertFalse(any('NS Port Builder' in str(a) for a in mapped))
        self.assertIn('-target', mapped)
        self.assertEqual(mapped[mapped.index('-target') + 1], 'air64-apple-ios18.0')

    def test_map_intercepts_direct_metal_exe_non_ascii_to_xcrun_shim_with_shim_off(self):
        ns = _extract_shim_helpers()
        _popen_init = ns['_popen_init']
        captured = ns['_captured_popen']
        argv = [
            r'C:\Program Files\Metal Developer Tools\bin\metal.exe',
            '-isysroot',
            r'C:\Users\LNP\AppData\Local\NS Port Builder\sdks\iPhoneOS27.2.sdk',
            '-c', '-O1', '-mios-version-min=18.0',
            '-x', 'metal', '-', '-o', r'C:\Users\LNP\中文工作区\out.air',
        ]
        _popen_init(object(), argv)
        self.assertEqual(len(captured), 1)
        mapped, kwargs = captured[0]
        self.assertEqual(mapped[1], 'C:/shim/xcrun_shim.py')
        self.assertEqual(mapped[2:5], ['-sdk', 'iphoneos', 'metal'])
        self.assertNotIn('-isysroot', mapped)
        self.assertEqual(kwargs.get('env', {}).get('NSPB_SHIM_OFF'), '1')

    def test_map_intercepts_direct_mac_metal_run_and_infers_macosx(self):
        ns = _extract_shim_helpers()
        _map = ns['_map']
        argv = [
            r'C:\Program Files\Metal Developer Tools\bin\metal.exe',
            '-isysroot', r'C:\Program Files\Metal Developer Tools',
            '-c', '-O1', '-mmacosx-version-min=26.0',
            '-x', 'metal', '-', '-o', r'C:\tmp\mac.air',
        ]
        mapped = _map(argv)
        self.assertEqual(Path(mapped[0]).name.lower(), 'metal.exe')
        self.assertNotIn('-isysroot', mapped)
        self.assertEqual(mapped[mapped.index('-target') + 1], 'air64-apple-macos26.0')

    def test_map_intercepts_overlong_direct_metallib_via_args_file(self):
        ns = _extract_shim_helpers()
        _map = ns['_map']
        airs = [f'C:/work/shader_{i:05d}.air' for i in range(1200)]
        argv = [r'C:\Program Files\Metal Developer Tools\bin\metallib.exe', *airs, '-o', 'C:/work/all.metallib']
        mapped = _map(argv)
        try:
            self.assertEqual(mapped[1], 'C:/shim/xcrun_shim.py')
            self.assertEqual(mapped[2], '--args-file')
            self.assertTrue(Path(mapped[3]).is_file())
        finally:
            if len(mapped) >= 4 and mapped[2] == '--args-file':
                Path(mapped[3]).unlink(missing_ok=True)


if __name__ == '__main__':
    unittest.main()
