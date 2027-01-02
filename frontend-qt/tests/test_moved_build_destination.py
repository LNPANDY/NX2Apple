"""Regression tests for moved build destination resolution (#2077)."""
from __future__ import annotations

import tempfile
import unittest
from pathlib import Path

from nspb_qt import library as lib
from nspb_qt import refresh_flow


class MovedBuildDestinationTests(unittest.TestCase):
    def test_resolve_game_out_dir_prefers_live_moved_app_over_missing_output_dir(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            old_downloads = root / 'Downloads' / 'Mario Kart World'
            new_docs = root / 'Documents' / 'NX2Apple' / 'Mario Kart World'
            new_docs.mkdir(parents=True)
            moved_app = new_docs / 'Mario Kart World.app'
            moved_app.mkdir()

            game = lib.LibraryGame(
                title_id='0400C3F00006E000',
                name='Mario Kart World',
                app_path=str(moved_app),
                output_dir=str(old_downloads),
            )
            resolved = refresh_flow._resolve_game_out_dir(game, default_out_dir=str(root / 'Documents' / 'NX2Apple'))
            self.assertEqual(resolved, str(new_docs))

    def test_resolve_game_out_dir_falls_back_to_default_when_old_dir_missing(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            old_downloads = root / 'Downloads' / 'DeletedGame'
            default_out = root / 'Documents' / 'NX2Apple'
            default_out.mkdir(parents=True)

            game = lib.LibraryGame(
                title_id='0400C3F00006E000',
                name='DeletedGame',
                output_dir=str(old_downloads),
            )
            resolved = refresh_flow._resolve_game_out_dir(game, default_out_dir=str(default_out))
            self.assertEqual(resolved, str(default_out))

    def test_resolve_game_out_dir_keeps_existing_output_dir(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            existing_out = root / 'ExistingOut'
            existing_out.mkdir()

            game = lib.LibraryGame(
                title_id='0400C3F00006E000',
                name='ExistingGame',
                output_dir=str(existing_out),
            )
            resolved = refresh_flow._resolve_game_out_dir(game, default_out_dir=str(root / 'Default'))
            self.assertEqual(resolved, str(existing_out))


if __name__ == '__main__':
    unittest.main()
