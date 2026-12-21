"""Tests for PR 4 game update catalog, RomFS identity, refresh queue, and Qt refresh dialogs.

CRITICAL: The core test class runs cleanly without PySide6 installed (verified via an explicit
no-PySide6 import guard test and zero skip markers on core logic).
"""
from __future__ import annotations

import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
QT = ROOT / 'frontend-qt'
if str(QT) not in sys.path:
    sys.path.insert(0, str(QT))

from nspb_qt import library as lib_mod  # noqa: E402
from nspb_qt import refresh_flow as rf  # noqa: E402


class RefreshFlowCoreTests(unittest.TestCase):
    def setUp(self) -> None:
        rf.clear_romfs_identity_cache()
        self._td = tempfile.TemporaryDirectory()
        self.tmp = Path(self._td.name)

    def tearDown(self) -> None:
        self._td.cleanup()

    def _engine_romfs_tool(self) -> Path:
        tool = ROOT / 'engine' / 'dm' / 'tools' / 'romfs_image.py'
        self.assertTrue(tool.is_file(), f'Expected synced engine tool at {tool}')
        return tool

    def _run_romfs_tool(self, args: list[str]) -> str:
        tool = self._engine_romfs_tool()
        proc = subprocess.run(
            [sys.executable, str(tool), *args],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(proc.returncode, 0, f'romfs_image.py failed: {proc.stdout}\n{proc.stderr}')
        return proc.stdout.strip()

    def _make_repo(self, chain: str = 'a5e7fb6e4fa4') -> Path:
        repo = self.tmp / f'repo-{chain}'
        hdr = repo / 'dm' / 'gfx' / 'nvn' / 'dmsh_chain.h'
        hdr.parent.mkdir(parents=True, exist_ok=True)
        hdr.write_text(f'#define DMSH_CHAIN "{chain}"\n', encoding='utf-8')
        script = repo / 'scripts' / 'build_ipa_from_nsp.py'
        script.parent.mkdir(parents=True, exist_ok=True)
        script.write_text('# --from-seed\n', encoding='utf-8')
        return repo

    def _pack_shader_lib(self, lib_dir: Path, game_id: str, inputs_digest: str) -> None:
        lib_dir.mkdir(parents=True, exist_ok=True)
        (lib_dir / '0000000000000001_b.metallib').write_bytes(b'metallib')
        (lib_dir / 'inputs.tsv').write_text(
            f'game\t{game_id}\ninputs\t{inputs_digest}\n',
            encoding='utf-8',
        )
        tools_dir = ROOT / 'engine' / 'dm' / 'tools'
        proc = subprocess.run(
            [
                sys.executable,
                '-c',
                'import sys; sys.path.insert(0, sys.argv[1]); import shader_lib; assert shader_lib.pack(sys.argv[2])',
                str(tools_dir),
                str(lib_dir),
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)

    def _create_seed(
        self,
        seed_root: Path,
        tid: str,
        *,
        chain: str = 'a5e7fb6e4fa4',
        romfs_identity: str = 'DMROMFSID1 size=64 index=1',
        gfx_api: str = 'nvn',
        profile_dir: Path | None = None,
        inputs_digest: str | None = None,
    ) -> Path:
        from nspb_qt import build_seed_cache

        sdir = seed_root / tid.upper()
        (sdir / 'ExeFS').mkdir(parents=True, exist_ok=True)
        (sdir / 'shader' / 'pkg').mkdir(parents=True, exist_ok=True)
        (sdir / 'shader' / 'tables').mkdir(parents=True, exist_ok=True)
        (sdir / 'shader' / 'ios').mkdir(parents=True, exist_ok=True)
        (sdir / 'ExeFS' / 'main').write_bytes(b'bin')
        if gfx_api == 'nvn':
            (sdir / 'shader' / 'pkg' / 'p0.bin').write_bytes(b'BTCDBTCD' + b'\x00' * 7 + b'\x01')
            (sdir / 'shader' / 'tables' / 'shader_map.tsv').write_text(
                'package\tindex\tstage\tkey\tsource\np0.bin\t0\tvs\t0000000000000001\tsrc\n',
                encoding='utf-8',
            )
            (sdir / 'shader' / 'tables' / 'shader_facts.tsv').write_text('0000000000000001\tvs\t0\n', encoding='utf-8')
            (sdir / 'shader' / 'tables' / 'shader_pairs.tsv').write_text('0000000000000001\t0000000000000001\n', encoding='utf-8')

        resolved_digest = inputs_digest
        if resolved_digest is None and profile_dir is not None:
            resolved_digest = build_seed_cache.compute_profile_inputs_digest(
                profile_dir, fallback_tables_dir=sdir / 'shader' / 'tables'
            )
        if not resolved_digest:
            resolved_digest = 'deadbeef0001'

        if gfx_api == 'nvn':
            head = f'# chain b-{chain} inputs {resolved_digest} fixture\n'
            (sdir / 'shader' / 'tables' / 'c1_full.tsv').write_text(head, encoding='utf-8')
            (sdir / 'shader' / 'tables' / 'cb_extent.tsv').write_text(head, encoding='utf-8')
            self._pack_shader_lib(sdir / 'shader' / 'ios' / f'b-{chain}', tid.lower(), resolved_digest)

        (sdir / 'seed.json').write_text(
            json.dumps(
                {
                    'schema': 1,
                    'title_id': tid.upper(),
                    'base_title_id': tid.upper(),
                    'app_name': 'Sample Game',
                    'gfx_api': gfx_api,
                    'chain': chain if gfx_api == 'nvn' else '',
                    'profile_id': tid.lower(),
                    'profile_kind': 'registered',
                    'romfs_identity': romfs_identity,
                }
            ),
            encoding='utf-8',
        )
        return sdir

    def test_import_succeeds_without_pyside6_installed(self) -> None:
        code = (
            'import sys\n'
            'for k in ("PySide6", "PySide6.QtCore", "PySide6.QtGui", "PySide6.QtWidgets"):\n'
            '    sys.modules[k] = None\n'
            f'sys.path.insert(0, {str(QT)!r})\n'
            'from nspb_qt import refresh_flow as mod\n'
            'assert mod.HAS_QT is False\n'
            'assert len(mod.GAME_UPDATED_VERSIONS) == 123\n'
        )
        proc = subprocess.run([sys.executable, '-c', code], capture_output=True, text=True, check=False)
        self.assertEqual(proc.returncode, 0, proc.stderr)

    def test_catalog_123_titles_match_swift_source_exactly(self) -> None:
        self.assertEqual(len(rf.GAME_UPDATED_VERSIONS), 123)
        counts: dict[str, int] = {}
        for ver in rf.GAME_UPDATED_VERSIONS.values():
            counts[ver] = counts.get(ver, 0) + 1
        self.assertEqual(counts, {'1.5.1': 35, '1.5.0': 66, '1.4.0': 16, '1.3.0': 6})
        self.assertEqual(rf.catalog_version_for('0400A3A01EE4C000'), '1.5.1')
        self.assertEqual(rf.catalog_version_for('0400486024DEC000'), '1.5.1')
        self.assertEqual(rf.catalog_version_for('0400C76024710000'), '1.5.1')
        self.assertEqual(rf.catalog_version_for('01001C8016B4E000'), '1.5.1')
        self.assertEqual(rf.catalog_version_for('010099801C4FA000'), '1.5.1')
        self.assertEqual(rf.catalog_version_for('0100152000022000'), '1.5.0')
        self.assertEqual(rf.catalog_version_for('01007A2027548000'), '1.5.0')
        self.assertEqual(rf.catalog_version_for('0100111100001111'), '1.2.0')
        self.assertEqual(rf.release_base_version('1.5.1-rc1'), '1.5.1')
        self.assertEqual(rf.release_base_version('1.5.0-local'), '1.5.0')

        swift_file = ROOT / 'frontend' / 'Sources' / 'NXCore' / 'GameUpdateCatalog.swift'
        swift_txt = swift_file.read_text(encoding='utf-8')
        swift_pairs = dict(re.findall(r'"([0-9A-Fa-f]{16})"\s*:\s*"(\d+\.\d+\.\d+)"', swift_txt))
        self.assertEqual(swift_pairs, rf.GAME_UPDATED_VERSIONS)

    def test_romfs_identity_matches_real_engine_tool_and_rejects_corruption(self) -> None:
        src = self.tmp / 'romfs-src'
        (src / 'sub').mkdir(parents=True, exist_ok=True)
        (src / 'hello.txt').write_text('switch-data\n', encoding='utf-8')
        (src / 'sub' / 'bin.dat').write_bytes(b'\x5A' * 99)

        img = self.tmp / 'game.img'
        self._run_romfs_tool([str(src), str(img)])
        base_id_line = self._run_romfs_tool(['--identity', str(img), '0100152000022000', '1.0', 'abc'])

        parsed = rf.parse_romfs_identity(base_id_line)
        self.assertIsNotNone(parsed)
        assert parsed is not None
        digest = rf.compute_romfs_identity(img)
        self.assertIsNotNone(digest)
        assert digest is not None
        self.assertEqual((digest.size, digest.index), (parsed.size, parsed.index))
        self.assertTrue(rf.matches_romfs_identity(img, base_id_line))

        msl_dir = self.tmp / 'msl'
        msl_dir.mkdir(parents=True, exist_ok=True)
        (msl_dir / 'shader.metallib').write_bytes(b'msl-payload')
        self._run_romfs_tool(['--append-msl', '--gfx-api', 'nvn', '--chain', 'b-a5e7fb6e4fa4', str(img), str(msl_dir)])
        self.assertTrue(rf.matches_romfs_identity(img, base_id_line))

        raw = bytearray(img.read_bytes())
        raw[-1] = 0xFF
        img.write_bytes(raw)
        self.assertIsNone(rf.compute_romfs_identity(img))
        self.assertFalse(rf.matches_romfs_identity(img, base_id_line))

        self.assertIsNone(rf.parse_romfs_identity('DMROMFSID1 title=x size= index=1'))

        overflow = self.tmp / 'overflow.img'
        overflow.write_bytes(b'DMROMFS1' + struct.pack('<QQQ', 0xFFFFFFFFFFFFFFFF, 16, 1))
        self.assertIsNone(rf.compute_romfs_identity(overflow))

        sym = self.tmp / 'sym.img'
        sym.symlink_to(overflow)
        self.assertIsNone(rf.compute_romfs_identity(sym))

    def test_scan_drive_completes_depth1_without_depth0_early_exit(self) -> None:
        src_match = self.tmp / 'src-match'
        src_other = self.tmp / 'src-other'
        src_match.mkdir()
        src_other.mkdir()
        (src_match / 'a.bin').write_bytes(b'match')
        (src_other / 'b.bin').write_bytes(b'other-longer')

        drive = self.tmp / 'usb'
        sub = drive / 'Game (0100152000022000)'
        sub.mkdir(parents=True)
        wrong_d0 = drive / 'wrong.img'
        right_d1 = sub / 'Game.img'
        self._run_romfs_tool([str(src_other), str(wrong_d0)])
        self._run_romfs_tool([str(src_match), str(right_d1)])
        exp_line = self._run_romfs_tool(['--identity', str(right_d1), '0100152000022000'])

        matched = rf.scan_drive_for_matching_img(
            drive,
            '0100152000022000',
            expected_identity=exp_line,
        )
        self.assertEqual(matched, str(right_d1))

        right_d0 = drive / '0100152000022000.img'
        shutil.copy2(right_d1, right_d0)
        os.utime(right_d0, (1_700_000_000, 1_700_000_000))
        os.utime(right_d1, (1_800_000_000, 1_800_000_000))
        matched_d0 = rf.scan_drive_for_matching_img(
            drive,
            '0100152000022000',
            expected_identity=exp_line,
        )
        self.assertEqual(matched_d0, str(right_d0))

    def test_assess_path_b_requires_local_img_for_fast_ios(self) -> None:
        tid = '0100152000022000'
        repo = self._make_repo('newchain0001')
        seeds = self.tmp / 'seeds'
        out_dir = self.tmp / 'out'
        out_dir.mkdir(parents=True, exist_ok=True)
        self._create_seed(seeds, tid, chain='oldchain0001')

        a_no_img = rf.assess_game_refresh(
            title_id=tid,
            is_marked_older=True,
            has_mac_build=False,
            mac_app_path='',
            has_ios_build=True,
            has_readable_source_inputs=False,
            out_dir=str(out_dir),
            game_name='Mario Kart',
            app_version='1.5.0',
            git_specific_changed=True,
            seed_root=seeds,
            engine_path=str(repo),
        )
        self.assertFalse(a_no_img.can_fast_ios)
        self.assertTrue(a_no_img.needs_img_guide_ios)
        self.assertEqual(a_no_img.hero_state, 'specific_full')

        img_file = out_dir / 'games' / 'Mario Kart' / 'Mario Kart.img'
        img_file.parent.mkdir(parents=True, exist_ok=True)
        img_file.write_bytes(b'\x00' * 64 + b'DMMSLTR1')
        a_with_img = rf.assess_game_refresh(
            title_id=tid,
            is_marked_older=True,
            has_mac_build=False,
            mac_app_path='',
            has_ios_build=True,
            has_readable_source_inputs=False,
            out_dir=str(out_dir),
            game_name='Mario Kart',
            app_version='1.5.0',
            git_specific_changed=None,
            seed_root=seeds,
            engine_path=str(repo),
        )
        self.assertTrue(a_with_img.can_fast_ios)
        self.assertFalse(a_with_img.needs_img_guide_ios)
        self.assertEqual(a_with_img.hero_state, 'specific_fast')

    def test_refresh_queue_dual_target_dedup_fast_first_and_single_shell_export(self) -> None:
        class _Sig:
            def __init__(self) -> None:
                self.fns: list = []

            def connect(self, fn) -> None:
                self.fns.append(fn)

            def disconnect(self, fn) -> None:
                if fn in self.fns:
                    self.fns.remove(fn)

            def emit(self, ok: bool, note: str) -> None:
                for fn in list(self.fns):
                    fn(ok, note)

        class _FakeModel:
            def __init__(self, games: list[lib_mod.LibraryGame]) -> None:
                self.running = False
                self.ipa_kind = 'shared'
                self.target = 'mac-app'
                self.base_path = ''
                self.update_path = ''
                self.dlc_paths: list[str] = []
                self.keys_path = ''
                self.out_dir = ''
                self.finished = _Sig()
                self._defer_shell_export = False
                self._queued_external_img_path = ''
                self.started: list[tuple] = []
                self.library = mock.Mock(games=games)

            def t(self, key: str, *_a) -> str:
                return key

            def log(self, _txt: str) -> None:
                pass

            def load_game_from_library(self, _g) -> None:
                pass

            def leave_game_folder(self) -> None:
                pass

            def start_fast_refresh(self, tid: str, **kw) -> None:
                self.started.append(('fast', tid, kw.get('target'), kw.get('export_shell_at_end')))
                self.running = False
                self.finished.emit(True, 'ok')

            def start_build(self, *, title_id: str | None = None) -> None:
                self.started.append(('full', title_id or '', self.target, not self._defer_shell_export))
                self.running = False
                self.finished.emit(True, 'ok')

        tid_a = '0100152000022000'
        tid_b = '010012101468C000'
        fm = _FakeModel([lib_mod.LibraryGame(title_id=tid_a, name='A'), lib_mod.LibraryGame(title_id=tid_b, name='B')])
        qm = rf.RefreshQueueManager(fm)

        added = qm.enqueue_many([
            rf.RefreshQueueItem(title_id=tid_b, target='ios', fast_refresh=False),
            rf.RefreshQueueItem(title_id=tid_a, target='mac-app', fast_refresh=True),
            rf.RefreshQueueItem(title_id=tid_a, target='ios', fast_refresh=True),
            rf.RefreshQueueItem(title_id=tid_a, target='mac-app', fast_refresh=False),
        ])
        self.assertEqual(added, 3)
        self.assertEqual([(it.title_id, it.target, it.fast_refresh) for it in qm.items], [
            (tid_a, 'mac-app', True),
            (tid_a, 'ios', True),
            (tid_b, 'ios', False),
        ])

        qm.start_if_idle()
        self.assertEqual(fm.started, [
            ('fast', tid_a, 'mac-app', False),
            ('fast', tid_a, 'ios', False),
            ('full', '', 'ios', True),
        ])

    def test_refresh_queue_full_rebuild_does_not_deadlock_on_empty_selectable_titles_and_recovers_from_silent_noop(self) -> None:
        class _Sig:
            def __init__(self) -> None:
                self._cbs: list = []

            def connect(self, fn) -> None:
                self._cbs.append(fn)

            def emit(self, *args) -> None:
                for fn in list(self._cbs):
                    fn(*args)

        class _StrictModel:
            """Mirrors Model.start_build's selectable_titles gate and silent-return behavior."""
            def __init__(self, games: list[lib_mod.LibraryGame]) -> None:
                self.running = False
                self.engine_syncing = False
                self.ipa_kind = 'shared'
                self.target = 'ios'
                self.base_path = ''
                self.update_path = ''
                self.dlc_paths: list[str] = []
                self.keys_path = ''
                self.out_dir = ''
                self.finished = _Sig()
                self._defer_shell_export = False
                self._queued_external_img_path = ''
                self.selectable_titles: tuple[str, ...] = ()
                self.started: list[tuple[str, str]] = []
                self.library = mock.Mock(games=games)

            def t(self, key: str, *_a) -> str:
                return key

            def log(self, _txt: str) -> None:
                pass

            def load_game_from_library(self, g: lib_mod.LibraryGame) -> None:
                self.base_path = (g.inputs.get('base') or [''])[0]

            def leave_game_folder(self) -> None:
                pass

            def start_fast_refresh(self, tid: str, **_kw) -> None:
                self.started.append(('fast', tid))
                self.running = False
                self.finished.emit(True, 'ok')

            def start_build(self, *, title_id: str | None = None) -> None:
                # Exact gate from Model.start_build (model.py:4239): passing title_id when selectable_titles is empty silently returns.
                if self.running or (title_id is not None and title_id not in self.selectable_titles):
                    return
                if not self.base_path:
                    # Exact gate from Model.start_build (model.py:4268): missing base_path returns silently without emitting finished.
                    return
                self.started.append(('full', self.base_path))
                self.running = False
                self.finished.emit(True, 'ok')

        tid_missing = '0100111100001000'
        tid_valid = '0100222200002000'
        fm = _StrictModel([
            lib_mod.LibraryGame(title_id=tid_missing, name='MissingBase', inputs={}),
            lib_mod.LibraryGame(title_id=tid_valid, name='ValidFull', inputs={'base': ['/games/valid.nsp']}),
        ])
        qm = rf.RefreshQueueManager(fm)
        qm.enqueue_many([
            rf.RefreshQueueItem(title_id=tid_missing, target='ios', fast_refresh=False),
            rf.RefreshQueueItem(title_id=tid_valid, target='ios', fast_refresh=False),
        ])

        qm.start_if_idle()
        # First item returned silently without running/emitting; queue must clear _active_item and advance to second item.
        self.assertEqual(fm.started, [('full', '/games/valid.nsp')])
        self.assertIsNone(qm.active_item)
        self.assertEqual(len(qm.items), 0)
        self.assertFalse(fm._defer_shell_export)
        self.assertEqual(fm._queued_external_img_path, '')

    def test_pull_img_from_ios_device_strict_subdir_dir_copy_and_cleanup(self) -> None:
        src = self.tmp / 'pull-src'
        src.mkdir()
        (src / 'a.txt').write_text('abc', encoding='utf-8')
        master = self.tmp / 'master.img'
        self._run_romfs_tool([str(src), str(master)])
        exp_line = self._run_romfs_tool(['--identity', str(master), '0100152000022000'])

        dest_dir = self.tmp / 'out' / 'games' / 'Mario Kart'
        fake_xcrun = self.tmp / 'xcrun'
        fake_xcrun.write_text('#!/bin/sh\n', encoding='utf-8')

        class _Proc:
            def __init__(self, args: list[str], mode: str) -> None:
                self.args = args
                self.mode = mode
                self.returncode = 0

            def __enter__(self) -> '_Proc':
                return self

            def __exit__(self, *_a) -> bool:
                return False

            def communicate(self, *_a, **_kw):
                if 'info' in self.args and 'files' in self.args:
                    sub_idx = self.args.index('--subdirectory')
                    subdir = self.args[sub_idx + 1]
                    assert subdir == 'Documents/games/0100152000022000', subdir
                    json_out = self.args[self.args.index('--json-output') + 1]
                    Path(json_out).write_text(
                        json.dumps({
                            'result': {
                                'files': [
                                    {'name': '../escape.img', 'metadata': {'size': 10}},
                                    {'name': 'romfs.img', 'metadata': {'size': 100}},
                                ]
                            }
                        }),
                        encoding='utf-8',
                    )
                elif 'copy' in self.args and 'from' in self.args:
                    dst = Path(self.args[self.args.index('--destination') + 1])
                    if self.mode == 'dir':
                        dst.mkdir(parents=True, exist_ok=True)
                        shutil.copy2(master, dst / 'romfs.img')
                    else:
                        dst.write_bytes(b'corrupt')
                return ('', '')

            def poll(self):
                return self.returncode

        with mock.patch.object(rf.sys, 'platform', 'darwin'), \
             mock.patch('nspb_qt.refresh_flow.subprocess.Popen', side_effect=lambda a, **_kw: _Proc(a, 'dir')):
            ok, out_path = rf.pull_img_from_ios_device(
                device_id='UDID-1',
                bundle_id='org.nxnative.shell',
                title_id='0100152000022000',
                dest_dir=dest_dir,
                dest_filename='Mario Kart.img',
                expected_identity=exp_line,
                xcrun_path=str(fake_xcrun),
            )
        self.assertTrue(ok, out_path)
        self.assertTrue(Path(out_path).is_file())
        self.assertTrue(Path(f'{out_path}.id').is_file())

        dest_bad = self.tmp / 'out_bad' / 'games' / 'Mario Kart'
        with mock.patch.object(rf.sys, 'platform', 'darwin'), \
             mock.patch('nspb_qt.refresh_flow.subprocess.Popen', side_effect=lambda a, **_kw: _Proc(a, 'bad')):
            ok_bad, _msg = rf.pull_img_from_ios_device(
                device_id='UDID-1',
                bundle_id='org.nxnative.shell',
                title_id='0100152000022000',
                dest_dir=dest_bad,
                dest_filename='Mario Kart.img',
                expected_identity=exp_line,
                xcrun_path=str(fake_xcrun),
            )
        self.assertFalse(ok_bad)
        self.assertFalse(any('.pull.tmp' in p.name for p in dest_bad.iterdir()))

    def test_assess_post_9b1d34a8_no_static_shader_map_and_split_pkg_validation(self) -> None:
        from nspb_qt import build_seed_cache

        tid = '0100E65002BB8000'
        chain = '108c5f92c3c4'
        repo = self._make_repo(chain)
        prof_dst = repo / 'dm' / 'games' / tid.upper()
        prof_src = next(
            (p for p in (ROOT / 'engine' / 'dm' / 'games' / tid.upper(), ROOT / 'engine' / 'dm' / 'games' / tid.lower()) if p.is_dir()),
            None,
        )
        if prof_src is not None:
            shutil.copytree(prof_src, prof_dst)
            (prof_dst / 'shader_map.tsv').unlink(missing_ok=True)
        else:
            prof_dst.mkdir(parents=True, exist_ok=True)
            (prof_dst / 'game.tsv').write_text('name\tTestGame\ngfx\tnvn\n', encoding='utf-8')
        (prof_dst / 'geo_mesh.tsv').write_text('0000000000000001\t0000000000000002\n', encoding='utf-8')

        seeds = self.tmp / 'seeds-9b1d34a8'
        out_dir = self.tmp / 'out-9b1d34a8'
        out_dir.mkdir(parents=True, exist_ok=True)
        sdir = self._create_seed(seeds, tid, chain=chain, profile_dir=prof_dst)

        # Verify inputs digest matches real dmsh_chain.py --inputs on merged directory when engine/ is present
        dmsh_tool = ROOT / 'engine' / 'dm' / 'gfx' / 'tools' / 'dmsh_chain.py'
        if dmsh_tool.is_file():
            merged_prof = self.tmp / 'merged-prof' / tid.upper()
            shutil.copytree(prof_dst, merged_prof)
            for tname in ('shader_map.tsv', 'shader_facts.tsv', 'shader_pairs.tsv'):
                shutil.copy2(sdir / 'shader' / 'tables' / tname, merged_prof / tname)
            py_res = subprocess.run(
                [sys.executable, str(dmsh_tool), '--inputs'],
                env=dict(os.environ, DM_GAME=str(merged_prof)),
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(py_res.returncode, 0, py_res.stderr)
            swift_style_digest = build_seed_cache.compute_profile_inputs_digest(
                prof_dst, fallback_tables_dir=sdir / 'shader' / 'tables'
            )
            self.assertEqual(swift_style_digest, py_res.stdout.strip())

        assess_ok = rf.assess_game_refresh(
            title_id=tid,
            is_marked_older=True,
            has_mac_build=False,
            has_ios_build=True,
            has_readable_source_inputs=False,
            out_dir=str(out_dir),
            game_name='Stardew Valley',
            app_version='1.5.1',
            seed_root=seeds,
            engine_path=str(repo),
        )
        self.assertTrue(assess_ok.can_fast_ios)
        self.assertFalse(assess_ok.needs_img_guide_ios)
        self.assertFalse(assess_ok.needs_shader_rebuild_ios)

        # Stale shader_map (pkg carries extra key not listed in shader_map.tsv) blocks fast reuse and guides recovery
        (sdir / 'shader' / 'pkg' / 'p0.bin').write_bytes(
            b'BTCDBTCD' + b'\x00' * 7 + b'\x01' + b'BTCDBTCD' + b'\x00' * 7 + b'\x02'
        )
        assess_stale = rf.assess_game_refresh(
            title_id=tid,
            is_marked_older=True,
            has_mac_build=False,
            has_ios_build=True,
            has_readable_source_inputs=False,
            out_dir=str(out_dir),
            game_name='Stardew Valley',
            app_version='1.5.1',
            seed_root=seeds,
            engine_path=str(repo),
        )
        self.assertFalse(assess_stale.can_fast_ios)
        self.assertTrue(assess_stale.needs_img_guide_ios)
        self.assertTrue(assess_stale.needs_shader_rebuild_ios)

        # Non-NVN (vk) without vk_shaders.metallib cannot skip shader build
        vk_tid = '0100535012974000'
        vk_seed = self._create_seed(seeds, vk_tid, chain='', gfx_api='vulkan')
        assess_vk = rf.assess_game_refresh(
            title_id=vk_tid,
            is_marked_older=True,
            has_mac_build=False,
            has_ios_build=True,
            has_readable_source_inputs=False,
            out_dir=str(out_dir),
            game_name='VKGame',
            app_version='1.5.1',
            seed_root=seeds,
            engine_path=str(repo),
        )
        self.assertFalse(assess_vk.can_fast_ios)
        self.assertTrue(assess_vk.needs_img_guide_ios)
        self.assertTrue(assess_vk.needs_shader_rebuild_ios)

        vk_lib = vk_seed / 'shader' / 'ios' / 'vk' / 'vk_shaders.metallib'
        vk_lib.parent.mkdir(parents=True, exist_ok=True)
        vk_lib.write_bytes(b'VKMETAL')
        assess_vk_ok = rf.assess_game_refresh(
            title_id=vk_tid,
            is_marked_older=True,
            has_mac_build=False,
            has_ios_build=True,
            has_readable_source_inputs=False,
            out_dir=str(out_dir),
            game_name='VKGame',
            app_version='1.5.1',
            seed_root=seeds,
            engine_path=str(repo),
        )
        self.assertTrue(assess_vk_ok.can_fast_ios)
        self.assertFalse(assess_vk_ok.needs_img_guide_ios)
        self.assertFalse(assess_vk_ok.needs_shader_rebuild_ios)


class DetectBuiltGameOlderTests(unittest.TestCase):
    def setUp(self) -> None:
        self._td = tempfile.TemporaryDirectory()
        self.tmp = Path(self._td.name)

    def tearDown(self) -> None:
        self._td.cleanup()

    def _make_engine(self, chain: str = 'a5e7fb6e4fa4') -> Path:
        repo = self.tmp / f'engine-{chain}'
        hdr = repo / 'dm' / 'gfx' / 'nvn' / 'dmsh_chain.h'
        hdr.parent.mkdir(parents=True, exist_ok=True)
        hdr.write_text(f'#define DMSH_CHAIN "{chain}"\n', encoding='utf-8')
        return repo

    def test_built_chain_tag_strips_b_prefix_case_insensitive(self) -> None:
        repo = self._make_engine('a5e7fb6e4fa4')
        ipa = self.tmp / 'game.ipa'
        ipa.write_bytes(b'ipa')

        g_match = lib_mod.LibraryGame(
            title_id='0100152000022000',
            name='Mario Kart',
            ipa_path=str(ipa),
            built_chain_tag='b-a5e7fb6e4fa4',
        )
        self.assertEqual(rf.detect_built_game_older(g_match, str(repo)), (False, ''))

        g_upper = lib_mod.LibraryGame(
            title_id='0100152000022000',
            name='Mario Kart',
            ipa_path=str(ipa),
            built_chain_tag='B-A5E7FB6E4FA4',
        )
        self.assertEqual(rf.detect_built_game_older(g_upper, str(repo)), (False, ''))

        g_older = lib_mod.LibraryGame(
            title_id='0100152000022000',
            name='Mario Kart',
            ipa_path=str(ipa),
            built_chain_tag='b-deadbeef1234',
        )
        self.assertEqual(rf.detect_built_game_older(g_older, str(repo)), (True, ''))

    def test_ios_framework_skips_vulkan_and_gl_gfx_api(self) -> None:
        repo = self._make_engine('a5e7fb6e4fa4')
        tid = '0100152000022000'
        ipa = self.tmp / 'game.ipa'
        ipa.write_bytes(b'ipa')

        for idx, (api, chain, expected_older) in enumerate([
            ('vulkan', 'oldchain0001', False),
            ('GL', 'oldchain0001', False),
            ('nvn', 'b-oldchain0001', True),
            ('nvn', 'b-a5e7fb6e4fa4', False),
        ]):
            shell_cache = self.tmp / f'shell-{idx}'
            mp = shell_cache / 'frameworks' / f'DmGame{tid}.framework' / 'game.manifest.json'
            mp.parent.mkdir(parents=True, exist_ok=True)
            mp.write_text(json.dumps({'gfx_api': api, 'chain': chain}), encoding='utf-8')
            game = lib_mod.LibraryGame(title_id=tid, name='Game', ipa_path=str(ipa))
            is_older, _ = rf.detect_built_game_older(game, str(repo), str(shell_cache))
            self.assertEqual(is_older, expected_older, f'api={api}, chain={chain}')

    def test_standalone_ios_app_plist_dmchain_and_shell_exclusion_and_corrupt_safe(self) -> None:
        repo = self._make_engine('a5e7fb6e4fa4')
        tid = '0100152000022000'

        app_match = self.tmp / 'match' / 'DmIOS.app'
        app_match.mkdir(parents=True, exist_ok=True)
        with open(app_match / 'Info.plist', 'wb') as f:
            plistlib.dump({'DMChain': 'b-a5e7fb6e4fa4'}, f)
        g_match = lib_mod.LibraryGame(title_id=tid, name='Game', ios_app_path=str(app_match))
        self.assertEqual(rf.detect_built_game_older(g_match, str(repo)), (False, ''))

        app_older = self.tmp / 'older' / 'DmIOS.app'
        app_older.mkdir(parents=True, exist_ok=True)
        with open(app_older / 'Info.plist', 'wb') as f:
            plistlib.dump({'DMChain': 'B-OLDCHAIN0001'}, f)
        g_older = lib_mod.LibraryGame(title_id=tid, name='Game', ios_app_path=str(app_older))
        self.assertEqual(rf.detect_built_game_older(g_older, str(repo)), (True, ''))

        shell_app = self.tmp / 'shell' / 'DmShell.app'
        shell_app.mkdir(parents=True, exist_ok=True)
        with open(shell_app / 'Info.plist', 'wb') as f:
            plistlib.dump({'DMChain': 'b-oldchain0001'}, f)
        g_shell = lib_mod.LibraryGame(title_id=tid, name='Game', ios_app_path=str(shell_app))
        self.assertEqual(rf.detect_built_game_older(g_shell, str(repo)), (False, ''))

        app_bad = self.tmp / 'bad' / 'DmIOS.app'
        app_bad.mkdir(parents=True, exist_ok=True)
        (app_bad / 'Info.plist').write_bytes(b'not-a-valid-plist')
        g_bad = lib_mod.LibraryGame(title_id=tid, name='Game', ios_app_path=str(app_bad))
        self.assertEqual(rf.detect_built_game_older(g_bad, str(repo)), (False, ''))

    def test_localize_pull_error_translates_all_device_failure_reasons(self) -> None:
        from nspb_qt.i18n import Lang
        from nspb_qt.l10n import TABLE

        def make_t(code: str):
            lang = Lang(code)
            def _t(key: str, *args) -> str:
                row = TABLE.get(key)
                txt = row.get(lang.code, row.get('en', key)) if row else key
                for arg in args:
                    txt = txt.replace('%@', str(arg), 1)
                return txt
            return _t

        raw_reasons = [
            'devicectl unavailable',
            'no device',
            'no .img found on device',
            'Command timed out after 120s',
            'invalid DMROMFS1 file',
            'devicectl copy failed',
        ]
        for code in ('en', 'zh', 'de'):
            t_fn = make_t(code)
            for reason in raw_reasons:
                localized = rf.localize_pull_error(reason, t_fn)
                self.assertTrue(localized, f'{code}: {reason}')
                self.assertNotIn(';', localized)
                self.assertNotIn('；', localized)
                if code == 'zh' and reason == 'no device':
                    self.assertNotIn('no device', localized)

    def test_clean_shell_game_name_and_shell_library_add_strip_package_tags(self) -> None:
        from nspb_qt.win import shell_export as se

        self.assertEqual(
            se.clean_shell_game_name('Super Mario Wonder [010015100B514000][v0].nsp'),
            'Super Mario Wonder',
        )
        self.assertEqual(
            se.clean_shell_game_name('Zelda [01007EF00011E000] (v65536).xci'),
            'Zelda',
        )

        fw_plain = self.tmp / 'DmGame010015100B514000.framework'
        fw_plain.mkdir(parents=True, exist_ok=True)
        lib = se.ShellLibrary()
        lib.add(se.ShellGame(
            title_id='010015100B514000',
            name='Super Mario Wonder [010015100B514000][v0].nsp',
            framework=str(fw_plain),
        ))
        self.assertEqual(lib.games[0].name, 'Super Mario Wonder')

        fw_manifest = self.tmp / 'DmGame01007EF00011E000.framework'
        fw_manifest.mkdir(parents=True, exist_ok=True)
        (fw_manifest / 'game.manifest.json').write_text(
            json.dumps({'name': 'The Legend of Zelda: Breath of the Wild'}),
            encoding='utf-8',
        )
        lib.add(se.ShellGame(
            title_id='01007EF00011E000',
            name='01007EF00011E000 [01007EF00011E000][v0].nsp',
            framework=str(fw_manifest),
        ))
        by_tid = {g.title_id: g.name for g in lib.games}
        self.assertEqual(by_tid['01007EF00011E000'], 'The Legend of Zelda: Breath of the Wild')

    def test_pr3_fixes_run_with_pyside6_masked_on_all_meta_path_finders(self) -> None:
        guard_script = self.tmp / 'verify_no_pyside6.py'
        guard_script.write_text(
            f"""import importlib.util
import sys

class _BlockingFinderWrapper:
    def __init__(self, inner):
        self._inner = inner

    def find_spec(self, fullname, path=None, target=None):
        if fullname == 'PySide6' or fullname.startswith('PySide6.'):
            return None
        fn = getattr(self._inner, 'find_spec', None)
        return fn(fullname, path, target) if fn is not None else None

for k in list(sys.modules):
    if k == 'PySide6' or k.startswith('PySide6.'):
        del sys.modules[k]
sys.meta_path[:] = [_BlockingFinderWrapper(f) for f in sys.meta_path]
assert importlib.util.find_spec('PySide6') is None

sys.path.insert(0, {str(QT)!r})
from nspb_qt import build_seed_cache as bsc
from nspb_qt import post_build_cleanup as pbc
from nspb_qt import refresh_flow as rf
from nspb_qt import s2arm_builder as sb
from nspb_qt.win import shell_export as se

assert rf.HAS_QT is False
assert sb.sdk_satisfies('10.0.402', '10.0.403', 'latestFeature') is False
assert sb.sdk_satisfies('10.0.403', '10.0.403', 'latestFeature') is True
assert se.clean_shell_game_name('Kirby [01004D300C5AE000][v0].nsp') == 'Kirby'
assert rf.localize_pull_error('Device transfer timed out.', lambda k, *a: f'LOC:{{k}}') == 'LOC:imgGuide.pullErrTimedOut'
assert bsc.is_empty_table_placeholder('/tmp/nonexistent') is False
assert pbc.place_aoc('/tmp/nonexistent_aoc_src', '/tmp/nonexistent_aoc_dst') == 0
""",
            encoding='utf-8',
        )
        proc = subprocess.run([sys.executable, str(guard_script)], capture_output=True, text=True, check=False)
        self.assertEqual(proc.returncode, 0, f'{proc.stdout}\n{proc.stderr}')


if rf.HAS_QT:
    from PySide6.QtWidgets import QApplication, QDialog, QFileDialog
    from nspb_qt.model import Model
    from nspb_qt.widgets import HeroBannerWidget

    class RefreshQtDialogsTests(unittest.TestCase):
        @classmethod
        def setUpClass(cls) -> None:
            cls._app = QApplication.instance() or QApplication([])

        def test_hero_banner_and_dialogs_and_non_native_qfiledialog(self) -> None:
            with tempfile.TemporaryDirectory() as td:
                root = Path(td)
                from PySide6.QtCore import QSettings
                from nspb_qt import model as model_mod

                with mock.patch.object(lib_mod, 'default_state_dir', return_value=root / 'state'), \
                     mock.patch.object(model_mod, 'QSettings', side_effect=lambda *a, **kw: QSettings(str(root / 's.ini'), QSettings.IniFormat)), \
                     mock.patch.object(Model, 'check_deps', lambda _self: None), \
                     mock.patch.object(lib_mod.ArtworkStore, 'request_banner_async'):
                    m = Model()
                    hero = HeroBannerWidget()
                    hero.set_data(
                        '0100152000022000',
                        'Mario Kart 8',
                        '0100152000022000',
                        m.t('library.readyMacAndIOS'),
                        '#52d97a',
                        m.t('library.play'),
                        True,
                        m.t('library.manage'),
                        None,
                        update_badge_text=m.t('library.refresh.badgeVersion', '1.5.0'),
                        refresh_label=f"{m.t('library.refresh.singleFastBoth')} 1.5.0",
                        batch_refresh_label='',
                        refresh_note=m.t('library.refresh.noteSpecificFast', 'Mario Kart 8', '1.5.0'),
                    )
                    self.assertIn(m.t('library.readyMacAndIOS').upper(), hero.status_lbl.text())
                    self.assertFalse(hero.refresh_btn.isHidden())
                    self.assertTrue(hero.batch_refresh_btn.isHidden())

                    (root / 'MK8.app').mkdir(parents=True, exist_ok=True)
                    (root / 'MK8.ipa').write_bytes(b'ipa')
                    game = lib_mod.LibraryGame(
                        title_id='0100152000022000',
                        name='Mario Kart 8',
                        app_path=str(root / 'MK8.app'),
                        ipa_path=str(root / 'MK8.ipa'),
                    )
                    assess = rf.GameRefreshAssessment(
                        state='specific_fast',
                        has_specific_update=True,
                        version_label='1.5.0',
                        can_fast_mac=True,
                        can_fast_ios=False,
                        needs_img_guide_ios=True,
                        missing_original_package=True,
                        has_usable_seed=False,
                    )
                    bd = rf.BatchRefreshDialog(m, [rf.BatchRefreshEntry(game=game, assessment=assess)])
                    self.assertEqual(bd.width(), 680)
                    self.assertEqual(len(bd._checkboxes), 2)
                    self.assertTrue(bd._checkboxes[0][0].isEnabled())
                    self.assertFalse(bd._checkboxes[1][0].isEnabled())
                    from PySide6.QtCore import Qt
                    self.assertFalse(bd.select_all_cb.isHidden())
                    self.assertTrue(bd.select_all_cb.isEnabled())
                    self.assertEqual(bd.select_all_cb.checkState(), Qt.CheckState.Checked)
                    bd.select_all_cb.click()
                    self.assertFalse(bd._checkboxes[0][0].isChecked())
                    self.assertEqual(bd.select_all_cb.checkState(), Qt.CheckState.Unchecked)
                    bd.select_all_cb.click()
                    self.assertTrue(bd._checkboxes[0][0].isChecked())
                    self.assertFalse(bd._checkboxes[1][0].isChecked())
                    self.assertEqual(bd.select_all_cb.checkState(), Qt.CheckState.Checked)
                    from PySide6.QtWidgets import QLabel
                    bd_texts = [lbl.text() for lbl in bd.findChildren(QLabel)]
                    self.assertIn(m.t('batchRefresh.missingPackage'), bd_texts)
                    bd.close()
                    bd.deleteLater()

                    assess_seed = rf.GameRefreshAssessment(
                        state='specific_fast',
                        has_specific_update=True,
                        version_label='1.5.0',
                        can_fast_mac=True,
                        can_fast_ios=False,
                        needs_img_guide_ios=True,
                        missing_original_package=True,
                        has_usable_seed=True,
                    )
                    bd_seed = rf.BatchRefreshDialog(m, [rf.BatchRefreshEntry(game=game, assessment=assess_seed)])
                    bd_seed_texts = [lbl.text() for lbl in bd_seed.findChildren(QLabel)]
                    self.assertIn(m.t('batchRefresh.missingImg'), bd_seed_texts)
                    bd_seed.close()
                    bd_seed.deleteLater()

                    non_native_flags: list[bool] = []

                    class _TrackingQFileDialog(QFileDialog):
                        def exec(self) -> int:
                            non_native_flags.append(bool(self.testOption(QFileDialog.Option.DontUseNativeDialog)))
                            return QDialog.DialogCode.Rejected

                    with mock.patch.object(rf, 'list_connected_ios_devices', return_value=[]):
                        guide = rf.MissingImgGuideDialog(m, game, assess, drive_folder=str(root))
                    self.assertEqual(guide.width(), 680)
                    with mock.patch('nspb_qt.refresh_flow.QFileDialog', _TrackingQFileDialog):
                        guide._on_choose_img_clicked()
                    self.assertEqual(non_native_flags, [True])
                    guide.close()
                    guide.deleteLater()
                    hero.close()
                    hero.deleteLater()
                    m.deleteLater()
                    from PySide6.QtCore import QEvent
                    import gc
                    self._app.sendPostedEvents(None, QEvent.DeferredDelete)
                    self._app.processEvents()
                    del bd, bd_seed, guide, hero, m
                    gc.collect()

        def test_compute_hero_refresh_strings_includes_has_archive_for_ios(self) -> None:
            with tempfile.TemporaryDirectory() as td:
                root = Path(td)
                from PySide6.QtCore import QSettings
                from nspb_qt import model as model_mod
                from nspb_qt.ui import MainWindow

                arch_dir = root / 'archive_only'
                arch_dir.mkdir(parents=True, exist_ok=True)
                with mock.patch.object(lib_mod, 'default_state_dir', return_value=root / 'state'), \
                     mock.patch.object(model_mod, 'QSettings', side_effect=lambda *a, **kw: QSettings(str(root / 's.ini'), QSettings.IniFormat)), \
                     mock.patch.object(Model, 'check_deps', lambda _self: None), \
                     mock.patch.object(lib_mod.ArtworkStore, 'request_banner_async'):
                    m = Model()
                    fake_win = mock.Mock(m=m)
                    game = lib_mod.LibraryGame(
                        title_id='0100152000022000',
                        name='Mario Kart 8',
                        archive_path=str(arch_dir),
                    )
                    self.assertFalse(game.has_app)
                    self.assertFalse(game.has_ipa)
                    self.assertFalse(game.has_ios_app)
                    self.assertTrue(game.has_archive)
                    self.assertTrue(game.is_ready_for_ios)

                    assess = rf.GameRefreshAssessment(
                        state='specific_full',
                        has_specific_update=True,
                        version_label='1.5.0',
                        can_fast_mac=False,
                        can_fast_ios=False,
                        needs_img_guide_ios=True,
                        missing_original_package=False,
                    )
                    fake_win._assessments = {game.title_id.upper(): assess}
                    _badge, ref_lbl, _batch, _note, _en = MainWindow._compute_hero_refresh_strings(
                        fake_win, game, is_building=False
                    )
                    self.assertIn(m.t('library.refresh.singleFastIOS'), ref_lbl)
                    m.deleteLater()
                    from PySide6.QtCore import QEvent
                    import gc
                    self._app.sendPostedEvents(None, QEvent.DeferredDelete)
                    self._app.processEvents()
                    del m
                    gc.collect()

        def test_batch_refresh_select_all_tristate_click_and_painting(self) -> None:
            with tempfile.TemporaryDirectory() as td:
                root = Path(td)
                from PySide6.QtCore import QEvent, QSettings, Qt
                from nspb_qt import model as model_mod
                import gc

                (root / 'MK8.app').mkdir(parents=True, exist_ok=True)
                (root / 'MK8.ipa').write_bytes(b'ipa')
                (root / 'SMO.app').mkdir(parents=True, exist_ok=True)
                with mock.patch.object(lib_mod, 'default_state_dir', return_value=root / 'state'), \
                     mock.patch.object(model_mod, 'QSettings', side_effect=lambda *a, **kw: QSettings(str(root / 's.ini'), QSettings.IniFormat)), \
                     mock.patch.object(Model, 'check_deps', lambda _self: None), \
                     mock.patch.object(lib_mod.ArtworkStore, 'request_banner_async'):
                    m = Model()
                    game1 = lib_mod.LibraryGame(
                        title_id='0100152000022000',
                        name='Mario Kart 8',
                        app_path=str(root / 'MK8.app'),
                        ipa_path=str(root / 'MK8.ipa'),
                    )
                    assess1 = rf.GameRefreshAssessment(
                        state='specific_fast',
                        has_specific_update=True,
                        version_label='1.5.0',
                        can_fast_mac=True,
                        can_fast_ios=False,
                        needs_img_guide_ios=True,
                        missing_original_package=True,
                        has_usable_seed=False,
                    )
                    game2 = lib_mod.LibraryGame(
                        title_id='0100000000010000',
                        name='Super Mario Odyssey',
                        app_path=str(root / 'SMO.app'),
                    )
                    assess2 = rf.GameRefreshAssessment(
                        state='specific_full',
                        has_specific_update=True,
                        version_label='1.5.0',
                        can_fast_mac=False,
                        can_fast_ios=False,
                        needs_img_guide_ios=False,
                        missing_original_package=False,
                        has_usable_seed=False,
                    )
                    bd = rf.BatchRefreshDialog(
                        m,
                        [
                            rf.BatchRefreshEntry(game=game1, assessment=assess1),
                            rf.BatchRefreshEntry(game=game2, assessment=assess2),
                        ],
                    )
                    bd.select_all_cb.resize(bd.select_all_cb.sizeHint())
                    enabled_cbs = [cb for cb, _it, _fg in bd._checkboxes if cb.isEnabled()]
                    disabled_cbs = [cb for cb, _it, _fg in bd._checkboxes if not cb.isEnabled()]
                    self.assertEqual(len(enabled_cbs), 2)
                    self.assertEqual(len(disabled_cbs), 1)
                    self.assertEqual(bd.select_all_cb.checkState(), Qt.CheckState.Checked)
                    bytes_checked = bytes(bd.select_all_cb.grab().toImage().constBits())

                    # 1. Real .click() when Checked -> clears all enabled items -> Unchecked
                    bd.select_all_cb.click()
                    self.assertEqual([cb.isChecked() for cb in enabled_cbs], [False, False])
                    self.assertEqual(bd.select_all_cb.checkState(), Qt.CheckState.Unchecked)
                    bytes_unchecked = bytes(bd.select_all_cb.grab().toImage().constBits())
                    self.assertNotEqual(bytes_checked, bytes_unchecked)

                    # 2. Click one row -> PartiallyChecked (renders dash distinct from both Unchecked and Checked)
                    enabled_cbs[0].click()
                    self.assertEqual([cb.isChecked() for cb in enabled_cbs], [True, False])
                    self.assertEqual(bd.select_all_cb.checkState(), Qt.CheckState.PartiallyChecked)
                    bytes_partial = bytes(bd.select_all_cb.grab().toImage().constBits())
                    self.assertNotEqual(bytes_partial, bytes_unchecked)
                    self.assertNotEqual(bytes_partial, bytes_checked)

                    # 3. Real .click() when PartiallyChecked -> selects all enabled items (disabled stays False) -> Checked
                    bd.select_all_cb.click()
                    self.assertEqual([cb.isChecked() for cb in enabled_cbs], [True, True])
                    self.assertFalse(disabled_cbs[0].isChecked())
                    self.assertEqual(bd.select_all_cb.checkState(), Qt.CheckState.Checked)

                    bd.close()
                    bd.deleteLater()
                    m.deleteLater()
                    self._app.sendPostedEvents(None, QEvent.DeferredDelete)
                    self._app.processEvents()
                    del bd, m
                    gc.collect()
