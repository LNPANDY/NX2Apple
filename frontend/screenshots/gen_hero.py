# -*- coding: utf-8 -*-
"""README hero feature banner generator (English and Chinese) and optional logos.

    python3 frontend/screenshots/gen_hero.py
    python3 frontend/screenshots/gen_hero.py --with-logos

Renders self-contained HTML with inline base64 font (frontend/fonts/Manrope.ttf) and
compiled app icon (frontend/AppIcon.icon) via headless Google Chrome at 2x scale
(2400x920 for the feature banners). Game profile and language counts are read from the
repository on every run so the artwork stays in sync with the tree.
"""
import argparse
import base64
import html
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
CHROME = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"


def repo_numbers(engine_dir: Path) -> tuple[int, int, int]:
    """Return (total_profiles, switch2_profiles, ui_languages) from the tree."""
    games_dir = engine_dir / 'dm/games'
    if not games_dir.is_dir():
        sys.exit(f'missing {games_dir}: run `python3 tools/engine.py sync` first or pass --engine')
    ids = [d.name for d in games_dir.iterdir() if d.is_dir() and re.fullmatch(r'[0-9A-F]{16}', d.name)]
    sw2 = sum(1 for tid in ids if tid.startswith('0400'))
    l10n_dir = REPO / 'frontend/l10n'
    langs = sum(1 for p in l10n_dir.glob('*.json') if p.is_file()) if l10n_dir.is_dir() else 10
    return len(ids), sw2, langs


TEXT = {
    'en': {
        'out': 'hero-features-en.png',
        'lang': 'en',
        'pill': 'Apple Silicon Native',
        'title': ('Switch games,', 'on iPhone, iPad & Mac'),
        'title_size': 43,
        'lead': 'Not an emulator. No terminal.<br>Build on Mac or Windows in clicks, play natively with Metal.',
        'stats': ['Game profiles', 'Switch 2 titles', 'UI languages'],
        'platforms': 'macOS  \u00b7  Windows  \u00b7  iPhone  \u00b7  iPad',
        'cards': [
            ('01', 'BUILD', 'sky', 'Multi-Engine & Fast Seeds',
             'Switch across nxnative, nxkit, and game-tuned forks. Refresh builds in minutes with zstd seeds.'),
            ('02', 'IOS SHELL', 'emerald', 'Hot-Load & .p12 Signing',
             'Slim shared iOS shell. Push new games over USB or AirDrop and sign on-device without reinstalling.'),
            ('03', 'METAL', 'emerald', 'MetalFX, HDR & ASTC',
             'Optional 60 fps framegen, HDR output, portrait full-screen, and GPU BC-to-ASTC transcoding for A15+.'),
            ('04', 'PLAY', 'sky', 'Zero-JIT Cheats & Console',
             'In-game cheats, live memory scanner, cloud save sync, Activity Log, and full controller console mode.'),
        ],
    },
    'zh': {
        'out': 'hero-features.png',
        'lang': 'zh-CN',
        'pill': 'Apple \u82af\u7247\u539f\u751f\u8fd0\u884c',
        'title': ('Switch \u6e38\u620f\uff0c', '\u539f\u751f\u8fd0\u884c\u4e8e iPhone \u4e0e Mac'),
        'title_size': 40,
        'lead': '\u975e\u6a21\u62df\u5668\uff0c\u65e0\u9700\u547d\u4ee4\u884c<br>Mac / Windows \u70b9\u51e0\u4e0b\u5b8c\u6210\u6784\u5efa\uff0cMetal \u539f\u751f\u6ee1\u5e27\u7545\u73a9',
        'stats': ['\u6b3e\u6e38\u620f\u914d\u7f6e', '\u6b3e Switch 2', '\u79cd\u754c\u9762\u8bed\u8a00'],
        'platforms': 'macOS  \u00b7  Windows  \u00b7  iPhone  \u00b7  iPad',
        'cards': [
            ('01', '\u6784\u5efa\u5f15\u64ce', 'sky', '\u591a\u5f15\u64ce\u4e0e zstd \u5feb\u5237',
             '\u4e00\u952e\u5207\u6362 nxnative\u3001nxkit \u4e0e\u7279\u8c03\u4e13\u7248\uff0czstd \u79cd\u5b50\u7f13\u5b58\u5b9e\u73b0\u5206\u949f\u7ea7\u589e\u91cf\u5237\u65b0'),
            ('02', 'iOS \u58f3\u5e94\u7528', 'emerald', '\u70ed\u52a0\u8f7d\u4e0e .p12 \u7b7e\u540d',
             '\u6570\u5341 MB \u8f7b\u91cf\u5171\u4eab\u58f3\u5e94\u7528\uff0c\u514d\u91cd\u88c5\u63a8\u9001\u65b0\u6e38\u620f\uff0c\u652f\u6301\u4fa7\u8f7d\u8bc1\u4e66\u8bbe\u5907\u7aef\u81ea\u52a8\u7b7e\u540d'),
            ('03', '\u56fe\u5f62\u589e\u5f3a', 'emerald', '\u8865\u5e27 \u00b7 HDR \u00b7 \u7ad6\u6846\u5168\u9762\u5c4f',
             '\u652f\u6301 60 \u5e27\u5149\u6d41\u8865\u5e27\u3001HDR \u8f93\u51fa\u4e0e\u7ad6\u5c4f\u5168\u9762\u5c4f\uff0cGPU \u7eb9\u7406\u8f6c\u7801\u89e3\u9501 A15+ \u673a\u578b'),
            ('04', '\u6e38\u73a9\u4f53\u9a8c', 'sky', '\u96f6 JIT \u91d1\u624b\u6307\u4e0e\u4e3b\u673a\u6a21\u5f0f',
             '\u5c40\u5185\u91d1\u624b\u6307\u3001\u5b9e\u65f6\u5185\u5b58\u641c\u7d22\u4e0e\u5728\u7ebf\u6293\u53d6\uff0c\u914d\u4e91\u5b58\u6863\u540c\u6b65\u3001\u6d3b\u52a8\u65e5\u5fd7\u4e0e\u5168\u624b\u67c4\u754c\u9762'),
        ],
    },
}

BANNER = """<!doctype html>
<html lang="%(lang)s">
<head>
<meta charset="utf-8">
<style>
@font-face { font-family: 'Manrope'; src: url('%(font)s'); font-weight: 200 800; }
* { margin: 0; padding: 0; box-sizing: border-box; }
html, body {
  width: %(w)dpx; height: %(h)dpx; overflow: hidden;
  font-family: 'Manrope', 'PingFang SC', 'Hiragino Sans GB', -apple-system, sans-serif;
  color: #F8FAFC;
  -webkit-font-smoothing: antialiased;
}
.canvas {
  position: relative; width: %(w)dpx; height: %(h)dpx;
  padding: 32px 44px;
  background:
    radial-gradient(640px 420px at 14%% 16%%, rgba(56, 189, 248, 0.20), transparent 66%%),
    radial-gradient(620px 440px at 88%% 86%%, rgba(52, 211, 153, 0.17), transparent 68%%),
    radial-gradient(360px 260px at 56%% 8%%, rgba(165, 180, 252, 0.10), transparent 72%%),
    linear-gradient(150deg, #0B0F17 0%%, #121A27 52%%, #090D14 100%%);
  display: grid;
  grid-template-columns: 506px 1fr;
  gap: 36px;
  align-items: stretch;
}
.dots {
  position: absolute; inset: 0; pointer-events: none;
  background-image: radial-gradient(rgba(255, 255, 255, 0.055) 1px, transparent 1px);
  background-size: 26px 26px;
  mask-image: radial-gradient(ellipse 85%% 85%% at 50%% 50%%, #000 35%%, transparent 100%%);
}
.left {
  position: relative; z-index: 1;
  display: flex; flex-direction: column; justify-content: space-between;
}
.top-bar {
  display: flex; align-items: center; gap: 12px;
}
.brand-pill {
  display: inline-flex; align-items: center; gap: 10px;
  padding: 6px 14px 6px 7px; border-radius: 13px;
  background: rgba(255, 255, 255, 0.065);
  border: 1px solid rgba(255, 255, 255, 0.13);
  box-shadow: inset 0 1px 0 rgba(255, 255, 255, 0.14);
}
.brand-pill img { width: 32px; height: 32px; border-radius: 8px; display: block; }
.brand-name { display: flex; align-items: baseline; gap: 7px; }
.brand-name b { font-size: 18.5px; font-weight: 800; letter-spacing: -0.5px; color: #FFFFFF; }
.brand-name span { font-size: 11px; font-weight: 600; color: rgba(203, 213, 225, 0.62); }
.native-pill {
  font-size: 11.5px; font-weight: 700; letter-spacing: 0.4px;
  color: #6EE7B7; padding: 6px 12px; border-radius: 999px;
  background: rgba(16, 185, 129, 0.13);
  border: 1px solid rgba(110, 231, 183, 0.30);
  white-space: nowrap;
}
.hero-copy { margin-top: 8px; }
h1 {
  font-size: %(title_size)dpx; line-height: 1.12; font-weight: 800;
  letter-spacing: -1.4px; color: #FFFFFF;
}
.accent {
  background: linear-gradient(92deg, #6EE7B7 0%%, #38BDF8 100%%);
  -webkit-background-clip: text; color: transparent;
}
.lead {
  margin-top: 13px; font-size: 15px; line-height: 1.56; font-weight: 500;
  color: rgba(203, 213, 225, 0.80);
}
.bottom-meta { display: flex; flex-direction: column; gap: 12px; }
.stats {
  display: grid; grid-template-columns: repeat(3, 1fr); gap: 10px;
}
.stat {
  padding: 11px 14px 10px; border-radius: 14px;
  background: rgba(255, 255, 255, 0.048);
  border: 1px solid rgba(255, 255, 255, 0.10);
  box-shadow: inset 0 1px 0 rgba(255, 255, 255, 0.10);
}
.stat b {
  display: block; font-size: 27px; font-weight: 800;
  letter-spacing: -0.9px; line-height: 1.05; color: #FFFFFF;
}
.stat span {
  display: flex; align-items: center; gap: 6px; margin-top: 5px;
  font-size: 11px; font-weight: 700; letter-spacing: 0.4px;
  color: rgba(203, 213, 225, 0.72); white-space: nowrap;
}
.stat span::before {
  content: ''; width: 6px; height: 6px; border-radius: 99px;
  background: var(--dot); box-shadow: 0 0 8px var(--dot); flex-shrink: 0;
}
.platforms {
  font-size: 11.5px; font-weight: 700; letter-spacing: 1.2px;
  color: rgba(148, 163, 184, 0.72); padding-left: 2px;
}
.cards {
  position: relative; z-index: 1;
  display: grid; grid-template-columns: 1fr 1fr; grid-template-rows: 1fr 1fr;
  gap: 14px;
}
.card {
  position: relative; padding: 19px 21px 18px; border-radius: 20px;
  display: flex; flex-direction: column; justify-content: flex-start;
  overflow: hidden;
  border: 1px solid rgba(125, 211, 252, 0.22);
  background: linear-gradient(155deg, rgba(56, 189, 248, 0.115) 0%%, rgba(15, 23, 42, 0.62) 100%%);
  box-shadow: 0 18px 36px rgba(0, 0, 0, 0.34), inset 0 1px 0 rgba(255, 255, 255, 0.16);
}
.card.emerald {
  border-color: rgba(110, 231, 183, 0.24);
  background: linear-gradient(155deg, rgba(52, 211, 153, 0.115) 0%%, rgba(15, 23, 42, 0.62) 100%%);
}
.card-head {
  display: flex; align-items: center; justify-content: space-between; gap: 8px;
}
.num {
  display: inline-flex; align-items: center; justify-content: center;
  min-width: 30px; height: 22px; padding: 0 8px; border-radius: 999px;
  font-size: 11px; font-weight: 800; letter-spacing: 0.6px;
  color: #082F49; background: linear-gradient(92deg, #7DD3FC 0%%, #38BDF8 100%%);
}
.card.emerald .num {
  color: #022C22; background: linear-gradient(92deg, #A7F3D0 0%%, #34D399 100%%);
}
.tag {
  font-size: 10.5px; font-weight: 800; letter-spacing: 0.9px;
  color: #7DD3FC; padding: 3px 9px; border-radius: 7px;
  background: rgba(56, 189, 248, 0.14);
  border: 1px solid rgba(125, 211, 252, 0.24);
  white-space: nowrap;
}
.card.emerald .tag {
  color: #6EE7B7;
  background: rgba(16, 185, 129, 0.15);
  border-color: rgba(110, 231, 183, 0.26);
}
.card-body { margin-top: 16px; }
.card h2 {
  font-size: 18px; font-weight: 800; letter-spacing: -0.4px;
  line-height: 1.24; color: #FFFFFF; white-space: nowrap;
}
.card p {
  margin-top: 8px; font-size: 13px; line-height: 1.52; font-weight: 500;
  color: rgba(203, 213, 225, 0.80);
}
</style>
</head>
<body>
<div class="canvas">
  <div class="dots"></div>
  <div class="left">
    <div class="top-bar">
      <div class="brand-pill">
        <img src="%(icon)s" alt="NX2Apple">
        <div class="brand-name"><b>NX2Apple</b><span>by nxnative</span></div>
      </div>
      <div class="native-pill">%(pill)s</div>
    </div>
    <div class="hero-copy">
      <h1>%(t1)s<br><span class="accent">%(t2)s</span></h1>
      <p class="lead">%(lead)s</p>
    </div>
    <div class="bottom-meta">
      <div class="stats">%(stats)s</div>
      <div class="platforms">%(platforms)s</div>
    </div>
  </div>
  <div class="cards">%(cards)s</div>
</div>
</body>
</html>
"""

LOGO = """<!doctype html>
<html>
<head>
<meta charset="utf-8">
<style>
@font-face { font-family: 'Manrope'; src: url('%(font)s'); font-weight: 200 800; }
* { margin: 0; padding: 0; box-sizing: border-box; }
html, body { width: %(w)dpx; height: %(h)dpx; overflow: hidden; background: transparent; }
body {
  font-family: 'Manrope', 'PingFang SC', sans-serif;
  display: flex; align-items: center; justify-content: center;
  -webkit-font-smoothing: antialiased;
}
.mark { display: flex; align-items: center; gap: 18px; }
.mark img { width: 72px; height: 72px; }
.mark b { font-size: 48px; font-weight: 700; letter-spacing: -1.6px; color: %(ink)s; }
.mark i { font-style: normal; font-size: 15px; font-weight: 500; display: block; margin-top: -4px; color: %(sub)s; }
</style>
</head>
<body>
<div class="mark"><img src="%(icon)s"><div><b>NX2Apple</b><i>by nxnative</i></div></div>
</body>
</html>
"""


def file_data_uri(path: Path, mime: str) -> str:
    return f'data:{mime};base64,' + base64.b64encode(path.read_bytes()).decode('ascii')


def app_icon_data_uri() -> str:
    """Compile frontend/AppIcon.icon and return its largest PNG as an inline Data URI."""
    tmp = Path(tempfile.mkdtemp(prefix='nx2apple-icon-'))
    try:
        subprocess.run(
            ['xcrun', 'actool', str(REPO / 'frontend/AppIcon.icon'), '--compile', str(tmp),
             '--platform', 'macosx', '--minimum-deployment-target', '13.0', '--app-icon', 'AppIcon',
             '--output-partial-info-plist', str(tmp / 'partial.plist')],
            check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        subprocess.run(
            ['iconutil', '-c', 'iconset', str(tmp / 'AppIcon.icns'), '-o', str(tmp / 'icon.iconset')],
            check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        pngs = sorted((tmp / 'icon.iconset').glob('*.png'), key=lambda p: p.stat().st_size, reverse=True)
        if not pngs:
            raise RuntimeError('Failed to extract PNG from AppIcon.icon')
        return file_data_uri(pngs[0], 'image/png')
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def render(page: str, out: Path, w: int, h: int) -> None:
    with tempfile.NamedTemporaryFile('w', suffix='.html', delete=False, encoding='utf-8') as f:
        f.write(page)
        html_path = Path(f.name)
    profile_dir = tempfile.mkdtemp(prefix='nx2apple-chrome-')
    out.unlink(missing_ok=True)
    try:
        res = subprocess.run(
            [CHROME, '--headless=new', '--disable-gpu', '--hide-scrollbars',
             '--force-device-scale-factor=2', f'--user-data-dir={profile_dir}',
             '--no-first-run', '--no-default-browser-check',
             '--default-background-color=00000000', f'--window-size={w},{h}',
             f'--screenshot={out}', html_path.as_uri()],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        if res.returncode != 0 and not (out.exists() and out.stat().st_size > 0):
            raise subprocess.CalledProcessError(res.returncode, res.args)
    finally:
        html_path.unlink(missing_ok=True)
        shutil.rmtree(profile_dir, ignore_errors=True)
    try:
        from PIL import Image
        with Image.open(out) as im:
            im.convert('RGB').save(out, format='PNG', optimize=True, compress_level=9)
    except Exception:
        pass
    print('saved', out.relative_to(REPO))


def main() -> int:
    parser = argparse.ArgumentParser(description='Render NX2Apple README hero banners.')
    parser.add_argument('--engine', type=Path, default=REPO / 'engine',
                        help='Path to synced engine/ directory (default: <repo>/engine)')
    parser.add_argument('--with-logos', action='store_true',
                        help='Also regenerate logo-dark.png and logo-light.png')
    args = parser.parse_args()

    if not Path(CHROME).exists():
        sys.exit('needs Google Chrome in /Applications (it renders the HTML)')

    font_uri = file_data_uri(REPO / 'frontend/fonts/Manrope.ttf', 'font/ttf')
    icon_uri = app_icon_data_uri()
    total, sw2, langs = repo_numbers(args.engine)

    w, h = 1200, 424
    nums = [(str(total), '#34D399'), (str(sw2), '#38BDF8'), (str(langs), '#A5B4FC')]
    for lang in TEXT.values():
        stats = ''.join(
            f'<div class="stat" style="--dot:{color}"><b>{val}</b><span>{html.escape(label)}</span></div>'
            for (val, color), label in zip(nums, lang['stats'])
        )
        cards = ''.join(
            f'<div class="card {tone}">'
            f'<div class="card-head"><span class="num">{num}</span><span class="tag">{html.escape(tag)}</span></div>'
            f'<div class="card-body"><h2>{html.escape(title)}</h2><p>{html.escape(desc)}</p></div>'
            f'</div>'
            for num, tag, tone, title, desc in lang['cards']
        )
        page = BANNER % {
            'lang': lang['lang'],
            'font': font_uri,
            'icon': icon_uri,
            'w': w,
            'h': h,
            'pill': html.escape(lang['pill']),
            'title_size': lang['title_size'],
            't1': html.escape(lang['title'][0]),
            't2': html.escape(lang['title'][1]),
            'lead': lang['lead'],
            'stats': stats,
            'platforms': html.escape(lang['platforms']),
            'cards': cards,
        }
        render(page, HERE / lang['out'], w, h)

    if args.with_logos:
        for name, ink, sub in [
            ('logo-dark.png', '#ffffff', 'rgba(255,255,255,.5)'),
            ('logo-light.png', '#0e0e0f', 'rgba(14,14,15,.55)'),
        ]:
            render(LOGO % {'font': font_uri, 'icon': icon_uri, 'w': 420, 'h': 110, 'ink': ink, 'sub': sub},
                   HERE / name, 420, 110)
    return 0


if __name__ == '__main__':
    sys.exit(main())
