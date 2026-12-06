"""Tests for space-free ASCII Windows iPhoneOS SDK path resolution."""
from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'frontend-qt'))

from nspb_qt.win import toolchain as tc  # noqa: E402
from nspb_qt.win import xcrun_shim  # noqa: E402


def _make_fake_sdk(parent: Path, folder_name: str = 'iPhoneOS27.2.sdk', version: str = '27.2') -> Path:
    sdk = parent / folder_name
    (sdk / 'System/Library/Frameworks/UIKit.framework/Headers').mkdir(parents=True, exist_ok=True)
    (sdk / 'System/Library/Frameworks/Foundation.framework').mkdir(parents=True, exist_ok=True)
    (sdk / 'usr/lib').mkdir(parents=True, exist_ok=True)
    (sdk / 'SDKSettings.json').write_text(json.dumps({'Version': version}), encoding='utf-8')
    (sdk / 'usr/lib/libSystem.tbd').write_text('--- !tapi-tbd\n', encoding='utf-8')
    return sdk


def _fake_mklink_runner(calls: list[list[str]], *, race_precreate: bool = False):
    """Simulate `cmd /c mklink /J <link> <target>` using a directory symlink in the test sandbox."""
    def _run(cmd, *args, **kwargs):
        calls.append([str(c) for c in cmd])
        if len(cmd) >= 6 and cmd[0] == 'cmd' and cmd[2] == 'mklink' and cmd[3] == '/J':
            link = Path(cmd[4])
            target = Path(cmd[5])
            if race_precreate and not os.path.lexists(link):
                os.symlink(target, link, target_is_directory=True)
                return subprocess.CompletedProcess(cmd, 1, '', 'Cannot create a file when that file already exists.')
            if os.path.lexists(link):
                return subprocess.CompletedProcess(cmd, 1, '', 'Cannot create a file when that file already exists.')
            os.symlink(target, link, target_is_directory=True)
            return subprocess.CompletedProcess(cmd, 0, f'Junction created for {link} <<===>> {target}\n', '')
        return subprocess.CompletedProcess(cmd, 1, '', 'unexpected command')

    return _run


class SpacelessSdkPathTest(unittest.TestCase):
    def setUp(self) -> None:
        self._td = tempfile.TemporaryDirectory(prefix='nspb-sdk-path-')
        self.addCleanup(self._td.cleanup)
        self.sandbox = Path(self._td.name)

    def test_pure_ascii_spaceless_path_passes_through_without_win32_or_mklink(self) -> None:
        sdk = _make_fake_sdk(self.sandbox / 'sdks', 'iPhoneOS27.2.sdk')
        with mock.patch.object(tc, '_is_windows', return_value=True), \
             mock.patch.object(tc, '_win_short_path_dir') as m_short, \
             mock.patch.object(tc.subprocess, 'run') as m_run:
            got = tc.spaceless_sdk_path(sdk)
        self.assertEqual(got, sdk)
        m_short.assert_not_called()
        m_run.assert_not_called()

    def test_non_windows_keeps_spaced_path_unchanged(self) -> None:
        sdk = _make_fake_sdk(self.sandbox / 'NS Port Builder' / 'sdks', 'iPhoneOS27.2.sdk')
        with mock.patch.object(tc, '_is_windows', return_value=False), \
             mock.patch.object(tc.subprocess, 'run') as m_run:
            got = tc.spaceless_sdk_path(sdk)
        self.assertEqual(got, sdk)
        m_run.assert_not_called()

    def test_windows_uses_8dot3_short_path_when_available(self) -> None:
        sdk = _make_fake_sdk(self.sandbox / 'NS Port Builder' / 'sdks', 'iPhoneOS27.2.sdk')
        short_alias = self.sandbox / 'SHORT8~1' / 'IPHONE~1.SDK'
        short_alias.parent.mkdir(parents=True, exist_ok=True)
        os.symlink(sdk, short_alias, target_is_directory=True)

        def fake_get_short(raw, buf, buf_len):
            text = str(short_alias)
            if buf is None or buf_len == 0:
                return len(text) + 1
            buf.value = text
            return len(text)

        fake_ctypes = types.SimpleNamespace(
            windll=types.SimpleNamespace(
                kernel32=types.SimpleNamespace(GetShortPathNameW=fake_get_short),
            ),
            create_unicode_buffer=lambda n: types.SimpleNamespace(value=''),
        )
        with mock.patch.object(tc, '_is_windows', return_value=True), \
             mock.patch.dict(sys.modules, {'ctypes': fake_ctypes}), \
             mock.patch.object(tc.subprocess, 'run') as m_run:
            got = tc.spaceless_sdk_path(sdk)

        self.assertEqual(got, short_alias)
        self.assertTrue(str(got).isascii())
        self.assertNotIn(' ', str(got))
        self.assertTrue(got.name.lower().endswith('.sdk'))
        self.assertEqual(tc.sdk_version(got)[0], '27.2')
        m_run.assert_not_called()

    def test_windows_falls_back_to_junction_and_reuses_idempotently(self) -> None:
        sdk = _make_fake_sdk(self.sandbox / 'NS Port Builder' / 'sdks', 'iPhoneOS27.2.sdk')
        pub_root = self.sandbox / 'public'
        pub_root.mkdir()
        calls: list[list[str]] = []

        with mock.patch.object(tc, '_is_windows', return_value=True), \
             mock.patch.object(tc, '_win_short_path_dir', return_value=None), \
             mock.patch.object(tempfile, 'gettempdir', return_value=str(self.sandbox / 'User With Space' / 'Temp')), \
             mock.patch.dict(os.environ, {'PUBLIC': str(pub_root), 'ProgramData': ''}), \
             mock.patch.object(tc.subprocess, 'run', side_effect=_fake_mklink_runner(calls)):
            first = tc.spaceless_sdk_path(sdk)
            second = tc.spaceless_sdk_path(sdk)

        self.assertEqual(first, second)
        self.assertEqual(len(calls), 1)
        self.assertTrue(str(first).isascii())
        self.assertNotIn(' ', str(first))
        self.assertTrue(first.name.endswith('.sdk'))
        self.assertEqual(os.path.realpath(first), os.path.realpath(sdk))
        self.assertEqual(tc.sdk_version(first)[0], '27.2')

    def test_windows_junction_creation_tolerates_concurrent_race(self) -> None:
        sdk = _make_fake_sdk(self.sandbox / 'NS Port Builder' / 'sdks', 'iPhoneOS27.2.sdk')
        pub_root = self.sandbox / 'public'
        pub_root.mkdir()
        calls: list[list[str]] = []

        with mock.patch.object(tc, '_is_windows', return_value=True), \
             mock.patch.object(tc, '_win_short_path_dir', return_value=None), \
             mock.patch.object(tempfile, 'gettempdir', return_value=str(self.sandbox / 'Space Temp')), \
             mock.patch.dict(os.environ, {'PUBLIC': str(pub_root), 'ProgramData': ''}), \
             mock.patch.object(tc.subprocess, 'run', side_effect=_fake_mklink_runner(calls, race_precreate=True)):
            got = tc.spaceless_sdk_path(sdk)

        self.assertEqual(len(calls), 1)
        self.assertEqual(os.path.realpath(got), os.path.realpath(sdk))
        self.assertEqual(tc.sdk_version(got)[0], '27.2')

    def test_stale_junction_is_replaced_without_rmtree_or_touching_old_sdk(self) -> None:
        old_sdk = _make_fake_sdk(self.sandbox / 'NS Port Builder' / 'old', 'iPhoneOS26.5.sdk', '26.5')
        sentinel = old_sdk / 'keep_me.txt'
        sentinel.write_text('precious sdk payload', encoding='utf-8')
        new_sdk = _make_fake_sdk(self.sandbox / 'NS Port Builder' / 'new', 'iPhoneOS27.2.sdk', '27.2')

        pub_root = self.sandbox / 'public'
        links_dir = pub_root / 'Temp' / 'nspb-sdk-links'
        links_dir.mkdir(parents=True)
        stale_link = links_dir / tc._sdk_junction_name(new_sdk)
        os.symlink(old_sdk, stale_link, target_is_directory=True)

        calls: list[list[str]] = []
        with mock.patch.object(tc, '_is_windows', return_value=True), \
             mock.patch.object(tc, '_win_short_path_dir', return_value=None), \
             mock.patch.object(tempfile, 'gettempdir', return_value=str(self.sandbox / 'Space Temp')), \
             mock.patch.dict(os.environ, {'PUBLIC': str(pub_root), 'ProgramData': ''}), \
             mock.patch.object(shutil, 'rmtree', side_effect=AssertionError('shutil.rmtree must never be called')), \
             mock.patch.object(tc.subprocess, 'run', side_effect=_fake_mklink_runner(calls)):
            got = tc.spaceless_sdk_path(new_sdk)

        self.assertEqual(got, stale_link)
        self.assertEqual(os.path.realpath(got), os.path.realpath(new_sdk))
        self.assertEqual(tc.sdk_version(got)[0], '27.2')
        self.assertTrue(sentinel.is_file())
        self.assertEqual(sentinel.read_text(encoding='utf-8'), 'precious sdk payload')
        self.assertEqual(len(calls), 1)

    def test_non_ascii_chinese_username_path_resolves_to_spaceless_ascii_junction(self) -> None:
        sdk = _make_fake_sdk(
            self.sandbox / '用户' / '测试名字' / 'AppData' / 'Local' / 'NS Port Builder' / 'sdks',
            'iPhoneOS27.2.sdk',
            '27.2',
        )
        pub_root = self.sandbox / 'public'
        pub_root.mkdir()
        calls: list[list[str]] = []

        with mock.patch.object(tc, '_is_windows', return_value=True), \
             mock.patch.object(tc, '_win_short_path_dir', return_value=None), \
             mock.patch.object(tempfile, 'gettempdir', return_value=str(self.sandbox / '用户' / 'Temp')), \
             mock.patch.dict(os.environ, {'PUBLIC': str(pub_root), 'ProgramData': ''}), \
             mock.patch.object(tc.subprocess, 'run', side_effect=_fake_mklink_runner(calls)):
            got = tc.spaceless_sdk_path(sdk)

        self.assertTrue(str(got).isascii(), f'expected ASCII path, got {got!r}')
        self.assertNotIn(' ', str(got))
        self.assertTrue(got.name.endswith('.sdk'))
        self.assertEqual(os.path.realpath(got), os.path.realpath(sdk))
        self.assertEqual(tc.sdk_version(got)[0], '27.2')

    def test_junction_failure_falls_back_safely_to_original_sdk_without_dirtying_cwd(self) -> None:
        sdk = _make_fake_sdk(self.sandbox / 'NS Port Builder' / 'sdks', 'iPhoneOS27.2.sdk')
        cwd_box = self.sandbox / 'cwd_check'
        cwd_box.mkdir()
        orig_cwd = os.getcwd()
        os.chdir(cwd_box)
        self.addCleanup(os.chdir, orig_cwd)

        pub_root = self.sandbox / 'public'
        pub_root.mkdir()

        def fail_mklink(cmd, *args, **kwargs):
            return subprocess.CompletedProcess(cmd, 1, '', 'Access is denied.')

        with mock.patch.object(tc, '_is_windows', return_value=True), \
             mock.patch.object(tc, '_win_short_path_dir', return_value=None), \
             mock.patch.object(tempfile, 'gettempdir', return_value=str(self.sandbox / 'Space Temp')), \
             mock.patch.dict(os.environ, {'PUBLIC': str(pub_root), 'ProgramData': ''}), \
             mock.patch.object(tc.subprocess, 'run', side_effect=fail_mklink):
            got = tc.spaceless_sdk_path(sdk)

        self.assertEqual(got, sdk)
        self.assertEqual(list(cwd_box.iterdir()), [])

    def test_negative_raw_default_sdk_has_spaces_while_ios_sdk_and_xcrun_return_spaceless(self) -> None:
        """Negative check: raw `%LOCALAPPDATA%\\NS Port Builder\\sdks\\iPhoneOS27.2.sdk` has spaces,
        whereas `ios_sdk()` and `xcrun_shim` return a space-free ASCII `.sdk` path on Windows."""
        local_app = self.sandbox / 'LocalAppData'
        raw_sdk = _make_fake_sdk(local_app / 'NS Port Builder' / 'sdks', 'iPhoneOS27.2.sdk', '27.2')
        self.assertIn(' ', str(raw_sdk))

        pub_root = self.sandbox / 'public'
        pub_root.mkdir()
        calls: list[list[str]] = []

        env_updates = {
            'LOCALAPPDATA': str(local_app),
            'PUBLIC': str(pub_root),
            'ProgramData': '',
        }
        with mock.patch.dict(os.environ, env_updates, clear=False), \
             mock.patch.object(tc, 'setting', return_value=None), \
             mock.patch.object(tc, '_is_windows', return_value=True), \
             mock.patch.object(tc, '_win_short_path_dir', return_value=None), \
             mock.patch.object(tempfile, 'gettempdir', return_value=str(self.sandbox / 'Space Temp')), \
             mock.patch.object(tc.subprocess, 'run', side_effect=_fake_mklink_runner(calls)):
            os.environ.pop('NSPB_IOS_SDK', None)
            resolved = tc.ios_sdk()
            self.assertIsNotNone(resolved)
            assert resolved is not None
            self.assertTrue(str(resolved).isascii())
            self.assertNotIn(' ', str(resolved))
            self.assertTrue(resolved.name.endswith('.sdk'))
            self.assertEqual(os.path.realpath(resolved), os.path.realpath(raw_sdk))

            shown = xcrun_shim._sdk_info('iphoneos', '--show-sdk-path')
            self.assertEqual(shown, str(resolved))
            self.assertNotIn(' ', shown)
            self.assertTrue(shown.isascii())
            self.assertEqual(xcrun_shim._sdk_info('iphoneos', '--show-sdk-version'), '27.2')

            cargs = xcrun_shim.clang_args(['-c', 'foo.c'])
            sysroot = cargs[cargs.index('-isysroot') + 1]
            self.assertEqual(sysroot, str(resolved))
            self.assertNotIn(' ', sysroot)


if __name__ == '__main__':
    unittest.main()
