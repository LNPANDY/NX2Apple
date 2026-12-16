"""Localised strings and the language list, read from the language files `frontend/l10n/<code>.json` (LNPANDY/NX2Apple#388).

The Mac launcher reads the same files, so both front ends say the same thing. Each file is one flat JSON
object: the keys are the texts' names, the values the texts, and `_language` is not a text. It holds the
language's own name (`name`), the lowercased prefixes and Windows locale names that select it (`locales`)
and optionally where the picker puts it (`order`). English and Chinese have every key. The other languages
may miss keys and then show the English text.

The languages are the files: a new `<code>.json` is a new language, with no change in the code.

Where the files are, in this order:
    NX_L10N_DIR              a folder named in the environment, for a try-out
    <bundle>/l10n            a frozen build (build-qt.yml adds the folder with --add-data)
    <next to the exe>/l10n   a frozen build that keeps its data beside the executable
    ../../frontend/l10n      a source run from the checkout

A missing or broken file never stops the app: that language has no texts, `t` shows the English text and
then the key, and the problem goes to standard error once (the files are read once, when this is imported).
"""
from __future__ import annotations

import json
import os
import re
import sys
from dataclasses import dataclass
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from .i18n import Lang

REQUIRED = ('en', 'zh')   # every key is in these two, and English is what a missing text falls back to


@dataclass(frozen=True)
class Language:
    """What a file says about its language. Without `_language` the name is the code and so is the only locale."""
    code: str
    name: str
    locales: tuple[str, ...]
    order: int | None = None


def _directory() -> str | None:
    """The folder with the language files, None when none of the places has en.json."""
    candidates = []
    named = os.environ.get('NX_L10N_DIR')
    if named:
        candidates.append(named)
    if getattr(sys, 'frozen', False):
        candidates.append(os.path.join(getattr(sys, '_MEIPASS', os.path.dirname(sys.executable)), 'l10n'))
        candidates.append(os.path.join(os.path.dirname(sys.executable), 'l10n'))
    else:
        candidates.append(os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', '..', 'frontend', 'l10n'))
    for c in candidates:
        if os.path.isfile(os.path.join(c, 'en.json')):
            return os.path.normpath(c)
    return None


def _report(message: str) -> None:
    print(f'l10n: {message}', file=sys.stderr)


def _language(code: str, body: dict) -> Language:
    entry = body.get('_language')
    name, locales, order = code, (code,), None
    if isinstance(entry, dict):
        if isinstance(entry.get('name'), str) and entry['name']:
            name = entry['name']
        given = tuple(s.lower() for s in entry.get('locales', ()) if isinstance(s, str) and s) \
            if isinstance(entry.get('locales'), list) else ()
        if given:
            locales = given
        if isinstance(entry.get('order'), int) and not isinstance(entry.get('order'), bool):
            order = entry['order']
    return Language(code, name, locales, order)


def read(directory: str | None, report=_report) -> tuple[list[Language], dict[str, dict[str, str]]]:
    """Every `*.json` in the folder: the languages in picker order and each one's texts by code.

    A file that is broken is left out. Picker order is `order` where a file has one, then the rest by code.
    """
    if directory is None:
        report('no language files found (l10n next to the app or frontend/l10n), the app shows its keys')
        return [], {}
    languages: list[Language] = []
    catalogs: dict[str, dict[str, str]] = {}
    try:
        names = sorted(n for n in os.listdir(directory) if n.endswith('.json') and not n.startswith('.'))
    except OSError as e:
        report(f'{directory} cannot be read: {e}')
        names = []
    for name in names:
        code = name[:-5]
        path = os.path.join(directory, name)
        try:
            with open(path, encoding='utf-8') as f:
                body = json.load(f)
        except (OSError, ValueError) as e:
            report(f'{path} cannot be read: {e}')
            continue
        if not isinstance(body, dict):
            report(f'{path} is not a JSON object')
            continue
        texts = {}
        for key, value in body.items():
            if key == '_language':
                continue
            if isinstance(value, str):
                texts[key] = value
            else:
                report(f'{code}.json: {key} is not a text')
        catalogs[code] = texts
        languages.append(_language(code, body))
    for code in REQUIRED:
        if f'{code}.json' not in names:
            report(f'{code}.json is missing, English and Chinese are needed')
    languages.sort(key=lambda lang: (lang.order is None, lang.order or 0, lang.code))
    return languages, catalogs


def load(directory: str | None, report=_report) -> dict[str, dict[str, str]]:
    """Every language's texts by code. A language whose file is missing or broken is left out."""
    return read(directory, report)[1]


def _table(catalogs: dict[str, dict[str, str]]) -> dict[str, dict[str, str]]:
    """key: {code: text}, for the languages that have a file. A text a language lacks is the English one."""
    english = catalogs.get('en', {})
    return {key: {code: texts.get(key, text) for code, texts in catalogs.items()} for key, text in english.items()}


LANGUAGES: list[Language]
CATALOGS: dict[str, dict[str, str]]
LANGUAGES, CATALOGS = read(_directory())
TABLE: dict[str, dict[str, str]] = _table(CATALOGS)


def t(key: str, lang: Lang, *args: object) -> str:
    """The string for `key` in `lang`, with %@-style arguments filled in.

    The files use %@ as the placeholder (the Mac launcher's String(format:)); the Qt side uses
    Python's %s, so the placeholder is translated here rather than in every call site.
    """
    row = TABLE.get(key)
    s = row.get(lang.code, row.get('en', key)) if row else key
    if not args:
        return s
    try:
        if re.search(r'%\d+\$(?:ll|l)?[@d]', s):   # positional (%1$@, %2$d, %1$ld): the argument by its number
            return re.sub(
                r'%%|%(\d+)\$(?:ll|l)?([@d])',
                lambda m: '%' if m.group(1) is None else str(args[int(m.group(1)) - 1 if int(m.group(1)) >= 1 else len(args)]),
                s,
            )
        py = re.sub(r'%%|%(?:@|lld)', lambda m: '%%' if m.group(0) == '%%' else ('%s' if m.group(0) == '%@' else '%d'), s)
        return py % args
    except (TypeError, ValueError, IndexError):
        return s


# Ordered keys baked into an iOS build's dm/env.txt for standalone one-game apps.
# Must stay aligned with frontend/Sources/NXCore/GameMenuText.swift.
IOS_GAME_MENU_TEXT_KEYS: tuple[str, ...] = (
    'ingame.moreSettings',
    'ingame.controllerLayout',
    'ingame.tapLayout',
    'ingame.setInEnvFile',
    'ingame.takeScreenshot',
    'ingame.touchControls',
    'ingame.currentSetInEnvFile',
)

IOS_TOUCH_MENU_TEXT_KEYS: tuple[str, ...] = (
    'ingame.touchSize',
    'ingame.touchOpacity',
    'ingame.touchSwapFace',
    'ingame.touchLeftStick',
    'ingame.touchDpad',
    'ingame.touchRightStick',
    'ingame.touchL3R3',
    'ingame.touchReset',
)

IOS_SCREENSHOT_TEXT_KEYS: tuple[str, ...] = (
    'ios.host.screenshotSaving',
    'ios.host.screenshotSavedPhotos',
    'ios.host.screenshotSavedFiles',
    'ios.host.screenshotFailed',
)


def _env_line_value(keys: tuple[str, ...], lang: Lang) -> str:
    return '\\n'.join(
        t(key, lang).replace('\n', ' ').replace('\\', '')
        for key in keys
    )


def ios_game_menu_env_line(lang: Lang) -> str:
    return 'DM_GAME_MENU_TEXT=' + _env_line_value(IOS_GAME_MENU_TEXT_KEYS, lang)


def ios_touch_menu_env_line(lang: Lang) -> str:
    return 'DM_TOUCH_MENU_TEXT=' + _env_line_value(IOS_TOUCH_MENU_TEXT_KEYS, lang)


def ios_screenshot_env_line(lang: Lang) -> str:
    return 'DM_SCREENSHOT_TEXT=' + _env_line_value(IOS_SCREENSHOT_TEXT_KEYS, lang)


WINDOWS_TEXT_EXEMPT_KEYS: frozenset[str] = frozenset({
    'build.mac',
    'build.macNote',
    'target.macDone',
    'msg.macAppDone',
    'target.tip',
})

_WINDOWS_LANG_REPLACEMENTS: dict[str, tuple[tuple[str, str], ...]] = {
    'zh': (
        ('在访达中显示', '在文件夹中显示'),
        ('在 Finder 中显示', '在文件夹中显示'),
        ('在访达里', '在文件资源管理器中'),
        ('在访达中', '在文件资源管理器中'),
        ('用访达复制', '用文件资源管理器复制'),
        ('在访达边栏', '在文件资源管理器'),
        ('访达文件共享', '文件共享'),
        ('访达', '文件资源管理器'),
        ('Finder', '文件资源管理器'),
        ('此 Mac ', '此电脑'),
        ('此 Mac', '此电脑'),
        ('这台 Mac ', '这台电脑'),
        ('这台 Mac', '这台电脑'),
    ),
    'en': (
        ('Reveal in Finder', 'Show in folder'),
        ('Show in Finder', 'Show in folder'),
        ('in the Finder sidebar', 'in File Explorer'),
        ('Finder File Sharing', 'File Sharing'),
        ('in the Finder', 'in File Explorer'),
        ('in Finder', 'in File Explorer'),
        ('with Finder', 'with File Explorer'),
        ('Finder', 'File Explorer'),
        ('this Mac', 'this PC'),
        ('This Mac', 'This PC'),
    ),
    'de': (
        ('Im Finder zeigen', 'Im Ordner zeigen'),
        ('in der Seitenleiste des Finders', 'im Explorer'),
        ('Finder-Dateifreigabe', 'Dateifreigabe'),
        ('Mit Finder kopieren', 'Mit dem Explorer kopieren'),
        ('mit dem Finder', 'mit dem Explorer'),
        ('im Finder', 'im Explorer'),
        ('Der Finder', 'Der Explorer'),
        ('Finders', 'Explorers'),
        ('Finder', 'Explorer'),
        ('diesem Mac', 'diesem PC'),
        ('Diesem Mac', 'Diesem PC'),
    ),
    'es': (
        ('Mostrar en el Finder', 'Mostrar en la carpeta'),
        ('en la barra lateral del Finder', 'en el Explorador de archivos'),
        ('Compartir archivos del Finder', 'Compartir archivos'),
        ('con el Finder', 'con el Explorador de archivos'),
        ('en el Finder', 'en el Explorador de archivos'),
        ('El Finder', 'El Explorador de archivos'),
        ('del Finder', 'del Explorador de archivos'),
        ('Finder', 'Explorador de archivos'),
        ('este Mac', 'este PC'),
        ('Este Mac', 'Este PC'),
    ),
    'fr': (
        ('Afficher dans le Finder', 'Afficher dans le dossier'),
        ('dans la barre latérale du Finder', 'dans l’Explorateur de fichiers'),
        ('le partage de fichiers du Finder', 'le partage de fichiers'),
        ('avec le Finder', 'avec l’Explorateur de fichiers'),
        ('dans le Finder', 'dans l’Explorateur de fichiers'),
        ('Le Finder', 'L’Explorateur de fichiers'),
        ('du Finder', 'de l’Explorateur de fichiers'),
        ('Finder', 'Explorateur de fichiers'),
        ('ce Mac', 'ce PC'),
        ('Ce Mac', 'Ce PC'),
    ),
    'it': (
        ('Mostra nel Finder', 'Mostra nella cartella'),
        ('nella barra laterale del Finder', 'in Esplora file'),
        ('Condivisione file del Finder', 'Condivisione file'),
        ('con il Finder', 'con Esplora file'),
        ('nel Finder', 'in Esplora file'),
        ('Il Finder', 'Esplora file'),
        ('del Finder', 'di Esplora file'),
        ('Finder', 'Esplora file'),
        ('questo Mac', 'questo PC'),
        ('Questo Mac', 'Questo PC'),
    ),
    'ja': (
        (' Finder で表示', 'フォルダで表示'),
        ('Finder で表示', 'フォルダで表示'),
        (' Finder のサイドバーで', 'エクスプローラーで'),
        ('Finder のサイドバーで', 'エクスプローラーで'),
        (' Finder のファイル共有', 'ファイル共有'),
        ('Finder のファイル共有', 'ファイル共有'),
        (' Finder でコピー', 'エクスプローラーでコピー'),
        ('Finder でコピー', 'エクスプローラーでコピー'),
        (' Finder に表示', 'エクスプローラーに表示'),
        ('Finder に表示', 'エクスプローラーに表示'),
        (' Finder で', 'エクスプローラーで'),
        ('Finder で', 'エクスプローラーで'),
        (' Finder', 'エクスプローラー'),
        ('Finder', 'エクスプローラー'),
        ('この Mac', 'この PC'),
        ('このMac', 'このPC'),
    ),
    'ko': (
        ('Finder에서 보기', '폴더에서 보기'),
        ('Finder 사이드바에서', '파일 탐색기에서'),
        ('Finder 파일 공유', '파일 공유'),
        ('Finder로 복사', '파일 탐색기로 복사'),
        ('Finder로', '파일 탐색기로'),
        ('Finder에', '파일 탐색기에'),
        ('Finder', '파일 탐색기'),
        ('이 Mac', '이 PC'),
    ),
    'pt-br': (
        ('Mostrar no Finder', 'Mostrar na pasta'),
        ('na barra lateral do Finder', 'no Explorador de Arquivos'),
        ('o Compartilhamento de Arquivos do Finder', 'o Compartilhamento de Arquivos'),
        ('com o Finder', 'com o Explorador de Arquivos'),
        ('no Finder', 'no Explorador de Arquivos'),
        ('O Finder', 'O Explorador de Arquivos'),
        ('do Finder', 'do Explorador de Arquivos'),
        ('Finder', 'Explorador de Arquivos'),
        ('este Mac', 'este PC'),
        ('Este Mac', 'Este PC'),
    ),
    'sv': (
        ('Visa i Finder', 'Visa i mappen'),
        ('i Finders sidofält', 'i Utforskaren'),
        ('Finder Fildelning', 'Fildelning'),
        ('med Finder', 'med Utforskaren'),
        ('i Finder', 'i Utforskaren'),
        ('Finders', 'Utforskarens'),
        ('Finder', 'Utforskaren'),
        ('den här Mac-datorn', 'den här datorn'),
        ('Den här Mac-datorn', 'Den här datorn'),
        ('den här Macen', 'den här datorn'),
        ('Den här Macen', 'Den här datorn'),
    ),
}


def adapt_windows_text(key: str, text: str, lang_code: str = '') -> str:
    """Adapt macOS Finder / This Mac wording to Windows equivalents across all launcher languages."""
    if key in WINDOWS_TEXT_EXEMPT_KEYS:
        return text
    code = (lang_code or '').strip().lower()
    # Apply the active language rules first, then English fallback (for keys missing in non-en locales).
    res = text
    for old, new in _WINDOWS_LANG_REPLACEMENTS.get(code, ()):
        res = res.replace(old, new)
    if code != 'en':
        for old, new in _WINDOWS_LANG_REPLACEMENTS['en']:
            res = res.replace(old, new)
    return res


def ios_env_file_text(lang: Lang, *, bc_on_cpu: bool = False) -> str:
    prefix = 'DM_PROF_TEX_BC_CPU=1\n' if bc_on_cpu else ''
    return f'{prefix}{ios_game_menu_env_line(lang)}\n{ios_touch_menu_env_line(lang)}\n{ios_screenshot_env_line(lang)}\n'
