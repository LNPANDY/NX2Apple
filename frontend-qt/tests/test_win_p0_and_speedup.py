"""Targeted regressions for Windows P0 fixes, zero-risk build speedups, and P1/P2 hardenings."""
from __future__ import annotations

import ast
import hashlib
import io
import json
import locale
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import types
import urllib.error
import unittest
from unittest import mock
import zipfile

ROOT = Path(__file__).resolve().parents[2]
QT_DIR = ROOT / 'frontend-qt'
if str(QT_DIR) not in sys.path:
    sys.path.insert(0, str(QT_DIR))

from nspb_qt import app_update  # noqa: E402
from nspb_qt import archive_guard as ag  # noqa: E402
from nspb_qt import input_staging  # noqa: E402
from nspb_qt import library as lib_mod  # noqa: E402
from nspb_qt import platform_util as pu  # noqa: E402
from nspb_qt.win import big_result  # noqa: E402
from nspb_qt.win import build_app  # noqa: E402
from nspb_qt.win import driver  # noqa: E402
from nspb_qt.win import fetch as wf  # noqa: E402
from nspb_qt.win import shell_export as se  # noqa: E402
from nspb_qt.win import shim  # noqa: E402


def _load_model_module():
    """Import `nspb_qt.model`, supplying a minimal `PySide6.QtCore` stub when absent."""
    try:
        from nspb_qt import model as model_mod
        return model_mod, lambda: None
    except ImportError:
        pass

    saved = {k: sys.modules.get(k) for k in ('PySide6', 'PySide6.QtCore', 'nspb_qt.model')}

    class _FakeSigInst:
        def __init__(self) -> None:
            self._slots: list = []

        def connect(self, fn) -> None:
            self._slots.append(fn)

        def emit(self, *args) -> None:
            for fn in list(self._slots):
                fn(*args)

    class _FakeSig:
        def __init__(self, *_a) -> None:
            self._name = ''

        def __set_name__(self, _owner, name: str) -> None:
            self._name = f'_sig_{name}'

        def __get__(self, obj, _owner=None):
            if obj is None:
                return self
            inst = getattr(obj, self._name, None)
            if inst is None:
                inst = _FakeSigInst()
                setattr(obj, self._name, inst)
            return inst

    class _FakeQObject:
        def __init__(self, *_a, **_kw) -> None:
            pass

        def thread(self):
            return None

        @staticmethod
        def currentThread():
            return None

    class _FakeQSettings:
        def __init__(self, *_a, **_kw) -> None:
            self._d: dict[str, object] = {}

        def value(self, k: str, default: object = '', **kw) -> object:
            return self._d.get(k, kw.get('defaultValue', default))

        def setValue(self, k: str, v: object) -> None:
            self._d[k] = v

        def remove(self, k: str) -> None:
            self._d.pop(k, None)

    class _FakeQt:
        QueuedConnection = 0

    class _FakeQMetaObject:
        @staticmethod
        def invokeMethod(obj, name: str, *args) -> None:
            fn = getattr(obj, name, None)
            if callable(fn):
                fn(*(args[1:] if args and args[0] == 0 else args))

    qt_pkg = types.ModuleType('PySide6')
    qt_core = types.ModuleType('PySide6.QtCore')
    qt_core.QObject = _FakeQObject
    qt_core.QThread = _FakeQObject
    qt_core.QSettings = _FakeQSettings
    qt_core.Signal = _FakeSig
    qt_core.Slot = lambda *_a, **_kw: (lambda f: f)
    qt_core.Qt = _FakeQt
    qt_core.QMetaObject = _FakeQMetaObject
    qt_core.Q_ARG = lambda _t, v: v
    qt_pkg.QtCore = qt_core
    sys.modules['PySide6'] = qt_pkg
    sys.modules['PySide6.QtCore'] = qt_core
    from nspb_qt import model as model_mod

    def _cleanup() -> None:
        for k, old in saved.items():
            if old is None:
                sys.modules.pop(k, None)
            else:
                sys.modules[k] = old

    return model_mod, _cleanup


def _make_stub_model(model_mod, tmp: Path):
    m = model_mod.Model.__new__(model_mod.Model)
    model_mod.QObject.__init__(m)
    m.t = lambda key, *args: f'{key}:{":".join(map(str, args))}' if args else key
    m.log_path = None
    m.logs: list[str] = []
    m.log = lambda s: m.logs.append(s)
    m._proc = None
    m._build_cancelled = False
    m._pso_poll_stop = None
    m._pso_poll_gen = 0
    m._pso_lock = threading.RLock()
    m.running = False
    m.app_update = None
    m.app_update_busy = False
    m.app_update_progress = None
    m.app_update_status = ''
    m._emit_repo_changed = lambda: None
    m.stages = []
    m.python_path = sys.executable
    m.repo_path = str(tmp / 'repo')
    engine_dir = tmp / 'repo' / 'engine'
    engine_dir.mkdir(parents=True, exist_ok=True)
    m.effective_work_dir = str(tmp / 'work')
    m.out_dir = str(tmp / 'out')
    m.base_path = str(tmp / 'game.nsp')
    m.game_folder = None
    m.target = 'ios'
    m.archive_path = ''
    m.needs_replace_old_img_reminder = False
    m.updated_img_path = ''
    m._defer_shell_export = False
    m._is_fast_refresh = False
    m._fast_refresh_out_dir = ''
    m._fast_refresh_external_img = ''
    m._queued_external_img_path = ''
    m._record_library_ios_completion = lambda *_a, **_kw: None
    m._verified_title_id = lambda _w, tid='': tid or '0100000000010000'
    m._resolve_archive_game_name = lambda _w, _t: 'TestGame'
    m._migrate_legacy_game_archive = lambda *_a, **_kw: None
    m._locate_ios_msl_source = lambda *_a, **_kw: None
    return m


class _ImmediateThread:
    def __init__(self, target=None, daemon=None) -> None:
        self._target = target
        self.daemon = daemon

    def start(self) -> None:
        if self._target is not None:
            self._target()


class WindowsP0AndSpeedupTests(unittest.TestCase):
    def setUp(self) -> None:
        self._td = tempfile.TemporaryDirectory(prefix='nspb-win-p0-')
        self.tmp = Path(self._td.name)

    def tearDown(self) -> None:
        self._td.cleanup()

    # ---- 1. Windows self-update: optional sha256 + mirror fallback + no swallowed TypeError ----

    def test_fetch_download_supports_none_sha256_and_enforces_strict_string_sha256(self) -> None:
        payload = b'PK\x03\x04-fake-update-archive-bytes'
        good_sha = hashlib.sha256(payload).hexdigest()

        class _Resp:
            def __init__(self, data: bytes) -> None:
                self._bio = io.BytesIO(data)
                self.headers = {'Content-Length': str(len(data))}

            def read(self, n: int = -1) -> bytes:
                return self._bio.read(n)

            def __enter__(self):
                return self

            def __exit__(self, *_a):
                return False

        dst_none = self.tmp / 'none.zip'
        with mock.patch.object(wf.urllib.request, 'urlopen', return_value=_Resp(payload)):
            got = wf.download('https://example.com/update.zip', dst_none, sha256=None)
        self.assertEqual(got, dst_none)
        self.assertEqual(dst_none.read_bytes(), payload)

        # Even if an old cached file exists, sha256=None must not blindly trust it
        dst_none.write_bytes(b'stale-unverified')
        with mock.patch.object(wf.urllib.request, 'urlopen', return_value=_Resp(payload)):
            wf.download('https://example.com/update.zip', dst_none, sha256=None)
        self.assertEqual(dst_none.read_bytes(), payload)

        # Explicit empty string or wrong digest must still be strictly rejected
        dst_bad = self.tmp / 'bad.zip'
        with mock.patch.object(wf.urllib.request, 'urlopen', side_effect=lambda *_a, **_k: _Resp(payload)):
            with self.assertRaises(wf.DownloadError):
                wf.download('https://example.com/update.zip', dst_bad, sha256='')

        dst_good = self.tmp / 'good.zip'
        with mock.patch.object(wf.urllib.request, 'urlopen', return_value=_Resp(payload)):
            wf.download('https://example.com/update.zip', dst_good, sha256=good_sha)
        self.assertEqual(dst_good.read_bytes(), payload)

    def test_fetch_latest_json_falls_back_through_github_mirrors_and_skips_html(self) -> None:
        expected = json.dumps({'tag_name': 'v1.6.0', 'assets': []}).encode('utf-8')
        seen_urls: list[str] = []

        class _Resp:
            def __init__(self, data: bytes) -> None:
                self._data = data

            def read(self) -> bytes:
                return self._data

            def __enter__(self):
                return self

            def __exit__(self, *_a):
                return False

        def fake_urlopen(req, timeout=15.0):
            url = getattr(req, 'full_url', str(req))
            seen_urls.append(url)
            if len(seen_urls) == 1:
                raise urllib.error.URLError('direct api blocked')
            if len(seen_urls) == 2:
                return _Resp(b'<html>mirror rate limited</html>')
            return _Resp(expected)

        # Round 1: direct fails, mirror 1 returns HTML -> falls back to mirror 2
        with mock.patch.object(app_update.urllib.request, 'urlopen', side_effect=fake_urlopen):
            data = app_update.fetch_latest_json()
        self.assertEqual(data, expected)
        self.assertEqual(len(seen_urls), 3)
        self.assertEqual(seen_urls[0], app_update.LATEST_RELEASE_URL)
        self.assertTrue(seen_urls[1].startswith('https://'))
        self.assertIn('api.github.com', seen_urls[2])

        # Round 2: mirror 1 returns proxy error JSON/plain text -> skips and uses mirror 2
        seen_urls.clear()

        def fake_urlopen_proxy_json(req, timeout=15.0):
            url = getattr(req, 'full_url', str(req))
            seen_urls.append(url)
            if len(seen_urls) == 1:
                raise urllib.error.URLError('direct api blocked')
            if len(seen_urls) == 2:
                return _Resp(b'{"error": "proxy rate limit"}')
            return _Resp(expected)

        with mock.patch.object(app_update.urllib.request, 'urlopen', side_effect=fake_urlopen_proxy_json):
            data2 = app_update.fetch_latest_json()
        self.assertEqual(data2, expected)
        self.assertEqual(len(seen_urls), 3)

    def test_perform_app_update_passes_digest_hex_or_none_and_never_swallows_typeerror(self) -> None:
        model_mod, cleanup = _load_model_module()
        self.addCleanup(cleanup)

        zip_src = self.tmp / 'src.zip'
        with zipfile.ZipFile(zip_src, 'w') as zf:
            zf.writestr('NX2Apple/NX2Apple.exe', b'MZ')
            zf.writestr('NX2Apple/_internal/python312.dll', b'dll')
        digest_hex = hashlib.sha256(zip_src.read_bytes()).hexdigest()

        calls: list[tuple[str, object]] = []

        def fake_download(url, dest, sha256=None, size=None, log=None, progress=None, algo='sha256'):
            calls.append((url, sha256))
            shutil.copy2(zip_src, dest)
            return Path(dest)

        # Case 1: Release carries sha256:<hex>
        m1 = _make_stub_model(model_mod, self.tmp)
        m1.app_update = app_update.Release(
            tag='v1.6.0',
            url='https://github.com/LNPANDY/NX2Apple/releases/download/v1.6.0/NX2Apple-windows-x64.zip',
            digest=f'sha256:{digest_hex}',
        )
        with mock.patch.object(model_mod.pu, 'IS_WIN', True), \
             mock.patch.object(model_mod.sys, 'frozen', True, create=True), \
             mock.patch.object(model_mod.threading, 'Thread', _ImmediateThread), \
             mock.patch.object(app_update, 'fresh_staging_root', return_value=self.tmp / 'upd1'), \
             mock.patch.object(app_update, 'relaunch_windows_update', return_value=True), \
             mock.patch.object(wf, 'download', side_effect=fake_download):
            (self.tmp / 'upd1').mkdir(parents=True, exist_ok=True)
            m1.perform_app_update()
        self.assertEqual(calls[-1][1], digest_hex)
        self.assertEqual(m1.app_update_status, 'app.relaunching:v1.6.0')

        # Case 2: Release has digest=None -> explicit sha256=None still works without TypeError
        m2 = _make_stub_model(model_mod, self.tmp)
        m2.app_update = app_update.Release(
            tag='v1.6.0',
            url='https://github.com/LNPANDY/NX2Apple/releases/download/v1.6.0/NX2Apple-windows-x64.zip',
            digest=None,
        )
        with mock.patch.object(model_mod.pu, 'IS_WIN', True), \
             mock.patch.object(model_mod.sys, 'frozen', True, create=True), \
             mock.patch.object(model_mod.threading, 'Thread', _ImmediateThread), \
             mock.patch.object(app_update, 'fresh_staging_root', return_value=self.tmp / 'upd2'), \
             mock.patch.object(app_update, 'relaunch_windows_update', return_value=True), \
             mock.patch.object(wf, 'download', side_effect=fake_download):
            (self.tmp / 'upd2').mkdir(parents=True, exist_ok=True)
            m2.perform_app_update()
        self.assertIsNone(calls[-1][1])
        self.assertEqual(m2.app_update_status, 'app.relaunching:v1.6.0')

        # Case 3: A TypeError must propagate and must NEVER be masked as app.stageNetFail
        m3 = _make_stub_model(model_mod, self.tmp)
        m3.app_update = m2.app_update
        with mock.patch.object(model_mod.pu, 'IS_WIN', True), \
             mock.patch.object(model_mod.sys, 'frozen', True, create=True), \
             mock.patch.object(model_mod.threading, 'Thread', _ImmediateThread), \
             mock.patch.object(app_update, 'fresh_staging_root', return_value=self.tmp / 'upd3'), \
             mock.patch.object(wf, 'download', side_effect=TypeError('bad signature')):
            (self.tmp / 'upd3').mkdir(parents=True, exist_ok=True)
            with self.assertRaises(TypeError):
                m3.perform_app_update()
        self.assertNotIn('stageNetFail', m3.app_update_status)
        self.assertEqual(m3.app_update_status, 'app.unpackFail:v1.6.0')
        self.assertTrue(any('bad signature' in entry for entry in m3.logs))
        self.assertFalse(m3.app_update_busy)

    # ---- 2. UTF-8 subprocess decoding under non-UTF8 Windows locale ----

    def test_win_proc_group_lines_decodes_utf8_even_under_cp936_locale(self) -> None:
        expected = '游戏名称：塞尔达传说 王国之泪 / C:\\Users\\张三\\Desktop\\游戏.nsp'
        code = (
            'import sys\n'
            f'sys.stdout.buffer.write(({expected!r} + "\\n").encode("utf-8"))\n'
            'sys.stdout.buffer.flush()\n'
        )
        with driver._WinProcGroup(
            [sys.executable, '-c', code],
            drain=0.5,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
        ) as grp:
            with mock.patch.object(locale, 'getpreferredencoding', return_value='cp936'):
                out_lines = list(grp.lines())
            rc = grp.finish()
        self.assertEqual(rc, 0)
        self.assertEqual(''.join(out_lines).strip(), expected)

    def test_subprocess_run_text_calls_specify_utf8_encoding(self) -> None:
        targets = (
            'frontend-qt/nspb_qt/win/build_app.py',
            'frontend-qt/nspb_qt/win/driver.py',
            'frontend-qt/nspb_qt/library.py',
        )
        for rel in targets:
            tree = ast.parse((ROOT / rel).read_text(encoding='utf-8'), filename=rel)
            for node in ast.walk(tree):
                if not isinstance(node, ast.Call):
                    continue
                func = node.func
                is_sub_run = (
                    isinstance(func, ast.Attribute)
                    and func.attr == 'run'
                    and isinstance(func.value, ast.Name)
                    and func.value.id == 'subprocess'
                )
                if not is_sub_run:
                    continue
                kw = {k.arg: k.value for k in node.keywords if k.arg}
                if isinstance(kw.get('text'), ast.Constant) and kw['text'].value is True:
                    enc = kw.get('encoding')
                    self.assertIsInstance(enc, ast.Constant, f'{rel}:{node.lineno} missing encoding')
                    self.assertEqual(enc.value, 'utf-8', f'{rel}:{node.lineno} must use utf-8')

    def test_driver_pwd_stub_does_not_recurse_without_home_env(self) -> None:
        saved_pwd = sys.modules.get('pwd')

        def _restore_pwd() -> None:
            if saved_pwd is None:
                sys.modules.pop('pwd', None)
            else:
                sys.modules['pwd'] = saved_pwd

        self.addCleanup(_restore_pwd)
        driver._install_pwd_stub()
        pwd_mod = sys.modules['pwd']
        # ntpath.expanduser also falls back to HOMEDRIVE and HOMEPATH.
        home_keys = ('HOME', 'USERPROFILE', 'HOMEDRIVE', 'HOMEPATH')
        env_clean = {k: v for k, v in os.environ.items() if k not in home_keys}
        with mock.patch.dict(os.environ, env_clean, clear=True):
            entry = pwd_mod.getpwuid(0)
            self.assertEqual(entry.pw_dir, '')
            self.assertIn(os.path.expanduser('~'), ('/', '~'))

    # ---- 3. NTFS hard links enabled in staging ----

    def test_hard_links_enabled_and_unlink_preserves_source(self) -> None:
        src_dir = self.tmp / 'roms'
        src_dir.mkdir()
        src_nsp = src_dir / 'Demo [0100000000010000].NSP'
        src_nsp.write_bytes(b'ROM-DATA-KEEP-INTACT')
        staging = input_staging.folder(str(self.tmp / 'work'))

        linked = input_staging.sync([str(src_nsp)], staging, hard_links=True)
        self.assertEqual(linked, 1)
        dst_nsp = Path(staging) / 'Demo [0100000000010000].nsp'
        self.assertTrue(dst_nsp.is_file())
        self.assertEqual(os.stat(src_nsp).st_nlink, 2)

        # Removing a stale staged file only unlinks the hard link, leaving the source intact
        input_staging.sync([], staging, hard_links=True)
        self.assertFalse(dst_nsp.exists())
        self.assertTrue(src_nsp.is_file())
        self.assertEqual(src_nsp.read_bytes(), b'ROM-DATA-KEEP-INTACT')

        # Verify model.py no longer gates staging on `hard_links=not pu.IS_WIN`
        model_src = (ROOT / 'frontend-qt' / 'nspb_qt' / 'model.py').read_text(encoding='utf-8')
        self.assertNotIn('hard_links=not pu.IS_WIN', model_src)

    # ---- 4. Build temp sandbox + shell_export --store ----

    def test_win_build_tmp_root_prefers_defender_short_path_and_falls_back_cleanly(self) -> None:
        local_app = self.tmp / 'Users' / '中文用户' / 'AppData' / 'Local'
        short_ok = self.tmp / 'short_tmp'
        short_ok.mkdir()
        pub_dir = self.tmp / 'public'

        # Case A: 8.3 short path available -> uses Defender-excluded short path
        with mock.patch.object(big_result, '_win_short_path', return_value=short_ok):
            got = big_result.win_build_tmp_root(
                require_ascii_no_space=True,
                env={'LOCALAPPDATA': str(local_app), 'PUBLIC': str(pub_dir)},
            )
        self.assertEqual(got, short_ok)

        # Case B: 8.3 disabled -> non-ASCII/spaced path must NOT be returned for metal/shim tools
        with mock.patch.object(big_result, '_win_short_path', side_effect=lambda p: p), \
             mock.patch.object(tempfile, 'gettempdir', return_value=str(local_app / 'Temp')):
            got_fb = big_result.win_build_tmp_root(
                require_ascii_no_space=True,
                env={'LOCALAPPDATA': str(local_app), 'PUBLIC': str(pub_dir)},
            )
        self.assertIsNotNone(got_fb)
        assert got_fb is not None
        self.assertTrue(str(got_fb).isascii())
        self.assertNotIn(' ', str(got_fb))
        self.assertEqual(got_fb, pub_dir / 'Temp' / 'nspb-tmp')

        # Case C: spool directory does not require space-free path and uses NS Port Builder\tmp
        ascii_local = self.tmp / 'LocalApp'
        spool = big_result.create_spool_dir(env={'LOCALAPPDATA': str(ascii_local)})
        try:
            self.assertTrue(Path(spool).is_dir())
            # Windows can spell the same existing directory with its 8.3 alias.
            self.assertTrue(Path(spool).parent.samefile(ascii_local / 'NS Port Builder' / 'tmp'))
        finally:
            ag.safe_rmtree(spool, ignore_errors=False)
        self.assertFalse(Path(spool).exists())

    def test_build_env_sets_sandbox_temp_on_windows_only_when_ascii_no_space(self) -> None:
        sd = self.tmp / 'shim'
        short_tmp = self.tmp / 'NSPORT~1' / 'tmp'
        short_tmp.mkdir(parents=True)
        with mock.patch.object(shim, '_IS_WINDOWS', True), \
             mock.patch.object(shim, 'shim_dir', return_value=sd), \
             mock.patch.object(big_result, 'win_build_tmp_root', return_value=short_tmp):
            env = shim.build_env({'PATH': '', 'PYTHONPATH': '', 'TEMP': r'C:\Users\中文\Temp'},
                                 python_exe=sys.executable)
        self.assertEqual(env['TMP'], str(short_tmp))
        self.assertEqual(env['TEMP'], str(short_tmp))
        self.assertEqual(env['TMPDIR'], str(short_tmp))

    def test_shell_export_passes_store_to_pack_ipa_and_stores_binary_assets(self) -> None:
        self.assertIn('.metallib', se.PACK_STORE_SUFFIXES)
        self.assertIn('.img', se.PACK_STORE_SUFFIXES)
        self.assertIn('.png', se.PACK_STORE_SUFFIXES)
        self.assertIn('.jpg', se.PACK_STORE_SUFFIXES)
        self.assertIn('.ttf', se.PACK_STORE_SUFFIXES)
        self.assertIn('.zst', se.PACK_STORE_SUFFIXES)

        se_src = (ROOT / 'frontend-qt' / 'nspb_qt' / 'win' / 'shell_export.py').read_text(encoding='utf-8')
        self.assertIn("'--store', PACK_STORE_SUFFIXES", se_src)

        pack_py = ROOT / 'engine' / 'dm' / 'ios' / 'tools' / 'pack_ipa.py'
        if pack_py.is_file():
            src_dir = self.tmp / 'src_assets'
            src_dir.mkdir()
            # Repetitive data would normally deflate well unless --store forces ZIP_STORED (0)
            (src_dir / 'shader.metallib').write_bytes(b'ABCD' * 2048)
            (src_dir / 'romfs.img').write_bytes(b'EFGH' * 2048)
            (src_dir / 'notes.txt').write_bytes(b'TEXT' * 2048)
            out_ipa = self.tmp / 'test.ipa'
            proc = subprocess.run(
                [sys.executable, str(pack_py), str(out_ipa), '--no-reuse', '--store',
                 se.PACK_STORE_SUFFIXES, f'Payload/DmShell.app={src_dir}'],
                capture_output=True, text=True, check=False,
            )
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            with zipfile.ZipFile(out_ipa, 'r') as zf:
                infos = {i.filename: i for i in zf.infolist()}
            self.assertEqual(infos['Payload/DmShell.app/shader.metallib'].compress_type, zipfile.ZIP_STORED)
            self.assertEqual(infos['Payload/DmShell.app/romfs.img'].compress_type, zipfile.ZIP_STORED)
            self.assertEqual(infos['Payload/DmShell.app/notes.txt'].compress_type, zipfile.ZIP_DEFLATED)

    # ---- 5. Safe replace & DriveCopy never pre-removes dst + safe_rmtree ----

    def test_safe_replace_retries_and_preserves_existing_dst_on_failure(self) -> None:
        src = self.tmp / 'new.bin'
        dst = self.tmp / 'old.bin'
        src.write_bytes(b'new-bytes')
        dst.write_bytes(b'existing-precious-bytes')

        attempts = 0
        real_replace = os.replace

        def flaky_replace(a, b):
            nonlocal attempts
            attempts += 1
            if attempts < 3:
                raise PermissionError(13, 'locked by AV')
            return real_replace(a, b)

        with mock.patch.object(ag.os, 'replace', side_effect=flaky_replace), \
             mock.patch.object(ag.time, 'sleep'):
            ag.safe_replace(src, dst, retries=5, base_delay=0.001)
        self.assertEqual(attempts, 3)
        self.assertEqual(dst.read_bytes(), b'new-bytes')

        # Persistent PermissionError must raise and keep existing dst untouched
        src2 = self.tmp / 'new2.bin'
        src2.write_bytes(b'replacement')
        with mock.patch.object(ag.os, 'replace', side_effect=PermissionError(13, 'still locked')), \
             mock.patch.object(ag.time, 'sleep'):
            with self.assertRaises(PermissionError):
                ag.safe_replace(src2, dst, retries=3, base_delay=0.001)
        self.assertEqual(dst.read_bytes(), b'new-bytes')

    def test_drive_copy_never_deletes_existing_dst_when_replace_is_locked(self) -> None:
        src_dir = self.tmp / 'src_game'
        dst_root = self.tmp / 'drive'
        src_dir.mkdir()
        (src_dir / 'MyGame.img').write_bytes(b'new-image-content')
        target_dir = dst_root / 'MyGame'
        target_dir.mkdir(parents=True)
        existing_dst = target_dir / 'MyGame.img'
        existing_dst.write_bytes(b'old-valid-image-content')

        replace_targets: list[str] = []
        real_replace = os.replace

        def lock_img_replace(a, b):
            replace_targets.append(os.fspath(b))
            if os.fspath(b).endswith('MyGame.img'):
                raise PermissionError(13, 'Explorer preview lock')
            return real_replace(a, b)

        with mock.patch.object(ag.os, 'replace', side_effect=lock_img_replace), \
             mock.patch.object(ag.time, 'sleep'):
            ok, _msg = lib_mod.DriveCopy.copy_to_folder(
                str(src_dir),
                str(dst_root),
                '0100000000010000',
                game_name='MyGame',
            )
        self.assertFalse(ok)
        self.assertTrue(any(p.endswith('MyGame.img') for p in replace_targets))
        self.assertTrue(existing_dst.is_file())
        self.assertEqual(existing_dst.read_bytes(), b'old-valid-image-content')
        self.assertFalse((target_dir / 'MyGame.img.partial').exists())

    def test_safe_rmtree_retries_and_renames_aside_on_windows(self) -> None:
        target = self.tmp / 'Payload' / 'DmIOS.app'
        (target / 'sub').mkdir(parents=True)
        (target / 'sub' / 'file.txt').write_text('x', encoding='utf-8')

        real_replace = os.replace
        calls = 0

        def flaky_rename_aside(a, b):
            nonlocal calls
            calls += 1
            if calls == 1:
                raise PermissionError(13, 'pending lock')
            return real_replace(a, b)

        with mock.patch.object(ag, '_IS_WINDOWS', True), \
             mock.patch.object(ag.os, 'replace', side_effect=flaky_rename_aside), \
             mock.patch.object(ag.time, 'sleep'):
            ok = ag.safe_rmtree(target, retries=4, base_delay=0.001)
        self.assertTrue(ok)
        self.assertFalse(target.exists())
        target.mkdir()
        self.assertTrue(target.is_dir())

    # ---- 6. Cancellation protection in pack_archive / _inject_msl_trailer ----

    def test_pack_archive_and_inject_msl_honor_cancel_and_track_proc(self) -> None:
        model_mod, cleanup = _load_model_module()
        self.addCleanup(cleanup)

        m = _make_stub_model(model_mod, self.tmp)
        work = Path(m.effective_work_dir)
        romfs_dir = work / 'extract' / 'v0' / 'RomFS'
        romfs_dir.mkdir(parents=True)
        (romfs_dir / 'data.bin').write_bytes(b'1234')
        tool = Path(m.engine_path) / 'dm' / 'tools' / 'romfs_image.py'
        tool.parent.mkdir(parents=True)
        tool.write_text(
            'import time\nprint("STARTED", flush=True)\ntime.sleep(30)\n',
            encoding='utf-8',
        )

        # 1) Pre-cancelled pack_archive refuses to spawn any child process
        m._build_cancelled = True
        ok_pre, msg_pre = m.pack_archive('0100000000010000')
        self.assertFalse(ok_pre)
        self.assertEqual(msg_pre, 'msg.stopped')
        self.assertFalse(m._inject_msl_trailer(self.tmp / 'x.img', ('msl', 'nvn', 'c', False)))

        # 2) In-flight cancellation via cancel_build() kills the child tree promptly
        m2 = _make_stub_model(model_mod, self.tmp)
        m2.effective_work_dir = str(work)
        m2.repo_path = m.repo_path
        m2.out_dir = str(self.tmp / 'out2')

        result_box: list[tuple[bool, str]] = []

        def _run() -> None:
            result_box.append(m2.pack_archive('0100000000010000'))

        t = threading.Thread(target=_run, daemon=True)
        t.start()
        deadline = time.monotonic() + 5.0
        while m2._proc is None and time.monotonic() < deadline:
            time.sleep(0.02)
        self.assertIsNotNone(m2._proc)
        m2.cancel_build()
        t.join(timeout=5.0)
        self.assertFalse(t.is_alive())
        self.assertEqual(result_box, [(False, 'msg.stopped')])
        self.assertIsNone(m2._proc)

    # ---- 7. UI log widget caps block count at 10000 ----

    def test_ui_log_sets_maximum_block_count(self) -> None:
        ui_src = (ROOT / 'frontend-qt' / 'nspb_qt' / 'ui.py').read_text(encoding='utf-8')
        tree = ast.parse(ui_src, filename='ui.py')
        matched = False
        for node in ast.walk(tree):
            if (
                isinstance(node, ast.Call)
                and isinstance(node.func, ast.Attribute)
                and node.func.attr == 'setMaximumBlockCount'
                and len(node.args) == 1
                and isinstance(node.args[0], ast.Constant)
                and node.args[0].value == 10000
            ):
                matched = True
                break
        self.assertTrue(matched, 'ui.py must call self.log.setMaximumBlockCount(10000)')

    # ---- 8. short_path case-insensitive Windows home + gl/vulkan shader_map.tsv ----

    def test_short_path_windows_case_insensitive_and_prefix_boundary(self) -> None:
        fake_home = Path(r'C:\Users\Alice')
        with mock.patch.object(pu, 'IS_WIN', True), \
             mock.patch.object(pu, 'Path', return_value=fake_home) as mock_path:
            mock_path.home.return_value = fake_home
            self.assertEqual(pu.short_path(r'c:\users\alice\Games\demo.nsp'), r'~\Games\demo.nsp')
            self.assertEqual(pu.short_path(r'C:\Users\Alice'), '~')
            # Must NOT collapse sibling account sharing prefix
            self.assertEqual(pu.short_path(r'C:\Users\Alice2\Games'), r'C:\Users\Alice2\Games')

    def test_build_app_gl_vulkan_does_not_require_shader_map_while_nvn_does(self) -> None:
        src = (ROOT / 'frontend-qt' / 'nspb_qt' / 'win' / 'build_app.py').read_text(encoding='utf-8')
        self.assertIn("if gfx in ('vulkan', 'gl'):", src)
        self.assertIn("for f in ('shader_map.tsv', 'c1_full.tsv'):", src)

        # Exercise real GL vs NVN profile handling against build_app.main()
        repo = self.tmp / 'repo'
        (repo / 'dm' / 'gfx' / 'nvn').mkdir(parents=True)
        (repo / 'dm' / 'gfx' / 'nvn' / 'dmsh_chain.h').write_text('#define DMSH_CHAIN "deadbeef0000"\n')
        for rel_src in (
            'dm/ios/framework/DmGameMarker.m',
            'dm/ios/framework/ShellGlue.m',
            'dm/ios/Sources/front_ios.m',
            'dm/ios/Sources/DmGamepad.m',
            'dm/ios/Sources/CloudSaves.m',
            'dm/ios/Sources/DataBookmark.m',
        ):
            p = repo / rel_src
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_text('', encoding='utf-8')
        games_mod_dir = repo / 'dm' / 'games'
        games_mod_dir.mkdir(parents=True)
        gd_gl = self.tmp / 'gd_gl'
        gd_gl.mkdir()
        (gd_gl / 'game.tsv').write_text('id\t0100000000010000\n')
        (games_mod_dir / 'game.py').write_text(
            'class _Prof:\n'
            f'    dir = {str(gd_gl)!r}\n'
            '    def get(self, k, d=""):\n'
            '        return {"package": "v0", "modules": "main", "romfs_marker": "marker.txt"}.get(k, d)\n'
            '    def modules_in(self, _p):\n'
            '        return ["main"]\n'
            'def load(_g):\n'
            '    return _Prof()\n',
            encoding='utf-8',
        )
        w = self.tmp / 'w'
        patched = w / 'build' / 'patched_v0'
        patched.mkdir(parents=True)
        (patched / 'main.patched.bin').write_bytes(b'bin')
        (patched / 'main.fixups.tsv').write_text('fixup\n')
        romfs = w / 'data' / 'v0' / 'RomFS'
        romfs.mkdir(parents=True)
        (romfs / 'marker.txt').write_text('ok')
        (w / 'msl_ios' / 'gl').mkdir(parents=True)
        (w / 'msl_ios' / 'gl' / 'gl_shaders.metallib').write_bytes(b'MTLB')
        sdk = self.tmp / 'sdk'
        (sdk / 'System' / 'Library' / 'Frameworks' / 'UIKit.framework').mkdir(parents=True)
        (sdk / 'System' / 'Library' / 'Frameworks' / 'UserNotifications.framework').mkdir(parents=True)
        clang = self.tmp / 'clang.exe'
        lld = self.tmp / 'ld64.lld.exe'
        clang.write_text('')
        lld.write_text('')

        sandbox_home = self.tmp / 'home'
        sandbox_local = self.tmp / 'localapp'
        sandbox_home.mkdir(parents=True, exist_ok=True)
        sandbox_local.mkdir(parents=True, exist_ok=True)
        base_env = {
            'HOME': str(sandbox_home),
            'USERPROFILE': str(sandbox_home),
            'LOCALAPPDATA': str(sandbox_local),
            'NSPB_TOOLCHAIN_JSON': str(self.tmp / 'toolchain.json'),
            'NSPB_REPO': str(repo),
            'GAME': '0100000000010000',
            'W': str(w),
            'PATCHED': str(patched),
            'ROMFS': str(romfs),
            'MSL_IOS': str(w / 'msl_ios'),
            'MODS': 'main',
            'GFXAPI': 'gl',
            'DM_DISPLAY_NAME': 'Stardew',
            'DM_APP_VERSION': '1.0',
            'DM_FRAMEWORK_ONLY': str(self.tmp / 'fw_out'),
            'CONTROL': '',
            'AOC': '',
        }

        def fake_py(*args, **_kw):
            name = Path(str(args[0])).name
            if name == 'game.py':
                cmd_kind = args[1]
                if cmd_kind == 'header':
                    Path(args[3]).write_text('#define DM_PROFILE 1\n')
                    return ''
                if cmd_kind == 'profile':
                    Path(args[3]).write_text('id\t0100000000010000\n')
                    return ''
                if len(args) >= 3 and args[2] == 'romfs_marker':
                    return 'marker.txt'
                return ''
            if name == 'gen_embed.py':
                Path(args[-2]).write_text('.text\n')
                return '-Wl,-sectcreate,__DATA,__dm,x'
            if name == 'settings.py':
                Path(args[4]).write_text('{"settings":[]}')
                return '{}'
            return ''

        saved_game = sys.modules.pop('game', None)
        self.addCleanup(lambda: sys.modules.__setitem__('game', saved_game) if saved_game is not None else sys.modules.pop('game', None))

        # GL and Vulkan succeed without gd_gl/shader_map.tsv and emit valid header in dm/shader_map.tsv
        for gfx_kind in ('gl', 'vulkan'):
            msl_sub = 'vk' if gfx_kind == 'vulkan' else 'gl'
            (w / 'msl_ios' / msl_sub).mkdir(parents=True, exist_ok=True)
            (w / 'msl_ios' / msl_sub / f'{msl_sub}_shaders.metallib').write_bytes(b'MTLB')
            env_g = {**base_env, 'GFXAPI': gfx_kind}
            with mock.patch.dict(os.environ, env_g, clear=True), \
                 mock.patch.object(build_app.tc, 'ios_sdk', return_value=sdk), \
                 mock.patch.object(build_app.tc, 'llvm_tool', return_value=clang), \
                 mock.patch.object(build_app.tc, 'ensure_ld64_lld', return_value=(lld, '')), \
                 mock.patch.object(build_app.tc, 'sdk_version', return_value=('26.0', '23A')), \
                 mock.patch.object(build_app, 'romfs_has', return_value=True), \
                 mock.patch.object(build_app, 'compat_rt_needed', return_value=False), \
                 mock.patch.object(build_app, 'host_sources', return_value=([], [])), \
                 mock.patch.object(build_app, 'compile_all', return_value=[]), \
                 mock.patch.object(build_app, 'link_framework', return_value=None), \
                 mock.patch.object(build_app, 'py', side_effect=fake_py):
                rc = build_app.main([])
            self.assertEqual(rc, 0)
            gl_shmap = self.tmp / 'fw_out' / 'DmGame0100000000010000.framework' / 'dm' / 'shader_map.tsv'
            self.assertTrue(gl_shmap.is_file())
            self.assertIn('package\tindex\tstage\tdm_ctl_sha16\tsource', gl_shmap.read_text(encoding='utf-8'))

        # NVN without shader_map.tsv must still fail strictly
        (w / 'msl_ios' / 'b-deadbeef0000').mkdir(parents=True)
        (w / 'msl_ios' / 'b-deadbeef0000' / 'inputs.tsv').write_text('game\t0100000000010000\ninputs\tabc\n')
        (gd_gl / 'c1_full.tsv').write_text('# chain b-deadbeef0000 inputs abc\n')
        nvn_env = {**base_env, 'GFXAPI': 'nvn'}
        with mock.patch.dict(os.environ, nvn_env, clear=True), \
             mock.patch.object(build_app.tc, 'ios_sdk', return_value=sdk), \
             mock.patch.object(build_app.tc, 'llvm_tool', return_value=clang), \
             mock.patch.object(build_app.tc, 'ensure_ld64_lld', return_value=(lld, '')), \
             mock.patch.object(build_app.tc, 'sdk_version', return_value=('26.0', '23A')), \
             mock.patch.object(build_app, 'romfs_has', return_value=True), \
             mock.patch.object(build_app, 'shader_lib_has', return_value=True), \
             mock.patch.object(build_app, 'shader_lib_stamp_lines', return_value={'game\t0100000000010000', 'inputs\tabc'}), \
             mock.patch.object(build_app, 'compat_rt_needed', return_value=False), \
             mock.patch.object(build_app, 'py', side_effect=lambda *a, **k: 'abc' if Path(str(a[0])).name == 'dmsh_chain.py' else fake_py(*a, **k)):
            with self.assertRaises(SystemExit):
                build_app.main([])


if __name__ == '__main__':
    unittest.main()
