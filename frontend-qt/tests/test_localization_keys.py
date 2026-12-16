"""The keys the code uses and the keys en.json has have to be the same set (LNPANDY/NX2Apple#388).

1. A key that code names in a lookup (`t('key')`, `self.m.t('key')`, `L10n.string("key", ...)`) is in en.json.
2. A key that code builds at run time (a prefix and a variable) starts with an entry of `dynamicKeys` in
   frontend/Tests/l10n-key-rules.json, and every entry has a key in en.json and a place in the sources that builds it.
3. A key of en.json that no source mentions, literally or under a `dynamicKeys` or `catalogKeys` entry, fails, unless it is in
   `unusedAllowed`. `catalogKeys` are the iOS shell's texts (`ios.*`): tools/l10n_shell_catalogs.py writes them into the shell's
   string catalogs, and tools/tests/test_l10n_shell_catalogs.py checks that the catalogs are current.

The sources are both front ends, so a key only the Windows launcher or only the Mac launcher uses is used. The Mac launcher
runs the same rules in frontend/Tests/NXCoreTests/LocalizationKeyTests.swift.
"""
from __future__ import annotations

import json
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
EN = ROOT / 'frontend' / 'l10n' / 'en.json'
RULES = ROOT / 'frontend' / 'Tests' / 'l10n-key-rules.json'
SOURCES = (ROOT / 'frontend-qt' / 'nspb_qt', ROOT / 'frontend' / 'Sources')

# A string literal that is a key lookup. Python: t('k'), .t("k"), t(f'k.{x}'), t('k.' + x). Swift: t("k"), L10n.string("k", ...),
# L10n.table["k"], t("k.\(x)"), t("k." + x). Group 2 is the literal's text, group 3 what follows it.
CALLS = (
    re.compile(r'''(?<![A-Za-z0-9_])t\(\s*f?(['"])((?:(?!\1).)*)\1(\s*[+%])?'''),
    re.compile(r'''L10n\.string\(\s*()"((?:[^"\\]|\\.)*)"()'''),
    re.compile(r'''L10n\.table\[\s*()"((?:[^"\\]|\\.)*)"()'''),
)
LITERAL = re.compile(r'''["']([A-Za-z0-9_][A-Za-z0-9_.\-]*)["']''')
DYNAMIC = re.compile(r'\\\(|\{')   # Swift interpolation, Python f-string field
# win/build_app.py has its own t() that writes a log line, it does not look up a text
NOT_LOOKUPS = ('build_app.py',)


def source_files():
    for base in SOURCES:
        for path in sorted(base.rglob('*')):
            if path.suffix in ('.py', '.swift') and path.is_file():
                yield path


class LocalizationKeys(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        en = json.loads(EN.read_text(encoding='utf-8'))
        cls.keys = {k for k in en if k != '_language'}
        rules = json.loads(RULES.read_text(encoding='utf-8'))
        cls.dynamic = [(d['prefix'], d['suffix']) for d in rules['dynamicKeys']]
        cls.catalog = [c['prefix'] for c in rules['catalogKeys']]
        cls.allowed = {a['key'] for a in rules['unusedAllowed']}
        cls.rules = rules
        cls.text = {p: p.read_text(encoding='utf-8') for p in source_files()}
        cls.literals: set[str] = set()
        cls.looked_up: list[tuple[Path, str, bool]] = []   # file, the literal's text, whether the key is built at run time
        for path, text in cls.text.items():
            cls.literals.update(LITERAL.findall(text))
            if path.name in NOT_LOOKUPS:
                continue
            for call in CALLS:
                for m in call.finditer(text):
                    body, tail = m.group(2), m.group(3) or ''
                    built = bool(DYNAMIC.search(body)) or tail.strip() in ('+', '%')
                    cls.looked_up.append((path, DYNAMIC.split(body)[0] if built else body, built))

    def covered(self, key: str) -> bool:
        return (any(key.startswith(p) and key.endswith(s) and len(key) >= len(p) + len(s) for p, s in self.dynamic)
                or any(key.startswith(p) for p in self.catalog))

    def test_the_sources_were_found(self):
        self.assertTrue(any(p.suffix == '.py' for p in self.text), 'no Python sources')
        self.assertTrue(any(p.suffix == '.swift' for p in self.text), 'no Swift sources')
        self.assertGreater(len(self.looked_up), 100, 'the lookup patterns found almost nothing')

    def test_every_literal_key_in_a_lookup_is_in_english(self):
        missing = sorted({f'{p.relative_to(ROOT)}: {k}' for p, k, built in self.looked_up if not built and k not in self.keys})
        self.assertEqual(missing, [], 'keys that a lookup names and en.json lacks')

    def test_every_built_key_starts_with_a_declared_prefix(self):
        undeclared = sorted({f'{p.relative_to(ROOT)}: {k}' for p, k, built in self.looked_up
                             if built and not any(k.startswith(prefix) or prefix.startswith(k) for prefix, _ in self.dynamic)})
        self.assertEqual(undeclared, [], 'keys built at run time whose prefix is not in dynamicKeys of l10n-key-rules.json')

    def test_every_declared_prefix_has_keys_and_is_built_somewhere(self):
        for prefix, suffix in self.dynamic:
            matching = [k for k in self.keys if k.startswith(prefix) and k.endswith(suffix) and len(k) >= len(prefix) + len(suffix)]
            self.assertTrue(matching, f'dynamicKeys {prefix!r} {suffix!r} has no key in en.json')
            # Built in a lookup or anywhere else (a Dep's name, a labelKey), so the check is that a string literal starts with it
            self.assertTrue(any(f'"{prefix}' in t or f"'{prefix}" in t for t in self.text.values()), f'no source has a string that starts with {prefix!r}')

    def test_every_catalog_prefix_has_keys_and_a_reason(self):
        for entry in self.rules['catalogKeys']:
            self.assertTrue(any(k.startswith(entry['prefix']) for k in self.keys), f'catalogKeys {entry["prefix"]!r} has no key in en.json')
            self.assertTrue(entry.get('why', '').strip(), f'catalogKeys {entry["prefix"]!r} has no reason')

    def test_no_key_is_unused(self):
        unused = sorted(k for k in self.keys if k not in self.literals and not self.covered(k) and k not in self.allowed)
        self.assertEqual(unused, [], 'keys in en.json that no source uses (remove them from every language file, or explain them in unusedAllowed)')

    def test_the_unused_allowlist_has_no_stale_entries(self):
        for entry in self.rules['unusedAllowed']:
            self.assertTrue(entry.get('why', '').strip(), f'{entry.get("key")} has no reason')
            self.assertIn(entry['key'], self.keys, f'{entry["key"]} is not in en.json any more')
            self.assertNotIn(entry['key'], self.literals, f'{entry["key"]} is used, so it needs no entry')
            self.assertFalse(self.covered(entry['key']), f'{entry["key"]} is covered by a dynamicKeys entry')


class IosScreenshotToastContract(unittest.TestCase):
    """Cross-frontend contract for DM_GAME_MENU_TEXT and DM_SCREENSHOT_TEXT."""

    def test_qt_and_swift_env_file_keys_match(self):
        import sys
        qt_root = str(ROOT / 'frontend-qt')
        if qt_root not in sys.path:
            sys.path.insert(0, qt_root)
        from nspb_qt import l10n as qt_l10n

        swift_src = (ROOT / 'frontend' / 'Sources' / 'NXCore' / 'GameMenuText.swift').read_text(encoding='utf-8')
        menu_m = re.search(r'static let keys = \[(.*?)\]', swift_src, re.S)
        touch_m = re.search(r'static let touchMenuKeys = \[(.*?)\]', swift_src, re.S)
        shot_m = re.search(r'static let screenshotKeys = \[(.*?)\]', swift_src, re.S)
        self.assertIsNotNone(menu_m, 'GameMenuText.keys missing')
        self.assertIsNotNone(touch_m, 'GameMenuText.touchMenuKeys missing')
        self.assertIsNotNone(shot_m, 'GameMenuText.screenshotKeys missing')
        swift_menu_keys = tuple(re.findall(r'"([^"]+)"', menu_m.group(1)))
        swift_touch_keys = tuple(re.findall(r'"([^"]+)"', touch_m.group(1)))
        swift_shot_keys = tuple(re.findall(r'"([^"]+)"', shot_m.group(1)))
        self.assertEqual(qt_l10n.IOS_GAME_MENU_TEXT_KEYS, swift_menu_keys)
        self.assertEqual(qt_l10n.IOS_TOUCH_MENU_TEXT_KEYS, swift_touch_keys)
        self.assertEqual(qt_l10n.IOS_SCREENSHOT_TEXT_KEYS, swift_shot_keys)

    def test_qt_screenshot_env_text_covers_all_languages(self):
        import sys
        qt_root = str(ROOT / 'frontend-qt')
        if qt_root not in sys.path:
            sys.path.insert(0, qt_root)
        from nspb_qt import l10n as qt_l10n
        from nspb_qt.i18n import Lang

        for lang_info in qt_l10n.LANGUAGES:
            env_text = qt_l10n.ios_env_file_text(Lang(lang_info.code), bc_on_cpu=False)
            lines = env_text.splitlines()
            self.assertEqual(len(lines), 3, f'unexpected line count for {lang_info.code}')
            self.assertTrue(lines[0].startswith('DM_GAME_MENU_TEXT='))
            self.assertTrue(lines[1].startswith('DM_TOUCH_MENU_TEXT='))
            self.assertTrue(lines[2].startswith('DM_SCREENSHOT_TEXT='))
            menu_parts = lines[0].removeprefix('DM_GAME_MENU_TEXT=').split('\\n')
            touch_parts = lines[1].removeprefix('DM_TOUCH_MENU_TEXT=').split('\\n')
            shot_parts = lines[2].removeprefix('DM_SCREENSHOT_TEXT=').split('\\n')
            self.assertEqual(len(menu_parts), 7, f'DM_GAME_MENU_TEXT must have 7 entries for {lang_info.code}')
            self.assertEqual(len(touch_parts), 8, f'DM_TOUCH_MENU_TEXT must have 8 entries for {lang_info.code}')
            self.assertEqual(len(shot_parts), 4, f'DM_SCREENSHOT_TEXT must have 4 entries for {lang_info.code}')
            for part in menu_parts + touch_parts + shot_parts:
                self.assertTrue(part.strip(), f'empty menu/toast text in {lang_info.code}')
                self.assertNotIn(';', part)
                self.assertNotIn('\uff1b', part)

        bc_text = qt_l10n.ios_env_file_text(Lang('zh'), bc_on_cpu=True)
        self.assertTrue(bc_text.startswith('DM_PROF_TEX_BC_CPU=1\n'))
        self.assertIn('截图已保存到相册', bc_text)

        swift_src = (ROOT / 'frontend' / 'Sources' / 'NXCore' / 'GameMenuText.swift').read_text(encoding='utf-8')
        self.assertIn('DM_PROF_TEX_BC_CPU=1', swift_src)


class WindowsFinderLocalizationContract(unittest.TestCase):
    """Reverse contract: Windows text adaptation removes macOS Finder terminology across all 10 languages."""

    def test_all_languages_have_zero_finder_leakage_after_windows_adaptation(self):
        import sys
        qt_root = str(ROOT / 'frontend-qt')
        if qt_root not in sys.path:
            sys.path.insert(0, qt_root)
        from nspb_qt import l10n as qt_l10n

        finder_re = re.compile(r'finder|访达', re.IGNORECASE)
        lang_files = sorted((ROOT / 'frontend' / 'l10n').glob('*.json'))
        self.assertGreaterEqual(len(lang_files), 10)

        leaks: list[str] = []
        for path in lang_files:
            code = path.stem
            data = json.loads(path.read_text(encoding='utf-8'))
            for key, val in data.items():
                if key == '_language' or not isinstance(val, str):
                    continue
                if key in qt_l10n.WINDOWS_TEXT_EXEMPT_KEYS:
                    continue
                adapted = qt_l10n.adapt_windows_text(key, val, code)
                if finder_re.search(adapted):
                    leaks.append(f'{code}:{key}: {adapted!r}')
                if adapted != val:
                    self.assertNotIn(';', adapted, f'semicolon introduced in {code}:{key}')
                    self.assertNotIn('\uff1b', adapted, f'fullwidth semicolon introduced in {code}:{key}')

        self.assertEqual(leaks, [], 'macOS Finder terminology leaked after Windows adaptation')

        # Spot-check natural localized adaptations across all 10 languages
        expected_reveals = {
            'en': 'Show in folder',
            'zh': '在文件夹中显示',
            'de': 'Im Ordner zeigen',
            'es': 'Mostrar en la carpeta',
            'fr': 'Afficher dans le dossier',
            'it': 'Mostra nella cartella',
            'ja': 'フォルダで表示',
            'ko': '폴더에서 보기',
            'pt-br': 'Mostrar na pasta',
            'sv': 'Visa i mappen',
        }
        for code, expected in expected_reveals.items():
            raw = json.loads((ROOT / 'frontend' / 'l10n' / f'{code}.json').read_text(encoding='utf-8'))['install.reveal']
            self.assertEqual(qt_l10n.adapt_windows_text('install.reveal', raw, code), expected, code)

        zh_named = json.loads((ROOT / 'frontend' / 'l10n' / 'zh.json').read_text(encoding='utf-8'))['transfer.finderNamed']
        self.assertEqual(qt_l10n.adapt_windows_text('transfer.finderNamed', zh_named, 'zh'), '在文件夹中显示 %@ 的数据')
        en_data = json.loads((ROOT / 'frontend' / 'l10n' / 'en.json').read_text(encoding='utf-8'))
        zh_data = json.loads((ROOT / 'frontend' / 'l10n' / 'zh.json').read_text(encoding='utf-8'))
        ja_data = json.loads((ROOT / 'frontend' / 'l10n' / 'ja.json').read_text(encoding='utf-8'))

        # Blocking 3: precise phrasing & spacing checks across en / zh / ja
        en_drive = qt_l10n.adapt_windows_text('fail.driveMissing.next', en_data['fail.driveMissing.next'], 'en')
        self.assertIn('in File Explorer', en_drive)
        self.assertNotIn('in the folder', en_drive)
        en_cache = qt_l10n.adapt_windows_text('shellCache.movedOldStays', en_data['shellCache.movedOldStays'], 'en')
        self.assertIn('in File Explorer', en_cache)
        self.assertNotIn('in the folder', en_cache)

        zh_drive = qt_l10n.adapt_windows_text('fail.driveMissing.next', zh_data['fail.driveMissing.next'], 'zh')
        self.assertIn('出现在文件资源管理器中', zh_drive)
        zh_cache = qt_l10n.adapt_windows_text('shellCache.movedOldStays', zh_data['shellCache.movedOldStays'], 'zh')
        self.assertIn('在文件资源管理器中删除 %@', zh_cache)
        zh_ext = qt_l10n.adapt_windows_text('shell.copyExternalNote', zh_data['shell.copyExternalNote'], 'zh')
        self.assertIn('不必经由此电脑传输', zh_ext)
        self.assertNotIn('此电脑 传输', zh_ext)

        ja_sep = qt_l10n.adapt_windows_text('shell.oneGameSeparateStep3Sub', ja_data['shell.oneGameSeparateStep3Sub'], 'ja')
        self.assertIn('データフォルダやファイル共有から', ja_sep)
        self.assertNotIn('や ファイル共有', ja_sep)
        ja_refused = qt_l10n.adapt_windows_text('shell.sendRefused', ja_data['shell.sendRefused'], 'ja')
        self.assertIn('代わりにエクスプローラーで', ja_refused)
        self.assertNotIn('代わりに エクスプローラー', ja_refused)
        ja_named = qt_l10n.adapt_windows_text('transfer.finderNamed', ja_data['transfer.finderNamed'], 'ja')
        self.assertEqual(ja_named, '%@ のデータをフォルダで表示')

        de_ext = json.loads((ROOT / 'frontend' / 'l10n' / 'de.json').read_text(encoding='utf-8'))['shell.copyExternalNote']
        self.assertIn('diesem PC', qt_l10n.adapt_windows_text('shell.copyExternalNote', de_ext, 'de'))
        self.assertIn('この PC', qt_l10n.adapt_windows_text('shell.copyExternalNote', ja_data['shell.copyExternalNote'], 'ja'))


if __name__ == '__main__':
    unittest.main()
