"""Regression tests for capping `shader_split.py` workers when using emulated Oodle on Windows.

`shim.build_env()` sets `J = min(61, max(8, 2 * cpu_count))` for Metal shader compilation.
When `shader_split.py` runs with emulated ARM64 Oodle (no native `oo2core_*_win64.dll`),
spawning up to 61 simultaneous Unicorn VMs exhausts system RAM (`MemoryError` / `UC_ERR_NOMEM`).
`driver.patch()` caps `J` to 8 for emulated Oodle shader splits while keeping full `J` for
native Oodle DLLs and Metal compilation.
"""
from __future__ import annotations

import sys
import types
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
QT = HERE.parent
sys.path.insert(0, str(QT))

from nspb_qt.win import driver, oodle_emu  # noqa: E402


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
    mod.captured_envs = []

    def split_shaders(py_, repo_, roms, mains, pkg, env, logs, g,
                      provisional=False, oodle=None, *a, **kw):
        mod.captured_envs.append(dict(env))
        return 'ok'

    mod.split_shaders = split_shaders
    return mod


class EmulatedOodleWorkerCapTest(unittest.TestCase):
    def test_caps_j_for_emulated_oodle_without_mutating_caller_env(self) -> None:
        mod = _make_fake_upstream()
        driver.patch(mod, Path('.'))
        caller_env = {'J': '61', 'OTHER': '1'}
        with mock.patch.object(oodle_emu, 'has_decoder', return_value=True), \
             mock.patch.object(oodle_emu, 'find_native_oodle_dll', return_value=None):
            mod.split_shaders('py', Path('.'), ['rom'], ['main'], Path('pkg'),
                              caller_env, Path('logs'), None, False, lambda: {})
        self.assertEqual(mod.captured_envs[-1]['J'], '8')
        self.assertEqual(caller_env['J'], '61')

    def test_preserves_smaller_j_for_emulated_oodle(self) -> None:
        mod = _make_fake_upstream()
        driver.patch(mod, Path('.'))
        caller_env = {'J': '4'}
        with mock.patch.object(oodle_emu, 'has_decoder', return_value=True), \
             mock.patch.object(oodle_emu, 'find_native_oodle_dll', return_value=None):
            mod.split_shaders('py', Path('.'), ['rom'], ['main'], Path('pkg'),
                              caller_env, Path('logs'), None, False, lambda: {})
        self.assertEqual(mod.captured_envs[-1]['J'], '4')

    def test_keeps_full_j_when_native_oodle_dll_present(self) -> None:
        mod = _make_fake_upstream()
        driver.patch(mod, Path('.'))
        caller_env = {'J': '61'}
        with mock.patch.object(oodle_emu, 'has_decoder', return_value=True), \
             mock.patch.object(oodle_emu, 'find_native_oodle_dll', return_value=Path('oo2core_9_win64.dll')):
            mod.split_shaders('py', Path('.'), ['rom'], ['main'], Path('pkg'),
                              caller_env, Path('logs'), None, False, lambda: {})
        self.assertEqual(mod.captured_envs[-1]['J'], '61')


if __name__ == '__main__':
    unittest.main()
