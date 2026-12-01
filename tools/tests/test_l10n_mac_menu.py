"""Tests for tools/l10n_mac_menu.py and the committed macMenu.* localization catalog."""
from __future__ import annotations

import json
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'tools'))
import l10n_mac_menu


class MacMenuCatalogTests(unittest.TestCase):
    def test_every_language_file_has_all_mac_menu_keys_and_matches_engine_bundle(self):
        languages = l10n_mac_menu.load_languages()
        self.assertGreaterEqual(len(languages), 10)
        self.assertEqual(l10n_mac_menu.missing(languages), {})
        self.assertEqual(l10n_mac_menu.forbidden(languages), [])
        catalog = l10n_mac_menu.build(languages)
        self.assertIn('settings.menu', catalog['en'])
        self.assertIn('cheats.menu', catalog['zh'])
        self.assertIn('controllers.panelTitle', catalog['ja'])
        if l10n_mac_menu.ENGINE_OUT.is_file():
            self.assertEqual(l10n_mac_menu.ENGINE_OUT.read_text(encoding='utf-8'), l10n_mac_menu.render(catalog))

    def test_missing_key_and_forbidden_punctuation_are_detected(self):
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            (d / 'en.json').write_text(json.dumps({
                '_language': {'name': 'English', 'locales': ['en']},
                'macMenu.settings.menu': 'Settings',
                'macMenu.cheats.menu': 'Cheats',
            }), encoding='utf-8')
            (d / 'zh.json').write_text(json.dumps({
                '_language': {'name': '中文', 'locales': ['zh']},
                'macMenu.settings.menu': '设置\uff1b测试',
            }), encoding='utf-8')
            langs = l10n_mac_menu.load_languages(d)
            self.assertEqual(l10n_mac_menu.missing(langs), {'zh': ['macMenu.cheats.menu']})
            self.assertEqual(l10n_mac_menu.forbidden(langs), ['zh.json:macMenu.settings.menu'])


if __name__ == '__main__':
    unittest.main()
