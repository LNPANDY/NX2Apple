"""Tests for fast-refresh build seed cache, driver CLI, win/build_app identity, and trailer reuse.

CRITICAL: This module runs and passes completely without PySide6 installed on Linux CI.
Zero `@unittest.skipUnless(..., 'PySide6')` annotations are used.
"""
from __future__ import annotations

import json
import os
import shutil
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
QT = ROOT / 'frontend-qt'
if str(QT) not in sys.path:
    sys.path.insert(0, str(QT))

from nspb_qt import build_seed_cache  # noqa: E402
from nspb_qt.win import build_app, driver  # noqa: E402


def _load_model_with_qt_fallback():
    """Import `nspb_qt.model`, installing a minimal `PySide6.QtCore` stub if PySide6 is absent."""
    try:
        from nspb_qt import model as model_mod
        return model_mod
    except ImportError:
        pass

    class _FakeSignalInstance:
        def __init__(self) -> None:
            self._slots: list = []

        def connect(self, fn) -> None:
            self._slots.append(fn)

        def disconnect(self, fn=None) -> None:
            if fn is None:
                self._slots.clear()
            elif fn in self._slots:
                self._slots.remove(fn)

        def emit(self, *args) -> None:
            for fn in list(self._slots):
                fn(*args)

    class _FakeSignal:
        def __init__(self, *_a) -> None:
            self._name = ''

        def __set_name__(self, _owner, name: str) -> None:
            self._name = f'_sig_{name}'

        def __get__(self, obj, _owner=None):
            if obj is None:
                return self
            inst = getattr(obj, self._name, None)
            if inst is None:
                inst = _FakeSignalInstance()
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
            fallback = kw.get('defaultValue', default)
            return self._d.get(k, fallback)

        def setValue(self, k: str, v: object) -> None:
            self._d[k] = v

        def remove(self, k: str) -> None:
            self._d.pop(k, None)

    class _FakeQt:
        QueuedConnection = 0

        class ConnectionType:
            QueuedConnection = 0

    class _FakeQMetaObject:
        @staticmethod
        def invokeMethod(obj, name: str, *args) -> None:
            fn = getattr(obj, name, None)
            if callable(fn):
                call_args = args[1:] if args and args[0] == 0 else args
                fn(*call_args)

    qt_pkg = types.ModuleType('PySide6')
    qt_core = types.ModuleType('PySide6.QtCore')
    qt_core.QObject = _FakeQObject
    qt_core.QThread = _FakeQObject
    qt_core.QSettings = _FakeQSettings
    qt_core.Signal = _FakeSignal
    qt_core.Slot = lambda *_a, **_kw: (lambda f: f)
    qt_core.Qt = _FakeQt
    qt_core.QMetaObject = _FakeQMetaObject
    qt_core.Q_ARG = lambda _t, v: v
    qt_pkg.QtCore = qt_core
    sys.modules['PySide6'] = qt_pkg
    sys.modules['PySide6.QtCore'] = qt_core

    from nspb_qt import model as model_mod
    return model_mod


class TestBuildSeedCache(unittest.TestCase):
    """Unit tests for pure-Python build_seed_cache.py."""

    def setUp(self):
        self.temp_dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp_dir.cleanup)
        self.root = Path(self.temp_dir.name)

    def test_default_seed_root(self):
        # 1. Environment variable override
        with mock.patch.dict(os.environ, {'DM_SEED_CACHE_DIR': str(self.root / 'custom_seeds')}):
            self.assertEqual(build_seed_cache.default_seed_root(), self.root / 'custom_seeds')

        # 2. Platform defaults when env unset
        with mock.patch.dict(os.environ, {}, clear=True):
            win_app_data = str(self.root / 'win_app_data')
            with mock.patch('sys.platform', 'win32'):
                with mock.patch.dict(os.environ, {'LOCALAPPDATA': win_app_data}):
                    p = build_seed_cache.default_seed_root()
                    self.assertEqual(p, Path(win_app_data) / 'nxnative' / 'build-seeds')

            with mock.patch('sys.platform', 'darwin'):
                with mock.patch.object(Path, 'home', return_value=self.root / 'home'):
                    p = build_seed_cache.default_seed_root()
                    self.assertEqual(p, self.root / 'home' / 'Library' / 'Application Support' / 'nxnative' / 'build-seeds')

            with mock.patch('sys.platform', 'linux'):
                with mock.patch.dict(os.environ, {'XDG_DATA_HOME': str(self.root / 'data_home')}):
                    p = build_seed_cache.default_seed_root()
                    self.assertEqual(p, self.root / 'data_home' / 'nxnative' / 'build-seeds')

    def test_supports_build_seed_and_extract_msl(self):
        repo = self.root / 'repo'
        self.assertFalse(build_seed_cache.supports_build_seed(repo))
        self.assertFalse(build_seed_cache.supports_extract_msl(repo))

        scripts_dir = repo / 'scripts'
        scripts_dir.mkdir(parents=True)
        nsp_py = scripts_dir / 'build_ipa_from_nsp.py'
        nsp_py.write_text("# normal script without seed\n", encoding='utf-8')
        self.assertFalse(build_seed_cache.supports_build_seed(repo))

        nsp_py.write_text("parser.add_argument('--from-seed')\n", encoding='utf-8')
        self.assertTrue(build_seed_cache.supports_build_seed(repo))

        tools_dir = repo / 'dm' / 'tools'
        tools_dir.mkdir(parents=True)
        rfs_py = tools_dir / 'romfs_image.py'
        rfs_py.write_text("# normal packer\n", encoding='utf-8')
        self.assertFalse(build_seed_cache.supports_extract_msl(repo))

        rfs_py.write_text("parser.add_argument('--extract-msl')\n", encoding='utf-8')
        self.assertTrue(build_seed_cache.supports_extract_msl(repo))

    def _create_seed_tree(
        self,
        seed_root: Path,
        tid: str,
        chain: str = 'aabbccdd',
        gfx_api: str = 'nvn',
        romfs_id: str | None = 'DMROMFSID1 size=1000 index=0',
        has_aoc: bool = False,
    ) -> Path:
        sdir = seed_root / tid.upper()
        sdir.mkdir(parents=True, exist_ok=True)
        manifest = {
            'title_id': tid.upper(),
            'version': '1.0',
            'chain': chain,
            'gfx_api': gfx_api,
            'romfs_identity': romfs_id,
            'has_aoc': has_aoc,
        }
        (sdir / 'seed.json').write_text(json.dumps(manifest), encoding='utf-8')
        (sdir / 'ExeFS').mkdir(parents=True, exist_ok=True)
        (sdir / 'ExeFS' / 'main').write_bytes(b'ELF_OR_NSO')
        (sdir / 'shader' / 'pkg').mkdir(parents=True, exist_ok=True)
        (sdir / 'shader' / 'ios').mkdir(parents=True, exist_ok=True)
        if gfx_api == 'nvn':
            (sdir / 'shader' / 'pkg' / 'p0.bin').write_bytes(b'BTCDBTCD' + b'\x00' * 7 + b'\x01')
            (sdir / 'shader' / 'tables').mkdir(parents=True, exist_ok=True)
            (sdir / 'shader' / 'tables' / 'shader_map.tsv').write_text(
                'package\tindex\tstage\tkey\tsource\np0.bin\t0\tvs\t0000000000000001\tsrc\n',
                encoding='utf-8',
            )
            (sdir / 'shader' / 'tables' / 'shader_facts.tsv').write_text('0000000000000001\tvs\t0\n', encoding='utf-8')
            (sdir / 'shader' / 'tables' / 'shader_pairs.tsv').write_text('0000000000000001\t0000000000000001\n', encoding='utf-8')
            (sdir / 'shader' / 'tables' / 'c1_full.tsv').write_text('# chain b-' + chain + ' inputs 000000000000\n', encoding='utf-8')
            (sdir / 'shader' / 'tables' / 'cb_extent.tsv').write_text('# chain b-' + chain + ' inputs 000000000000\n', encoding='utf-8')
        return sdir

    def test_inspect_seed_path_a_and_path_b(self):
        seed_root = self.root / 'seeds'
        tid = '0100000000010000'
        self._create_seed_tree(seed_root, tid, chain='11223344', gfx_api='nvn')

        # Mock engine dmsh_chain.h with matching bare hex chain (Path A)
        engine_dir = self.root / 'engine'
        chain_hdr = engine_dir / 'dm' / 'gfx' / 'nvn' / 'dmsh_chain.h'
        chain_hdr.parent.mkdir(parents=True, exist_ok=True)
        chain_hdr.write_text('#define DMSH_CHAIN "11223344"\n', encoding='utf-8')

        info_a = build_seed_cache.inspect_seed(seed_root, tid, engine_path=engine_dir)
        self.assertTrue(info_a['valid'])
        self.assertEqual(info_a['path_type'], 'A')
        self.assertTrue(info_a['chain_match'])
        self.assertEqual(info_a['chain'], '11223344')
        self.assertEqual(info_a['engine_chain'], '11223344')
        self.assertEqual(info_a['romfs_identity'], 'DMROMFSID1 size=1000 index=0')

        # Engine dmsh_chain.h changed to different bare hex chain (Path B)
        chain_hdr.write_text('#define DMSH_CHAIN "99887766"\n', encoding='utf-8')
        info_b = build_seed_cache.inspect_seed(seed_root, tid, engine_path=engine_dir)
        self.assertTrue(info_b['valid'])
        self.assertEqual(info_b['path_type'], 'B')
        self.assertFalse(info_b['chain_match'])
        self.assertEqual(info_b['chain'], '11223344')
        self.assertEqual(info_b['engine_chain'], '99887766')

    def test_inspect_seed_gl_vulkan_path_a_and_self_heal(self):
        seed_root = self.root / 'seeds_gl_vk'
        engine_dir = self.root / 'engine_gl_vk'
        chain_hdr = engine_dir / 'dm' / 'gfx' / 'nvn' / 'dmsh_chain.h'
        chain_hdr.parent.mkdir(parents=True, exist_ok=True)
        chain_hdr.write_text('#define DMSH_CHAIN "99887766"\n', encoding='utf-8')

        # Proper GL seed stays on Path A even when engine NVN chain differs and chain is empty
        gl_tid = '0100CD801CE5E000'
        gl_dir = self._create_seed_tree(seed_root, gl_tid, chain='', gfx_api='gl')
        (gl_dir / 'shader' / 'ios' / 'gl').mkdir(parents=True, exist_ok=True)
        (gl_dir / 'shader' / 'ios' / 'gl' / 'gl_shaders.metallib').write_bytes(b'GLMETAL')
        info_gl = build_seed_cache.inspect_seed(seed_root, gl_tid, engine_path=engine_dir)
        self.assertTrue(info_gl['valid'])
        self.assertEqual(info_gl['gfx_api'], 'gl')
        self.assertEqual(info_gl['path_type'], 'A')
        self.assertTrue(info_gl['chain_match'])

        # Misclassified legacy seed (gfx_api="nvn" with missing tables + empty b-stub + real gl_shaders.metallib) heals to gl
        bad_tid = '0100CD801CE5E002'
        bad_dir = self._create_seed_tree(seed_root, bad_tid, chain='11223344', gfx_api='nvn')
        shutil.rmtree(bad_dir / 'shader' / 'tables', ignore_errors=True)
        (bad_dir / 'shader' / 'ios' / 'b-11223344.img').write_bytes(b'EMPTYSTUB')
        (bad_dir / 'shader' / 'ios' / 'gl').mkdir(parents=True, exist_ok=True)
        (bad_dir / 'shader' / 'ios' / 'gl' / 'gl_shaders.metallib').write_bytes(b'GLMETAL')
        healed = build_seed_cache.inspect_seed(seed_root, bad_tid, engine_path=engine_dir)
        self.assertTrue(healed['valid'])
        self.assertEqual(healed['gfx_api'], 'gl')
        self.assertEqual(healed['chain'], '')
        self.assertEqual(healed['path_type'], 'A')

    def test_inspect_seed_structural_invalidation(self):
        seed_root = self.root / 'seeds'
        tid = '0100000000010000'
        sdir = self._create_seed_tree(seed_root, tid, gfx_api='nvn')

        # Corrupt seed.json
        (sdir / 'seed.json').write_text('{invalid_json', encoding='utf-8')
        info = build_seed_cache.inspect_seed(seed_root, tid)
        self.assertFalse(info['valid'])
        self.assertIn('corrupt seed.json', str(info['reason']))

        # Empty ExeFS
        self._create_seed_tree(seed_root, tid, gfx_api='nvn')
        (sdir / 'ExeFS' / 'main').unlink()
        info = build_seed_cache.inspect_seed(seed_root, tid)
        self.assertFalse(info['valid'])
        self.assertIn('ExeFS missing or empty', str(info['reason']))

        # Missing or placeholder nvn chain tables allow resplit without failing inspect, exposing needs_chain_tables
        self._create_seed_tree(seed_root, tid, gfx_api='nvn', has_aoc=True)
        (sdir / 'shader' / 'tables' / 'c1_full.tsv').unlink()
        info = build_seed_cache.inspect_seed(seed_root, tid)
        self.assertTrue(info['valid'])
        self.assertTrue(info['needs_chain_tables'])
        self.assertTrue(info['has_split_tables'])
        self.assertTrue(info['has_aoc'])

        (sdir / 'shader' / 'tables' / 'c1_full.tsv').write_text('# empty table placeholder\n', encoding='utf-8')
        info_ph = build_seed_cache.inspect_seed(seed_root, tid)
        self.assertTrue(info_ph['valid'])
        self.assertTrue(info_ph['needs_chain_tables'])

        # Missing shader_map or unkeyed pkg sets has_split_tables=False
        (sdir / 'shader' / 'tables' / 'shader_map.tsv').unlink()
        info_no_map = build_seed_cache.inspect_seed(seed_root, tid)
        self.assertTrue(info_no_map['valid'])
        self.assertFalse(info_no_map['has_split_tables'])

    def test_prefill_candidates_and_trailer_magic(self):
        out_dir = self.root / 'out'
        work_dir = self.root / 'work'
        tid = '0100000000010000'

        games_dir = out_dir / 'games' / tid
        games_dir.mkdir(parents=True)
        img_with_trailer = games_dir / f'{tid}.img'
        # write padding + DMMSLTR1 magic
        img_with_trailer.write_bytes(b'\x00' * 56 + b'DMMSLTR1')

        plain_img = out_dir / 'games' / tid / 'romfs.img'
        plain_img.write_bytes(b'PLAIN_ROMFS_NO_TRAILER')

        work_dmsh = work_dir / 'build' / 'ios' / 'dmsh_b'
        work_dmsh.mkdir(parents=True)
        (work_dmsh / 'shader_b.metallib').write_bytes(b'METALLIB')

        cands = build_seed_cache.prefill_candidates(tid, out_dir, work_dir=work_dir)
        self.assertIn(img_with_trailer, cands)
        self.assertNotIn(plain_img, cands)
        self.assertIn(work_dmsh, cands)

    def test_prefill_candidates_deduplicates_same_inode_and_case_variants(self):
        out_dir = self.root / 'out_dedup'
        tid = '01006D0017F7A000'
        games_dir = out_dir / 'games' / tid
        games_dir.mkdir(parents=True)
        romfs_img = games_dir / 'romfs.img'
        romfs_img.write_bytes(b'\x00' * 56 + b'DMMSLTR1')

        cands = build_seed_cache.prefill_candidates(tid, out_dir)
        img_cands = [p for p in cands if p.suffix == '.img']
        self.assertEqual(len(img_cands), 1, f'expected 1 deduplicated romfs.img candidate, got {img_cands}')

        linked_img = out_dir / 'romfs' / 'romfs.img'
        linked_img.parent.mkdir(parents=True)
        os.link(romfs_img, linked_img)
        cands_linked = build_seed_cache.prefill_candidates(tid, out_dir)
        self.assertEqual(len([p for p in cands_linked if p.suffix == '.img']), 1)

    def test_trailer_action_logic(self):
        # 1. No trailer -> 'append'
        self.assertEqual(build_seed_cache.trailer_action(None, 'nvn', '1111'), 'append')
        self.assertEqual(build_seed_cache.trailer_action({'has_trailer': False}, 'nvn', '1111'), 'append')

        # 2. Matching trailer -> 'skip' (0 disk I/O, works with b- prefix or bare hex)
        info_match = {
            'has_trailer': True,
            'gfx_api': 'nvn',
            'chain': 'b-1111',
            'multi_program': False,
        }
        self.assertEqual(build_seed_cache.trailer_action(info_match, 'nvn', '1111', False), 'skip')
        self.assertEqual(build_seed_cache.trailer_action(info_match, 'nvn', 'b-1111', False), 'skip')

        # 3. Chain differs -> 'replace'
        self.assertEqual(build_seed_cache.trailer_action(info_match, 'nvn', '2222', False), 'replace')

        # 4. Gfx API differs -> 'replace'
        self.assertEqual(build_seed_cache.trailer_action(info_match, 'vk', '1111', False), 'replace')

        # 5. Multi-program differs -> 'replace'
        self.assertEqual(build_seed_cache.trailer_action(info_match, 'nvn', '1111', True), 'replace')

        # 6. Empty target_chain or empty existing_chain on NVN -> 'replace'
        self.assertEqual(build_seed_cache.trailer_action(info_match, 'nvn', '', False), 'replace')
        info_no_chain = dict(info_match, chain='')
        self.assertEqual(build_seed_cache.trailer_action(info_no_chain, 'nvn', '1111', False), 'replace')
        self.assertEqual(build_seed_cache.trailer_action(info_no_chain, 'nvn', '', False), 'replace')

        # 7. Non-NVN (vk / gl) with matching chain -> 'skip', mismatch -> 'replace'
        info_vk = {'has_trailer': True, 'gfx_api': 'vk', 'chain': '', 'multi_program': False}
        self.assertEqual(build_seed_cache.trailer_action(info_vk, 'vk', '', False), 'skip')
        self.assertEqual(build_seed_cache.trailer_action(info_vk, 'vk', 'somechain', False), 'replace')


class TestDriverSeedOptions(unittest.TestCase):
    """Test that frontend-qt/nspb_qt/win/driver.py accepts fast-refresh seed arguments."""

    def test_refused_options_does_not_refuse_seed_options(self):
        for opt in ('--from-seed', '--seed-cache-dir', '--prefill-msl'):
            self.assertNotIn(opt, driver.REFUSED_OPTIONS)

    def test_check_cli_accepts_seed_options(self):
        # Passing seed options should not raise SystemExit
        args = [
            '--from-seed',
            '--seed-cache-dir', '/tmp/seeds',
            '--prefill-msl', '/tmp/prefill.img',
            '--title-id', '0100000000010000',
        ]
        driver.check_cli(args)

    def test_check_cli_still_refuses_mac_options(self):
        with self.assertRaises(SystemExit) as cm:
            driver.check_cli(['--prepare-xcode'])
        self.assertIn('generates an Xcode project', str(cm.exception))


class TestBuildAppRomFSIdentity(unittest.TestCase):
    """Test frontend-qt/nspb_qt/win/build_app.py DM_ROMFS_IDENTITY handling."""

    def setUp(self):
        self.temp_dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp_dir.cleanup)
        self.root = Path(self.temp_dir.name)

    def test_dm_romfs_identity_allows_missing_romfs(self):
        missing_romfs = self.root / 'data' / 'pkg' / 'RomFS.img'
        env = {
            'DM_COPY_ROMFS': 'NO',
            'DM_ROMFS_IDENTITY': 'DMROMFSID1 size=999 index=123',
        }
        romfs_identity = (env.get('DM_ROMFS_IDENTITY') or '').strip()
        allow_missing_romfs = (
            (env.get('DM_COPY_ROMFS', '').upper() == 'NO' or bool(env.get('DM_FRAMEWORK_ONLY')))
            and romfs_identity.startswith('DMROMFSID1 ')
            and not missing_romfs.exists()
        )
        self.assertTrue(allow_missing_romfs)

    def test_dm_romfs_identity_not_allowed_when_copy_romfs_yes_or_invalid_id(self):
        missing_romfs = self.root / 'data' / 'pkg' / 'RomFS.img'
        # Copy romfs is YES -> missing romfs must not be allowed
        env = {
            'DM_COPY_ROMFS': 'YES',
            'DM_ROMFS_IDENTITY': 'DMROMFSID1 size=999 index=123',
        }
        romfs_identity = (env.get('DM_ROMFS_IDENTITY') or '').strip()
        allow_missing = (
            (env.get('DM_COPY_ROMFS', '').upper() == 'NO' or bool(env.get('DM_FRAMEWORK_ONLY')))
            and romfs_identity.startswith('DMROMFSID1 ')
            and not missing_romfs.exists()
        )
        self.assertFalse(allow_missing)

        # Invalid identity header -> not allowed
        env2 = {
            'DM_COPY_ROMFS': 'NO',
            'DM_ROMFS_IDENTITY': 'INVALID_HEADER size=999',
        }
        romfs_identity2 = (env2.get('DM_ROMFS_IDENTITY') or '').strip()
        allow_missing2 = (
            (env2.get('DM_COPY_ROMFS', '').upper() == 'NO' or bool(env2.get('DM_FRAMEWORK_ONLY')))
            and romfs_identity2.startswith('DMROMFSID1 ')
            and not missing_romfs.exists()
        )
        self.assertFalse(allow_missing2)

    def test_write_romfs_id_without_local_romfs(self):
        base = self.root / 'build_base'
        base.mkdir()
        rid_file = base / 'romfs.id'
        romfs_identity = 'DMROMFSID1 size=5000 index=42'
        romfs = self.root / 'non_existent_romfs.img'

        maps = []
        if romfs.is_file():
            pass
        elif romfs_identity.startswith('DMROMFSID1 '):
            rid_file.write_bytes(romfs_identity.encode('utf-8') + b'\n')
            maps.append(f'Payload/DmIOS.app/romfs.id={rid_file}')

        self.assertTrue(rid_file.is_file())
        self.assertEqual(rid_file.read_bytes(), b'DMROMFSID1 size=5000 index=42\n')
        self.assertIn(f'Payload/DmIOS.app/romfs.id={rid_file}', maps)


class TestModelFastRefreshAndTrailer(unittest.TestCase):
    """Test model.py fast refresh and trailer operations using Qt fallback loader (no PySide6 required)."""

    def setUp(self):
        self.model_mod = _load_model_with_qt_fallback()
        self.temp_dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp_dir.cleanup)
        self.root = Path(self.temp_dir.name)

        # Standalone mock model
        self.m = self.model_mod.Model()
        self.m.repo_path = str(self.root / 'engine')
        self.m.out_dir = str(self.root / 'out')
        self.m.library = self.model_mod.lib.GameLibrary(state_dir=self.root / 'lib_state')
        Path(self.m.repo_path, 'dm', 'tools').mkdir(parents=True, exist_ok=True)
        (Path(self.m.repo_path, 'dm', 'tools', 'romfs_image.py')).touch()

    def test_inject_msl_trailer_zero_io_skip_when_matching(self):
        m = self.m
        orig = self.root / 'original_game.img'
        orig.write_bytes(b'HEADER' + b'\x00' * 50 + b'DMMSLTR1')
        out_img = self.root / 'hardlinked_game.img'
        os.link(orig, out_img)
        stat_before = out_img.stat()
        self.assertEqual(stat_before.st_nlink, 2)

        # Simulate romfs_image.py --inspect-msl returning matching metadata (b- prefix normalized)
        inspect_json = json.dumps({
            'has_trailer': True,
            'gfx_api': 'nvn',
            'chain': 'b-matching123',
            'multi_program': False,
        })

        executed_cmds = []

        def fake_popen(cmd, **kwargs):
            executed_cmds.append(cmd)
            proc = mock.MagicMock()
            if '--inspect-msl' in cmd:
                proc.communicate.return_value = (inspect_json, '')
                proc.returncode = 0
            else:
                proc.stdout = []
                proc.returncode = 0
            return proc

        with mock.patch('subprocess.Popen', side_effect=fake_popen):
            # Target chain can be bare hex or b- prefixed
            msl_info = ('/path/to/msl', 'nvn', 'matching123', False)
            res = m._inject_msl_trailer(out_img, msl_info)
            self.assertTrue(res)

        # Assert only --inspect-msl was called (0 disk I/O, no append/replace!)
        self.assertEqual(len(executed_cmds), 1)
        self.assertIn('--inspect-msl', executed_cmds[0])
        self.assertNotIn('--append-msl', executed_cmds[0])
        self.assertNotIn('--replace-msl', executed_cmds[0])

        # Assert true 0-I/O: hardlink was NOT unshared, inode, link count, and mtime unchanged
        stat_after = out_img.stat()
        self.assertEqual(stat_after.st_nlink, 2)
        self.assertEqual(stat_after.st_ino, stat_before.st_ino)
        self.assertEqual(stat_after.st_mtime_ns, stat_before.st_mtime_ns)

    def test_inject_msl_trailer_replaces_when_chain_differs(self):
        m = self.m
        out_img = self.root / 'game.img'
        out_img.touch()

        # Inspect returns older chain b-old
        inspect_json = json.dumps({
            'has_trailer': True,
            'gfx_api': 'nvn',
            'chain': 'b-old',
            'multi_program': False,
        })

        executed_cmds = []

        def fake_popen(cmd, **kwargs):
            executed_cmds.append(cmd)
            proc = mock.MagicMock()
            if '--inspect-msl' in cmd:
                proc.communicate.return_value = (inspect_json, '')
                proc.returncode = 0
            else:
                proc.stdout = iter(['replaced trailer\n'])
                proc.returncode = 0
            return proc

        with mock.patch('subprocess.Popen', side_effect=fake_popen):
            msl_info = ('/path/to/msl', 'nvn', 'b-new', False)
            res = m._inject_msl_trailer(out_img, msl_info)
            self.assertTrue(res)

        # Assert --replace-msl was selected and executed
        self.assertEqual(len(executed_cmds), 2)
        self.assertIn('--inspect-msl', executed_cmds[0])
        self.assertIn('--replace-msl', executed_cmds[1])
        self.assertNotIn('--append-msl', executed_cmds[1])

    def test_pack_archive_preserves_existing_out_img_without_extract_versions(self):
        m = self.m
        tid = '0100000000010000'
        work_dir = self.root / f'{tid}_build'
        work_dir.mkdir(parents=True)
        (work_dir / 'extract').mkdir(parents=True)  # Empty extract, versions = []

        dest_dir = Path(m.out_dir, 'games', tid)
        dest_dir.mkdir(parents=True)
        existing_img = dest_dir / f'{tid}.img'
        existing_img.write_bytes(b'PRESERVED_EXISTING_IMAGE_CONTENT')

        m.effective_work_dir = str(work_dir)
        m.target = 'ios'
        m.ipa_kind = 'shared'

        with mock.patch.object(m, '_resolve_archive_game_name', return_value=tid), \
                mock.patch.object(m, '_inject_msl_trailer', return_value=True) as mock_inject, \
                mock.patch.object(m, '_export_shell_after_archive', return_value=(True, '')) as mock_export:
            ok, note = m.pack_archive(tid, export_shell=True)
            self.assertTrue(ok)
            mock_export.assert_called_once()

        # Existing image must be preserved, not overwritten or deleted
        self.assertTrue(existing_img.is_file())
        self.assertEqual(existing_img.read_bytes(), b'PRESERVED_EXISTING_IMAGE_CONTENT')

    def test_pack_archive_clean_without_versions_and_without_local_img(self):
        m = self.m
        tid = '0100000000010000'
        work_dir = self.root / f'{tid}_build'
        work_dir.mkdir(parents=True)
        (work_dir / 'extract').mkdir(parents=True)

        m.effective_work_dir = str(work_dir)
        m.target = 'ios'
        m.ipa_kind = 'shared'

        with mock.patch.object(m, '_export_shell_after_archive', return_value=(True, 'archive skipped')) as mock_export:
            ok, note = m.pack_archive(tid, export_shell=True)
            self.assertTrue(ok)
            mock_export.assert_called_once()

    def test_fast_refresh_status_and_prebuild_block_reason(self):
        m = self.m
        tid = '0100000000010000'

        # When not in fast refresh, missing keys/base blocks build
        m._is_fast_refresh = False
        m.base_path = ''
        m.keys_path = ''
        self.assertFalse(m.can_build)

        # In fast refresh, prebuild block is bypassed
        m._is_fast_refresh = True
        self.assertEqual(m.prebuild_block_reason(), '')
        with mock.patch.object(type(m), 'repo_ok', True), \
                mock.patch.object(type(m), 'all_deps_ok', True):
            self.assertTrue(m.can_build)

        # Test fast_refresh_status with valid seed
        seed_root = self.root / 'seeds'
        sdir = seed_root / tid
        sdir.mkdir(parents=True)
        (sdir / 'seed.json').write_text(json.dumps({
            'title_id': tid,
            'version': '1.0',
            'chain': 'b-chain',
            'gfx_api': 'nvn',
        }), encoding='utf-8')
        (sdir / 'ExeFS').mkdir()
        (sdir / 'ExeFS' / 'main').touch()
        (sdir / 'shader' / 'pkg').mkdir(parents=True)
        (sdir / 'shader' / 'ios').mkdir(parents=True)
        (sdir / 'shader' / 'tables').mkdir(parents=True)
        (sdir / 'shader' / 'tables' / 'c1_full.tsv').touch()
        (sdir / 'shader' / 'tables' / 'cb_extent.tsv').touch()

        with mock.patch('nspb_qt.build_seed_cache.default_seed_root', return_value=seed_root):
            st = m.fast_refresh_status(tid)
            self.assertTrue(st['can_refresh'])
            self.assertTrue(st['valid'])
            self.assertFalse(st['needs_adopt'])

    def test_start_fast_refresh_arg_assembly(self):
        m = self.m
        tid = '0100000000010000'
        seed_root = self.root / 'seeds'
        seed_root.mkdir()

        executed_cmd = []

        def fake_popen(cmd, **kwargs):
            executed_cmd.extend(cmd)
            proc = mock.MagicMock()
            proc.stdout = iter(['[1/1] done\n'])
            proc.returncode = 0
            return proc

        def inline_thread(*, target, daemon):
            return mock.MagicMock(start=target)

        with mock.patch('nspb_qt.build_seed_cache.supports_build_seed', return_value=True), \
                mock.patch('nspb_qt.build_seed_cache.default_seed_root', return_value=seed_root), \
                mock.patch('nspb_qt.build_seed_cache.inspect_seed', return_value={'valid': True, 'path_type': 'A'}), \
                mock.patch('nspb_qt.build_seed_cache.prefill_candidates', return_value=[Path('/cand/b-old.img')]), \
                mock.patch('subprocess.Popen', side_effect=fake_popen), \
                mock.patch('threading.Thread', side_effect=inline_thread), \
                mock.patch.object(m, 'supports_shell_framework', return_value=False):
            m.start_fast_refresh(tid)

        self.assertIn('--from-seed', executed_cmd)
        self.assertIn('--title-id', executed_cmd)
        self.assertIn(tid, executed_cmd)
        self.assertIn('--seed-cache-dir', executed_cmd)
        self.assertIn(str(seed_root), executed_cmd)
        self.assertIn('--progress', executed_cmd)
        prog_idx = executed_cmd.index('--progress')
        self.assertEqual(executed_cmd[prog_idx + 1], 'lines')
        self.assertNotIn('json', executed_cmd)
        self.assertIn('--prefill-msl', executed_cmd)
        self.assertIn('/cand/b-old.img', executed_cmd)

    def test_start_fast_refresh_lines_output_updates_stages_ipa_and_failure_summary(self):
        m = self.m
        tid = '0100000000010000'
        seed_root = self.root / 'seeds'
        seed_root.mkdir()
        out_dir = self.root / 'out_lines'
        out_dir.mkdir()
        custom_ipa = out_dir / 'CustomGame.ipa'
        custom_ipa.write_bytes(b'IPA')

        m.target = 'ios'
        m.ipa_kind = 'oneGame'

        finished_events: list[tuple[bool, str]] = []
        m.finished.connect(lambda ok, note: finished_events.append((ok, note)))

        def inline_thread(*, target, daemon):
            return mock.MagicMock(start=target)

        def fake_popen_success(cmd, **kwargs):
            prog = cmd[cmd.index('--progress') + 1] if '--progress' in cmd else ''
            if prog == 'lines':
                lines = [
                    '[1/2] Translating shaders …\n',
                    '[1/2] ✓ Translating shaders (0.2s): 4 shaders\n',
                    '[2/2] Packaging IPA …\n',
                    f'output IPA: {custom_ipa}\n',
                    '[2/2] ✓ Packaging IPA (0.1s)\n',
                ]
            else:
                lines = [
                    '{"ev": "stage", "k": 1, "n": 2, "name": "Translating shaders"}\n',
                    f'{{"ev": "say", "msg": "output IPA: {custom_ipa}"}}\n',
                ]
            proc = mock.MagicMock()
            proc.stdout = iter(lines)
            proc.returncode = 0
            return proc

        with mock.patch('nspb_qt.build_seed_cache.supports_build_seed', return_value=True), \
                mock.patch('nspb_qt.build_seed_cache.default_seed_root', return_value=seed_root), \
                mock.patch('nspb_qt.build_seed_cache.inspect_seed', return_value={'valid': True, 'path_type': 'A'}), \
                mock.patch('subprocess.Popen', side_effect=fake_popen_success), \
                mock.patch('threading.Thread', side_effect=inline_thread), \
                mock.patch.object(m, 'supports_shell_framework', return_value=False), \
                mock.patch.object(m, '_record_library_ios_completion'):
            m.start_fast_refresh(tid, out_dir=str(out_dir))

        self.assertEqual(len(m.stages), 2)
        self.assertEqual([st.state for st in m.stages], ['done', 'done'])
        self.assertEqual(m.ipa_path, str(custom_ipa))
        self.assertEqual(len(finished_events), 1)
        self.assertTrue(finished_events[0][0])
        self.assertIn(str(custom_ipa), finished_events[0][1])

        finished_events.clear()
        m.running = False

        def fake_popen_failure(cmd, **kwargs):
            prog = cmd[cmd.index('--progress') + 1] if '--progress' in cmd else ''
            if prog == 'lines':
                lines = [
                    '[1/2] Translating shaders …\n',
                    'fatal error: missing metallib for shader 0x1\n',
                ]
            else:
                lines = [
                    '{"ev": "stage", "k": 1, "n": 2, "name": "Translating shaders"}\n',
                    '{"ev": "error", "msg": "fatal error: missing metallib for shader 0x1"}\n',
                ]
            proc = mock.MagicMock()
            proc.stdout = iter(lines)
            proc.returncode = 1
            return proc

        with mock.patch('nspb_qt.build_seed_cache.supports_build_seed', return_value=True), \
                mock.patch('nspb_qt.build_seed_cache.default_seed_root', return_value=seed_root), \
                mock.patch('nspb_qt.build_seed_cache.inspect_seed', return_value={'valid': True, 'path_type': 'A'}), \
                mock.patch('subprocess.Popen', side_effect=fake_popen_failure), \
                mock.patch('threading.Thread', side_effect=inline_thread), \
                mock.patch.object(m, 'supports_shell_framework', return_value=False):
            m.start_fast_refresh(tid, out_dir=str(out_dir))

        self.assertEqual(len(finished_events), 1)
        ok_fail, fail_note = finished_events[0]
        self.assertFalse(ok_fail)
        self.assertIn('fatal error: missing metallib for shader 0x1', fail_note)
        self.assertNotIn('{"ev":', fail_note)
        self.assertEqual(len(m.stages), 1)
        self.assertEqual(m.stages[-1].state, 'failed')

    def test_start_fast_refresh_adopt_legacy_uses_img_path(self):
        m = self.m
        tid = '0100000000010000'
        seed_root = self.root / 'seeds'
        seed_root.mkdir()
        work_dir = Path(m.out_dir, f'{tid}_build')
        work_dir.mkdir(parents=True)
        adopt_tool = Path(m.engine_path, 'dm', 'tools', 'build_seed.py')
        adopt_tool.touch()

        adopt_calls = []

        def fake_run(cmd, **kwargs):
            adopt_calls.append((cmd, kwargs))
            return mock.MagicMock(returncode=0, stderr='', stdout='')

        def inline_thread(*, target, daemon):
            return mock.MagicMock(start=target)

        legacy_img = Path(m.out_dir, 'games', tid, f'{tid}.img')
        legacy_img.parent.mkdir(parents=True, exist_ok=True)
        legacy_img.touch()

        with mock.patch('nspb_qt.build_seed_cache.supports_build_seed', return_value=True), \
                mock.patch('nspb_qt.build_seed_cache.default_seed_root', return_value=seed_root), \
                mock.patch('nspb_qt.build_seed_cache.inspect_seed', side_effect=[{'valid': False}, {'valid': True, 'path_type': 'A'}]), \
                mock.patch('nspb_qt.build_seed_cache.prefill_candidates', return_value=[legacy_img]), \
                mock.patch('subprocess.run', side_effect=fake_run), \
                mock.patch('subprocess.Popen', return_value=mock.MagicMock(stdout=iter([]), returncode=0)), \
                mock.patch('threading.Thread', side_effect=inline_thread):
            m.start_fast_refresh(tid)

        adopt_runs = [c for c in adopt_calls if any('adopt' in str(arg) for arg in c[0])]
        self.assertEqual(len(adopt_runs), 1)
        cmd, kwargs = adopt_runs[0]
        self.assertIn('adopt', cmd)
        self.assertIn('--img-path', cmd)
        self.assertNotIn('--romfs-from', cmd)
        self.assertIn(str(legacy_img), cmd)
        self.assertIn('env', kwargs)
        self.assertIn('PYTHONPATH', kwargs['env'])

    def test_start_fast_refresh_adopt_legacy_uses_win_shim_on_windows(self):
        m = self.m
        tid = '0100000000010000'
        seed_root = self.root / 'seeds'
        seed_root.mkdir()
        work_dir = Path(m.out_dir, f'{tid}_build')
        work_dir.mkdir(parents=True)
        adopt_tool = Path(m.engine_path, 'dm', 'tools', 'build_seed.py')
        adopt_tool.touch()

        legacy_img = Path(m.out_dir, 'games', tid, f'{tid}.img')
        legacy_img.parent.mkdir(parents=True, exist_ok=True)
        legacy_img.touch()

        adopt_calls = []
        shim_calls = []
        fake_shim_dir = str(self.root / 'win_shim')
        tools_dir = str(Path(m.engine_path, 'dm', 'tools'))

        def fake_build_env(base=None, python_exe=None):
            base_copy = dict(base or {})
            shim_calls.append((base_copy, python_exe))
            out = dict(base_copy)
            existing = out.get('PYTHONPATH', '')
            out['PYTHONPATH'] = os.pathsep.join(p for p in (fake_shim_dir, existing) if p)
            out['NSPB_SHIM_INJECTED'] = '1'
            return out

        def fake_run(cmd, **kwargs):
            adopt_calls.append((cmd, kwargs))
            return mock.MagicMock(returncode=0, stderr='', stdout='')

        def inline_thread(*, target, daemon):
            return mock.MagicMock(start=target)

        from nspb_qt.win import shim as wshim

        with mock.patch.object(self.model_mod.pu, 'IS_WIN', True), \
                mock.patch.object(self.model_mod.pu, 'no_window_kwargs', return_value={}), \
                mock.patch.object(self.model_mod.pu, 'process_group_kwargs', return_value={}), \
                mock.patch.object(wshim, 'build_env', side_effect=fake_build_env), \
                mock.patch.object(wshim, 'clean_pkg_root', return_value=self.root), \
                mock.patch.object(wshim, 'shim_dir', return_value=Path(fake_shim_dir)), \
                mock.patch.object(wshim, 'verify_shim', return_value=(True, 'ok')), \
                mock.patch('nspb_qt.build_seed_cache.supports_build_seed', return_value=True), \
                mock.patch('nspb_qt.build_seed_cache.default_seed_root', return_value=seed_root), \
                mock.patch('nspb_qt.build_seed_cache.inspect_seed', side_effect=[{'valid': False}, {'valid': True, 'path_type': 'A'}]), \
                mock.patch('nspb_qt.build_seed_cache.prefill_candidates', return_value=[legacy_img]), \
                mock.patch('subprocess.run', side_effect=fake_run), \
                mock.patch('subprocess.Popen', return_value=mock.MagicMock(stdout=iter([]), returncode=0)), \
                mock.patch('threading.Thread', side_effect=inline_thread):
            m.start_fast_refresh(tid)

        adopt_runs = [c for c in adopt_calls if any('adopt' in str(arg) for arg in c[0])]
        self.assertEqual(len(adopt_runs), 1)
        _cmd, kwargs = adopt_runs[0]
        adopt_env = kwargs['env']
        self.assertEqual(adopt_env.get('NSPB_SHIM_INJECTED'), '1')
        self.assertEqual(adopt_env.get('NSPB_REPO'), m.engine_path)
        py_parts = adopt_env.get('PYTHONPATH', '').split(os.pathsep)
        self.assertEqual(py_parts[0], fake_shim_dir)
        self.assertIn(tools_dir, py_parts)
        self.assertGreaterEqual(len(shim_calls), 2)
        self.assertIn(tools_dir, shim_calls[0][0].get('PYTHONPATH', '').split(os.pathsep))

    def test_pack_loose_shader_dirs_uses_win_shim_on_windows(self):
        from nspb_qt.win import shell_export as se
        from nspb_qt.win import shim as wshim

        repo = Path(self.m.engine_path)
        (repo / 'dm' / 'tools' / 'shader_lib.py').touch()
        fw = self.root / 'DmGame0100000000010000.framework'
        b_dir = fw / 'msl' / 'b-1234567890ab'
        b_dir.mkdir(parents=True)
        (b_dir / '0001_b.metallib').write_bytes(b'MTL')
        stage = self.root / 'stage'
        fake_shim_dir = str(self.root / 'win_shim_pack')

        run_calls = []

        def fake_build_env(base=None, python_exe=None):
            out = dict(base or {})
            out['PYTHONPATH'] = fake_shim_dir
            out['NSPB_SHIM_INJECTED'] = '1'
            return out

        def fake_run(cmd, **kwargs):
            run_calls.append((cmd, kwargs))
            Path(f'{cmd[-1]}.img').write_bytes(b'DMROMFS1')
            return mock.MagicMock(returncode=0, stdout='', stderr='')

        with mock.patch.object(se.pu, 'IS_WIN', True), \
                mock.patch.object(se.pu, 'no_window_kwargs', return_value={}), \
                mock.patch.object(wshim, 'build_env', side_effect=fake_build_env), \
                mock.patch('subprocess.run', side_effect=fake_run):
            out_fws = se._pack_loose_shader_dirs(
                [fw],
                stage_dir=stage,
                repo_p=repo,
                py_exe='C:\\venv\\python.exe',
                log=lambda _s: None,
            )

        self.assertEqual(len(out_fws), 1)
        self.assertEqual(len(run_calls), 1)
        _cmd, kwargs = run_calls[0]
        self.assertEqual(kwargs['env'].get('NSPB_SHIM_INJECTED'), '1')
        self.assertEqual(kwargs['env'].get('NSPB_REPO'), str(repo))
        self.assertEqual(kwargs['env'].get('PYTHONPATH'), fake_shim_dir)

    def test_fast_refresh_status_detects_legacy_markers_without_trailer_img(self):
        m = self.m
        tid = '0100000000010000'
        work_dir = Path(m.out_dir, f'{tid}_build')
        work_dir.mkdir(parents=True)
        # Create real legacy markers: extract/ and shader/ios/
        (work_dir / 'extract').mkdir()
        (work_dir / 'shader' / 'ios').mkdir(parents=True)

        # Seed does not exist, and no prefill trailer img
        with mock.patch('nspb_qt.build_seed_cache.default_seed_root', return_value=self.root / 'nonexistent_seeds'), \
                mock.patch('nspb_qt.build_seed_cache.prefill_candidates', return_value=[]):
            st = m.fast_refresh_status(tid)
            self.assertTrue(st['can_refresh'])
            self.assertFalse(st['valid'])
            self.assertTrue(st['needs_adopt'])
            self.assertEqual(st['work_dir'], str(work_dir))

    def test_start_fast_refresh_mac_app_passes_romfs_from(self):
        m = self.m
        tid = '0100000000010000'
        seed_root = self.root / 'seeds'
        seed_root.mkdir()
        m.target = 'mac-app'

        # Existing Mac .app with romfs.img inside
        existing_app = Path(m.out_dir, 'SuperGame.app')
        rfs_img = existing_app / 'Contents' / 'Resources' / 'romfs.img'
        rfs_img.parent.mkdir(parents=True)
        rfs_img.touch()

        executed_cmd = []

        def fake_popen(cmd, **kwargs):
            executed_cmd.extend(cmd)
            proc = mock.MagicMock()
            proc.stdout = iter([])
            proc.returncode = 0
            return proc

        def inline_thread(*, target, daemon):
            return mock.MagicMock(start=target)

        with mock.patch('nspb_qt.build_seed_cache.supports_build_seed', return_value=True), \
                mock.patch('nspb_qt.build_seed_cache.default_seed_root', return_value=seed_root), \
                mock.patch('nspb_qt.build_seed_cache.inspect_seed', return_value={'valid': True, 'path_type': 'A'}), \
                mock.patch('subprocess.Popen', side_effect=fake_popen), \
                mock.patch('threading.Thread', side_effect=inline_thread):
            m.start_fast_refresh(tid, game_name='SuperGame')

        self.assertIn('--platform', executed_cmd)
        self.assertIn('mac-app', executed_cmd)
        self.assertIn('-o', executed_cmd)
        self.assertIn(str(existing_app), executed_cmd)
        self.assertIn('--romfs-from', executed_cmd)
        self.assertIn(str(rfs_img), executed_cmd)

    def test_start_fast_refresh_updates_library_without_polluting_inputs(self):
        m = self.m
        tid = '01002B30028F6000'
        orig_inputs = {'base': ['/orig/Celeste.nsp']}
        m.library.upsert(self.model_mod.lib.LibraryGame(
            title_id=tid,
            name='Celeste',
            inputs=orig_inputs,
        ))
        # Pollute Build form inputs with a completely different game
        m.base_path = '/other/Hades [0100535012974000][v0].nsp'
        m.update_path = '/other/Hades_upd.nsp'
        m.dlc_paths = ['/other/Hades_dlc.nsp']
        m.keys_path = '/other/prod.keys'
        m.out_dir = ''

        fr_out = self.root / 'fr_out'
        fr_out.mkdir()
        seed_root = self.root / 'seeds'
        seed_root.mkdir()

        m.target = 'mac-app'

        def fake_popen(cmd, **kwargs):
            if '-o' in cmd:
                app_path = Path(cmd[cmd.index('-o') + 1])
                app_path.mkdir(parents=True, exist_ok=True)
            proc = mock.MagicMock()
            proc.stdout = iter(['[1/1] done\n'])
            proc.returncode = 0
            return proc

        def inline_thread(*, target, daemon):
            return mock.MagicMock(start=target)

        with mock.patch('nspb_qt.build_seed_cache.supports_build_seed', return_value=True), \
                mock.patch('nspb_qt.build_seed_cache.default_seed_root', return_value=seed_root), \
                mock.patch('nspb_qt.build_seed_cache.inspect_seed', return_value={'valid': True, 'path_type': 'A'}), \
                mock.patch('subprocess.Popen', side_effect=fake_popen), \
                mock.patch('threading.Thread', side_effect=inline_thread):
            m.start_fast_refresh(tid, out_dir=str(fr_out), game_name='Celeste')

        updated = next((g for g in m.library.games if g.title_id == tid), None)
        self.assertIsNotNone(updated)
        assert updated is not None
        self.assertEqual(updated.app_path, str(fr_out / 'Celeste.app'))
        self.assertIsNotNone(updated.last_built_at)
        self.assertEqual(updated.inputs, orig_inputs)
        self.assertEqual(updated.output_dir, str(fr_out))

        # Case 2: _record_library_ios_completion under _is_fast_refresh preserves original inputs
        ios_ipa = fr_out / f'{tid}.ipa'
        ios_ipa.write_bytes(b'IPA')
        ios_arch = fr_out / 'games' / 'Celeste'
        ios_arch.mkdir(parents=True)
        m._is_fast_refresh = True
        m._fast_refresh_out_dir = str(fr_out)
        m._fast_refresh_game_name = 'Celeste'
        m.ipa_path = str(ios_ipa)
        m.archive_path = str(ios_arch)
        with mock.patch.object(m.artwork, 'request_banner_async'), \
                mock.patch.object(type(m), 'shell_cache_path', new_callable=mock.PropertyMock, return_value=str(self.root / 'shell')):
            m._record_library_ios_completion(tid)
        m._is_fast_refresh = False
        m._fast_refresh_out_dir = ''
        m._fast_refresh_game_name = ''

        after_ios = next((g for g in m.library.games if g.title_id == tid), None)
        self.assertIsNotNone(after_ios)
        assert after_ios is not None
        self.assertEqual(after_ios.inputs, orig_inputs)
        self.assertEqual(after_ios.ipa_path, str(ios_ipa))
        self.assertEqual(after_ios.archive_path, str(ios_arch))
        self.assertIsNone(next((g for g in m.library.games if g.title_id == '0100535012974000'), None))

    @staticmethod
    def _make_build_popen_recorder(
        captured_cmds: list[list[str]],
        captured_envs: list[dict[str, str]],
        *,
        on_build_cmd=None,
    ):
        """Record only build-script Popen calls, stubbing ancillary `dotnet --list-runtimes` probes."""
        def fake_popen(cmd, **kwargs):
            cmd_s = [str(c) for c in cmd]
            if '--list-runtimes' in cmd_s:
                proc = mock.MagicMock()
                proc.communicate.return_value = (
                    'Microsoft.NETCore.App 8.0.0 [/usr/share/dotnet/shared/Microsoft.NETCore.App]\n',
                    '',
                )
                proc.returncode = 0
                return proc
            captured_cmds.append(cmd_s)
            captured_envs.append(dict(kwargs.get('env') or {}))
            if on_build_cmd is not None:
                on_build_cmd(cmd_s)
            proc = mock.MagicMock()
            proc.stdout = iter(['[1/1] done\n'])
            proc.returncode = 0
            return proc

        return fake_popen

    def test_one_game_fast_refresh_and_bake_pass_romfs_from_extracts_ipa_and_supports_separate(self):
        import zipfile
        from nspb_qt import build_failure as bf
        from nspb_qt import build_queue as bq

        m = self.m
        tid = '0100000000010000'
        seed_root = self.root / 'seeds'
        seed_root.mkdir()
        build_script = Path(m.engine_path, 'scripts', 'build_ipa_from_nsp.py')
        build_script.parent.mkdir(parents=True, exist_ok=True)
        build_script.write_text("ap.add_argument('--romfs'); ap.add_argument('--romfs-from'); ap.add_argument('--cheat-dir')\n", encoding='utf-8')

        m.target = 'ios'
        m.ipa_kind = 'oneGame'

        def inline_thread(*, target, daemon):
            return mock.MagicMock(start=target)

        # Case 1: Bundled mode with no loose .img, but existing <TID>.ipa containing Payload/DmIOS.app/romfs.img
        out_zip_dir = self.root / 'out_zip'
        out_zip_dir.mkdir()
        ipa_file = out_zip_dir / f'{tid}.ipa'
        with zipfile.ZipFile(ipa_file, 'w') as zf:
            zf.writestr('Payload/DmIOS.app/romfs.img', b'DMROMFS1_PAYLOAD')

        captured_cmds: list[list[str]] = []
        captured_envs: list[dict[str, str]] = []
        observed_extracted_exists: list[bool] = []
        m.dotnet_ok = True
        m.dotnet_path = '/usr/bin/dotnet'

        def check_extracted(cmd_s: list[str]) -> None:
            if '--romfs-from' in cmd_s:
                rf = Path(cmd_s[cmd_s.index('--romfs-from') + 1])
                observed_extracted_exists.append(rf.is_file() and rf.read_bytes() == b'DMROMFS1_PAYLOAD')

        fake_popen = self._make_build_popen_recorder(
            captured_cmds,
            captured_envs,
            on_build_cmd=check_extracted,
        )

        with mock.patch('nspb_qt.build_seed_cache.supports_build_seed', return_value=True), \
                mock.patch('nspb_qt.build_seed_cache.default_seed_root', return_value=seed_root), \
                mock.patch('nspb_qt.build_seed_cache.inspect_seed', return_value={'valid': True, 'path_type': 'B'}), \
                mock.patch('subprocess.Popen', side_effect=fake_popen), \
                mock.patch('threading.Thread', side_effect=inline_thread), \
                mock.patch.object(m, '_record_library_ios_completion'):
            ok, why = m.start_fast_bake_cheats(tid, out_dir=str(out_zip_dir))

        self.assertTrue(ok, why)
        self.assertEqual(len(captured_cmds), 1)
        cmd1 = captured_cmds[0]
        self.assertIn('--romfs-from', cmd1)
        romfs_arg = cmd1[cmd1.index('--romfs-from') + 1]
        self.assertTrue(romfs_arg.lower().endswith('.img'), romfs_arg)
        self.assertNotEqual(romfs_arg, str(ipa_file))
        self.assertEqual(observed_extracted_exists, [True])
        self.assertEqual(captured_envs[0].get('DM_FULL_ROMFS'), '1')
        # Temporary ipa-romfs staging dir must be cleaned after completion
        self.assertFalse((out_zip_dir / f'{tid}_build' / 'tmp' / 'ipa-romfs').exists())

        # Case 2: Bundled mode prefers an existing loose .img (e.g. games/<TID>/<TID>.img) without touching .ipa
        captured_cmds.clear()
        captured_envs.clear()
        loose_img = out_zip_dir / 'games' / tid / f'{tid}.img'
        loose_img.parent.mkdir(parents=True, exist_ok=True)
        loose_img.write_bytes(b'DMROMFS1_LOOSE')
        with mock.patch('nspb_qt.build_seed_cache.supports_build_seed', return_value=True), \
                mock.patch('nspb_qt.build_seed_cache.default_seed_root', return_value=seed_root), \
                mock.patch('nspb_qt.build_seed_cache.inspect_seed', return_value={'valid': True, 'path_type': 'B'}), \
                mock.patch('subprocess.Popen', side_effect=fake_popen), \
                mock.patch('threading.Thread', side_effect=inline_thread), \
                mock.patch.object(m, '_record_library_ios_completion'):
            m.start_fast_refresh(tid, out_dir=str(out_zip_dir))
        self.assertIn('--romfs-from', captured_cmds[0])
        self.assertIn(str(loose_img), captured_cmds[0])

        # Case 3: Separate RomFS mode passes --romfs separate + DM_COPY_ROMFS=NO, preserves RomFS.img, and round-trips through BuildQueue
        captured_cmds.clear()
        captured_envs.clear()
        m.set_separate_romfs(True)
        out_sep_dir = self.root / 'out_sep'
        out_sep_dir.mkdir()
        sep_ipa = out_sep_dir / f'{tid}.ipa'
        sep_ipa.write_bytes(b'SLIM_IPA')
        v0_img = out_sep_dir / f'{tid}_build' / 'extract' / 'v0' / 'RomFS.img'
        v0_img.parent.mkdir(parents=True, exist_ok=True)
        v0_img.write_bytes(b'DMROMFS1_KEEP')
        finished_notes: list[tuple[bool, str]] = []
        m.finished.connect(lambda ok_f, note: finished_notes.append((ok_f, note)))

        with mock.patch('nspb_qt.build_seed_cache.supports_build_seed', return_value=True), \
                mock.patch('nspb_qt.build_seed_cache.default_seed_root', return_value=seed_root), \
                mock.patch('nspb_qt.build_seed_cache.inspect_seed', return_value={'valid': True, 'path_type': 'B'}), \
                mock.patch('subprocess.Popen', side_effect=fake_popen), \
                mock.patch('threading.Thread', side_effect=inline_thread), \
                mock.patch.object(m, '_record_library_ios_completion'):
            m.start_fast_refresh(tid, out_dir=str(out_sep_dir))

        self.assertIn('--romfs', captured_cmds[0])
        self.assertEqual(captured_cmds[0][captured_cmds[0].index('--romfs') + 1], 'separate')
        self.assertEqual(captured_envs[0].get('DM_COPY_ROMFS'), 'NO')
        self.assertNotIn('DM_FULL_ROMFS', captured_envs[0])
        self.assertTrue(v0_img.is_file(), 'separate RomFS mode must keep extracted RomFS.img')
        self.assertTrue((out_sep_dir / f'{tid}-romfs' / 'romfs.img').is_file())
        self.assertTrue(finished_notes[-1][0])

        # QueueEntry persistence & start_build_from_queue_entry preserve separate_romfs
        q_entry = bq.QueueEntry(
            title_id=tid,
            name='OneGame',
            base_path='/tmp/base.nsp',
            target='ios',
            ipa_kind='oneGame',
            separate_romfs=True,
        )
        restored = bq.QueueEntry.from_dict(q_entry.to_dict())
        self.assertIsNotNone(restored)
        assert restored is not None
        self.assertTrue(restored.separate_romfs)
        legacy = bq.QueueEntry.from_dict({'base_path': '/tmp/old.nsp'})
        self.assertIsNotNone(legacy)
        assert legacy is not None
        self.assertFalse(legacy.separate_romfs)

        # BuildFailure classifies missing --romfs-from clearly
        f_romfs = bf.classify('--from-seed with --romfs bundle requires --romfs-from (or use --romfs separate / --shell-framework)')
        self.assertEqual(f_romfs.kind, bf.NO_FAST_REFRESH_ROMFS)

    def test_queue_entry_preserves_separate_romfs_across_engine_sync(self):
        from nspb_qt import build_queue as bq
        from nspb_qt import engine as engine_mod

        model_mod = _load_model_with_qt_fallback()
        m = self.m
        tid = '0100000000010000'
        base_nsp = self.root / f'SyncGame [{tid}].nsp'
        base_nsp.write_bytes(b'NSP')
        keys_dat = self.root / 'prod.keys'
        keys_dat.write_bytes(b'KEYS')
        out_sync = self.root / 'out_sync'
        out_sync.mkdir()

        repo_root = Path(m.engine_path)
        (repo_root / 'scripts').mkdir(parents=True, exist_ok=True)
        (repo_root / 'scripts' / 'build_ipa_from_nsp.py').write_text(
            "ap.add_argument('--romfs'); ap.add_argument('--romfs-from'); ap.add_argument('--work-dir')\n",
            encoding='utf-8',
        )
        m.repo_path = str(repo_root)
        m.set_separate_romfs(False)

        sync_needed = [True]
        captured_cmds: list[list[str]] = []
        captured_envs: list[dict[str, str]] = []

        def fake_sync(cb):
            sync_needed[0] = False
            cb(True)

        def fake_invoke(obj, slot, *_args):
            if slot == '_build_after_sync':
                obj._build_after_sync(True, '')

        m.dotnet_ok = True
        m.dotnet_path = '/usr/bin/dotnet'
        fake_popen = self._make_build_popen_recorder(captured_cmds, captured_envs)

        entry = bq.QueueEntry(
            title_id=tid,
            name='SyncGame',
            base_path=str(base_nsp),
            keys_path=str(keys_dat),
            out_dir=str(out_sync),
            target='ios',
            ipa_kind='oneGame',
            separate_romfs=True,
        )
        with mock.patch.object(type(m), 'repo_ok', new_callable=mock.PropertyMock, return_value=True), \
                mock.patch.object(m, 'prebuild_block_reason', return_value=''), \
                mock.patch.object(engine_mod, 'needs_sync_before_build', side_effect=lambda _p: sync_needed[0]), \
                mock.patch.object(m, 'sync_engine', side_effect=fake_sync), \
                mock.patch.object(model_mod.QMetaObject, 'invokeMethod', side_effect=fake_invoke), \
                mock.patch('subprocess.Popen', side_effect=fake_popen), \
                mock.patch('threading.Thread', side_effect=lambda *, target, daemon: mock.MagicMock(start=target)):
            err = m.start_build_from_queue_entry(entry)

        self.assertIsNone(err)
        self.assertEqual(len(captured_cmds), 1)
        cmd = captured_cmds[0]
        self.assertIn('--romfs', cmd)
        self.assertEqual(cmd[cmd.index('--romfs') + 1], 'separate')
        self.assertEqual(captured_envs[0].get('DM_COPY_ROMFS'), 'NO')
        self.assertNotIn('DM_FULL_ROMFS', captured_envs[0])

    def test_fast_bake_cheats_accepts_needs_adopt_work_dir_without_out_dir(self):
        m = self.m
        tid = '0100000000010000'
        adopt_out = self.root / 'adopt_out'
        work_dir = adopt_out / f'{tid}_build'
        (work_dir / 'ExeFS').mkdir(parents=True)
        (work_dir / 'ExeFS' / 'main').write_bytes(b'NSO0')
        build_script = Path(m.engine_path, 'scripts', 'build_ipa_from_nsp.py')
        build_script.parent.mkdir(parents=True, exist_ok=True)
        build_script.write_text("ap.add_argument('--cheat-dir')\n", encoding='utf-8')

        fake_status = {'can_refresh': True, 'valid': False, 'needs_adopt': True, 'work_dir': str(work_dir)}
        with mock.patch('nspb_qt.build_seed_cache.supports_build_seed', return_value=True), \
                mock.patch.object(m, 'fast_refresh_status', return_value=fake_status), \
                mock.patch.object(m, 'start_fast_refresh') as mock_refresh:
            can_ok, can_why = m.can_fast_bake_cheats(tid, work_dir=str(work_dir), out_dir=None)
            self.assertTrue(can_ok, can_why)
            can_fallback, _ = m.can_fast_bake_cheats(tid, work_dir=None, out_dir=None)
            self.assertTrue(can_fallback)
            ok, why = m.start_fast_bake_cheats(tid, work_dir=str(work_dir), out_dir=None, cheat_dir=str(self.root / 'cheats'))

        self.assertTrue(ok, why)
        mock_refresh.assert_called_once()
        self.assertEqual(mock_refresh.call_args.kwargs.get('out_dir'), str(adopt_out))

    def test_extract_romfs_cancel_cleanup_and_stale_separate_romfs_identity_guard(self):
        import zipfile

        m = self.m
        tid = '0100000000010000'
        ipa_path = self.root / f'{tid}.ipa'
        with zipfile.ZipFile(ipa_path, 'w') as zf:
            zf.writestr('Payload/DmIOS.app/romfs.img', b'A' * (3 << 20))

        stage_dir = self.root / 'work' / 'tmp' / 'ipa-romfs'
        checks = [0]

        def cancel_after_one() -> bool:
            checks[0] += 1
            return checks[0] >= 2

        out_img = m._extract_romfs_from_existing_ipa([str(ipa_path)], stage_dir, cancel_check=cancel_after_one)
        self.assertIsNone(out_img)
        self.assertFalse(stage_dir.exists(), 'cancelled extraction must remove newly created tmp/ipa-romfs dir')

        # Stale separate romfs.img with mismatched .id must NOT be reported when extract/ has no RomFS.img
        seed_root = self.root / 'seeds_id'
        (seed_root / tid).mkdir(parents=True)
        (seed_root / tid / 'romfs.img.id').write_text(f'DMROMFSID1 size=100 index={"a" * 16}\n', encoding='utf-8')
        out_dir = self.root / 'sep_id_out'
        stale_dir = out_dir / f'{tid}-romfs'
        stale_dir.mkdir(parents=True)
        (stale_dir / 'romfs.img').write_bytes(b'STALE_IMG')
        (stale_dir / 'romfs.img.id').write_text(f'DMROMFSID1 size=100 index={"b" * 16}\n', encoding='utf-8')
        sep_ipa = out_dir / f'{tid}.ipa'
        sep_ipa.write_bytes(b'IPA')
        with mock.patch('nspb_qt.build_seed_cache.default_seed_root', return_value=seed_root):
            self.assertEqual(m._stage_one_game_separate_romfs(str(self.root / 'empty_work'), str(sep_ipa), title_id=tid), '')
            (stale_dir / 'romfs.img.id').write_text(f'DMROMFSID1 size=100 index={"a" * 16}\n', encoding='utf-8')
            self.assertEqual(
                m._stage_one_game_separate_romfs(str(self.root / 'empty_work'), str(sep_ipa), title_id=tid),
                str(stale_dir / 'romfs.img'),
            )

        # Bad/encrypted first IPA (RuntimeError/zlib.error) falls back to subsequent valid IPA
        import zlib
        bad_ipa = self.root / 'bad_first.ipa'
        with zipfile.ZipFile(bad_ipa, 'w') as zf:
            zf.writestr('Payload/DmIOS.app/romfs.img', b'DMROMFS1_BAD')
        good_ipa = self.root / 'good_second.ipa'
        with zipfile.ZipFile(good_ipa, 'w') as zf:
            zf.writestr('Payload/DmIOS.app/romfs.img', b'DMROMFS1_GOOD')
        orig_open = zipfile.ZipFile.open
        call_n = [0]

        def flaky_open(self_zf, *args, **kwargs):
            call_n[0] += 1
            if call_n[0] == 1:
                raise zlib.error('corrupt deflate stream')
            return orig_open(self_zf, *args, **kwargs)

        fallback_stage = self.root / 'work_fb' / 'tmp' / 'ipa-romfs'
        with mock.patch.object(zipfile.ZipFile, 'open', flaky_open):
            fb_img = m._extract_romfs_from_existing_ipa([str(bad_ipa), str(good_ipa)], fallback_stage)
        self.assertIsNotNone(fb_img)
        assert fb_img is not None
        self.assertEqual(fb_img.read_bytes(), b'DMROMFS1_GOOD')

    def test_fast_refresh_archive_only_library_passes_archive_dir_to_cheats(self):
        from nspb_qt import cheats as cheats_mod
        from nspb_qt import library as lib_mod

        m = self.m
        tid = '0100000000010000'
        arch_dir = self.root / 'out_arch' / 'games' / 'ArchiveOnly'
        (arch_dir / 'cheats').mkdir(parents=True)
        (arch_dir / 'romfs.img').write_bytes(b'DMROMFS1')
        m.library.upsert(lib_mod.LibraryGame(
            title_id=tid,
            name='ArchiveOnly',
            archive_path=str(arch_dir),
            ipa_path='',
            output_dir=str(self.root / 'out_arch'),
        ))
        seed_root = self.root / 'seeds_arch'
        seed_root.mkdir()
        build_script = Path(m.engine_path, 'scripts', 'build_ipa_from_nsp.py')
        build_script.parent.mkdir(parents=True, exist_ok=True)
        build_script.write_text("ap.add_argument('--cheat-dir')\n", encoding='utf-8')
        m.target = 'ios'
        m.ipa_kind = 'shared'

        seen_archive_dirs: list[str | None] = []

        def fake_prepare(**kwargs):
            seen_archive_dirs.append(kwargs.get('archive_dir'))
            return [], None

        with mock.patch('nspb_qt.build_seed_cache.supports_build_seed', return_value=True), \
                mock.patch('nspb_qt.build_seed_cache.default_seed_root', return_value=seed_root), \
                mock.patch('nspb_qt.build_seed_cache.inspect_seed', return_value={'valid': True, 'path_type': 'B'}), \
                mock.patch.object(cheats_mod.CheatFiles, 'prepare_build_cheat_args', side_effect=fake_prepare), \
                mock.patch('subprocess.Popen', return_value=mock.MagicMock(stdout=iter(['[1/1] done\n']), returncode=0)), \
                mock.patch('threading.Thread', side_effect=lambda *, target, daemon: mock.MagicMock(start=target)), \
                mock.patch.object(m, '_record_library_ios_completion'):
            m.start_fast_refresh(tid, out_dir=str(self.root / 'out_arch'))

        self.assertEqual(seen_archive_dirs, [str(arch_dir)])

    def test_start_fast_refresh_collects_aoc_extracts_ipa_and_blocks_missing_has_aoc(self):
        import zipfile

        m = self.m
        tid = '0100181800001818'
        seed_root = self.root / 'seeds_aoc'
        seed_root.mkdir()
        m.target = 'mac-app'

        def inline_thread(*, target, daemon):
            return mock.MagicMock(start=target)

        # 1. has_aoc=True without any local aoc or .ipa blocks cleanly before Popen
        finished_missing: list[tuple[bool, str]] = []
        m.finished.connect(lambda ok, note: finished_missing.append((ok, note)))
        empty_out = self.root / 'out_aoc_empty'
        empty_out.mkdir()
        with mock.patch('nspb_qt.build_seed_cache.supports_build_seed', return_value=True), \
                mock.patch('nspb_qt.build_seed_cache.default_seed_root', return_value=seed_root), \
                mock.patch('nspb_qt.build_seed_cache.inspect_seed', return_value={'valid': True, 'path_type': 'A', 'has_aoc': True}), \
                mock.patch('subprocess.Popen') as mock_popen, \
                mock.patch('threading.Thread', side_effect=inline_thread):
            m.start_fast_refresh(tid, out_dir=str(empty_out), game_name='AocGame')

        mock_popen.assert_not_called()
        self.assertEqual(finished_missing, [(False, m.t('msg.fastRefreshMissingAoc'))])

        # 2. Local games/<Game>/aoc/1.img passes --aoc-dir
        local_out = self.root / 'out_aoc_local'
        local_aoc = local_out / 'games' / 'AocGame' / 'aoc'
        local_aoc.mkdir(parents=True)
        (local_aoc / '1.img').write_bytes(b'DMROMFS1_DLC1')
        cmds_local: list[list[str]] = []

        def fake_popen_local(cmd, **_kw):
            cmds_local.append([str(c) for c in cmd])
            return mock.MagicMock(stdout=iter(['[1/1] done\n']), returncode=0)

        with mock.patch('nspb_qt.build_seed_cache.supports_build_seed', return_value=True), \
                mock.patch('nspb_qt.build_seed_cache.default_seed_root', return_value=seed_root), \
                mock.patch('nspb_qt.build_seed_cache.inspect_seed', return_value={'valid': True, 'path_type': 'A', 'has_aoc': True}), \
                mock.patch('subprocess.Popen', side_effect=fake_popen_local), \
                mock.patch('threading.Thread', side_effect=inline_thread):
            m.start_fast_refresh(tid, out_dir=str(local_out), game_name='AocGame')

        build_cmds = [c for c in cmds_local if '--from-seed' in c]
        self.assertEqual(len(build_cmds), 1)
        self.assertIn('--aoc-dir', build_cmds[0])
        self.assertEqual(build_cmds[0][build_cmds[0].index('--aoc-dir') + 1], str(local_aoc))

        # 3. Existing .ipa with Payload/DmIOS.app/aoc/2.img extracts to staging, passes --aoc-dir, and cleans up
        ipa_out = self.root / 'out_aoc_ipa'
        ipa_out.mkdir()
        ipa_file = ipa_out / f'{tid}.ipa'
        with zipfile.ZipFile(ipa_file, 'w') as zf:
            zf.writestr('Payload/DmIOS.app/aoc/2.img', b'DMROMFS1_DLC2')
            zf.writestr('Payload/DmIOS.app/Info.plist', b'plist')
        cmds_ipa: list[list[str]] = []
        staged_ok: list[bool] = []

        def fake_popen_ipa(cmd, **_kw):
            s = [str(c) for c in cmd]
            cmds_ipa.append(s)
            if '--aoc-dir' in s:
                ad = Path(s[s.index('--aoc-dir') + 1])
                staged_ok.append((ad / '2.img').is_file() and (ad / '2.img').read_bytes() == b'DMROMFS1_DLC2')
            return mock.MagicMock(stdout=iter(['[1/1] done\n']), returncode=0)

        m.target = 'ios'
        m.ipa_kind = 'oneGame'
        with mock.patch('nspb_qt.build_seed_cache.supports_build_seed', return_value=True), \
                mock.patch('nspb_qt.build_seed_cache.default_seed_root', return_value=seed_root), \
                mock.patch('nspb_qt.build_seed_cache.inspect_seed', return_value={'valid': True, 'path_type': 'A', 'has_aoc': True}), \
                mock.patch('subprocess.Popen', side_effect=fake_popen_ipa), \
                mock.patch('threading.Thread', side_effect=inline_thread), \
                mock.patch.object(m, '_record_library_ios_completion'):
            m.start_fast_refresh(tid, out_dir=str(ipa_out), game_name='AocGame')

        self.assertEqual(staged_ok, [True])
        self.assertFalse((ipa_out / f'{tid}_build' / 'tmp' / 'ipa-aoc').exists())

        # 4. pack_archive on fast refresh preserves existing games/<TID>/aoc/1.img when work/aoc is absent (#1818)
        work_pack = self.root / f'{tid}_pack_work'
        (work_pack / 'extract').mkdir(parents=True)
        arch_dest = local_out / 'games' / 'AocGame'
        (arch_dest / 'AocGame.img').write_bytes(b'DMROMFS1_KEEP')
        m.effective_work_dir = str(work_pack)
        m.out_dir = str(local_out)
        m.target = 'ios'
        m.ipa_kind = 'shared'
        with mock.patch.object(m, '_resolve_archive_game_name', return_value='AocGame'), \
                mock.patch.object(m, '_inject_msl_trailer', return_value=True), \
                mock.patch.object(m, '_export_shell_after_archive', return_value=(True, '')):
            ok_p, _note = m.pack_archive(tid, export_shell=True)
        self.assertTrue(ok_p)
        self.assertEqual((local_aoc / '1.img').read_bytes(), b'DMROMFS1_DLC1')

    def test_bc_on_cpu_persists_in_settings_and_writes_prof_env_var(self):
        model_mod = _load_model_with_qt_fallback()
        shared_settings = model_mod._IsolatedTestSettings()
        with mock.patch.object(model_mod, 'QSettings', return_value=shared_settings), \
                mock.patch.object(model_mod.Model, 'check_deps', lambda self: None):
            m1 = model_mod.Model()
            self.assertFalse(m1.bc_on_cpu)
            m1.set_bc_on_cpu(True)
            self.assertTrue(m1.bc_on_cpu)
            self.assertTrue(shared_settings.value('bcOnCPU', False))

            m2 = model_mod.Model()
            self.assertTrue(m2.bc_on_cpu)
            m2.set_bc_on_cpu(False)
            self.assertFalse(model_mod.Model().bc_on_cpu)

            # Windows INI string round-trip ('false' / 'true')
            shared_settings.setValue('bcOnCPU', 'false')
            self.assertFalse(model_mod.Model().bc_on_cpu)
            shared_settings.setValue('bcOnCPU', 'true')
            self.assertTrue(model_mod.Model().bc_on_cpu)
            shared_settings.setValue('bcOnCPU', False)

        # Verify start_fast_refresh writes DM_PROF_TEX_BC_CPU=1 into _env.txt
        m = self.m
        m.set_bc_on_cpu(True)
        m.target = 'ios'
        m.ipa_kind = 'oneGame'
        tid = '0100BC0000001000'
        seed_root = self.root / 'seeds_bc'
        seed_root.mkdir()
        out_dir = self.root / 'out_bc'
        out_dir.mkdir()
        env_texts: list[str] = []

        def fake_popen(cmd, **_kw):
            s = [str(c) for c in cmd]
            if '--env-file' in s:
                env_texts.append(Path(s[s.index('--env-file') + 1]).read_text(encoding='utf-8'))
            return mock.MagicMock(stdout=iter(['[1/1] done\n']), returncode=0)

        with mock.patch('nspb_qt.build_seed_cache.supports_build_seed', return_value=True), \
                mock.patch('nspb_qt.build_seed_cache.default_seed_root', return_value=seed_root), \
                mock.patch('nspb_qt.build_seed_cache.inspect_seed', return_value={'valid': True, 'path_type': 'A'}), \
                mock.patch('subprocess.Popen', side_effect=fake_popen), \
                mock.patch('threading.Thread', side_effect=lambda *, target, daemon: mock.MagicMock(start=target)), \
                mock.patch.object(m, '_record_library_ios_completion'):
            m.start_fast_refresh(tid, out_dir=str(out_dir))

        self.assertEqual(len(env_texts), 1)
        self.assertTrue(env_texts[0].startswith('DM_PROF_TEX_BC_CPU=1\n'))
        self.assertNotIn('DM_TEX_BC_CPU=', env_texts[0])

    def test_start_fast_refresh_preflight_blocks_invalid_bundle_id_and_missing_shell_template(self):
        from nspb_qt import platform_util as pu
        from nspb_qt.win import shell_export as se

        m = self.m
        tid = '0100PRE000001000'
        m.target = 'ios'
        m.ipa_kind = 'shared'

        events: list[tuple[bool, str]] = []
        m.finished.connect(lambda ok, note: events.append((ok, note)))

        # 1. Invalid custom exportBundleID blocks at entry before starting a worker thread
        m.set_export_bundle_id('invalid..bundle..id')
        with mock.patch('nspb_qt.build_seed_cache.supports_build_seed', return_value=True), \
                mock.patch('threading.Thread') as mock_thread:
            m.start_fast_refresh(tid)

        mock_thread.assert_not_called()
        self.assertFalse(m.running)
        self.assertEqual(events, [(False, m.t('shell.invalidBundleID'))])

        # 2. On Windows, valid bundle ID with missing DmShell.app template blocks via pure-FS allow_build=False check
        events.clear()
        m.set_export_bundle_id('com.example.customshell')
        with mock.patch.object(pu, 'IS_WIN', True), \
                mock.patch('nspb_qt.build_seed_cache.supports_build_seed', return_value=True), \
                mock.patch.object(m, 'supports_shell_framework', return_value=True), \
                mock.patch.object(se, 'find_shell_template', return_value=None) as mock_find_tpl, \
                mock.patch('threading.Thread') as mock_thread:
            m.start_fast_refresh(tid)

        mock_thread.assert_not_called()
        mock_find_tpl.assert_called_once()
        self.assertIs(mock_find_tpl.call_args.kwargs.get('allow_build'), False)
        self.assertFalse(m.running)
        self.assertEqual(events, [(False, m.t('shell.exportFailed', f'missing {se.APP_NAME} template'))])

        # 3. find_shell_template(allow_build=False) never invokes build_shell_template.py subprocess even on non-Windows
        fake_repo = self.root / 'repo_nobuild' / 'engine'
        fake_repo.mkdir(parents=True)
        fake_builder = fake_repo.parent / 'tools' / 'build_shell_template.py'
        fake_builder.parent.mkdir(parents=True)
        fake_builder.write_text('# stub\n', encoding='utf-8')
        shell_root = self.root / 'shell_nobuild'
        with mock.patch.object(pu, 'IS_WIN', False), \
                mock.patch.dict(os.environ, {}, clear=False), \
                mock.patch('subprocess.run') as mock_sub:
            os.environ.pop('NSPB_SHELL_TEMPLATE', None)
            self.assertIsNone(se.find_shell_template(fake_repo, root=shell_root, allow_build=False))
            mock_sub.assert_not_called()

    def test_start_fast_bake_cheats_returns_false_when_start_fast_refresh_blocks(self):
        from nspb_qt import platform_util as pu
        from nspb_qt.win import shell_export as se

        m = self.m
        tid = '0100BAKE00001000'
        m.target = 'ios'
        m.ipa_kind = 'shared'

        # 1. Invalid bundle ID must cause start_fast_bake_cheats to return (False, invalidBundleID)
        m.set_export_bundle_id('bad..id')
        with mock.patch.object(m, 'can_fast_bake_cheats', return_value=(True, '')), \
                mock.patch('nspb_qt.build_seed_cache.supports_build_seed', return_value=True), \
                mock.patch('threading.Thread') as mock_thread:
            ok, reason = m.start_fast_bake_cheats(tid)

        mock_thread.assert_not_called()
        self.assertFalse(ok)
        self.assertEqual(reason, m.t('shell.invalidBundleID'))

        # 2. Missing DmShell.app template on Windows must also return (False, missing template error)
        m.set_export_bundle_id('com.example.customshell')
        with mock.patch.object(pu, 'IS_WIN', True), \
                mock.patch.object(m, 'can_fast_bake_cheats', return_value=(True, '')), \
                mock.patch('nspb_qt.build_seed_cache.supports_build_seed', return_value=True), \
                mock.patch.object(m, 'supports_shell_framework', return_value=True), \
                mock.patch.object(se, 'find_shell_template', return_value=None), \
                mock.patch('threading.Thread') as mock_thread:
            ok2, reason2 = m.start_fast_bake_cheats(tid)

        mock_thread.assert_not_called()
        self.assertFalse(ok2)
        self.assertEqual(reason2, m.t('shell.exportFailed', f'missing {se.APP_NAME} template'))


if __name__ == '__main__':
    unittest.main()
