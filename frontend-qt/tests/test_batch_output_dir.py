"""Regression tests for batch build default output directory resolution (Mac/Qt parity)."""
from __future__ import annotations

import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'frontend-qt'))

from nspb_qt import build_queue as bq
from nspb_qt import library as lib
from nspb_qt import refresh_flow as rf


class BatchOutputDirectoryTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix='qt-batch-out-'))
        self.addCleanup(shutil.rmtree, self.tmp, True)

    def test_discovered_unbuilt_external_game_leaves_output_dir_empty_and_uses_default_games_folder(self) -> None:
        default_games = self.tmp / 'LocalGames'
        ext_game_dir = self.tmp / 'ExternalDrive' / 'SwitchROMs' / 'MarioKart'
        default_games.mkdir(parents=True)
        ext_game_dir.mkdir(parents=True)
        nsp = ext_game_dir / 'Mario Kart 8 [0100152000022000][v0].nsp'
        nsp.write_bytes(b'A' * 64)

        discovered = lib.GameLibrary.discover_in_folder(str(self.tmp / 'ExternalDrive'))
        self.assertEqual(len(discovered), 1)
        game = discovered[0]
        self.assertEqual(game.output_dir, '')

        resolved = lib.resolve_game_output_dir(game, default_out_dir=str(default_games))
        self.assertEqual(resolved, str(default_games))

        library = lib.GameLibrary(state_dir=self.tmp / 'state')
        library.games_folder = str(default_games)
        library.upsert(game)
        disc = bq.DiscoveredGame(
            title_id=game.title_id,
            name=game.name,
            base_path=str(nsp),
            game_dir=str(ext_game_dir),
        )
        batch_out = bq.resolve_batch_out_dir(disc, library=library, default_out_dir=str(default_games))
        self.assertEqual(batch_out, str(default_games))

    def test_unbuilt_game_falls_back_to_source_folder_when_default_missing(self) -> None:
        missing_default = self.tmp / 'MissingGamesFolder'
        ext_game_dir = self.tmp / 'ExternalDrive' / 'SwitchROMs' / 'MarioKart'
        ext_game_dir.mkdir(parents=True)
        nsp = ext_game_dir / 'Mario Kart 8 [0100152000022000][v0].nsp'
        nsp.write_bytes(b'A' * 64)

        game = lib.LibraryGame(
            title_id='0100152000022000',
            name='Mario Kart 8',
            inputs={'base': [str(nsp)]},
        )
        self.assertEqual(
            lib.resolve_game_output_dir(game, default_out_dir=str(missing_default)),
            str(ext_game_dir),
        )
        self.assertEqual(
            lib.resolve_game_output_dir(game, default_out_dir=''),
            str(ext_game_dir),
        )

        disc = bq.DiscoveredGame(
            title_id='0100152000022000',
            name='Mario Kart 8',
            base_path=str(nsp),
            game_dir=str(ext_game_dir),
        )
        self.assertEqual(
            bq.resolve_batch_out_dir(disc, library=None, default_out_dir=str(missing_default)),
            str(ext_game_dir),
        )

    def test_built_game_stays_in_place_even_when_default_games_folder_is_set(self) -> None:
        default_games = self.tmp / 'LocalGames'
        moved_built = self.tmp / 'CustomBuilt' / 'MarioKart'
        ext_game_dir = self.tmp / 'ExternalDrive' / 'MarioKart'
        default_games.mkdir(parents=True)
        moved_built.mkdir(parents=True)
        ext_game_dir.mkdir(parents=True)
        nsp = ext_game_dir / 'Mario Kart 8 [0100152000022000][v0].nsp'
        nsp.write_bytes(b'A' * 64)
        moved_app = moved_built / 'Mario Kart 8.app'
        moved_app.mkdir()

        game = lib.LibraryGame(
            title_id='0100152000022000',
            name='Mario Kart 8',
            app_path=str(moved_app),
            inputs={'base': [str(nsp)]},
        )
        self.assertEqual(
            rf._resolve_game_out_dir(game, default_out_dir=str(default_games)),
            str(moved_built),
        )

        library = lib.GameLibrary(state_dir=self.tmp / 'state-built')
        library.games_folder = str(default_games)
        library.upsert(game)
        disc = bq.DiscoveredGame(
            title_id=game.title_id,
            name=game.name,
            base_path=str(nsp),
            game_dir=str(ext_game_dir),
        )
        self.assertEqual(
            bq.resolve_batch_out_dir(disc, library=library, default_out_dir=str(default_games)),
            str(moved_built),
        )

    def test_built_ios_archive_and_ipa_stay_in_place(self) -> None:
        default_games = self.tmp / 'LocalGames'
        ios_root = self.tmp / 'IOSBuilt'
        arch_dir = ios_root / 'games' / '0100152000022000'
        ext_game_dir = self.tmp / 'ExternalDrive' / 'MarioKart'
        default_games.mkdir(parents=True)
        arch_dir.mkdir(parents=True)
        ext_game_dir.mkdir(parents=True)
        nsp = ext_game_dir / 'Mario Kart 8 [0100152000022000][v0].nsp'
        nsp.write_bytes(b'A' * 64)

        arch_game = lib.LibraryGame(
            title_id='0100152000022000',
            name='Mario Kart 8',
            archive_path=str(arch_dir),
            inputs={'base': [str(nsp)]},
        )
        self.assertEqual(
            lib.resolve_game_output_dir(arch_game, default_out_dir=str(default_games)),
            str(ios_root),
        )

        ipa_dir = self.tmp / 'IPABuilt'
        ipa_dir.mkdir(parents=True)
        ipa_file = ipa_dir / 'Mario Kart 8.ipa'
        ipa_file.write_bytes(b'PK')
        ipa_game = lib.LibraryGame(
            title_id='0100152000022000',
            name='Mario Kart 8',
            ipa_path=str(ipa_file),
            inputs={'base': [str(nsp)]},
        )
        self.assertEqual(
            lib.resolve_game_output_dir(ipa_game, default_out_dir=str(default_games)),
            str(ipa_dir),
        )

    def test_manually_selected_output_dir_is_preserved(self) -> None:
        default_games = self.tmp / 'LocalGames'
        manual_out = self.tmp / 'ManualOut'
        ext_game_dir = self.tmp / 'ExternalDrive' / 'MarioKart'
        default_games.mkdir(parents=True)
        manual_out.mkdir(parents=True)
        ext_game_dir.mkdir(parents=True)
        nsp = ext_game_dir / 'Mario Kart 8 [0100152000022000][v0].nsp'
        nsp.write_bytes(b'A' * 64)

        game = lib.LibraryGame(
            title_id='0100152000022000',
            name='Mario Kart 8',
            output_dir=str(manual_out),
            inputs={'base': [str(nsp)]},
        )
        self.assertEqual(
            lib.resolve_game_output_dir(game, default_out_dir=str(default_games)),
            str(manual_out),
        )

    def test_default_games_output_dir_prefers_games_folder_over_stale_single_game_out_dir(self) -> None:
        default_games = self.tmp / 'LocalGames'
        stale_single = self.tmp / 'OtherGameBuiltDir'
        default_games.mkdir(parents=True)
        stale_single.mkdir(parents=True)

        class _FakeLib:
            games_folder = str(default_games)

        class _FakeModel:
            library = _FakeLib()
            out_dir = str(stale_single)

        self.assertEqual(bq._default_games_output_dir(_FakeModel()), str(default_games))

    def test_headless_without_pyside6_all_finders_blocked(self) -> None:
        script = self.tmp / 'block_pyside6_check.py'
        script.write_text(
            'import importlib.util, sys, tempfile\n'
            'from pathlib import Path\n'
            'class _Blocker:\n'
            '    def __init__(self, inner): self._inner = inner\n'
            '    def find_spec(self, fullname, path=None, target=None):\n'
            '        if fullname == "PySide6" or fullname.startswith("PySide6."):\n'
            '            return None\n'
            '        return self._inner.find_spec(fullname, path, target)\n'
            'sys.meta_path = [_Blocker(f) for f in sys.meta_path]\n'
            'assert importlib.util.find_spec("PySide6") is None\n'
            f'sys.path.insert(0, {str(ROOT / "frontend-qt")!r})\n'
            'from nspb_qt import build_queue as bq, library as lib, refresh_flow as rf\n'
            'assert bq.HAS_QT is False\n'
            'with tempfile.TemporaryDirectory() as td:\n'
            '    root = Path(td)\n'
            '    def_dir = root / "Games"; def_dir.mkdir()\n'
            '    ext_dir = root / "Ext"; ext_dir.mkdir()\n'
            '    nsp = ext_dir / "Game [0100152000022000][v0].nsp"; nsp.write_bytes(b"X" * 32)\n'
            '    games = lib.GameLibrary.discover_in_folder(str(ext_dir))\n'
            '    assert len(games) == 1 and games[0].output_dir == ""\n'
            '    assert lib.resolve_game_output_dir(games[0], default_out_dir=str(def_dir)) == str(def_dir)\n'
            '    assert rf._resolve_game_out_dir(games[0], default_out_dir=str(def_dir)) == str(def_dir)\n'
            '    disc = bq.DiscoveredGame(title_id=games[0].title_id, name=games[0].name, base_path=str(nsp), game_dir=str(ext_dir))\n'
            '    assert bq.resolve_batch_out_dir(disc, default_out_dir=str(def_dir)) == str(def_dir)\n',
            encoding='utf-8',
        )
        proc = subprocess.run([sys.executable, str(script)], capture_output=True, text=True, check=False)
        self.assertEqual(proc.returncode, 0, f'stderr:\n{proc.stderr}\nstdout:\n{proc.stdout}')


if __name__ == '__main__':
    unittest.main()
