"""Unit tests for .github/scripts/build_pages_10k.py and bilingual /10k pages."""
from __future__ import annotations

from html.parser import HTMLParser
import json
from pathlib import Path
import re
import sys
import tempfile
import tokenize
import unittest

SCRIPTS_DIR = Path(__file__).resolve().parents[1]
REPO_ROOT = Path(__file__).resolve().parents[3]
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

import build_pages as bp  # noqa: E402
import build_pages_10k as bp10k  # noqa: E402

FORBIDDEN_SEMICOLONS = (chr(59), chr(0xFF1B), chr(0xFE54), chr(0x037E))
FORBIDDEN_DASHES = ('\u2014',)
FORBIDDEN_IMAGE_URL_RE = re.compile(r'https?://[^\s"\'<>]+\.(?:jpg|jpeg|png|webp)(?:\b|[?#])', re.I)
FORBIDDEN_GAME_NAMES_RE = re.compile(
    r'\b(?:balatro|dead\s+cells|stardew\s+valley|dave\s+the\s+diver|sifu|tomb\s+raider|'
    r'vampire\s+survivors|brotato|zelda|mario|pokemon|pokémon)\b',
    re.I,
)


class _PageInspector(HTMLParser):
    """Extract visible text, meta tags, links and images from generated HTML."""

    def __init__(self) -> None:
        super().__init__(convert_charrefs=True)
        self._skip_depth = 0
        self.text_parts: list[str] = []
        self.meta_contents: list[str] = []
        self.meta_map: dict[str, str] = {}
        self.links: list[str] = []
        self.images: list[str] = []

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        tag_l = tag.lower()
        attr_map = dict(attrs)
        if tag_l in ('script', 'style'):
            self._skip_depth += 1
            return
        if tag_l == 'meta' and attr_map.get('content'):
            name = (attr_map.get('name') or '').lower()
            prop = (attr_map.get('property') or '').lower()
            if name:
                self.meta_map[name] = attr_map['content'] or ''
            if name == 'description' or prop.startswith('og:'):
                self.meta_contents.append(attr_map['content'] or '')
        if tag_l == 'a' and attr_map.get('href'):
            self.links.append(attr_map['href'] or '')
        if tag_l == 'img' and attr_map.get('src'):
            self.images.append(attr_map['src'] or '')
        if tag_l == 'input' and attr_map.get('placeholder'):
            self.text_parts.append(attr_map['placeholder'] or '')

    def handle_endtag(self, tag: str) -> None:
        if tag.lower() in ('script', 'style') and self._skip_depth > 0:
            self._skip_depth -= 1

    def handle_data(self, data: str) -> None:
        if self._skip_depth == 0:
            self.text_parts.append(data)


def _inspect_html(raw: str) -> _PageInspector:
    parser = _PageInspector()
    parser.feed(raw)
    parser.close()
    return parser


class BuildPages10kRealRepoTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.tmp = tempfile.TemporaryDirectory(prefix='nx-pages-10k-')
        cls.out = Path(cls.tmp.name) / 'site'
        bp.build_site(REPO_ROOT, cls.out, 'https://lnpandy.github.io/NX2Apple')

    @classmethod
    def tearDownClass(cls) -> None:
        cls.tmp.cleanup()

    def test_generated_files_and_milestone_json_integrity(self) -> None:
        for rel in ('10k/index.html', 'zh/10k/index.html', '10k/milestone.json'):
            p = self.out / rel
            self.assertTrue(p.is_file(), f'Missing {rel}')
            self.assertGreater(p.stat().st_size, 0, f'Empty {rel}')

        raw_json = (self.out / '10k/milestone.json').read_text(encoding='utf-8')
        self.assertIsNone(FORBIDDEN_IMAGE_URL_RE.search(raw_json))
        self.assertIsNone(FORBIDDEN_GAME_NAMES_RE.search(raw_json))
        for bad in FORBIDDEN_SEMICOLONS + FORBIDDEN_DASHES:
            self.assertNotIn(bad, raw_json, f'Forbidden char {bad!r} in milestone.json')
        for forbidden_term in ('prod.keys', 'title.keys'):
            self.assertNotIn(forbidden_term, raw_json.lower())
        self.assertIsNone(re.search(r'\b(?:nsp|xci)\b', raw_json, re.I))

        data = json.loads(raw_json)
        self.assertGreater(data['repo']['stars'], 0)
        self.assertEqual(data['repo']['target_stars'], 10000)
        self.assertEqual(data['repo']['upstream_repo'], 'seedds/nxnative')
        self.assertGreaterEqual(len(data['star_history']), 10)
        self.assertEqual(len(data['milestones']), 6)
        self.assertGreaterEqual(len(data['contributors']), 10)
        by_login = {c['login'].lower(): c for c in data['contributors']}
        self.assertIn('seedds', by_login)
        self.assertEqual(by_login['seedds']['role_en'], 'Upstream Engine Author')
        self.assertEqual(by_login['seedds']['role_zh'], '上游引擎作者')
        prev_stars = -1
        for pt in data['star_history']:
            self.assertGreaterEqual(pt['stars'], prev_stars)
            prev_stars = pt['stars']

    def test_bilingual_compliance_zero_semicolons_and_links(self) -> None:
        for rel in ('10k/index.html', 'zh/10k/index.html'):
            with self.subTest(page=rel):
                raw = (self.out / rel).read_text(encoding='utf-8')
                info = _inspect_html(raw)
                visible = ' '.join(info.text_parts)

                self.assertEqual(info.meta_map.get('robots'), 'index, follow')
                self.assertEqual(
                    info.meta_map.get('google-site-verification'),
                    bp.DEFAULT_GOOGLE_SITE_VERIFICATION,
                )
                self.assertIsNone(FORBIDDEN_IMAGE_URL_RE.search(raw))
                self.assertIsNone(FORBIDDEN_GAME_NAMES_RE.search(visible))
                self.assertNotIn('docs/images/', raw)
                self.assertNotIn('raw.githubusercontent.com', raw)
                self.assertNotIn('prod.keys', raw.lower())
                self.assertNotIn('title.keys', raw.lower())
                self.assertNotIn('377+ built-in', raw.lower())
                self.assertIsNone(re.search(r'\bnsp\b', visible, re.I))
                self.assertIsNone(re.search(r'\bxci\b', visible, re.I))

                for img_src in info.images:
                    self.assertTrue(
                        img_src.startswith('data:image/png'),
                        f'Unexpected static image src in {rel}: {img_src}',
                    )

                for bad in FORBIDDEN_SEMICOLONS + FORBIDDEN_DASHES:
                    self.assertNotIn(bad, visible, f'Forbidden char {bad!r} in visible text of {rel}')
                    for meta in info.meta_contents:
                        self.assertNotIn(bad, meta, f'Forbidden char {bad!r} in meta of {rel}')

                for commercial in ('patreon', 'ko-fi', 'gumroad'):
                    self.assertNotIn(commercial, raw.lower())
                self.assertIn('seedds/nxnative', visible)

        en_raw = (self.out / '10k/index.html').read_text(encoding='utf-8')
        zh_raw = (self.out / 'zh/10k/index.html').read_text(encoding='utf-8')

        en_head = en_raw.split('<head>', 1)[1].split('</head>', 1)[0]
        zh_head = zh_raw.split('<head>', 1)[1].split('</head>', 1)[0]

        # Head redirect script sits before styles and targets ../zh/10k/
        self.assertIn("window.location.replace('../zh/10k/' + window.location.search + window.location.hash)", en_head)
        self.assertLess(en_head.index("window.location.replace('../zh/10k/'"), en_head.index('<style>'))
        self.assertIn("localStorage.getItem('nx_pages_lang')", en_head)
        self.assertIn("explicitLang === 'en'", en_head)
        self.assertIn('<link rel="alternate" hreflang="en" href="https://lnpandy.github.io/NX2Apple/10k/">', en_head)
        self.assertIn('<link rel="alternate" hreflang="zh-Hans" href="https://lnpandy.github.io/NX2Apple/zh/10k/">', en_head)
        self.assertIn('<link rel="alternate" hreflang="x-default" href="https://lnpandy.github.io/NX2Apple/10k/">', en_head)

        # Chinese page must never auto-redirect back and provides clean toggle back to English
        self.assertNotIn('window.location.replace', zh_head)
        self.assertNotIn('nx_pages_lang', zh_head)
        self.assertIn('href="../../10k/?lang=en"', zh_raw)
        self.assertIn('href="../zh/10k/"', en_raw)
        self.assertIn('href="../"', en_raw)
        self.assertIn('href="../"', zh_raw)
        self.assertNotIn('href="../../"', zh_raw)

        # Optional video slot binds the pure open-source 26s milestone film URL
        expected_slot = (
            f'id="optional-video-slot" class="optional-video-slot"'
            f' data-default-video="{bp10k.DEFAULT_MILESTONE_VIDEO_URL}" hidden'
        )
        self.assertIn(expected_slot, en_raw)
        self.assertIn(expected_slot, zh_raw)

    def test_python_comments_ui_strings_and_js_have_no_semicolons(self) -> None:
        for py_path in (SCRIPTS_DIR / 'build_pages_10k.py', Path(__file__).resolve()):
            with py_path.open('rb') as fh:
                for tok in tokenize.tokenize(fh.readline):
                    if tok.type == tokenize.COMMENT:
                        for bad in FORBIDDEN_SEMICOLONS + FORBIDDEN_DASHES:
                            self.assertNotIn(bad, tok.string, f'{py_path.name}:{tok.start[0]} comment contains {bad!r}')

        for lang, mapping in bp10k.UI_10K_STRINGS.items():
            for key, val in mapping.items():
                for bad in FORBIDDEN_SEMICOLONS + FORBIDDEN_DASHES:
                    self.assertNotIn(bad, val, f'UI_10K_STRINGS[{lang}][{key}] contains {bad!r}')

        head_js = bp10k.build_head_lang_script_10k()
        js_en = bp10k.build_js_10k('en', bp10k.UI_10K_STRINGS['en'])
        js_zh = bp10k.build_js_10k('zh', bp10k.UI_10K_STRINGS['zh'])
        # Ensure valid GitHub handle regex quantifier is preserved (not f-string interpolated)
        self.assertIn('/^[A-Za-z0-9-]{1,39}$/', js_en)
        self.assertIn('/^[A-Za-z0-9-]{1,39}$/', js_zh)
        for script_text in (head_js, js_en, js_zh):
            for bad in FORBIDDEN_SEMICOLONS + FORBIDDEN_DASHES:
                self.assertNotIn(bad, script_text, f'Forbidden character {bad!r} in generated 10k JS')

    def test_generated_js_has_no_undefined_top_level_calls_blocking_nebula(self) -> None:
        js = bp10k.build_js_10k('zh', bp10k.UI_10K_STRINGS['zh'])
        self.assertNotIn('renderCompareVisual', js)
        self.assertNotIn('compareSplit', js)
        self.assertIn('requestAnimationFrame(nebulaLoop)', js)

        defined_funcs = set(re.findall(r'\bfunction\s+([A-Za-z_$][\w$]*)\s*\(', js))
        defined_vars = set(re.findall(r'\b(?:const|let|var)\s+([A-Za-z_$][\w$]*)\s*=', js))
        known = defined_funcs | defined_vars | {
            'Array', 'Boolean', 'Date', 'Error', 'Image', 'IntersectionObserver',
            'JSON', 'Math', 'Number', 'Object', 'String', 'URL', 'URLSearchParams',
            'clearTimeout', 'encodeURIComponent', 'fetch', 'parseFloat', 'parseInt',
            'requestAnimationFrame', 'setTimeout', 'if', 'for', 'while', 'switch',
            'catch', 'return', 'typeof', 'function',
        }
        # Every bare call at statement start (not a method call .foo()) must resolve
        for line in js.splitlines():
            stripped = line.strip()
            if stripped.startswith(('/*', '*', '//', 'function ')):
                continue
            m = re.match(r'^([A-Za-z_$][\w$]*)\s*\(', stripped)
            if m:
                ident = m.group(1)
                self.assertIn(ident, known, f'Undefined JS call blocking hydration: {ident}() in {stripped!r}')

    def test_workflow_tracks_10k_files(self) -> None:
        wf_text = (REPO_ROOT / '.github/workflows/pages.yml').read_text(encoding='utf-8')
        for token in (
            '.github/scripts/build_pages_10k.py',
            '.github/scripts/data/milestone_10k.json',
            '.github/scripts/tests/test_build_pages_10k.py',
            '10k/index.html',
            'zh/10k/index.html',
            '10k/milestone.json',
        ):
            self.assertIn(token, wf_text)


if __name__ == '__main__':
    unittest.main()
