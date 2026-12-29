"""Unit tests for .github/scripts/build_pages.py and .github/workflows/pages.yml."""
from __future__ import annotations

from html.parser import HTMLParser
import json
import os
from pathlib import Path
import re
import sys
import tempfile
import tokenize
import unittest
from unittest import mock
import xml.etree.ElementTree as ET

SCRIPTS_DIR = Path(__file__).resolve().parents[1]
REPO_ROOT = Path(__file__).resolve().parents[3]
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

import build_pages as bp  # noqa: E402

FORBIDDEN_SEMICOLONS = (chr(59), chr(0xFF1B), chr(0xFE54), chr(0x037E))
FORBIDDEN_IMAGE_URL_RE = re.compile(r'https?://[^\s"\'<>]+\.(?:jpg|jpeg|png|webp)(?:\b|[?#])', re.I)


class _VisibleTextExtractor(HTMLParser):
    """Extract rendered visible text and meta tags from generated HTML."""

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


def _extract_html_info(html_text: str) -> _VisibleTextExtractor:
    parser = _VisibleTextExtractor()
    parser.feed(html_text)
    parser.close()
    return parser


class BuildPagesRealRepoTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.tmp = tempfile.TemporaryDirectory(prefix='nx-pages-real-')
        cls.out = Path(cls.tmp.name) / 'site'
        cls.catalog = bp.build_site(REPO_ROOT, cls.out, 'https://lnpandy.github.io/NX2Apple')

    @classmethod
    def tearDownClass(cls) -> None:
        cls.tmp.cleanup()

    def test_real_repo_counts_and_files(self) -> None:
        counts = self.catalog['counts']
        self.assertEqual(counts['all'], 754)
        self.assertEqual(counts['switch2'], 82)
        self.assertEqual(counts['ios'], 100)
        self.assertEqual(counts['fps60'], 71)
        self.assertNotIn('featured', counts)

        for rel in ('index.html', 'zh/index.html', 'games.json', 'sitemap.xml', 'robots.txt', '.nojekyll'):
            self.assertTrue((self.out / rel).is_file(), f'Missing {rel}')

        sitemap_raw = (self.out / 'sitemap.xml').read_text(encoding='utf-8')
        for bad in FORBIDDEN_SEMICOLONS:
            self.assertNotIn(bad, sitemap_raw, f'Found semicolon {bad!r} in sitemap.xml')
        sitemap_root = ET.fromstring(sitemap_raw)
        ns = {'sm': 'http://www.sitemaps.org/schemas/sitemap/0.9'}
        locs = [el.text for el in sitemap_root.findall('sm:url/sm:loc', ns)]
        self.assertEqual(
            locs,
            [
                'https://lnpandy.github.io/NX2Apple/',
                'https://lnpandy.github.io/NX2Apple/zh/',
                'https://lnpandy.github.io/NX2Apple/10k/',
                'https://lnpandy.github.io/NX2Apple/zh/10k/',
            ],
        )
        lastmods = [el.text for el in sitemap_root.findall('sm:url/sm:lastmod', ns)]
        self.assertEqual(len(lastmods), 4)
        for lm in lastmods:
            self.assertRegex(lm or '', r'^\d{4}-\d{2}-\d{2}$')

        games_raw = (self.out / 'games.json').read_text(encoding='utf-8')
        games_json = json.loads(games_raw)
        self.assertEqual(games_json['counts']['all'], 754)
        self.assertEqual(len(games_json['games']), 754)
        self.assertEqual(games_json['version'], bp.read_app_version(REPO_ROOT))
        self.assertEqual(games_json['engine_pin'], bp.read_upstream_ref(REPO_ROOT))

        self.assertNotIn('docs/images/', games_raw)
        self.assertNotIn('raw.githubusercontent.com', games_raw)
        self.assertNotIn('prod.keys', games_raw.lower())
        self.assertNotIn('title.keys', games_raw.lower())
        self.assertIsNone(FORBIDDEN_IMAGE_URL_RE.search(games_raw))

        by_id = {g['id']: g for g in games_json['games']}
        self.assertEqual(len(by_id), 754)
        for g in games_json['games']:
            self.assertNotIn('image_url', g)
            self.assertNotIn('featured', g['tags'])
        self.assertIn('ios', by_id['04007EF01F8AE000']['tags'])
        self.assertIn('fps60', by_id['04007EF01F8AE000']['tags'])
        self.assertIn('iPhone', by_id['04007EF01F8AE000']['status_zh'])
        self.assertIn('ios', by_id['040074A01BF12000']['tags'])
        self.assertIn('ios', by_id['0400486024DEC000']['tags'])
        self.assertIn('ios', by_id['0400E95004038001']['tags'])
        self.assertIn('ios', by_id['010049901D704000']['tags'])
        self.assertIn('switch2', by_id['0400DDB020648000']['tags'])
        self.assertIn('fps60', by_id['0400F5802371E000']['tags'])
        self.assertNotIn('ios', by_id['0400380020056000']['tags'])
        self.assertNotIn('ios', by_id['010003F003A34000']['tags'])
        self.assertNotIn('fps60', by_id['0400486024DEC000']['tags'])
        self.assertIn('ios', by_id['01007200201C8000']['tags'])
        self.assertIn('ios', by_id['040091C0232EE000']['tags'])
        self.assertIn('fps60', by_id['040091C0232EE000']['tags'])
        self.assertIn('fps60', by_id['04007EF00011E001']['tags'])
        self.assertIn('fps60', by_id['0400B7C00933A000']['tags'])
        self.assertNotIn('ios', by_id['0400303021AAC000']['tags'])
        self.assertNotIn('ios', by_id['0400F43008C44001']['tags'])
        self.assertNotIn('ios', by_id['040012F028BC2000']['tags'])
        self.assertNotIn('ios', by_id['0400CA902660C000']['tags'])
        self.assertIn('switch2', by_id['040093D0233B0000']['tags'])
        self.assertIn('fps60', by_id['040093D0233B0000']['tags'])
        self.assertNotIn('ios', by_id['040093D0233B0000']['tags'])
        self.assertIn('switch2', by_id['040019A01E2F2001']['tags'])
        self.assertIn('fps60', by_id['040019A01E2F2001']['tags'])
        self.assertNotIn('ios', by_id['040019A01E2F2001']['tags'])
        self.assertIn('fps60', by_id['0400A3A01EE4C000']['tags'])
        self.assertNotIn('ios', by_id['0400A3A01EE4C000']['tags'])
        self.assertIn('switch2', by_id['04008BE0262BC000']['tags'])
        self.assertIn('fps60', by_id['04008BE0262BC000']['tags'])
        self.assertNotIn('ios', by_id['04008BE0262BC000']['tags'])
        self.assertIn('switch2', by_id['0400000000010000']['tags'])
        self.assertIn('fps60', by_id['0400000000010000']['tags'])
        self.assertNotIn('ios', by_id['0400000000010000']['tags'])
        self.assertIn('switch2', by_id['04008150213A2000']['tags'])
        self.assertNotIn('ios', by_id['04008150213A2000']['tags'])
        self.assertIn('href="./10k/"', (self.out / 'index.html').read_text(encoding='utf-8'))
        self.assertIn('href="./10k/"', (self.out / 'zh/index.html').read_text(encoding='utf-8'))
        self.assertFalse(bp.text_confirms_ios('Mac opening and Lumiose Station verified at 60 fps.'))
        self.assertFalse(bp.text_confirms_ios('iOS remains unverified'))
        self.assertTrue(bp.text_confirms_ios('已在iPhone上验证可玩'))

    def test_compliance_hardening_and_zero_semicolons(self) -> None:
        for rel in ('index.html', 'zh/index.html'):
            with self.subTest(page=rel):
                raw = (self.out / rel).read_text(encoding='utf-8')
                info = _extract_html_info(raw)
                visible = ' '.join(info.text_parts)

                self.assertEqual(info.meta_map.get('robots'), 'index, follow')
                self.assertNotIn('googlebot', info.meta_map)
                self.assertNotIn('noindex', raw.lower())
                self.assertEqual(
                    info.meta_map.get('google-site-verification'),
                    'Ylr7-WM7Q1f_P8D5kJn5pV2_B3c36rb0xah3wvXUXOI',
                )

                self.assertNotIn('docs/images/', raw)
                self.assertNotIn('raw.githubusercontent.com', raw)
                self.assertNotIn('cloudflareinsights.com', raw)
                self.assertNotIn('data-cf-beacon', raw)
                self.assertNotIn('featured-section', raw)
                self.assertNotIn('gallery-grid', raw)
                self.assertIsNone(FORBIDDEN_IMAGE_URL_RE.search(raw))
                for img_src in info.images:
                    self.assertTrue(img_src.startswith('data:image/png'), f'Unexpected external image: {img_src}')

                lower_raw = raw.lower()
                self.assertNotIn('prod.keys', lower_raw)
                self.assertNotIn('title.keys', lower_raw)
                self.assertIsNone(re.search(r'\bnsp\b', visible, re.I))
                self.assertIsNone(re.search(r'\bxci\b', visible, re.I))

                for bad in FORBIDDEN_SEMICOLONS:
                    self.assertNotIn(bad, visible, f'Found semicolon {bad!r} in visible text of {rel}')
                    for meta in info.meta_contents:
                        self.assertNotIn(bad, meta, f'Found semicolon {bad!r} in meta of {rel}')

                self.assertIn(bp.MAC_DOWNLOAD_URL, info.links)
                self.assertIn(bp.WIN_DOWNLOAD_URL, info.links)
                self.assertIn(bp.REPO_URL, info.links)
                self.assertIn('The Legend of Zelda: Breath of the Wild', visible)
                self.assertIn('01007EF00011E000', visible)

        zh_info = _extract_html_info((self.out / 'zh/index.html').read_text(encoding='utf-8'))
        zh_visible = ' '.join(zh_info.text_parts)
        self.assertIn('NX2Apple 构建配置兼容性索引', zh_visible)
        self.assertIn('塞尔达传说 旷野之息', zh_visible)
        self.assertIn('下载 macOS 版（Apple 芯片）', zh_visible)
        self.assertIn('下载 Windows 版（x64）', zh_visible)
        self.assertIn('0400 架构', zh_visible)

        en_info = _extract_html_info((self.out / 'index.html').read_text(encoding='utf-8'))
        en_visible = ' '.join(en_info.text_parts)
        self.assertIn('NX2Apple Profile Compatibility Index', en_visible)
        self.assertIn('Download for macOS (Apple Silicon)', en_visible)
        self.assertIn('Download for Windows (x64)', en_visible)
        self.assertIn('0400 Series', en_visible)

        robots = (self.out / 'robots.txt').read_text(encoding='utf-8')
        self.assertIn('Allow: /', robots)
        self.assertIn('Sitemap: https://lnpandy.github.io/NX2Apple/sitemap.xml', robots)
        self.assertEqual(
            robots,
            'User-agent: *\nAllow: /\nSitemap: https://lnpandy.github.io/NX2Apple/sitemap.xml\n',
        )

    def test_python_comments_and_ui_strings_have_no_semicolons(self) -> None:
        for py_path in (SCRIPTS_DIR / 'build_pages.py', Path(__file__).resolve()):
            with py_path.open('rb') as fh:
                for tok in tokenize.tokenize(fh.readline):
                    if tok.type == tokenize.COMMENT:
                        for bad in FORBIDDEN_SEMICOLONS:
                            self.assertNotIn(bad, tok.string, f'{py_path.name}:{tok.start[0]} comment contains {bad!r}')
        for lang, mapping in bp.UI_STRINGS.items():
            for key, val in mapping.items():
                for bad in FORBIDDEN_SEMICOLONS:
                    self.assertNotIn(bad, val, f'UI_STRINGS[{lang}][{key}] contains {bad!r}')


class BuildPagesFixtureAndSecurityTests(unittest.TestCase):
    def _write_fixture_repo(self, root: Path, *, xss_payload: bool = False) -> None:
        (root / 'frontend/Sources/NXModel').mkdir(parents=True)
        (root / 'frontend/Sources/NXModel/AppUpdateStore.swift').write_text(
            'package static ' + 'let appVersion = "9.9.9"\n',
            encoding='utf-8',
        )
        (root / '.upstream-ref').write_text('a' * 40 + '\n', encoding='utf-8')

        evil_name = '<script>alert(1)</script> " onmouseover="alert(2)"' if xss_payload else 'Sample Switch Game'
        evil_note = '<img src=x onerror=alert(3)> 60 fps' + chr(59) + ' Mac & iPhone' if xss_payload else '60 fps'
        evil_href = 'javascript:alert(4)' if xss_payload else 'https://github.com/seedds/nxnative/blob/' + ('a' * 40) + '/dm/games/0100111122220000/README.md'
        evil_img = 'javascript:alert(5)' if xss_payload else 'https://raw.githubusercontent.com/seedds/nxnative/' + ('a' * 40) + '/docs/images/sample.jpg'

        en_md = f"""# Games

<!-- gallery: kept by hand -->
<table>
<tr>
<td align="center" valign="top" width="33%"><img src="{evil_img}" width="256" alt="Test"><br><small><b><a href="{evil_href}">{evil_name}</a></b><br>{evil_note}</small></td>
</tr>
</table>
<!-- end of gallery -->

## Switch 2 games

| Game | Title ID | Upstream says | On this fork |
|---|---|---|---|
| Switch 2 Mac Only | `0400111122220000` | Plays on Mac. No IPA built | Not tried |
| Switch 2 iPhone OK | `0400333344440000` | Plays on Mac (60 fps). No IPA built | Verified on iPhone at 60 fps |

## Profiles

| Game | Title ID | Update required | Status |
|---|---|---|---|
| {evil_name} | `0100111122220000` | 1.0.0 (v65536) | {evil_note} |
| Switch 2 Mac Only | `0400111122220000` | v65536 | Profile present, not verified on a phone |
| Switch 2 iPhone OK | `0400333344440000` | v131072 | **Verified** \u2014 plays on an iPhone at 60 fps |
"""

        zh_md = f"""# 游戏

## Switch 2 游戏

| 游戏 | 标题 ID | 上游的说法 | 本 fork |
|---|---|---|---|
| Switch 2 仅 Mac | `0400111122220000` | 在 Mac 上可玩。没有构建过 IPA | 没有试过 |
| Switch 2 iPhone 可玩 | `0400333344440000` | 在 Mac 上可玩 60 fps。没有构建过 IPA | 已在 iPhone 验证 60 fps |

## Profile 列表

| 游戏 | Title ID | 需要的更新包 | 状态 |
|---|---|---|---|
| 中文测试游戏 | `0100111122220000` | 1.0.0 (v65536) | 有 profile，未在手机上验证 |
| Switch 2 仅 Mac | `0400111122220000` | v65536 | 有 profile，未在手机上验证 |
| Switch 2 iPhone 可玩 | `0400333344440000` | v131072 | **已在 iPhone 验证** \u2014\u2014 60 fps 可玩 |
"""
        (root / 'GAMES.md').write_text(en_md, encoding='utf-8')
        (root / 'GAMES.zh-CN.md').write_text(zh_md, encoding='utf-8')

    def test_xss_escaping_and_image_stripping(self) -> None:
        with tempfile.TemporaryDirectory(prefix='nx-pages-xss-') as tmp:
            root = Path(tmp) / 'repo'
            out = Path(tmp) / 'out'
            root.mkdir()
            self._write_fixture_repo(root, xss_payload=True)

            catalog = bp.build_site(root, out, 'https://example.github.io/NX2Apple')
            by_id = {g['id']: g for g in catalog['games']}
            self.assertIn('switch2', by_id['0400111122220000']['tags'])
            self.assertNotIn('ios', by_id['0400111122220000']['tags'])
            self.assertIn('switch2', by_id['0400333344440000']['tags'])
            self.assertIn('ios', by_id['0400333344440000']['tags'])
            self.assertIn('fps60', by_id['0400333344440000']['tags'])
            for g in catalog['games']:
                self.assertNotIn('image_url', g)

            for rel in ('index.html', 'zh/index.html'):
                raw = (out / rel).read_text(encoding='utf-8')
                self.assertNotIn('<script>alert(1)</script>', raw)
                self.assertNotIn('<img src=x onerror=alert(3)>', raw)
                self.assertNotIn('javascript:alert', raw)
                self.assertNotIn('sample.jpg', raw)
                info = _extract_html_info(raw)
                visible = ' '.join(info.text_parts)
                for bad in FORBIDDEN_SEMICOLONS:
                    self.assertNotIn(bad, visible)
                self.assertIn('&lt;script&gt;alert(1)&lt;/script&gt;', raw)

    def test_workflow_hardening_and_sha_pinning(self) -> None:
        wf_path = REPO_ROOT / '.github/workflows/pages.yml'
        text = wf_path.read_text(encoding='utf-8')
        uses_lines = re.findall(r'uses:\s*([^\n]+)', text)
        self.assertGreaterEqual(len(uses_lines), 5)
        for ref in uses_lines:
            self.assertRegex(
                ref.strip(),
                r'^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+@[0-9a-f]{40}\s+#\s+v\d+',
                f'Action must be pinned to 40-char commit SHA with version comment: {ref}',
            )
        build_block = text.split('  build:')[1].split('  deploy:')[0]
        deploy_block = text.split('  deploy:')[1]
        self.assertNotIn('actions/configure-pages', build_block)
        self.assertIn('include-hidden-files: true', build_block)
        self.assertIn("github.event_name != 'pull_request'", build_block)
        self.assertIn('test -f "$OUT/sitemap.xml"', build_block)
        self.assertIn("'sitemap.xml'", build_block)
        self.assertNotIn("assert not (site / 'sitemap.xml').exists()", build_block)
        self.assertIn('pages: write', deploy_block)
        self.assertIn('id-token: write', deploy_block)
        self.assertIn("github.event_name != 'pull_request'", deploy_block)
        self.assertIn('group: github-pages', deploy_block)
        self.assertIn("steps.pages_check.outputs.ready == 'true'", deploy_block)
        self.assertIn('build_type', deploy_block)
        self.assertIn('PAGES_CF_BEACON_TOKEN', build_block)
        self.assertIn('vars.PAGES_CF_BEACON_TOKEN', build_block)
        self.assertIn('PAGES_GOOGLE_SITE_VERIFICATION', build_block)
        self.assertIn('vars.PAGES_GOOGLE_SITE_VERIFICATION', build_block)

    def test_cf_beacon_token_injection_and_validation(self) -> None:
        with tempfile.TemporaryDirectory(prefix='nx-pages-beacon-') as tmp:
            root = Path(tmp) / 'repo'
            root.mkdir()
            self._write_fixture_repo(root, xss_payload=False)

            out_default = Path(tmp) / 'out-default'
            bp.build_site(root, out_default, 'https://example.github.io/NX2Apple')
            for rel in ('index.html', 'zh/index.html'):
                raw = (out_default / rel).read_text(encoding='utf-8')
                self.assertNotIn('cloudflareinsights.com', raw)
                self.assertNotIn('data-cf-beacon', raw)

            hex_token = '0123456789abcdef0123456789ABCDEF'
            out_hex = Path(tmp) / 'out-hex'
            bp.build_site(root, out_hex, 'https://example.github.io/NX2Apple', cf_beacon_token=f'  {hex_token}  ')
            expected_tag = (
                f'<script defer src="https://static.cloudflareinsights.com/beacon.min.js" '
                f'data-cf-beacon=\'{{"token":"{hex_token}","spa":false}}\'></script>\n</body>'
            )
            for rel in ('index.html', 'zh/index.html'):
                raw = (out_hex / rel).read_text(encoding='utf-8')
                self.assertIn(expected_tag, raw)
                self.assertIn('"spa":false', raw)
                self.assertNotIn('&quot;', raw)
                for bad in FORBIDDEN_SEMICOLONS:
                    self.assertNotIn(bad, expected_tag)

            uuid_token = '01234567-89ab-cdef-0123-456789abcdef'
            out_env = Path(tmp) / 'out-env'
            with mock.patch.dict(os.environ, {'PAGES_CF_BEACON_TOKEN': uuid_token}, clear=False):
                rc = bp.main(['--repo-root', str(root), '--out', str(out_env)])
                self.assertEqual(rc, 0)
            expected_uuid_tag = (
                f'<script defer src="https://static.cloudflareinsights.com/beacon.min.js" '
                f'data-cf-beacon=\'{{"token":"{uuid_token}","spa":false}}\'></script>\n</body>'
            )
            for rel in ('index.html', 'zh/index.html'):
                raw = (out_env / rel).read_text(encoding='utf-8')
                self.assertIn(expected_uuid_tag, raw)

            for bad_token in (
                'bad-token',
                '0' * 31,
                '0' * 36,
                '-' * 36,
                '" onclick="alert(1)',
                '<script>alert(1)</script>',
            ):
                with self.subTest(bad_token=bad_token):
                    with self.assertRaises(ValueError):
                        bp.build_site(root, Path(tmp) / 'out-bad', cf_beacon_token=bad_token)

    def test_google_site_verification_override_and_validation(self) -> None:
        with tempfile.TemporaryDirectory(prefix='nx-pages-gsc-') as tmp:
            root = Path(tmp) / 'repo'
            root.mkdir()
            self._write_fixture_repo(root, xss_payload=False)

            out_default = Path(tmp) / 'out-default'
            with mock.patch.dict(os.environ, {'PAGES_GOOGLE_SITE_VERIFICATION': ''}, clear=False):
                rc = bp.main(['--repo-root', str(root), '--out', str(out_default)])
                self.assertEqual(rc, 0)
            for rel in ('index.html', 'zh/index.html'):
                info = _extract_html_info((out_default / rel).read_text(encoding='utf-8'))
                self.assertEqual(
                    info.meta_map.get('google-site-verification'),
                    bp.DEFAULT_GOOGLE_SITE_VERIFICATION,
                )

            custom_token = 'CustomVerification_Token-0123456789'
            out_env = Path(tmp) / 'out-env'
            with mock.patch.dict(os.environ, {'PAGES_GOOGLE_SITE_VERIFICATION': custom_token}, clear=False):
                rc = bp.main(['--repo-root', str(root), '--out', str(out_env)])
                self.assertEqual(rc, 0)
            for rel in ('index.html', 'zh/index.html'):
                info = _extract_html_info((out_env / rel).read_text(encoding='utf-8'))
                self.assertEqual(info.meta_map.get('google-site-verification'), custom_token)

            out_disabled = Path(tmp) / 'out-disabled'
            bp.build_site(root, out_disabled, 'https://example.github.io/NX2Apple', google_site_verification='')
            for rel in ('index.html', 'zh/index.html'):
                raw = (out_disabled / rel).read_text(encoding='utf-8')
                self.assertNotIn('google-site-verification', raw)

            for bad_token in (
                'short_token',
                'a' * 101,
                'validLengthBut HasSpace_0123',
                'validLengthButHasSemicolon' + chr(59),
                '" onclick="alert(1)00000000',
            ):
                with self.subTest(bad_token=bad_token):
                    with self.assertRaises(ValueError):
                        bp.build_site(root, Path(tmp) / 'out-bad', google_site_verification=bad_token)

    def test_markdown_link_stripping_and_no_orphan_switch2(self) -> None:
        self.assertEqual(
            bp.strip_markdown_inline('See [notes](https://example.com) and **bold** `code`'),
            'See notes and bold code',
        )
        self.assertEqual(
            bp.no_orphan_title("Fire Emblem Fortune's Weave (Switch 2)"),
            "Fire Emblem Fortune's Weave (Switch\u00a02)",
        )

    def test_head_auto_zh_redirect_and_zero_semicolons(self) -> None:
        with tempfile.TemporaryDirectory(prefix='nx-pages-lang-') as tmp:
            root = Path(tmp) / 'repo'
            out = Path(tmp) / 'out'
            root.mkdir()
            self._write_fixture_repo(root, xss_payload=False)

            bp.build_site(root, out, 'https://example.github.io/NX2Apple')
            en_raw = (out / 'index.html').read_text(encoding='utf-8')
            zh_raw = (out / 'zh/index.html').read_text(encoding='utf-8')

            en_head = en_raw.split('<head>', 1)[1].split('</head>', 1)[0]
            zh_head = zh_raw.split('<head>', 1)[1].split('</head>', 1)[0]

            # Head redirect script must sit before styles so redirect precedes first paint and analytics
            self.assertIn("window.location.replace('zh/' + window.location.search + window.location.hash)", en_head)
            self.assertLess(en_head.index("window.location.replace('zh/'"), en_head.index('<style>'))
            self.assertIn("localStorage.getItem('nx_pages_lang')", en_head)
            self.assertIn("localStorage.setItem('nx_pages_lang', 'en')", en_head)
            self.assertIn("params.get('lang')", en_head)
            self.assertIn("explicitLang === 'en'", en_head)
            self.assertIn("saved === 'en'", en_head)
            self.assertIn('navigator.languages', en_head)
            self.assertIn('bot|crawl|spider|slurp|mediapartners', en_head)

            # Standard hreflang links including x-default pointing to English root
            self.assertIn('<link rel="alternate" hreflang="en" href="https://example.github.io/NX2Apple/">', en_head)
            self.assertIn('<link rel="alternate" hreflang="zh-Hans" href="https://example.github.io/NX2Apple/zh/">', en_head)
            self.assertIn('<link rel="alternate" hreflang="x-default" href="https://example.github.io/NX2Apple/">', en_head)

            # Chinese page must never auto-redirect back to English root
            self.assertNotIn('window.location.replace', zh_head)
            self.assertNotIn('nx_pages_lang', zh_head)
            self.assertIn('href="../?lang=en"', zh_raw)
            self.assertIn("localStorage.setItem('nx_pages_lang', 'en')", zh_raw)
            self.assertIn("localStorage.setItem('nx_pages_lang', 'zh')", zh_raw)
            self.assertIn("enParams.set('lang', 'en')", zh_raw)

            # Generated head redirect and bottom JS must contain zero semicolons or em dashes
            head_js = bp.build_head_lang_script()
            bottom_js_en = bp.build_js('en', 'Copied {tid}', 'Showing {shown} of {total}')
            bottom_js_zh = bp.build_js('zh', '已复制 {tid}', '显示 {shown} / {total}')
            for script_text in (head_js, bottom_js_en, bottom_js_zh):
                for bad in FORBIDDEN_SEMICOLONS + ('\u2014',):
                    self.assertNotIn(bad, script_text, f'Forbidden character {bad!r} in generated JS')


if __name__ == '__main__':
    unittest.main()
