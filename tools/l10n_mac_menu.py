#!/usr/bin/env python3
"""Generate the compact Mac in-game menu localization bundle from frontend/l10n/*.json.

Every `macMenu.*` key in `frontend/l10n/<code>.json` is exported (with the `macMenu.` prefix stripped) into
`engine/dm/mac/mac_menu_l10n.json` so standalone `.app` bundles packed by `dm/mac/pack_app.py` have all
10 languages without needing the launcher at runtime.

    python3 tools/l10n_mac_menu.py            # write engine/dm/mac/mac_menu_l10n.json
    python3 tools/l10n_mac_menu.py --check    # exit 1 if any language lacks a macMenu.* key or the bundle is stale
"""
from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
L10N = ROOT / 'frontend' / 'l10n'
ENGINE_OUT = ROOT / 'engine' / 'dm' / 'mac' / 'mac_menu_l10n.json'
PREFIX = 'macMenu.'
SOURCE_LANGUAGE = 'en'


def load_languages(l10n: Path = L10N) -> dict[str, dict[str, str]]:
    languages: dict[str, dict[str, str]] = {}
    for path in sorted(l10n.glob('*.json')):
        if path.name.startswith('.'):
            continue
        body = json.loads(path.read_text(encoding='utf-8'))
        languages[path.stem] = {k: v for k, v in body.items() if k != '_language'}
    if SOURCE_LANGUAGE not in languages:
        raise SystemExit(f'{l10n}/{SOURCE_LANGUAGE}.json is missing')
    return languages


def missing(languages: dict[str, dict[str, str]]) -> dict[str, list[str]]:
    keys = sorted(k for k in languages[SOURCE_LANGUAGE] if k.startswith(PREFIX))
    out = {code: [k for k in keys if k not in texts] for code, texts in sorted(languages.items())}
    return {code: lacking for code, lacking in out.items() if lacking}


def forbidden(languages: dict[str, dict[str, str]]) -> list[str]:
    bad: list[str] = []
    for code, texts in sorted(languages.items()):
        for key, val in sorted(texts.items()):
            if not key.startswith(PREFIX):
                continue
            if '\x3b' in val or '\uff1b' in val or '\u2014' in val:
                bad.append(f'{code}.json:{key}')
    return bad


def build(languages: dict[str, dict[str, str]]) -> dict[str, dict[str, str]]:
    english = languages[SOURCE_LANGUAGE]
    keys = sorted(k for k in english if k.startswith(PREFIX))
    catalog: dict[str, dict[str, str]] = {}
    for code, texts in sorted(languages.items()):
        entries: dict[str, str] = {}
        for full_key in keys:
            val = texts.get(full_key, '').strip()
            if val:
                entries[full_key[len(PREFIX):]] = val
        catalog[code] = entries
    return catalog


def render(catalog: dict[str, dict[str, str]]) -> str:
    return json.dumps(catalog, ensure_ascii=False, indent=2, sort_keys=True) + '\n'


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument('--out', type=Path, default=ENGINE_OUT, help='destination mac_menu_l10n.json path')
    parser.add_argument('--check', action='store_true', help='verify completeness and bundle freshness without writing')
    args = parser.parse_args(argv)

    languages = load_languages()
    english_keys = [k for k in languages[SOURCE_LANGUAGE] if k.startswith(PREFIX)]
    if not english_keys:
        print('no macMenu.* keys found in frontend/l10n/en.json', file=sys.stderr)
        return 1

    lacking = missing(languages)
    for code, keys in lacking.items():
        print(f'frontend/l10n/{code}.json lacks {len(keys)} macMenu texts: ' + ', '.join(keys), file=sys.stderr)

    bad_chars = forbidden(languages)
    if bad_chars:
        print('forbidden punctuation in macMenu texts: ' + ', '.join(bad_chars), file=sys.stderr)

    text = render(build(languages))
    out: Path = args.out
    if args.check:
        if lacking or bad_chars:
            return 1
        if out.exists():
            current = out.read_text(encoding='utf-8')
            if current != text:
                print(f'out of date, run python3 tools/l10n_mac_menu.py: {out}', file=sys.stderr)
                return 1
        return 0

    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(text, encoding='utf-8')
    print(f'wrote {out}')
    return 1 if (lacking or bad_chars) else 0


if __name__ == '__main__':
    sys.exit(main())
