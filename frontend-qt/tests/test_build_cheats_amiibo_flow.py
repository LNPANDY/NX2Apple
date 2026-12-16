"""Headless regressions for build-page Cheats/Amiibo target resolution and dialog folder reveal."""
from __future__ import annotations

import ast
import os
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))

from nspb_qt import inputs, l10n, library as lib, platform_util as pu


class BuildPageCheatsAmiiboRegressionTests(unittest.TestCase):
    def test_resolve_new_nsp_builds_valid_library_game_without_work_dir_kwarg(self) -> None:
        with tempfile.TemporaryDirectory(prefix='nspb-build-ca-') as td:
            nsp = Path(td, '[0100E65002BB8000][v0].nsp')
            nsp.write_bytes(b'')
            out = Path(td, 'out')

            g = lib.resolve_build_target_game(base_path=str(nsp), out_dir=str(out))
            self.assertIsNotNone(g)
            assert g is not None
            self.assertEqual(g.title_id, '0100E65002BB8000')
            self.assertEqual(g.output_dir, str(out))
            self.assertEqual(g.work_dir, os.path.join(str(out), '0100E65002BB8000_build'))
            self.assertEqual(g.inputs.get('base'), [str(nsp)])

    def test_resolve_game_folder_with_int_title_id_and_nup(self) -> None:
        with tempfile.TemporaryDirectory(prefix='nspb-folder-ca-') as td:
            dump_dir = Path(td, 'Captain Toad')
            dump_dir.mkdir()
            folder = inputs.GameFolderContents(
                folder=str(dump_dir),
                title_id=0x01009BF0072D4000,
                nup=str(dump_dir / 'game.nup'),
            )

            g = lib.resolve_build_target_game(game_folder=folder)
            self.assertIsNotNone(g)
            assert g is not None
            self.assertEqual(g.title_id, '01009BF0072D4000')
            self.assertEqual(g.name, 'Captain Toad')
            self.assertEqual(g.output_dir, str(dump_dir))
            self.assertEqual(g.work_dir, os.path.join(str(dump_dir), '01009BF0072D4000_build'))
            self.assertEqual(g.inputs.get('base'), [str(dump_dir / 'game.nup')])

    def test_resolve_game_folder_with_zero_title_id_falls_back_to_build_key(self) -> None:
        with tempfile.TemporaryDirectory(prefix='nspb-folder0-ca-') as td:
            dump_dir = Path(td, 'Untitled Dump')
            dump_dir.mkdir()
            folder = inputs.GameFolderContents(folder=str(dump_dir), title_id=0)

            g = lib.resolve_build_target_game(game_folder=folder)
            self.assertIsNotNone(g)
            assert g is not None
            self.assertEqual(g.title_id, inputs.build_key(str(dump_dir)))
            self.assertEqual(g.work_dir, os.path.join(str(dump_dir), f'{g.title_id}_build'))

    def test_resolve_prefers_existing_library_entry_and_none_when_empty(self) -> None:
        existing = lib.LibraryGame(title_id='0100E65002BB8000', name='Stardew Valley', output_dir='/tmp/out')
        resolved = lib.resolve_build_target_game(
            base_path='/tmp/[0100E65002BB8000][v0].nsp',
            library_games=[existing],
        )
        self.assertIs(resolved, existing)
        self.assertIsNone(lib.resolve_build_target_game())

    def test_ui_and_amiibo_dialog_do_not_call_missing_apis(self) -> None:
        ui_src = (ROOT / 'nspb_qt' / 'ui.py').read_text(encoding='utf-8')
        amiibo_src = (ROOT / 'nspb_qt' / 'amiibo_dialog.py').read_text(encoding='utf-8')

        self.assertFalse('work_dir=work_dir' in ui_src, 'ui.py must not pass work_dir= to LibraryGame')
        self.assertFalse('game_folder.name' in ui_src, 'GameFolderContents has no .name attribute')
        self.assertFalse('pu.open_folder(' in amiibo_src, 'platform_util exposes reveal(), not open_folder()')
        self.assertTrue(hasattr(pu, 'reveal'))
        self.assertFalse(hasattr(pu, 'open_folder'))

        tree = ast.parse(ui_src)
        resolve_fn = next(
            (n for n in ast.walk(tree) if isinstance(n, ast.FunctionDef) and n.name == '_resolve_current_build_game'),
            None,
        )
        self.assertIsNotNone(resolve_fn)
        resolve_src = ast.get_source_segment(ui_src, resolve_fn) or ''
        self.assertIn('resolve_build_target_game', resolve_src)

        cheats_fn = next(
            (n for n in ast.walk(tree) if isinstance(n, ast.FunctionDef) and n.name == '_open_current_build_cheats'),
            None,
        )
        self.assertIsNotNone(cheats_fn)
        cheats_src = ast.get_source_segment(ui_src, cheats_fn) or ''
        self.assertIn('fast_bake_started', cheats_src)
        self.assertIn("_switch_page('builds')", cheats_src)

    def test_windows_zh_adapt_replaces_this_mac_in_delete_nothing(self) -> None:
        zh = l10n.adapt_windows_text(
            'delete.nothing',
            '这台 Mac 上没有这个游戏的文件，只会从游戏库移除它的条目。',
            'zh',
        )
        self.assertNotIn('Mac', zh)
        self.assertEqual(zh, '这台电脑上没有这个游戏的文件，只会从游戏库移除它的条目。')


if __name__ == '__main__':
    unittest.main()
