"""Localization hygiene contracts for launcher and iOS shell string files."""
from __future__ import annotations

import json
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
L10N_DIR = ROOT / 'frontend' / 'l10n'

# Upstream dm/games/settings.tsv notes that contain semicolons: en.json keeps
# these five verbatim as ShellUI Localizable.xcstrings lookup keys while
# launch.set.* and every non-English translation remain semicolon-free.
UPSTREAM_SEMICOLON_LOOKUP_KEYS = frozenset({
    'ios.setting.DM_FRAMEGEN.note',
    'ios.setting.DM_KBD_PLAYER.note',
    'ios.setting.DM_PSO_MTL4.note',
    'ios.setting.DM_VIEWPORT_X.note',
    'ios.setting.DM_VIEWPORT_Y.note',
})

PLATFORM_NEUTRAL_IOS_KEYS = (
    'ios.host.differentVersionNote',
    'ios.host.filesDamagedNote',
    'ios.host.manifestDamagedNote',
    'ios.host.manifestMissingNote',
    'ios.host.settingsDamagedNote',
    'ios.host.settingsMissingNote',
    'ios.ui.deleteNote',
    'ios.ui.needsNewerApp',
    'ios.ui.rebuildNote',
    'ios.ui.chooseSameCloudFolder',
    'ios.ui.cloudFolderNote',
)


def _load_locale(code: str) -> dict[str, object]:
    return json.loads((L10N_DIR / f'{code}.json').read_text(encoding='utf-8'))


def _all_locale_codes() -> list[str]:
    return sorted(p.stem for p in L10N_DIR.glob('*.json') if not p.name.startswith('.'))


class L10nHygieneTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.codes = _all_locale_codes()
        cls.locales = {code: _load_locale(code) for code in cls.codes}

    def test_en_has_no_semicolons_outside_upstream_lookup_keys(self) -> None:
        en = self.locales['en']
        bad_semi = []
        bad_fullwidth = []
        for key, value in en.items():
            if not isinstance(value, str):
                continue
            if '；' in value:
                bad_fullwidth.append(key)
            if ';' in value and key not in UPSTREAM_SEMICOLON_LOOKUP_KEYS:
                bad_semi.append(key)
        self.assertEqual(bad_fullwidth, [], 'en.json must not contain full-width semicolons')
        self.assertEqual(bad_semi, [], 'unexpected semicolons in en.json outside upstream ios.setting lookup keys')
        for key in sorted(UPSTREAM_SEMICOLON_LOOKUP_KEYS):
            self.assertIn(key, en)
            self.assertIn(';', str(en[key]), f'{key} must keep its verbatim upstream lookup key')

    def test_non_english_locales_have_no_semicolons(self) -> None:
        offenders: list[str] = []
        for code in self.codes:
            if code == 'en':
                continue
            for key, value in self.locales[code].items():
                if isinstance(value, str) and (';' in value or '；' in value):
                    offenders.append(f'{code}.json:{key}')
        self.assertEqual(offenders, [], 'non-English l10n files must not contain semicolons')

    def test_ios_kbd_player_note_omits_macos_in_non_english_locales(self) -> None:
        key = 'ios.setting.DM_KBD_PLAYER.note'
        for code in self.codes:
            if code == 'en':
                continue
            value = str(self.locales[code].get(key, ''))
            self.assertTrue(value, f'{code}.json lacks {key}')
            self.assertNotRegex(value, re.compile(r'macos', re.IGNORECASE), f'{code}.json:{key} must not mention macOS')

    def test_platform_neutral_ios_prompts_avoid_mac_only_wording(self) -> None:
        mac_en = re.compile(r'\b(on your Mac|on the Mac|from your Mac|Mac app)\b')
        for key in PLATFORM_NEUTRAL_IOS_KEYS:
            en_text = str(self.locales['en'].get(key, ''))
            zh_text = str(self.locales['zh'].get(key, ''))
            self.assertTrue(en_text, f'en.json lacks {key}')
            self.assertTrue(zh_text, f'zh.json lacks {key}')
            self.assertNotRegex(en_text, mac_en, f'en.json:{key} still has Mac-only wording: {en_text!r}')
            self.assertNotIn('Mac', zh_text, f'zh.json:{key} still has Mac-only wording: {zh_text!r}')
        self.assertIn('安装', str(self.locales['zh']['ios.ui.needsNewerApp']))

    def test_players_user_slot_uses_player_label(self) -> None:
        self.assertEqual(self.locales['en'].get('ios.ui.playersUserSlot'), 'Player %lld')
        self.assertEqual(self.locales['zh'].get('ios.ui.playersUserSlot'), '玩家 %lld')
        for code in self.codes:
            value = str(self.locales[code].get('ios.ui.playersUserSlot', ''))
            self.assertIn('%lld', value, f'{code}.json:ios.ui.playersUserSlot must keep %lld')
            self.assertNotIn('User', value, f'{code}.json:ios.ui.playersUserSlot still uses User')
            self.assertNotIn('用户', value, f'{code}.json:ios.ui.playersUserSlot still uses 用户')


if __name__ == '__main__':
    unittest.main()
