#!/usr/bin/env python3
"""Build the bilingual interactive 10,000-Star milestone pages for NX2Apple.

Reads .github/scripts/data/milestone_10k.json using only the Python 3.9+
standard library and emits self-contained Obsidian and Aurora Liquid Glass pages:
  - /10k/index.html       (English milestone showcase)
  - /zh/10k/index.html    (Simplified Chinese milestone showcase)
  - /10k/milestone.json   (Structured milestone data feed)
"""
from __future__ import annotations

import html
import json
import math
from pathlib import Path
import re

import build_pages as bp

MILESTONE_DATA_REL = Path('.github/scripts/data/milestone_10k.json')
DEFAULT_MILESTONE_VIDEO_URL = 'https://github.com/user-attachments/assets/2b431fe0-94ed-4692-81a7-f4023a65a3b0'

EM_DASH = '\u2014'
EN_DASH = '\u2013'

DEFAULT_FALLBACK_DATA: dict[str, object] = {
    'generated_at': '2026-12-14T12:21:00Z',
    'repo': {
        'full_name': 'LNPANDY/NX2Apple',
        'url': 'https://github.com/LNPANDY/NX2Apple',
        'stars': 10154,
        'target_stars': 10000,
        'forks': 1212,
        'commits': 2647,
        'releases_count': 112,
        'desktop_downloads': 300192,
        'mac_downloads': 242956,
        'win_downloads': 57236,
        'latest_version': '1.5.4',
        'upstream_profiles': 621,
        'upstream_repo': 'seedds/nxnative',
        'upstream_url': 'https://github.com/seedds/nxnative',
        'engine_shrink_pct': 60,
        'engine_size_before_mb': 197.7,
        'engine_size_after_mb': 79.1,
        'unpacked_saved_mb': 745,
        'languages_count': 10,
    },
    'star_history': [
        {'date': '2026-10-21', 'stars': 1},
        {'date': '2026-11-05', 'stars': 3601},
        {'date': '2026-11-21', 'stars': 7950},
        {'date': '2026-12-14', 'stars': 10148},
    ],
    'milestones': [
        {
            'id': 'genesis',
            'tag': 'v0.1.0',
            'date': '2026-10-21',
            'stars_at': 1,
            'url': 'https://github.com/LNPANDY/NX2Apple/releases/tag/v0.1.0',
            'title_en': 'First Public Release',
            'title_zh': '首个公开版本启航',
            'desc_en': 'Initial Apple Silicon launcher wrapping upstream native execution.',
            'desc_zh': '初代 Apple Silicon 启动器发布，封装上游原生运行底座。',
            'highlights_en': ['Apple Silicon launcher', 'Automated native build', 'Upstream nxnative base'],
            'highlights_zh': ['Apple Silicon 启动器', '自动化原生构建管线', '基于上游 nxnative 底座'],
        },
        {
            'id': 'road-to-10k',
            'tag': 'v1.5.4',
            'date': '2026-12-06',
            'stars_at': 9353,
            'url': 'https://github.com/LNPANDY/NX2Apple/releases/tag/v1.5.4',
            'title_en': 'Road to 10,000 Stars',
            'title_zh': '冲刺一万颗星',
            'desc_en': 'Built-in virtual Amiibo sync, isolated save profiles, and 10 languages.',
            'desc_zh': '内置虚拟 Amiibo 同步、多人独立存档隔离与 10 国语言支持。',
            'highlights_en': ['Virtual Amiibo sync', 'Isolated save profiles', '10 languages'],
            'highlights_zh': ['虚拟 Amiibo 同步', '多人独立存档隔离', '10 国语言界面'],
        },
    ],
    'contributors': [
        {
            'login': 'v0lumehi',
            'id': 34629096,
            'contributions': 1274,
            'html_url': 'https://github.com/v0lumehi',
            'role_en': 'Maintainer',
            'role_zh': '核心维护者',
        },
        {
            'login': 'LNPANDY',
            'id': 90243050,
            'contributions': 1065,
            'html_url': 'https://github.com/LNPANDY',
            'role_en': 'Founder & Lead',
            'role_zh': '发起人与主维护者',
        },
    ],
}


def clean_10k_text(text: str, *, chinese: bool = False) -> str:
    """Strip semicolons and em/en dashes from visible milestone text."""
    out = bp.clean_visible_text(text, chinese=chinese)
    out = out.replace(EM_DASH, ' · ').replace(EN_DASH, '-')
    out = re.sub(r'[ \t]{2,}', ' ', out)
    return out.strip()


def sanitize_milestone_payload(raw: dict[str, object]) -> dict[str, object]:
    """Validate and sanitize milestone JSON fields for safe static publishing."""
    repo_in = dict(raw.get('repo') or {})  # type: ignore[arg-type]
    repo = {
        'full_name': clean_10k_text(str(repo_in.get('full_name', 'LNPANDY/NX2Apple'))),
        'url': bp.safe_http_url(str(repo_in.get('url', bp.REPO_URL))) or bp.REPO_URL,
        'stars': max(0, int(repo_in.get('stars', 0))),
        'target_stars': max(1, int(repo_in.get('target_stars', 10000))),
        'forks': max(0, int(repo_in.get('forks', 0))),
        'commits': max(0, int(repo_in.get('commits', 0))),
        'releases_count': max(0, int(repo_in.get('releases_count', 0))),
        'desktop_downloads': max(0, int(repo_in.get('desktop_downloads', 0))),
        'mac_downloads': max(0, int(repo_in.get('mac_downloads', 0))),
        'win_downloads': max(0, int(repo_in.get('win_downloads', 0))),
        'latest_version': clean_10k_text(str(repo_in.get('latest_version', '1.5.4'))),
        'upstream_profiles': max(0, int(repo_in.get('upstream_profiles', 621))),
        'upstream_repo': clean_10k_text(str(repo_in.get('upstream_repo', 'seedds/nxnative'))),
        'upstream_url': bp.safe_http_url(str(repo_in.get('upstream_url', 'https://github.com/seedds/nxnative')))
        or 'https://github.com/seedds/nxnative',
        'engine_shrink_pct': max(0, int(repo_in.get('engine_shrink_pct', 60))),
        'engine_size_before_mb': float(repo_in.get('engine_size_before_mb', 197.7)),
        'engine_size_after_mb': float(repo_in.get('engine_size_after_mb', 79.1)),
        'unpacked_saved_mb': max(0, int(repo_in.get('unpacked_saved_mb', 745))),
        'languages_count': max(1, int(repo_in.get('languages_count', 10))),
    }

    history: list[dict[str, object]] = []
    for item in list(raw.get('star_history') or []):  # type: ignore[arg-type]
        if not isinstance(item, dict):
            continue
        date_s = clean_10k_text(str(item.get('date', '')))
        stars_n = max(0, int(item.get('stars', 0)))
        if date_s:
            history.append({'date': date_s, 'stars': stars_n})
    if not history:
        history = [{'date': '2026-12-07', 'stars': repo['stars']}]

    milestones: list[dict[str, object]] = []
    for item in list(raw.get('milestones') or []):  # type: ignore[arg-type]
        if not isinstance(item, dict):
            continue
        m_url = bp.safe_http_url(str(item.get('url', ''))) or bp.RELEASES_URL
        milestones.append(
            {
                'id': clean_10k_text(str(item.get('id', ''))),
                'tag': clean_10k_text(str(item.get('tag', ''))),
                'date': clean_10k_text(str(item.get('date', ''))),
                'stars_at': max(0, int(item.get('stars_at', 0))),
                'url': m_url,
                'title_en': clean_10k_text(str(item.get('title_en', '')), chinese=False),
                'title_zh': clean_10k_text(str(item.get('title_zh', '')), chinese=True),
                'desc_en': clean_10k_text(str(item.get('desc_en', '')), chinese=False),
                'desc_zh': clean_10k_text(str(item.get('desc_zh', '')), chinese=True),
                'highlights_en': [
                    clean_10k_text(str(h), chinese=False) for h in list(item.get('highlights_en') or [])
                ],
                'highlights_zh': [
                    clean_10k_text(str(h), chinese=True) for h in list(item.get('highlights_zh') or [])
                ],
            }
        )

    contributors: list[dict[str, object]] = []
    for item in list(raw.get('contributors') or []):  # type: ignore[arg-type]
        if not isinstance(item, dict):
            continue
        login = clean_10k_text(str(item.get('login', '')))
        if not login:
            continue
        c_url = bp.safe_http_url(str(item.get('html_url', ''))) or f'https://github.com/{login}'
        role_en = clean_10k_text(str(item.get('role_en', 'Community Contributor')), chinese=False)
        role_zh = clean_10k_text(str(item.get('role_zh', '社区贡献者')), chinese=True)
        if login.lower() == 'seedds':
            role_en = 'Upstream Engine Author'
            role_zh = '上游引擎作者'
        contributors.append(
            {
                'login': login,
                'id': max(1, int(item.get('id', 1))),
                'contributions': max(1, int(item.get('contributions', 1))),
                'html_url': c_url,
                'role_en': role_en,
                'role_zh': role_zh,
            }
        )

    return {
        'generated_at': clean_10k_text(str(raw.get('generated_at', '2026-12-07T00:00:00Z'))),
        'repo': repo,
        'star_history': history,
        'milestones': milestones,
        'contributors': contributors,
    }


def load_milestone_data(repo_root: Path) -> dict[str, object]:
    """Load milestone_10k.json from repo_root, falling back to bundled script data."""
    candidates = (
        repo_root / MILESTONE_DATA_REL,
        Path(__file__).resolve().parent / 'data/milestone_10k.json',
    )
    for path in candidates:
        if path.is_file():
            raw = json.loads(path.read_text(encoding='utf-8'))
            return sanitize_milestone_payload(raw)
    return sanitize_milestone_payload(DEFAULT_FALLBACK_DATA)


def format_compact_k(num: int) -> str:
    if num >= 1000:
        return f'{num // 1000}K+'
    return str(num)


def format_comma(num: int) -> str:
    return f'{num:,}'


UI_10K_STRINGS: dict[str, dict[str, str]] = {
    'en': {
        'html_lang': 'en',
        'page_title': 'NX2Apple 10,000 Stars Milestone',
        'meta_desc': 'Interactive 10,000-Star milestone chronicle for NX2Apple: real star growth timeline, 3D contributor nebula, engineering milestones, and pioneer card studio.',
        'brand_sub': '10K Milestone',
        'nav_portal': 'Compatibility Index',
        'nav_timeline': 'Timeline',
        'nav_nebula': 'Nebula',
        'nav_studio': 'Card Studio',
        'lang_en': 'EN',
        'lang_zh': '中文',
        'star_cta': 'Star on GitHub',
        'hero_title_sprint': 'Road to 10,000 Stars.',
        'hero_title_celebrate': '10,000 Stars. One Independent Repo.',
        'hero_lead_sprint': 'Native Apple Silicon and Metal execution without emulator overhead, shaped by contributors across macOS, Windows, iPhone and iPad.',
        'hero_lead_celebrate': 'One repository, ten thousand stars, and zero emulator overhead across macOS, Windows, iPhone and iPad. Thank you to every builder and tester.',
        'toggle_to_celebrate': 'Preview 10K Celebration',
        'toggle_to_sprint': 'View Live Sprint',
        'badge_sprint_status': 'Live Sprint',
        'badge_celebrate_status': 'Milestone Reached',
        'badge_to_go': '{left} to go',
        'badge_reached_sub': 'One Repo · Independent Milestone',
        'hero_pill_1': 'Native Metal · Zero Emulator',
        'hero_pill_2': 'macOS · Windows · iPhone · iPad',
        'hero_pill_3': 'Open-Source Pipeline',
        'metric_stars': 'GitHub Stars',
        'metric_downloads': 'Desktop Downloads',
        'metric_commits': 'Commits',
        'metric_forks': 'Forks',
        'metric_languages': 'Languages',
        'timeline_heading': 'Growth Timeline',
        'timeline_lead': 'Real stargazer velocity paired with six major architecture releases from v0.1.0 to v1.5.4.',
        'timeline_curve_title': 'Verified Stargazer Trajectory',
        'timeline_open_release': 'View Release',
        'timeline_stars_label': '{stars} stars',
        'nebula_heading': '3D Contributor Nebula',
        'nebula_lead': 'Every bright star marks a real human contributor on a Fibonacci sphere, surrounded by deep-space starlight for the community. Drag horizontally to orbit or search by GitHub handle.',
        'nebula_search_placeholder': 'Search contributor GitHub ID...',
        'nebula_zoom_in': 'Zoom in',
        'nebula_zoom_out': 'Zoom out',
        'nebula_reset': 'Reset view',
        'nebula_commits_label': 'Commits',
        'nebula_orbit_label': 'Community',
        'nebula_profile_cta': 'Open GitHub Profile',
        'nebula_drag_hint': 'Drag to rotate · Click any star to focus',
        'nebula_no_match': 'No matching contributor found',
        'bento_heading': 'Engineering Craft',
        'bento_lead': 'Measured engineering progress across package size, cross-platform builds, desktop distribution and upstream collaboration.',
        'bento_a_title': '60% Smaller Engine Footprint',
        'bento_a_desc': 'Trimmed engine archives from {before} MB down to {after} MB, reclaiming ~{saved} MB of local storage after extraction.',
        'bento_a_before': 'Before',
        'bento_a_after': 'Now (-{pct}%)',
        'bento_a_saved': '~{saved} MB saved unpacked',
        'bento_b_title': 'Four-Platform Native Workflow',
        'bento_b_desc': 'Build on macOS or Windows, then run natively on iPhone, iPad and Mac with Metal acceleration.',
        'bento_b_node_1': 'macOS & Windows Builders',
        'bento_b_node_2': 'iPhone · iPad · Mac Metal',
        'bento_b_f1': '10s Shared Shell Fast Refresh',
        'bento_b_f2': 'In-Game Virtual Controller',
        'bento_b_f3': 'Built-In Virtual Amiibo Library',
        'bento_b_f4': 'Isolated Multi-Player Saves',
        'bento_c_title': 'Real Desktop Distribution',
        'bento_c_desc': 'Verified cumulative desktop launcher downloads across GitHub Releases for Apple Silicon and Windows x64.',
        'bento_c_mac': 'macOS (Apple Silicon)',
        'bento_c_win': 'Windows (x64)',
        'bento_d_title': 'Built on Upstream Excellence',
        'bento_d_desc': 'Powered by {profiles} upstream compatibility profiles from seedds/nxnative. Explore the full searchable matrix in our bilingual portal.',
        'bento_d_profiles': '{profiles} Upstream Profiles',
        'bento_d_portal_cta': 'Open Compatibility Index',
        'bento_d_upstream_cta': 'Visit seedds/nxnative',
        'studio_heading': '10K Pioneer Card Studio',
        'studio_lead': 'Enter any GitHub username without signing in to mint an offline high-resolution keepsake card for X or Xiaohongshu.',
        'studio_input_label': 'GitHub Username',
        'studio_input_placeholder': 'Enter GitHub handle (e.g. LNPANDY)',
        'studio_ratio_label': 'Aspect Ratio',
        'studio_ratio_169': '16:9 · X Landscape (1600x900)',
        'studio_ratio_34': '3:4 · Vertical Card (1200x1600)',
        'studio_generate': 'Render Card',
        'studio_download': 'Save HD PNG',
        'studio_copy': 'Copy Share Text',
        'studio_badge_core': 'CORE CONTRIBUTOR',
        'studio_badge_pioneer': '10K PIONEER',
        'studio_status_core': 'Matched verified contributor · {commits} commits',
        'studio_status_pioneer': 'Assigned deterministic stamp · Pioneer #{num}',
        'studio_copied': 'Share text copied',
        'studio_saved': 'HD PNG card downloaded',
        'studio_share_text': 'Celebrating 10,000 Stars on NX2Apple ({tag})! Native Metal workflow across Mac, Windows, iPhone and iPad: https://lnpandy.github.io/NX2Apple/10k/',
        'footer_back': 'Back to Compatibility Index',
        'footer_notice': 'Independent open-source build frontend. No game files, firmware or cryptographic keys are distributed or hosted.',
    },
    'zh': {
        'html_lang': 'zh-CN',
        'page_title': 'NX2Apple 一万颗星里程碑',
        'meta_desc': 'NX2Apple 万星交互式纪念页：真实 Star 增长时间轴、3D 深空贡献者星云、硬核工程进化面板与离线万星纪念卡工作室。',
        'brand_sub': '万星里程碑',
        'nav_portal': '兼容检索门户',
        'nav_timeline': '增长时间轴',
        'nav_nebula': '贡献者星云',
        'nav_studio': '纪念卡工作室',
        'lang_en': 'EN',
        'lang_zh': '中文',
        'star_cta': 'Star 支持项目',
        'hero_title_sprint': '冲刺 10,000 颗星。',
        'hero_title_celebrate': '10,000 ★ · 开源里程碑。',
        'hero_lead_sprint': '原生 Apple Silicon 与 Metal 零模拟器开销管线，由跨 macOS、Windows、iPhone 与 iPad 的社区同行者共同铸就。',
        'hero_lead_celebrate': '一个仓库，一万颗星，横跨 macOS、Windows、iPhone 与 iPad 的原生 Metal 体验。感谢每一位开发者与测试者。',
        'toggle_to_celebrate': '预览万星庆典完全体',
        'toggle_to_sprint': '切回实时冲刺态',
        'badge_sprint_status': '实时冲刺中',
        'badge_celebrate_status': '里程碑达成',
        'badge_to_go': '距离万星还差 {left} 颗',
        'badge_reached_sub': '一个仓库 · 独立开源里程碑',
        'hero_pill_1': '原生 Metal · 零模拟器开销',
        'hero_pill_2': 'macOS · Windows · iPhone · iPad',
        'hero_pill_3': '独立开源构建管线',
        'metric_stars': 'GitHub Stars',
        'metric_downloads': '桌面端累计下载',
        'metric_commits': '累计提交',
        'metric_forks': '社区复刻',
        'metric_languages': '支持语言',
        'timeline_heading': '星数增长时间轴',
        'timeline_lead': '来自真实 Stargazer 记录的增长曲线，与从 v0.1.0 到 v1.5.4 的六次关键架构跃迁一一对应。',
        'timeline_curve_title': '真实 Star 增长轨迹',
        'timeline_open_release': '查看发行说明',
        'timeline_stars_label': '{stars} 颗星',
        'nebula_heading': '3D 贡献者星云',
        'nebula_lead': '每一颗亮星都对应一位真实人类贡献者，分布在斐波那契 3D 球面之上，周围环绕着代表全体 Star 用户的深空星海。横向拖动即可自由旋转，或直接搜索 GitHub ID 点亮。',
        'nebula_search_placeholder': '搜索贡献者 GitHub ID...',
        'nebula_zoom_in': '放大',
        'nebula_zoom_out': '缩小',
        'nebula_reset': '重置视角',
        'nebula_commits_label': '贡献提交',
        'nebula_orbit_label': '开源角色',
        'nebula_profile_cta': '访问 GitHub 主页',
        'nebula_drag_hint': '拖动旋转星云 · 点击任意亮星聚焦名片',
        'nebula_no_match': '未找到匹配的贡献者',
        'bento_heading': '硬核工程与生态底座',
        'bento_lead': '不堆砌虚标数字，用可复现的包体瘦身、全链路原生构建、真实下载分发与上游协作说话。',
        'bento_a_title': '引擎包体瘦身 60%',
        'bento_a_desc': '引擎归档体积从 {before} MB 压降至 {after} MB，单包解压后可节省约 {saved} MB 本地存储空间。',
        'bento_a_before': '优化前',
        'bento_a_after': '当前 (-{pct}%)',
        'bento_a_saved': '解压立省约 {saved} MB',
        'bento_b_title': '四端全链路原生工作流',
        'bento_b_desc': '在 macOS 或 Windows 一键构建，直达 iPhone、iPad 与 Mac 原生 Metal 畅玩体验。',
        'bento_b_node_1': 'macOS 与 Windows 构建端',
        'bento_b_node_2': 'iPhone · iPad · Mac 原生 Metal',
        'bento_b_f1': '共享壳 10 秒极速快刷',
        'bento_b_f2': '局内虚拟手柄与实时调参',
        'bento_b_f3': '内置虚拟 Amiibo 数据同步',
        'bento_b_f4': '多人独立存档位隔离',
        'bento_c_title': '真实桌面端分发规模',
        'bento_c_desc': '统计自 GitHub Releases 的 macOS Apple Silicon 与 Windows x64 启动器累计真实下载量。',
        'bento_c_mac': 'macOS (Apple 芯片)',
        'bento_c_win': 'Windows (x64)',
        'bento_d_title': '致敬上游引擎基石',
        'bento_d_desc': '底层兼容配置由上游 seedds/nxnative 提供（收录 {profiles} 个上游配置）。欢迎前往官方双语检索门户按名称与 Title ID 实时查询。',
        'bento_d_profiles': '{profiles} 个上游配置',
        'bento_d_portal_cta': '前往兼容检索门户',
        'bento_d_upstream_cta': '访问 seedds/nxnative',
        'studio_heading': '生成我的万星纪念卡',
        'studio_lead': '无需登录，输入任意 GitHub 用户名即可在浏览器本地离线生成高清纪念海报，一键保存分享至 X 或小红书。',
        'studio_input_label': 'GitHub 用户名',
        'studio_input_placeholder': '输入你的 GitHub ID（例如 LNPANDY）',
        'studio_ratio_label': '选择海报画幅',
        'studio_ratio_169': '16:9 · X 横版 (1600x900)',
        'studio_ratio_34': '3:4 · 小红书竖版 (1200x1600)',
        'studio_generate': '刷新纪念卡',
        'studio_download': '保存高清 PNG',
        'studio_copy': '复制分享文案',
        'studio_badge_core': 'CORE CONTRIBUTOR',
        'studio_badge_pioneer': '10K PIONEER',
        'studio_status_core': '已命中真实贡献者 · {commits} 次提交',
        'studio_status_pioneer': '已签发专属星标印章 · Pioneer #{num}',
        'studio_copied': '分享文案已复制',
        'studio_saved': '高清 PNG 纪念卡已保存',
        'studio_share_text': '见证 NX2Apple 突破 10,000 Stars（{tag}）！跨 Mac、Windows、iPhone 与 iPad 的原生 Metal 开源体验：https://lnpandy.github.io/NX2Apple/zh/10k/',
        'footer_back': '返回兼容检索门户',
        'footer_notice': '独立开源构建前端 · 不分发或托管任何游戏文件、固件与加密密钥',
    },
}


def build_head_lang_script_10k() -> str:
    """Return early head redirect script for Chinese browsers on /10k/ with zero semicolons."""
    return (
        '(function () {\n'
        '  try {\n'
        '    const params = new URLSearchParams(window.location.search)\n'
        "    const explicitLang = params.get('lang')\n"
        "    let saved = ''\n"
        '    try {\n'
        "      saved = localStorage.getItem('nx_pages_lang') || ''\n"
        '    } catch (_) {}\n'
        "    if (explicitLang === 'en') {\n"
        '      try {\n'
        "        localStorage.setItem('nx_pages_lang', 'en')\n"
        '      } catch (_) {}\n'
        "      params.delete('lang')\n"
        '      const qs = params.toString()\n'
        "      const cleanUrl = window.location.pathname + (qs ? '?' + qs : '') + window.location.hash\n"
        "      window.history.replaceState(null, '', cleanUrl)\n"
        '      return\n'
        '    }\n'
        "    if (saved === 'en') return\n"
        "    const ua = navigator.userAgent || ''\n"
        '    if (/bot|crawl|spider|slurp|mediapartners/i.test(ua)) return\n'
        "    const langs = (navigator.languages && navigator.languages.length) ? navigator.languages : [navigator.language || '']\n"
        "    const primary = String(langs[0] || '').trim()\n"
        '    if (/^zh(?:$|[-_])/i.test(primary)) {\n'
        "      window.location.replace('../zh/10k/' + window.location.search + window.location.hash)\n"
        '    }\n'
        '  } catch (_) {}\n'
        '})()'
    )


def build_css_10k() -> str:
    """Return Obsidian & Aurora Liquid Glass CSS for /10k and /zh/10k."""
    return """
:root {
  --bg-deep: #050608;
  --bg-elev: #0B0E14;
  --glass: rgba(13, 17, 25, 0.74);
  --glass-strong: rgba(16, 21, 31, 0.88);
  --glass-soft: rgba(255, 255, 255, 0.035);
  --border: rgba(255, 255, 255, 0.09);
  --border-hi: rgba(255, 255, 255, 0.20);
  --text: rgba(248, 250, 252, 0.96);
  --text-secondary: rgba(203, 213, 225, 0.78);
  --text-muted: rgba(148, 163, 184, 0.74);
  --aurora: #38BDF8;
  --teal: #2DD4BF;
  --gold: #F5C451;
  --gold-hi: #FDE68A;
  --gold-on: #090B10;
  --radius-xl: 24px;
  --radius-lg: 18px;
  --radius-md: 13px;
  --radius-pill: 999px;
  --mono: 'JetBrains Mono', 'SF Mono', ui-monospace, Menlo, Consolas, monospace;
  --sans: -apple-system, BlinkMacSystemFont, 'SF Pro Display', 'Inter', 'PingFang SC', 'Hiragino Sans GB', 'Microsoft YaHei', system-ui, sans-serif;
}
* { box-sizing: border-box; margin: 0; padding: 0; }
html {
  scroll-behavior: smooth;
  color-scheme: dark;
  max-width: 100%;
  overflow-x: clip;
  scrollbar-color: rgba(148, 163, 184, 0.35) #050608;
  scrollbar-width: thin;
}
::selection { background: rgba(56, 189, 248, 0.28); color: #F8FAFC; }
body[data-mode="celebrate"] ::selection { background: rgba(245, 196, 81, 0.32); color: #FFFBEB; }
::-webkit-scrollbar { width: 9px; height: 9px; }
::-webkit-scrollbar-track { background: #050608; }
::-webkit-scrollbar-thumb { background: rgba(148, 163, 184, 0.26); border-radius: 999px; border: 2px solid #050608; }
::-webkit-scrollbar-thumb:hover { background: rgba(148, 163, 184, 0.44); }

body {
  min-height: 100vh;
  max-width: 100%;
  overflow-x: clip;
  background-color: var(--bg-deep);
  background-image:
    radial-gradient(980px 560px at 14% -6%, rgba(56, 189, 248, 0.11), transparent 64%),
    radial-gradient(840px 500px at 88% 4%, rgba(45, 212, 191, 0.08), transparent 64%),
    radial-gradient(900px 620px at 50% 42%, rgba(11, 14, 20, 0.94), transparent 72%),
    linear-gradient(180deg, #050608 0%, #090C12 45%, #0B0E14 100%);
  color: var(--text);
  font-family: var(--sans);
  line-height: 1.55;
  -webkit-font-smoothing: antialiased;
  caret-color: var(--aurora);
  transition: background-color 420ms ease;
}
body[data-mode="celebrate"] {
  background-image:
    radial-gradient(1040px 580px at 16% -4%, rgba(245, 196, 81, 0.13), transparent 64%),
    radial-gradient(860px 520px at 86% 2%, rgba(56, 189, 248, 0.10), transparent 64%),
    radial-gradient(900px 620px at 50% 44%, rgba(12, 15, 22, 0.94), transparent 72%),
    linear-gradient(180deg, #050608 0%, #0A0D13 48%, #0B0E14 100%);
  caret-color: var(--gold);
}
a { color: inherit; text-decoration: none; text-underline-offset: 4px; }
button { font: inherit; color: inherit; cursor: pointer; background: none; border: none; }
input { font: inherit; color: inherit; }
:focus-visible { outline: 2px solid var(--aurora); outline-offset: 3px; border-radius: 6px; }
body[data-mode="celebrate"] :focus-visible { outline-color: var(--gold); }
.tabular { font-family: var(--mono); font-variant-numeric: tabular-nums; }
.wrap { width: 100%; max-width: 1220px; margin: 0 auto; padding: 0 24px; }

.glass-panel {
  background: var(--glass);
  border: 1px solid var(--border);
  box-shadow: 0 24px 56px rgba(0, 0, 0, 0.52), inset 0 1px 0 rgba(255, 255, 255, 0.09);
  backdrop-filter: blur(20px) saturate(135%);
  -webkit-backdrop-filter: blur(20px) saturate(135%);
}

/* Sticky Navigation */
.topbar {
  position: sticky; top: 0; z-index: 50;
  background: rgba(5, 6, 8, 0.80);
  backdrop-filter: blur(22px) saturate(150%);
  -webkit-backdrop-filter: blur(22px) saturate(150%);
  border-bottom: 1px solid rgba(255, 255, 255, 0.08);
}
.topbar-inner {
  display: flex; align-items: center; justify-content: space-between;
  gap: 14px; min-height: 64px;
}
.brand { display: flex; align-items: center; gap: 11px; flex-shrink: 0; }
.brand-icon {
  width: 34px; height: 34px; border-radius: 9px;
  border: 1px solid rgba(255, 255, 255, 0.16);
  box-shadow: 0 6px 18px rgba(0, 0, 0, 0.55);
  object-fit: cover;
}
.brand-fallback {
  width: 34px; height: 34px; border-radius: 9px;
  background: linear-gradient(150deg, #161C28, #0A0D13);
  border: 1px solid rgba(56, 189, 248, 0.34);
  display: grid; place-items: center; font-weight: 800; font-size: 13px; color: var(--aurora);
}
.brand-text b { display: block; font-size: 15.5px; font-weight: 800; letter-spacing: -0.02em; }
.brand-text span { display: block; font-size: 11px; color: var(--text-muted); margin-top: -2px; }

.top-nav { display: flex; align-items: center; gap: 6px; }
.nav-link {
  padding: 7px 12px; border-radius: var(--radius-pill);
  font-size: 13px; font-weight: 600; color: var(--text-secondary);
  transition: color 150ms ease, background 150ms ease;
  white-space: nowrap;
}
.nav-link:hover { color: var(--text); background: rgba(255, 255, 255, 0.06); }
.nav-link.portal-link {
  border: 1px solid rgba(255, 255, 255, 0.10);
  background: rgba(255, 255, 255, 0.03);
}
.top-actions { display: flex; align-items: center; gap: 10px; }

.lang-switch {
  display: inline-flex; align-items: center; padding: 3px;
  border-radius: var(--radius-pill);
  background: rgba(255, 255, 255, 0.05);
  border: 1px solid var(--border);
}
.lang-btn {
  padding: 5px 11px; border-radius: var(--radius-pill);
  font-size: 12px; font-weight: 700; color: var(--text-secondary);
  transition: background 150ms ease, color 150ms ease;
}
.lang-btn.active { background: #F8FAFC; color: #050608; }

.star-btn {
  display: inline-flex; align-items: center; gap: 7px;
  padding: 7px 14px; border-radius: var(--radius-pill);
  background: rgba(245, 196, 81, 0.11);
  border: 1px solid rgba(245, 196, 81, 0.34);
  font-size: 13px; font-weight: 700; color: var(--gold-hi);
  transition: transform 150ms ease, border-color 150ms ease, background 150ms ease;
  white-space: nowrap;
}
.star-btn:hover { transform: translateY(-1px); border-color: var(--gold); background: rgba(245, 196, 81, 0.18); }
.star-btn svg { width: 15px; height: 15px; fill: var(--gold); flex-shrink: 0; }
.star-pill-val {
  padding: 1px 7px; border-radius: var(--radius-pill);
  background: rgba(5, 6, 8, 0.55); color: #FFFBEB;
  font-family: var(--mono); font-size: 11px; font-weight: 700;
}

/* Hero Section */
.hero { padding: 72px 0 42px; position: relative; }
.hero-top {
  display: grid; grid-template-columns: minmax(0, 1.16fr) minmax(0, 0.84fr);
  gap: 36px; align-items: center; margin-bottom: 44px;
}
.hero-copy { display: flex; flex-direction: column; gap: 20px; min-width: 0; }
.hero-title {
  font-size: clamp(38px, 5.2vw, 64px);
  font-weight: 800; line-height: 1.05; letter-spacing: -0.036em;
  text-wrap: balance; color: #F8FAFC;
}
body[data-mode="celebrate"] .hero-title-accent { color: var(--gold); }
.hero-title-accent { color: var(--aurora); transition: color 280ms ease; }
.hero-lead {
  font-size: clamp(15.5px, 1.38vw, 18px);
  color: var(--text-secondary); max-width: 56ch; line-height: 1.66;
}
.hero-pills { display: flex; flex-wrap: wrap; gap: 8px; }
.hero-pill-item {
  padding: 6px 12px; border-radius: var(--radius-pill);
  background: rgba(255, 255, 255, 0.04); border: 1px solid rgba(255, 255, 255, 0.09);
  font-size: 12px; font-weight: 600; color: var(--text-secondary);
}
.hero-controls { display: flex; flex-wrap: wrap; align-items: center; gap: 12px; margin-top: 6px; }

.mode-toggle-btn {
  display: inline-flex; align-items: center; gap: 9px;
  min-height: 46px; padding: 10px 20px; border-radius: var(--radius-pill);
  background: linear-gradient(180deg, rgba(245, 196, 81, 0.22), rgba(245, 196, 81, 0.11));
  border: 1px solid rgba(245, 196, 81, 0.48);
  color: var(--gold-hi); font-size: 14px; font-weight: 700;
  box-shadow: 0 10px 28px rgba(245, 196, 81, 0.14), inset 0 1px 0 rgba(255, 255, 255, 0.18);
  transition: transform 160ms ease, border-color 160ms ease, background 160ms ease;
}
.mode-toggle-btn:hover { transform: translateY(-1px); border-color: var(--gold-hi); background: rgba(245, 196, 81, 0.26); }
body[data-mode="celebrate"] .mode-toggle-btn {
  background: rgba(56, 189, 248, 0.13);
  border-color: rgba(56, 189, 248, 0.42);
  color: #BAE6FD;
  box-shadow: 0 10px 24px rgba(56, 189, 248, 0.12), inset 0 1px 0 rgba(255, 255, 255, 0.12);
}
.mode-toggle-btn svg { width: 16px; height: 16px; flex-shrink: 0; }

.ghost-cta {
  display: inline-flex; align-items: center; gap: 8px;
  min-height: 46px; padding: 10px 18px; border-radius: var(--radius-pill);
  background: rgba(255, 255, 255, 0.05);
  border: 1px solid var(--border-hi);
  color: var(--text); font-size: 13.5px; font-weight: 600;
  transition: transform 160ms ease, border-color 160ms ease, background 160ms ease;
}
.ghost-cta:hover { transform: translateY(-1px); background: rgba(255, 255, 255, 0.09); border-color: rgba(255, 255, 255, 0.34); }
.ghost-cta svg { width: 15px; height: 15px; flex-shrink: 0; }

/* 3D Liquid Glass Crest */
.crest-stage {
  perspective: 1100px;
  display: flex; justify-content: center; align-items: center;
  position: relative;
}
.crest-card {
  position: relative; width: 100%; max-width: 410px;
  padding: 26px 26px 24px; border-radius: 26px;
  background: linear-gradient(155deg, rgba(18, 24, 36, 0.88), rgba(8, 11, 16, 0.94));
  border: 1px solid rgba(255, 255, 255, 0.12);
  box-shadow: 0 28px 64px rgba(0, 0, 0, 0.62), inset 0 1px 0 rgba(255, 255, 255, 0.16);
  transform-style: preserve-3d;
  transition: transform 220ms cubic-bezier(0.22, 1, 0.36, 1), border-color 320ms ease, box-shadow 320ms ease;
  overflow: hidden;
}
body[data-mode="celebrate"] .crest-card {
  border-color: rgba(245, 196, 81, 0.42);
  box-shadow: 0 30px 72px rgba(0, 0, 0, 0.68), 0 0 0 1px rgba(245, 196, 81, 0.16), inset 0 1px 0 rgba(253, 230, 138, 0.28);
}
.crest-glare {
  position: absolute; inset: 0; pointer-events: none;
  background: radial-gradient(320px 260px at var(--glare-x, 50%) var(--glare-y, 20%), rgba(56, 189, 248, 0.18), transparent 68%);
  transition: opacity 220ms ease;
}
body[data-mode="celebrate"] .crest-glare {
  background: radial-gradient(340px 280px at var(--glare-x, 50%) var(--glare-y, 20%), rgba(245, 196, 81, 0.24), transparent 68%);
}
.crest-burst-canvas {
  position: absolute; inset: 0; width: 100%; height: 100%;
  pointer-events: none; z-index: 2;
}
.crest-body {
  position: relative; z-index: 3;
  display: flex; flex-direction: column; align-items: center; gap: 14px;
  text-align: center;
}
.crest-status-chip {
  display: inline-flex; align-items: center; gap: 7px;
  padding: 5px 12px; border-radius: var(--radius-pill);
  font-size: 11.5px; font-weight: 700; letter-spacing: 0.03em; text-transform: uppercase;
  background: rgba(56, 189, 248, 0.12); border: 1px solid rgba(56, 189, 248, 0.32); color: #BAE6FD;
}
body[data-mode="celebrate"] .crest-status-chip {
  background: rgba(245, 196, 81, 0.15); border-color: rgba(245, 196, 81, 0.42); color: var(--gold-hi);
}
.crest-dot {
  width: 7px; height: 7px; border-radius: 50%;
  background: var(--aurora); box-shadow: 0 0 10px var(--aurora);
}
body[data-mode="celebrate"] .crest-dot {
  background: var(--gold); box-shadow: 0 0 12px var(--gold);
}
.crest-ring-wrap {
  position: relative; width: 204px; height: 204px;
  display: grid; place-items: center;
}
.crest-ring-svg { width: 204px; height: 204px; transform: rotate(-90deg); }
.crest-ring-track { fill: none; stroke: rgba(255, 255, 255, 0.08); stroke-width: 7; }
.crest-ring-progress {
  fill: none; stroke: url(#crestGradSprint); stroke-width: 7.5;
  stroke-linecap: round;
  transition: stroke-dashoffset 820ms cubic-bezier(0.22, 1, 0.36, 1);
}
body[data-mode="celebrate"] .crest-ring-progress { stroke: url(#crestGradGold); }
.crest-ring-center {
  position: absolute; inset: 0;
  display: flex; flex-direction: column; align-items: center; justify-content: center; gap: 3px;
}
.crest-star-mark { width: 22px; height: 22px; fill: var(--aurora); transition: fill 280ms ease; }
body[data-mode="celebrate"] .crest-star-mark { fill: var(--gold); }
.crest-number {
  font-family: var(--mono); font-variant-numeric: tabular-nums;
  font-size: 36px; font-weight: 800; letter-spacing: -0.03em; line-height: 1.05; color: #F8FAFC;
}
.crest-target { font-family: var(--mono); font-size: 12px; color: var(--text-muted); }
.crest-foot {
  width: 100%; padding-top: 12px;
  border-top: 1px solid rgba(255, 255, 255, 0.08);
  display: flex; align-items: center; justify-content: space-between; gap: 10px;
  font-size: 12.5px; color: var(--text-secondary);
}
.crest-foot strong { font-family: var(--mono); color: #F8FAFC; font-weight: 700; }

/* Optional Video Slot (hidden unless milestone_10k.mp4 or window.NX_10K_VIDEO_URL is present) */
.optional-video-slot {
  position: relative;
  margin: 22px 0 24px;
  border-radius: var(--radius-xl); overflow: hidden;
  border: 1px solid rgba(255, 255, 255, 0.11);
  background: #06080C;
  box-shadow: 0 28px 66px rgba(0, 0, 0, 0.62);
}
.stage-video {
  display: block; width: 100%; aspect-ratio: 16 / 9; object-fit: cover; background: #050608;
}
.video-slot-bar {
  position: absolute; right: 14px; top: 14px; z-index: 4;
  display: inline-flex; gap: 8px;
}
.video-slot-btn {
  padding: 6px 12px; border-radius: var(--radius-pill);
  background: rgba(5, 6, 8, 0.78); border: 1px solid rgba(255, 255, 255, 0.18);
  backdrop-filter: blur(12px); -webkit-backdrop-filter: blur(12px);
  font-size: 12px; font-weight: 700; color: #F8FAFC;
}
.video-slot-btn:hover { border-color: var(--gold); color: var(--gold-hi); }

/* Metrics Strip */
.metrics-strip {
  margin-top: 20px;
  display: grid; grid-template-columns: repeat(5, minmax(0, 1fr));
  border-radius: var(--radius-lg); overflow: hidden;
}
.metric-cell {
  padding: 18px 20px;
  display: flex; flex-direction: column; gap: 4px;
  border-right: 1px solid rgba(255, 255, 255, 0.07);
}
.metric-cell:last-child { border-right: none; }
.metric-val {
  font-family: var(--mono); font-variant-numeric: tabular-nums;
  font-size: clamp(22px, 2.2vw, 29px); font-weight: 800; letter-spacing: -0.025em;
  color: #F8FAFC; line-height: 1.1;
}
.metric-label { font-size: 12px; font-weight: 600; color: var(--text-muted); }

/* Shared Section Rhythm */
.section-block { padding: 68px 0 24px; }
.section-header {
  display: flex; flex-direction: column; gap: 10px;
  margin-bottom: 28px; max-width: 68ch;
}
.section-header h2 {
  font-size: clamp(26px, 3.2vw, 38px);
  font-weight: 800; letter-spacing: -0.03em; line-height: 1.12;
  text-wrap: balance; color: #F8FAFC;
}
.section-header p { font-size: 15px; color: var(--text-secondary); line-height: 1.65; }

/* Scroll-linked Growth Timeline */
.timeline-grid {
  display: grid; grid-template-columns: minmax(0, 1.04fr) minmax(0, 0.96fr);
  gap: 24px; align-items: start;
}
.timeline-sticky {
  position: sticky; top: 86px;
  padding: 24px; border-radius: var(--radius-xl);
  display: flex; flex-direction: column; gap: 16px;
}
.curve-head {
  display: flex; align-items: flex-end; justify-content: space-between; gap: 12px; flex-wrap: wrap;
}
.curve-head h3 { font-size: 15px; font-weight: 700; color: var(--text-secondary); }
.curve-readout { text-align: right; }
.curve-readout-stars {
  font-family: var(--mono); font-variant-numeric: tabular-nums;
  font-size: 28px; font-weight: 800; color: var(--gold-hi); line-height: 1.05;
}
.curve-readout-meta { font-family: var(--mono); font-size: 12px; color: var(--text-muted); }

.curve-svg-wrap { width: 100%; aspect-ratio: 16 / 10; position: relative; }
.curve-svg { width: 100%; height: 100%; display: block; overflow: visible; }
.curve-grid-line { stroke: rgba(255, 255, 255, 0.07); stroke-width: 1; stroke-dasharray: 4 4; }
.curve-axis-label { fill: rgba(148, 163, 184, 0.72); font-family: var(--mono); font-size: 11px; }
.curve-area { fill: url(#timelineAreaGrad); opacity: 0.75; }
.curve-track { fill: none; stroke: rgba(255, 255, 255, 0.14); stroke-width: 2.2; stroke-linecap: round; stroke-linejoin: round; }
.curve-glow {
  fill: none; stroke: url(#timelineStrokeGrad); stroke-width: 3.2;
  stroke-linecap: round; stroke-linejoin: round;
  filter: drop-shadow(0 0 8px rgba(56, 189, 248, 0.48));
}
.curve-pulse-outer { fill: rgba(245, 196, 81, 0.24); }
.curve-pulse-dot { fill: var(--gold); stroke: #050608; stroke-width: 2.2; }

.timeline-cards { display: flex; flex-direction: column; gap: 14px; }
.ms-card {
  padding: 20px 22px; border-radius: var(--radius-lg);
  background: var(--glass); border: 1px solid var(--border);
  box-shadow: 0 14px 36px rgba(0, 0, 0, 0.40), inset 0 1px 0 rgba(255, 255, 255, 0.07);
  display: flex; flex-direction: column; gap: 11px;
  transition: border-color 180ms ease, transform 180ms ease, background 180ms ease;
  cursor: pointer;
}
.ms-card:hover { transform: translateY(-2px); border-color: rgba(255, 255, 255, 0.24); }
.ms-card.active {
  border-color: rgba(56, 189, 248, 0.50);
  background: rgba(17, 24, 36, 0.88);
  box-shadow: 0 20px 44px rgba(0, 0, 0, 0.55), 0 0 0 1px rgba(56, 189, 248, 0.16), inset 0 1px 0 rgba(255, 255, 255, 0.14);
}
body[data-mode="celebrate"] .ms-card.active {
  border-color: rgba(245, 196, 81, 0.52);
  box-shadow: 0 20px 44px rgba(0, 0, 0, 0.55), 0 0 0 1px rgba(245, 196, 81, 0.18), inset 0 1px 0 rgba(253, 230, 138, 0.18);
}
.ms-top { display: flex; align-items: center; justify-content: space-between; gap: 10px; flex-wrap: wrap; }
.ms-meta { display: inline-flex; align-items: center; gap: 9px; flex-wrap: wrap; }
.ms-tag {
  padding: 3px 10px; border-radius: var(--radius-pill);
  background: rgba(56, 189, 248, 0.14); border: 1px solid rgba(56, 189, 248, 0.34);
  font-family: var(--mono); font-size: 12px; font-weight: 700; color: #BAE6FD;
}
.ms-date { font-family: var(--mono); font-size: 12px; color: var(--text-muted); }
.ms-stars {
  font-family: var(--mono); font-size: 12px; font-weight: 700; color: var(--gold-hi);
  padding: 3px 9px; border-radius: var(--radius-pill);
  background: rgba(245, 196, 81, 0.10); border: 1px solid rgba(245, 196, 81, 0.26);
}
.ms-card h3 { font-size: 18px; font-weight: 750; letter-spacing: -0.02em; color: #F8FAFC; }
.ms-card p { font-size: 13.5px; color: var(--text-secondary); line-height: 1.6; }
.ms-chips { display: flex; flex-wrap: wrap; gap: 7px; }
.ms-chip {
  padding: 4px 10px; border-radius: var(--radius-pill);
  background: rgba(255, 255, 255, 0.045); border: 1px solid rgba(255, 255, 255, 0.09);
  font-size: 12px; color: var(--text-secondary); font-weight: 500;
}
.ms-link {
  align-self: flex-start; font-size: 12.5px; font-weight: 700; color: var(--aurora);
  display: inline-flex; align-items: center; gap: 5px;
}
.ms-link svg { width: 14px; height: 14px; flex-shrink: 0; }
.ms-link:hover { text-decoration: underline; }

/* 3D Contributor Nebula */
.nebula-toolbar {
  display: flex; flex-wrap: wrap; align-items: center; justify-content: space-between;
  gap: 12px; margin-bottom: 16px;
}
.nebula-search-wrap {
  position: relative; flex: 1 1 280px; max-width: 400px;
  display: flex; align-items: center;
  background: var(--glass-strong); border: 1px solid var(--border-hi);
  border-radius: var(--radius-pill); padding: 0 14px; min-height: 44px;
}
.nebula-search-wrap:focus-within { border-color: var(--aurora); box-shadow: 0 0 0 3px rgba(56, 189, 248, 0.16); }
.nebula-search-wrap svg { width: 16px; height: 16px; color: var(--text-muted); flex-shrink: 0; }
.nebula-search-wrap input {
  width: 100%; border: none; outline: none; background: transparent;
  padding: 9px 10px; font-size: 13.5px; color: var(--text);
}
.nebula-search-wrap input::placeholder { color: var(--text-muted); }

.nebula-chips { display: flex; flex-wrap: wrap; gap: 7px; align-items: center; }
.contrib-chip {
  padding: 6px 12px; border-radius: var(--radius-pill);
  background: rgba(255, 255, 255, 0.05); border: 1px solid var(--border);
  font-family: var(--mono); font-size: 12px; font-weight: 600; color: var(--text-secondary);
  transition: all 140ms ease;
}
.contrib-chip:hover { color: #F8FAFC; border-color: rgba(255, 255, 255, 0.28); }
.contrib-chip.active {
  background: rgba(245, 196, 81, 0.18); border-color: rgba(245, 196, 81, 0.50); color: var(--gold-hi);
}

.nebula-layout {
  display: grid; grid-template-columns: minmax(0, 1.48fr) minmax(0, 0.72fr);
  gap: 18px; align-items: stretch;
}
.nebula-stage {
  position: relative; min-height: 460px; border-radius: var(--radius-xl); overflow: hidden;
  background: radial-gradient(circle at 50% 48%, rgba(16, 26, 42, 0.78), #05070B 74%);
  border: 1px solid rgba(255, 255, 255, 0.10);
  box-shadow: 0 26px 60px rgba(0, 0, 0, 0.62), inset 0 1px 0 rgba(255, 255, 255, 0.08);
}
.nebula-canvas {
  display: block; width: 100%; height: 100%; min-height: 460px;
  cursor: grab; touch-action: pan-y;
}
.nebula-canvas.dragging { cursor: grabbing; }
.nebula-overlay-bottom {
  position: absolute; left: 16px; right: 16px; bottom: 14px;
  display: flex; align-items: center; justify-content: space-between; gap: 10px;
  pointer-events: none;
}
.nebula-hint-pill {
  padding: 5px 11px; border-radius: var(--radius-pill);
  background: rgba(5, 6, 8, 0.70); border: 1px solid rgba(255, 255, 255, 0.10);
  font-size: 11.5px; color: var(--text-secondary);
  backdrop-filter: blur(10px); -webkit-backdrop-filter: blur(10px);
}
.nebula-zoom-controls {
  display: inline-flex; gap: 6px; pointer-events: auto;
}
.zoom-btn {
  min-width: 34px; height: 34px; padding: 0 10px; border-radius: var(--radius-pill);
  background: rgba(5, 6, 8, 0.78); border: 1px solid rgba(255, 255, 255, 0.16);
  font-family: var(--mono); font-size: 13px; font-weight: 700; color: #F8FAFC;
  transition: border-color 140ms ease, background 140ms ease;
}
.zoom-btn:hover { border-color: var(--aurora); background: rgba(15, 23, 36, 0.92); }

.contrib-card {
  padding: 26px; border-radius: var(--radius-xl);
  display: flex; flex-direction: column; justify-content: space-between; gap: 20px;
}
.contrib-card-top { display: flex; flex-direction: column; gap: 18px; }
.contrib-head { display: flex; align-items: center; gap: 16px; }
.contrib-avatar-wrap {
  position: relative; width: 68px; height: 68px; border-radius: 50%; flex-shrink: 0;
  padding: 2px;
  background: linear-gradient(145deg, var(--gold), var(--aurora));
  box-shadow: 0 10px 24px rgba(0, 0, 0, 0.48);
}
.contrib-avatar {
  width: 100%; height: 100%; border-radius: 50%; object-fit: cover;
  background: #0D121B; display: block;
}
.contrib-avatar-fallback {
  width: 100%; height: 100%; border-radius: 50%;
  background: radial-gradient(circle at 35% 30%, #1E293B, #090D14);
  display: none; place-items: center;
  font-family: var(--mono); font-size: 20px; font-weight: 800; color: var(--gold-hi);
}
.contrib-ident { min-width: 0; }
.contrib-login {
  font-family: var(--mono); font-size: 20px; font-weight: 800; color: #F8FAFC;
  word-break: break-all; line-height: 1.2;
}
.contrib-role {
  display: inline-flex; margin-top: 6px; padding: 3px 10px; border-radius: var(--radius-pill);
  background: rgba(245, 196, 81, 0.14); border: 1px solid rgba(245, 196, 81, 0.34);
  font-size: 11.5px; font-weight: 700; color: var(--gold-hi);
}
.contrib-stats {
  display: grid; grid-template-columns: repeat(2, minmax(0, 1fr)); gap: 10px;
}
.contrib-stat-box {
  padding: 13px 14px; border-radius: var(--radius-md);
  background: rgba(255, 255, 255, 0.035); border: 1px solid rgba(255, 255, 255, 0.08);
}
.contrib-stat-box span { display: block; font-size: 11.5px; color: var(--text-muted); }
.contrib-stat-box strong {
  display: block; margin-top: 4px;
  font-family: var(--mono); font-variant-numeric: tabular-nums;
  font-size: 19px; font-weight: 800; color: #F8FAFC; line-height: 1.25;
}
.contrib-search-msg {
  font-size: 12.5px; color: #FCA5A5; min-height: 18px;
}
.contrib-cta {
  display: inline-flex; align-items: center; justify-content: center; gap: 8px;
  min-height: 46px; padding: 10px 18px; border-radius: var(--radius-md);
  background: rgba(56, 189, 248, 0.14); border: 1px solid rgba(56, 189, 248, 0.38);
  color: #E0F2FE; font-size: 13.5px; font-weight: 700;
  transition: background 150ms ease, border-color 150ms ease;
}
.contrib-cta svg { width: 15px; height: 15px; flex-shrink: 0; }
.contrib-cta:hover { background: rgba(56, 189, 248, 0.22); border-color: var(--aurora); }
.contrib-note {
  padding: 13px 14px; border-radius: var(--radius-md);
  background: rgba(255, 255, 255, 0.028); border: 1px solid rgba(255, 255, 255, 0.07);
  font-size: 12.5px; color: var(--text-secondary); line-height: 1.6;
}

/* Engineering Bento */
.bento-grid {
  display: grid; grid-template-columns: repeat(12, minmax(0, 1fr)); gap: 16px;
}
.bento-card {
  padding: 26px; border-radius: var(--radius-xl);
  display: flex; flex-direction: column; justify-content: space-between; gap: 18px;
  min-width: 0;
}
.bento-span-7 { grid-column: span 7; }
.bento-span-5 { grid-column: span 5; }
.bento-card h3 { font-size: 21px; font-weight: 800; letter-spacing: -0.025em; color: #F8FAFC; }
.bento-card p { font-size: 14px; color: var(--text-secondary); line-height: 1.62; }

.size-bars { display: flex; flex-direction: column; gap: 14px; }
.bar-row { display: flex; flex-direction: column; gap: 7px; }
.bar-meta { display: flex; align-items: baseline; justify-content: space-between; gap: 10px; font-size: 13px; }
.bar-meta strong { font-family: var(--mono); color: #F8FAFC; }
.bar-track {
  height: 12px; border-radius: var(--radius-pill);
  background: rgba(255, 255, 255, 0.06); overflow: hidden;
  border: 1px solid rgba(255, 255, 255, 0.07);
}
.bar-fill-old {
  height: 100%; border-radius: var(--radius-pill);
  background: rgba(148, 163, 184, 0.36);
}
.bar-fill-new {
  height: 100%; border-radius: var(--radius-pill);
  background: linear-gradient(90deg, var(--teal), var(--aurora));
  box-shadow: 0 0 18px rgba(56, 189, 248, 0.38);
}
.bar-fill-gold {
  height: 100%; border-radius: var(--radius-pill);
  background: linear-gradient(90deg, #F59E0B, var(--gold-hi));
}
.saved-pill {
  align-self: flex-start; padding: 6px 12px; border-radius: var(--radius-pill);
  background: rgba(45, 212, 191, 0.12); border: 1px solid rgba(45, 212, 191, 0.34);
  font-family: var(--mono); font-size: 12px; font-weight: 700; color: #99F6E4;
}

.flow-diagram {
  display: flex; align-items: center; gap: 10px; flex-wrap: wrap;
  padding: 14px 16px; border-radius: var(--radius-md);
  background: rgba(255, 255, 255, 0.035); border: 1px solid rgba(255, 255, 255, 0.08);
}
.flow-node {
  padding: 7px 12px; border-radius: 10px;
  background: rgba(56, 189, 248, 0.11); border: 1px solid rgba(56, 189, 248, 0.28);
  font-size: 12.5px; font-weight: 700; color: #E0F2FE;
}
.flow-node.gold {
  background: rgba(245, 196, 81, 0.12); border-color: rgba(245, 196, 81, 0.34); color: var(--gold-hi);
}
.flow-arrow { font-family: var(--mono); color: var(--text-muted); font-weight: 700; }

.feature-list {
  display: grid; grid-template-columns: repeat(2, minmax(0, 1fr)); gap: 9px;
  list-style: none;
}
.feature-list li {
  padding: 10px 12px; border-radius: 11px;
  background: rgba(255, 255, 255, 0.035); border: 1px solid rgba(255, 255, 255, 0.07);
  font-size: 12.5px; font-weight: 600; color: var(--text);
  display: flex; align-items: center; gap: 8px;
}
.feature-dot { width: 6px; height: 6px; border-radius: 50%; background: var(--teal); flex-shrink: 0; }

.bento-actions { display: flex; flex-wrap: wrap; gap: 10px; align-items: center; }
.primary-btn {
  display: inline-flex; align-items: center; justify-content: center; gap: 8px;
  min-height: 44px; padding: 10px 18px; border-radius: var(--radius-md);
  background: linear-gradient(180deg, var(--gold-hi), var(--gold));
  color: var(--gold-on); font-size: 13.5px; font-weight: 800;
  box-shadow: 0 12px 26px rgba(245, 196, 81, 0.20);
  transition: transform 150ms ease, filter 150ms ease;
}
.primary-btn:hover { transform: translateY(-1px); filter: brightness(1.04); }
.secondary-btn {
  display: inline-flex; align-items: center; justify-content: center; gap: 8px;
  min-height: 44px; padding: 10px 16px; border-radius: var(--radius-md);
  background: rgba(255, 255, 255, 0.06); border: 1px solid var(--border-hi);
  color: var(--text); font-size: 13.5px; font-weight: 700;
  transition: transform 150ms ease, border-color 150ms ease, background 150ms ease;
}
.secondary-btn:hover { transform: translateY(-1px); background: rgba(255, 255, 255, 0.10); border-color: rgba(255, 255, 255, 0.34); }

/* Pioneer Card Studio */
.studio-grid {
  display: grid; grid-template-columns: minmax(0, 0.86fr) minmax(0, 1.14fr);
  gap: 20px; align-items: start;
}
.studio-form {
  padding: 26px; border-radius: var(--radius-xl);
  display: flex; flex-direction: column; gap: 18px;
}
.field-group { display: flex; flex-direction: column; gap: 8px; }
.field-label { font-size: 12.5px; font-weight: 700; color: var(--text-secondary); }
.studio-input {
  width: 100%; min-height: 46px; padding: 10px 14px; border-radius: var(--radius-md);
  background: rgba(5, 6, 8, 0.72); border: 1px solid var(--border-hi);
  color: #F8FAFC; font-family: var(--mono); font-size: 14px; outline: none;
  transition: border-color 150ms ease, box-shadow 150ms ease;
}
.studio-input:focus { border-color: var(--gold); box-shadow: 0 0 0 3px rgba(245, 196, 81, 0.18); }

.ratio-group { display: grid; grid-template-columns: 1fr; gap: 8px; }
.ratio-btn {
  min-height: 44px; padding: 10px 14px; border-radius: var(--radius-md);
  background: rgba(255, 255, 255, 0.04); border: 1px solid var(--border);
  text-align: left; font-size: 13px; font-weight: 650; color: var(--text-secondary);
  display: flex; align-items: center; justify-content: space-between; gap: 8px;
  transition: all 150ms ease;
}
.ratio-btn:hover { color: #F8FAFC; border-color: rgba(255, 255, 255, 0.24); }
.ratio-btn.active {
  background: rgba(56, 189, 248, 0.14); border-color: rgba(56, 189, 248, 0.50); color: #E0F2FE;
}
.studio-status {
  padding: 11px 13px; border-radius: var(--radius-md);
  background: rgba(255, 255, 255, 0.04); border: 1px solid rgba(255, 255, 255, 0.08);
  font-size: 12.5px; color: var(--text-secondary); line-height: 1.5;
}
.studio-status.is-core {
  background: rgba(245, 196, 81, 0.11); border-color: rgba(245, 196, 81, 0.34); color: var(--gold-hi);
}
.studio-actions { display: flex; flex-wrap: wrap; gap: 10px; }

.studio-preview-shell {
  padding: 20px; border-radius: var(--radius-xl);
  display: flex; flex-direction: column; align-items: center; justify-content: center;
  min-height: 360px;
}
.studio-canvas {
  display: block; max-width: 100%; height: auto;
  border-radius: 14px;
  box-shadow: 0 22px 54px rgba(0, 0, 0, 0.65);
  border: 1px solid rgba(255, 255, 255, 0.12);
}
.studio-canvas.portrait { max-height: 540px; width: auto; }
main { padding-bottom: 56px; }

/* Toast & Footer */
.toast {
  position: fixed; left: 50%; bottom: 24px; transform: translate(-50%, 16px);
  padding: 10px 18px; border-radius: var(--radius-pill);
  background: #F8FAFC; color: #050608;
  font-size: 13px; font-weight: 800; box-shadow: 0 14px 34px rgba(0, 0, 0, 0.55);
  opacity: 0; pointer-events: none; transition: opacity 180ms ease, transform 180ms ease; z-index: 80;
}
.toast.show { opacity: 1; transform: translate(-50%, 0); }

footer {
  border-top: 1px solid rgba(255, 255, 255, 0.08);
  padding: 26px 0 42px; font-size: 12.5px; color: var(--text-muted);
}
.footer-inner { display: flex; flex-wrap: wrap; align-items: center; justify-content: space-between; gap: 12px; }
.footer-links { display: flex; flex-wrap: wrap; gap: 16px; }
.footer-links a { color: var(--text-secondary); font-weight: 600; }
.footer-links a:hover { color: var(--gold-hi); text-decoration: underline; }

@media (max-width: 1020px) {
  .hero-top, .timeline-grid, .nebula-layout, .studio-grid {
    grid-template-columns: minmax(0, 1fr);
  }
  .timeline-sticky { position: static; }
  .metrics-strip { grid-template-columns: repeat(3, minmax(0, 1fr)); }
  .metric-cell { border-bottom: 1px solid rgba(255, 255, 255, 0.07); }
  .bento-span-7, .bento-span-5 { grid-column: span 12; }
}
@media (max-width: 700px) {
  .wrap { padding: 0 16px; }
  .topbar-inner { min-height: 58px; gap: 8px; }
  .top-nav { display: none; }
  .brand-text span { display: none; }
  .hero { padding: 26px 0 22px; }
  .metrics-strip { grid-template-columns: repeat(2, minmax(0, 1fr)); }
  .feature-list { grid-template-columns: minmax(0, 1fr); }
  .nebula-stage, .nebula-canvas { min-height: 360px; }
  .star-btn span.star-cta-label { display: none; }
}
@media (prefers-reduced-motion: reduce) {
  html { scroll-behavior: auto; }
  .crest-card, .ms-card, .crest-ring-progress { transition: none; }
}
"""


def build_timeline_svg(history: list[dict[str, object]], target_stars: int) -> tuple[str, list[dict[str, float]]]:
    """Pre-compute smooth SVG path coordinates for the real star_history curve."""
    width = 560.0
    height = 330.0
    pad_l = 48.0
    pad_r = 22.0
    pad_t = 24.0
    pad_b = 34.0
    plot_w = width - pad_l - pad_r
    plot_h = height - pad_t - pad_b

    max_stars = max(target_stars, max(int(p['stars']) for p in history))
    n = len(history)
    coords: list[dict[str, float]] = []
    for idx, pt in enumerate(history):
        t = idx / max(1, n - 1)
        x = pad_l + t * plot_w
        y = pad_t + plot_h * (1.0 - (int(pt['stars']) / max(1, max_stars)))
        coords.append({'x': round(x, 2), 'y': round(y, 2), 'stars': float(pt['stars'])})

    line_cmds = [f'M {coords[0]["x"]} {coords[0]["y"]}']
    for c in coords[1:]:
        line_cmds.append(f'L {c["x"]} {c["y"]}')
    line_d = ' '.join(line_cmds)
    base_y = round(pad_t + plot_h, 2)
    area_d = f'{line_d} L {coords[-1]["x"]} {base_y} L {coords[0]["x"]} {base_y} Z'

    grid_lines: list[str] = []
    for tick in (0, 2500, 5000, 7500, 10000):
        if tick > max_stars:
            continue
        gy = round(pad_t + plot_h * (1.0 - tick / max(1, max_stars)), 2)
        label = f'{tick // 1000}K' if tick >= 1000 else '0'
        grid_lines.append(
            f'<line class="curve-grid-line" x1="{pad_l}" y1="{gy}" x2="{width - pad_r}" y2="{gy}"></line>'
            f'<text class="curve-axis-label" x="{pad_l - 8}" y="{gy + 4}" text-anchor="end">{label}</text>'
        )

    first_date = str(history[0]['date'])
    mid_date = str(history[len(history) // 2]['date'])
    last_date = str(history[-1]['date'])
    axis_dates = (
        f'<text class="curve-axis-label" x="{pad_l}" y="{height - 8}" text-anchor="start">{html.escape(first_date)}</text>'
        f'<text class="curve-axis-label" x="{round(pad_l + plot_w / 2, 1)}" y="{height - 8}" text-anchor="middle">{html.escape(mid_date)}</text>'
        f'<text class="curve-axis-label" x="{width - pad_r}" y="{height - 8}" text-anchor="end">{html.escape(last_date)}</text>'
    )

    last_pt = coords[-1]
    svg = (
        f'<svg id="timeline-svg" class="curve-svg" viewBox="0 0 {int(width)} {int(height)}" role="img" aria-label="Star growth curve">'
        '<defs>'
        '<linearGradient id="timelineStrokeGrad" x1="0%" y1="0%" x2="100%" y2="0%">'
        '<stop offset="0%" stop-color="#2DD4BF"></stop>'
        '<stop offset="55%" stop-color="#38BDF8"></stop>'
        '<stop offset="100%" stop-color="#F5C451"></stop>'
        '</linearGradient>'
        '<linearGradient id="timelineAreaGrad" x1="0%" y1="0%" x2="0%" y2="100%">'
        '<stop offset="0%" stop-color="rgba(56, 189, 248, 0.24)"></stop>'
        '<stop offset="100%" stop-color="rgba(56, 189, 248, 0.0)"></stop>'
        '</linearGradient>'
        '</defs>'
        f'{"".join(grid_lines)}'
        f'{axis_dates}'
        f'<path class="curve-area" d="{area_d}"></path>'
        f'<path class="curve-track" d="{line_d}"></path>'
        f'<path id="curve-glow-path" class="curve-glow" d="{line_d}"></path>'
        f'<circle id="curve-pulse-outer" class="curve-pulse-outer" cx="{last_pt["x"]}" cy="{last_pt["y"]}" r="12"></circle>'
        f'<circle id="curve-pulse-dot" class="curve-pulse-dot" cx="{last_pt["x"]}" cy="{last_pt["y"]}" r="5.5"></circle>'
        '</svg>'
    )
    return svg, coords


def build_js_10k(lang: str, strings: dict[str, str]) -> str:
    """Return interactive milestone script with zero semicolons and zero em dashes."""
    client_copy = {
        'lang': lang,
        'heroTitleSprint': strings['hero_title_sprint'],
        'heroTitleCelebrate': strings['hero_title_celebrate'],
        'heroLeadSprint': strings['hero_lead_sprint'],
        'heroLeadCelebrate': strings['hero_lead_celebrate'],
        'toggleToCelebrate': strings['toggle_to_celebrate'],
        'toggleToSprint': strings['toggle_to_sprint'],
        'badgeSprintStatus': strings['badge_sprint_status'],
        'badgeCelebrateStatus': strings['badge_celebrate_status'],
        'badgeToGo': strings['badge_to_go'],
        'badgeReachedSub': strings['badge_reached_sub'],
        'nebulaNoMatch': strings['nebula_no_match'],
        'studioBadgeCore': strings['studio_badge_core'],
        'studioBadgePioneer': strings['studio_badge_pioneer'],
        'studioStatusCore': strings['studio_status_core'],
        'studioStatusPioneer': strings['studio_status_pioneer'],
        'studioCopied': strings['studio_copied'],
        'studioSaved': strings['studio_saved'],
        'studioShareText': strings['studio_share_text'],
        'timelineStarsLabel': strings['timeline_stars_label'],
    }
    return f"""
(function () {{
  const COPY = {json.dumps(client_copy, ensure_ascii=False)}
  const dataEl = document.getElementById('nx-10k-data')
  const DATA = dataEl ? JSON.parse(dataEl.textContent || '{{}}') : {{}}
  const REPO = DATA.repo || {{}}
  const HISTORY = Array.isArray(DATA.star_history) ? DATA.star_history : []
  const MILESTONES = Array.isArray(DATA.milestones) ? DATA.milestones : []
  const CONTRIBUTORS = Array.isArray(DATA.contributors) ? DATA.contributors : []
  const CURVE_PTS = Array.isArray(DATA.curve_points) ? DATA.curve_points : []

  const TARGET_STARS = Number(REPO.target_stars || 10000)
  let liveStars = Number(REPO.stars || 10148)
  let liveForks = Number(REPO.forks || 0)
  const urlParams = new URLSearchParams(window.location.search)
  let previewCelebrate = urlParams.get('celebrate') === '1'
  let celebrateActive = liveStars >= TARGET_STARS || previewCelebrate

  const toastEl = document.getElementById('toast')
  let toastTimer = 0
  function showToast(msg) {{
    if (!toastEl) return
    toastEl.textContent = msg
    toastEl.classList.add('show')
    if (toastTimer) clearTimeout(toastTimer)
    toastTimer = setTimeout(() => toastEl.classList.remove('show'), 2000)
  }}

  function fmtNum(n) {{
    return Number(n || 0).toLocaleString('en-US')
  }}

  function fmtCompactK(n) {{
    const v = Number(n || 0)
    return v >= 1000 ? Math.floor(v / 1000) + 'K+' : String(v)
  }}

  function mulberry32(seed) {{
    let a = seed >>> 0
    return function () {{
      a |= 0
      a = (a + 0x6D2B79F5) | 0
      let t = Math.imul(a ^ (a >>> 15), 1 | a)
      t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t
      return ((t ^ (t >>> 14)) >>> 0) / 4294967296
    }}
  }}

  function fnvHash(str) {{
    let h = 2166136261
    const s = String(str || '').toLowerCase()
    let i = 0
    while (i < s.length) {{
      h ^= s.charCodeAt(i)
      h = Math.imul(h, 16777619)
      i += 1
    }}
    return h >>> 0
  }}

  /* Language preference wiring */
  const langEnBtn = document.getElementById('lang-switch-en')
  const langZhBtn = document.getElementById('lang-switch-zh')
  function syncLangSwitchLinks() {{
    const suffix = previewCelebrate ? '?celebrate=1' : ''
    if (COPY.lang === 'zh') {{
      if (langEnBtn) langEnBtn.href = '../../10k/?lang=en' + (previewCelebrate ? '&celebrate=1' : '')
      if (langZhBtn) langZhBtn.href = './' + suffix
    }} else {{
      if (langEnBtn) langEnBtn.href = './' + suffix
      if (langZhBtn) langZhBtn.href = '../zh/10k/' + suffix
    }}
  }}
  if (langEnBtn) {{
    langEnBtn.addEventListener('click', () => {{
      try {{ localStorage.setItem('nx_pages_lang', 'en') }} catch (_) {{}}
    }})
  }}
  if (langZhBtn) {{
    langZhBtn.addEventListener('click', () => {{
      try {{ localStorage.setItem('nx_pages_lang', 'zh') }} catch (_) {{}}
    }})
  }}

  /* Hero dual-state & 3D liquid glass crest */
  const heroTitleEl = document.getElementById('hero-title')
  const heroLeadEl = document.getElementById('hero-lead')
  const modeToggleBtn = document.getElementById('mode-toggle-btn')
  const modeToggleLabel = document.getElementById('mode-toggle-label')
  const crestCard = document.getElementById('crest-card')
  const crestStatusEl = document.getElementById('crest-status')
  const crestNumEl = document.getElementById('crest-number')
  const crestTargetEl = document.getElementById('crest-target')
  const crestFootLeft = document.getElementById('crest-foot-left')
  const crestFootRight = document.getElementById('crest-foot-right')
  const crestRing = document.getElementById('crest-ring-progress')
  const topStarPill = document.getElementById('top-star-val')
  const metricStarsEl = document.getElementById('metric-stars-val')
  const metricForksEl = document.getElementById('metric-forks-val')
  const burstCanvas = document.getElementById('crest-burst-canvas')

  const RING_CIRC = 2 * Math.PI * 86
  let burstParticles = []
  let burstAnim = 0

  function triggerCrestBurst() {{
    if (!burstCanvas) return
    const rect = burstCanvas.getBoundingClientRect()
    const dpr = Math.min(window.devicePixelRatio || 1, 2)
    burstCanvas.width = Math.max(1, Math.round(rect.width * dpr))
    burstCanvas.height = Math.max(1, Math.round(rect.height * dpr))
    const cx = burstCanvas.width * 0.5
    const cy = burstCanvas.height * 0.46
    const rng = mulberry32(10000)
    burstParticles = []
    let bi = 0
    while (bi < 42) {{
      const ang = (bi / 42) * Math.PI * 2 + rng() * 0.25
      const spd = (2.1 + rng() * 4.4) * dpr
      burstParticles.push({{
        x: cx,
        y: cy,
        vx: Math.cos(ang) * spd,
        vy: Math.sin(ang) * spd,
        r: (1.6 + rng() * 2.4) * dpr,
        life: 1.0,
        gold: bi % 3 !== 0
      }})
      bi += 1
    }}
    if (burstAnim) cancelAnimationFrame(burstAnim)
    const ctx = burstCanvas.getContext('2d')
    function stepBurst() {{
      if (!ctx) return
      ctx.clearRect(0, 0, burstCanvas.width, burstCanvas.height)
      let alive = 0
      for (const p of burstParticles) {{
        p.x += p.vx
        p.y += p.vy
        p.vx *= 0.94
        p.vy *= 0.94
        p.life -= 0.024
        if (p.life > 0) {{
          alive += 1
          ctx.beginPath()
          ctx.arc(p.x, p.y, p.r * p.life, 0, Math.PI * 2)
          ctx.fillStyle = p.gold
            ? 'rgba(245, 196, 81, ' + (p.life * 0.85).toFixed(3) + ')'
            : 'rgba(56, 189, 248, ' + (p.life * 0.80).toFixed(3) + ')'
          ctx.fill()
        }}
      }}
      if (alive > 0) burstAnim = requestAnimationFrame(stepBurst)
      else ctx.clearRect(0, 0, burstCanvas.width, burstCanvas.height)
    }}
    burstAnim = requestAnimationFrame(stepBurst)
  }}

  function renderHeroState(withBurst) {{
    celebrateActive = liveStars >= TARGET_STARS || previewCelebrate
    document.body.dataset.mode = celebrateActive ? 'celebrate' : 'sprint'
    const displayStars = celebrateActive ? Math.max(liveStars, TARGET_STARS) : liveStars
    const pct = Math.min(100, (displayStars / TARGET_STARS) * 100)
    const remaining = Math.max(0, TARGET_STARS - liveStars)

    if (heroTitleEl) {{
      heroTitleEl.textContent = celebrateActive ? COPY.heroTitleCelebrate : COPY.heroTitleSprint
    }}
    if (heroLeadEl) {{
      heroLeadEl.textContent = celebrateActive ? COPY.heroLeadCelebrate : COPY.heroLeadSprint
    }}
    if (modeToggleLabel) {{
      modeToggleLabel.textContent = celebrateActive ? COPY.toggleToSprint : COPY.toggleToCelebrate
    }}
    if (modeToggleBtn) {{
      modeToggleBtn.style.display = liveStars >= TARGET_STARS ? 'none' : 'inline-flex'
    }}
    if (crestStatusEl) {{
      crestStatusEl.textContent = celebrateActive ? COPY.badgeCelebrateStatus : COPY.badgeSprintStatus
    }}
    if (crestNumEl) {{
      crestNumEl.textContent = celebrateActive ? fmtNum(displayStars) : fmtNum(liveStars)
    }}
    if (crestTargetEl) {{
      crestTargetEl.textContent = celebrateActive ? '★ 10K CLUB' : '/ ' + fmtNum(TARGET_STARS)
    }}
    if (crestFootLeft) {{
      crestFootLeft.textContent = celebrateActive
        ? COPY.badgeReachedSub
        : COPY.badgeToGo.replace('{{left}}', fmtNum(remaining))
    }}
    if (crestFootRight) {{
      crestFootRight.textContent = pct.toFixed(1) + '%'
    }}
    if (crestRing) {{
      crestRing.style.strokeDasharray = String(RING_CIRC)
      crestRing.style.strokeDashoffset = String(RING_CIRC * (1 - pct / 100))
    }}
    if (topStarPill) topStarPill.textContent = fmtNum(liveStars)
    if (metricStarsEl) metricStarsEl.textContent = fmtNum(liveStars)
    if (metricForksEl && liveForks > 0) metricForksEl.textContent = fmtNum(liveForks)
    syncLangSwitchLinks()
    if (withBurst && celebrateActive) triggerCrestBurst()
  }}

  if (modeToggleBtn) {{
    modeToggleBtn.addEventListener('click', () => {{
      previewCelebrate = !previewCelebrate
      const nextParams = new URLSearchParams(window.location.search)
      if (previewCelebrate) nextParams.set('celebrate', '1')
      else nextParams.delete('celebrate')
      const qs = nextParams.toString()
      window.history.replaceState(null, '', window.location.pathname + (qs ? '?' + qs : '') + window.location.hash)
      renderHeroState(true)
    }})
  }}

  if (crestCard) {{
    crestCard.addEventListener('pointermove', (ev) => {{
      const rect = crestCard.getBoundingClientRect()
      const rx = ((ev.clientX - rect.left) / Math.max(1, rect.width)) - 0.5
      const ry = ((ev.clientY - rect.top) / Math.max(1, rect.height)) - 0.5
      crestCard.style.transform = 'rotateY(' + (rx * 13).toFixed(2) + 'deg) rotateX(' + (-ry * 11).toFixed(2) + 'deg)'
      crestCard.style.setProperty('--glare-x', ((rx + 0.5) * 100).toFixed(1) + '%')
      crestCard.style.setProperty('--glare-y', ((ry + 0.5) * 100).toFixed(1) + '%')
    }})
    crestCard.addEventListener('pointerleave', () => {{
      crestCard.style.transform = 'rotateY(0deg) rotateX(0deg)'
      crestCard.style.setProperty('--glare-x', '50%')
      crestCard.style.setProperty('--glare-y', '20%')
    }})
  }}

  /* Live GitHub stars fetch with 10-minute sessionStorage cache */
  function hydrateLiveRepoStats() {{
    const CACHE_KEY = 'nx_10k_repo_cache'
    const TTL_MS = 10 * 60 * 1000
    try {{
      const raw = sessionStorage.getItem(CACHE_KEY)
      if (raw) {{
        const cached = JSON.parse(raw)
        if (cached && typeof cached.stars === 'number' && (Date.now() - Number(cached.ts || 0)) < TTL_MS) {{
          liveStars = cached.stars
          if (typeof cached.forks === 'number') liveForks = cached.forks
          renderHeroState(false)
          return
        }}
      }}
    }} catch (_) {{}}
    if (typeof fetch !== 'function') return
    fetch('https://api.github.com/repos/LNPANDY/NX2Apple', {{ headers: {{ Accept: 'application/vnd.github+json' }} }})
      .then((res) => (res.ok ? res.json() : null))
      .then((info) => {{
        if (!info || typeof info.stargazers_count !== 'number') return
        liveStars = info.stargazers_count
        if (typeof info.forks_count === 'number') liveForks = info.forks_count
        try {{
          sessionStorage.setItem(CACHE_KEY, JSON.stringify({{ ts: Date.now(), stars: liveStars, forks: liveForks }}))
        }} catch (_) {{}}
        renderHeroState(liveStars >= TARGET_STARS)
      }})
      .catch(() => {{}})
  }}

  /* Optional video slot mount when milestone_10k.mp4 or window.NX_10K_VIDEO_URL is present */
  const videoSlot = document.getElementById('optional-video-slot')
  const stageVideo = document.getElementById('stage-video')
  const videoSoundBtn = document.getElementById('video-sound-btn')
  const videoFsBtn = document.getElementById('video-fs-btn')
  const resolvedVideoUrl = (typeof window.NX_10K_VIDEO_URL === 'string' && window.NX_10K_VIDEO_URL)
    ? window.NX_10K_VIDEO_URL
    : ((videoSlot && videoSlot.dataset.defaultVideo) || '')
  if (resolvedVideoUrl && videoSlot && stageVideo) {{
    stageVideo.src = resolvedVideoUrl
    stageVideo.muted = true
    stageVideo.loop = true
    stageVideo.autoplay = true
    videoSlot.hidden = false
    if (typeof stageVideo.play === 'function') stageVideo.play().catch(() => {{}})
    if (videoSoundBtn) {{
      videoSoundBtn.addEventListener('click', () => {{
        stageVideo.muted = !stageVideo.muted
        videoSoundBtn.textContent = stageVideo.muted
          ? (COPY.lang === 'zh' ? '开启声音' : 'Unmute')
          : (COPY.lang === 'zh' ? '静音预览' : 'Mute')
      }})
    }}
    if (videoFsBtn) {{
      videoFsBtn.addEventListener('click', () => {{
        stageVideo.muted = false
        if (videoSoundBtn) videoSoundBtn.textContent = COPY.lang === 'zh' ? '静音预览' : 'Mute'
        if (stageVideo.requestFullscreen) stageVideo.requestFullscreen().catch(() => {{}})
        else if (stageVideo.webkitEnterFullscreen) stageVideo.webkitEnterFullscreen()
      }})
    }}
  }}

  function drawRoundedRect(ctx, x, y, w, h, r) {{
    const rr = Math.min(r, w / 2, h / 2)
    ctx.beginPath()
    ctx.moveTo(x + rr, y)
    ctx.arcTo(x + w, y, x + w, y + h, rr)
    ctx.arcTo(x + w, y + h, x, y + h, rr)
    ctx.arcTo(x, y + h, x, y, rr)
    ctx.arcTo(x, y, x + w, y, rr)
    ctx.closePath()
  }}

  /* Scroll-linked Growth Timeline */
  const curveGlow = document.getElementById('curve-glow-path')
  const pulseOuter = document.getElementById('curve-pulse-outer')
  const pulseDot = document.getElementById('curve-pulse-dot')
  const readoutStars = document.getElementById('curve-readout-stars')
  const readoutMeta = document.getElementById('curve-readout-meta')
  const msCards = Array.from(document.querySelectorAll('.ms-card[data-ms-idx]'))

  let curveTotalLen = 0
  if (curveGlow && typeof curveGlow.getTotalLength === 'function') {{
    curveTotalLen = curveGlow.getTotalLength()
    curveGlow.style.strokeDasharray = String(curveTotalLen)
  }}

  function setTimelineActive(idx) {{
    const safeIdx = Math.max(0, Math.min(MILESTONES.length - 1, idx))
    const ms = MILESTONES[safeIdx]
    if (!ms) return
    let ci = 0
    while (ci < msCards.length) {{
      msCards[ci].classList.toggle('active', ci === safeIdx)
      ci += 1
    }}
    let bestPtIdx = 0
    let bestDiff = Infinity
    let pi = 0
    while (pi < CURVE_PTS.length) {{
      const diff = Math.abs(CURVE_PTS[pi].stars - Number(ms.stars_at || 0))
      if (diff < bestDiff) {{
        bestDiff = diff
        bestPtIdx = pi
      }}
      pi += 1
    }}
    const ratio = CURVE_PTS.length > 1 ? bestPtIdx / (CURVE_PTS.length - 1) : 1
    if (curveGlow && curveTotalLen > 0) {{
      curveGlow.style.strokeDashoffset = String(curveTotalLen * (1 - Math.max(0.05, ratio)))
    }}
    const pt = CURVE_PTS[bestPtIdx]
    if (pt && pulseOuter && pulseDot) {{
      pulseOuter.setAttribute('cx', String(pt.x))
      pulseOuter.setAttribute('cy', String(pt.y))
      pulseDot.setAttribute('cx', String(pt.x))
      pulseDot.setAttribute('cy', String(pt.y))
    }}
    if (readoutStars) readoutStars.textContent = fmtNum(ms.stars_at) + ' ★'
    if (readoutMeta) readoutMeta.textContent = ms.tag + ' · ' + ms.date
  }}

  for (const card of msCards) {{
    card.addEventListener('click', (ev) => {{
      if (ev.target && ev.target.closest('a')) return
      setTimelineActive(Number(card.dataset.msIdx || 0))
    }})
  }}

  if (msCards.length > 0 && 'IntersectionObserver' in window) {{
    const io = new IntersectionObserver(
      (entries) => {{
        let chosen = -1
        for (const en of entries) {{
          if (en.isIntersecting) chosen = Number(en.target.dataset.msIdx || 0)
        }}
        if (chosen >= 0) setTimelineActive(chosen)
      }},
      {{ rootMargin: '-28% 0px -48% 0px', threshold: 0.1 }}
    )
    for (const c of msCards) io.observe(c)
  }}

  /* Interactive 3D Contributor Nebula (Fibonacci sphere + seeded PRNG) */
  const nebulaCanvas = document.getElementById('nebula-canvas')
  const nebulaSearch = document.getElementById('nebula-search')
  const nebulaSearchMsg = document.getElementById('nebula-search-msg')
  const contribChips = Array.from(document.querySelectorAll('.contrib-chip[data-login]'))
  const zoomInBtn = document.getElementById('nebula-zoom-in')
  const zoomOutBtn = document.getElementById('nebula-zoom-out')
  const zoomResetBtn = document.getElementById('nebula-reset')

  const cardAvatar = document.getElementById('contrib-avatar')
  const cardFallback = document.getElementById('contrib-avatar-fallback')
  const cardLogin = document.getElementById('contrib-login')
  const cardRole = document.getElementById('contrib-role')
  const cardCommits = document.getElementById('contrib-commits')
  const cardOrbit = document.getElementById('contrib-orbit')
  const cardProfile = document.getElementById('contrib-profile-link')

  function communityTagFor(c) {{
    const l = String((c && c.login) || '').toLowerCase()
    const isZh = COPY.lang === 'zh'
    if (l === 'lnpandy') return isZh ? '项目发起人' : 'NX2Apple Lead'
    if (l === 'v0lumehi') return isZh ? '核心架构' : 'Core Architecture'
    if (l === 'seedds') return isZh ? 'nxnative 引擎' : 'nxnative Engine'
    if (String((c && c.role_en) || '').toLowerCase().includes('core')) return isZh ? '核心共建' : 'Core Builder'
    return isZh ? '开源同行者' : 'Open Source'
  }}

  const bgStars = []
  const bgRng = mulberry32(943010000)
  let si = 0
  while (si < 1400) {{
    const u = bgRng() * 2 - 1
    const th = bgRng() * Math.PI * 2
    const r = 1.05 + bgRng() * 1.15
    const s = Math.sqrt(Math.max(0, 1 - u * u))
    bgStars.push({{
      x: s * Math.cos(th) * r,
      y: u * r,
      z: s * Math.sin(th) * r,
      size: 0.6 + bgRng() * 1.2,
      alpha: 0.14 + bgRng() * 0.42
    }})
    si += 1
  }}

  const goldenAngle = Math.PI * (3 - Math.sqrt(5))
  const heroSlots = {{
    v0lumehi: [0.46, -0.24, 0.85],
    lnpandy: [-0.46, -0.28, 0.84],
    seedds: [0.02, 0.24, 0.94]
  }}
  const restTotal = Math.max(1, CONTRIBUTORS.length - Object.keys(heroSlots).length)
  let restIdx = 0
  const nebulaNodes = CONTRIBUTORS.map((c, idx) => {{
    const key = String(c.login || '').toLowerCase()
    let x = 0
    let y = 0
    let z = 0
    if (heroSlots[key]) {{
      x = heroSlots[key][0]
      y = heroSlots[key][1]
      z = heroSlots[key][2]
    }} else {{
      const u = (restIdx + 0.5) / restTotal
      y = (1 - u * 2) * 0.92
      const radius = Math.sqrt(Math.max(0, 1 - y * y))
      const theta = goldenAngle * restIdx + 0.75
      x = Math.cos(theta) * radius
      z = Math.sin(theta) * radius
      restIdx += 1
    }}
    const weight = Math.log2(Number(c.contributions || 1) + 1)
    return {{
      index: idx,
      rank: idx + 1,
      data: c,
      x: x,
      y: y,
      z: z,
      baseR: 3.4 + Math.min(7.4, weight * 0.92),
      isGold: idx < 2 || Number(c.contributions || 0) >= 40 || key === 'seedds',
      sx: 0,
      sy: 0,
      sz: 0,
      sr: 0
    }}
  }})

  let rotY = 0.08
  let rotX = 0.06
  let velY = 0.0024
  let velX = 0
  let zoomLevel = 1.0
  let targetRotY = null
  let targetRotX = null
  let selectedIdx = 0
  let hoveredIdx = -1
  let isDragging = false
  let dragStartX = 0
  let dragStartY = 0
  let dragMoved = false
  let nebulaVisible = true

  function selectContributor(idx, focusOrbit) {{
    const node = nebulaNodes[idx]
    if (!node) return
    selectedIdx = idx
    const c = node.data
    if (cardLogin) cardLogin.textContent = '@' + c.login
    if (cardRole) cardRole.textContent = COPY.lang === 'zh' ? c.role_zh : c.role_en
    if (cardCommits) cardCommits.textContent = fmtNum(c.contributions)
    if (cardOrbit) cardOrbit.textContent = communityTagFor(c)
    if (cardProfile) cardProfile.href = c.html_url || ('https://github.com/' + encodeURIComponent(c.login))
    if (cardFallback) cardFallback.textContent = String(c.login || 'NX').slice(0, 2).toUpperCase()
    if (cardAvatar && cardFallback) {{
      cardAvatar.style.display = 'block'
      cardFallback.style.display = 'none'
      cardAvatar.alt = c.login
      cardAvatar.onerror = () => {{
        cardAvatar.style.display = 'none'
        cardFallback.style.display = 'grid'
      }}
      cardAvatar.src = 'https://avatars.githubusercontent.com/u/' + String(c.id) + '?v=4&s=160'
    }}
    for (const chip of contribChips) {{
      chip.classList.toggle('active', String(chip.dataset.login || '').toLowerCase() === c.login.toLowerCase())
    }}
    if (focusOrbit) {{
      targetRotY = -Math.atan2(node.x, node.z)
      const horiz = Math.sqrt(node.x * node.x + node.z * node.z)
      targetRotX = Math.atan2(node.y, Math.max(0.001, horiz)) * 0.72
      velY = 0
      velX = 0
    }}
  }}

  function renderNebulaFrame() {{
    if (!nebulaCanvas) return
    const rect = nebulaCanvas.getBoundingClientRect()
    const dpr = Math.min(window.devicePixelRatio || 1, 2)
    const w = Math.max(280, Math.round(rect.width * dpr))
    const h = Math.max(280, Math.round(rect.height * dpr))
    if (nebulaCanvas.width !== w || nebulaCanvas.height !== h) {{
      nebulaCanvas.width = w
      nebulaCanvas.height = h
    }}
    const ctx = nebulaCanvas.getContext('2d')
    if (!ctx) return

    if (targetRotY !== null && targetRotX !== null) {{
      const dy = Math.atan2(Math.sin(targetRotY - rotY), Math.cos(targetRotY - rotY))
      const dx = targetRotX - rotX
      rotY += dy * 0.11
      rotX += dx * 0.11
      if (Math.abs(dy) < 0.005 && Math.abs(dx) < 0.005) {{
        targetRotY = null
        targetRotX = null
      }}
    }} else if (!isDragging) {{
      rotY += velY
      rotX += velX
      velY = velY * 0.96 + 0.0022 * 0.04
      velX *= 0.92
      rotX = Math.max(-0.95, Math.min(0.95, rotX))
    }}

    ctx.clearRect(0, 0, w, h)
    const cx = w * 0.5
    const cy = h * 0.5
    const baseScale = Math.min(w, h) * 0.36 * zoomLevel
    const cosY = Math.cos(rotY)
    const sinY = Math.sin(rotY)
    const cosX = Math.cos(rotX)
    const sinX = Math.sin(rotX)

    /* Subtle equatorial orbit ring */
    ctx.save()
    ctx.beginPath()
    ctx.ellipse(cx, cy, baseScale * 1.12, baseScale * 0.34, 0.12, 0, Math.PI * 2)
    ctx.strokeStyle = 'rgba(56, 189, 248, 0.10)'
    ctx.lineWidth = 1.2 * dpr
    ctx.stroke()
    ctx.restore()

    /* Deep-space background starlight */
    for (const s of bgStars) {{
      const x1 = s.x * cosY + s.z * sinY
      const z1 = -s.x * sinY + s.z * cosY
      const y2 = s.y * cosX - z1 * sinX
      const z2 = s.y * sinX + z1 * cosX
      const persp = 3.2 / (3.2 - z2)
      if (persp <= 0) continue
      const px = cx + x1 * baseScale * persp
      const py = cy + y2 * baseScale * persp
      if (px < -4 || px > w + 4 || py < -4 || py > h + 4) continue
      ctx.fillStyle = 'rgba(203, 213, 225, ' + (s.alpha * Math.min(1, persp * 0.7)).toFixed(3) + ')'
      ctx.fillRect(px, py, s.size * dpr, s.size * dpr)
    }}

    /* Project and depth-sort contributor stars */
    const projected = []
    for (const n of nebulaNodes) {{
      const x1 = n.x * cosY + n.z * sinY
      const z1 = -n.x * sinY + n.z * cosY
      const y2 = n.y * cosX - z1 * sinX
      const z2 = n.y * sinX + z1 * cosX
      const persp = 2.7 / (2.7 - z2)
      n.sx = cx + x1 * baseScale * persp
      n.sy = cy + y2 * baseScale * persp
      n.sz = z2
      n.sr = n.baseR * persp * dpr
      projected.push(n)
    }}
    projected.sort((a, b) => a.sz - b.sz)

    for (const n of projected) {{
      const isSelected = n.index === selectedIdx
      const isHovered = n.index === hoveredIdx
      const frontFade = Math.max(0.32, Math.min(1.0, (n.sz + 1.15) / 1.9))
      const glowR = n.sr * (isSelected ? 4.2 : (isHovered ? 3.5 : 2.6))
      const grad = ctx.createRadialGradient(n.sx, n.sy, 0, n.sx, n.sy, glowR)
      if (n.isGold || isSelected) {{
        grad.addColorStop(0, 'rgba(253, 230, 138, ' + (0.95 * frontFade).toFixed(3) + ')')
        grad.addColorStop(0.35, 'rgba(245, 196, 81, ' + (0.48 * frontFade).toFixed(3) + ')')
        grad.addColorStop(1, 'rgba(245, 196, 81, 0)')
      }} else {{
        grad.addColorStop(0, 'rgba(224, 242, 254, ' + (0.92 * frontFade).toFixed(3) + ')')
        grad.addColorStop(0.35, 'rgba(56, 189, 248, ' + (0.46 * frontFade).toFixed(3) + ')')
        grad.addColorStop(1, 'rgba(56, 189, 248, 0)')
      }}
      ctx.beginPath()
      ctx.arc(n.sx, n.sy, glowR, 0, Math.PI * 2)
      ctx.fillStyle = grad
      ctx.fill()

      ctx.beginPath()
      ctx.arc(n.sx, n.sy, n.sr * (isSelected ? 1.25 : 0.85), 0, Math.PI * 2)
      ctx.fillStyle = n.isGold || isSelected ? '#FFFBEB' : '#E0F2FE'
      ctx.fill()

      if (isSelected || isHovered) {{
        ctx.beginPath()
        ctx.arc(n.sx, n.sy, n.sr * 2.1, 0, Math.PI * 2)
        ctx.strokeStyle = isSelected ? 'rgba(245, 196, 81, 0.85)' : 'rgba(56, 189, 248, 0.72)'
        ctx.lineWidth = 1.5 * dpr
        ctx.stroke()
      }}

    }}

    const labelCandidates = projected
      .filter((n) => n.index === selectedIdx || n.index === hoveredIdx || (n.sz > 0.15 && (n.isGold || n.index < 10)))
      .sort((a, b) => {{
        const pa = a.index === selectedIdx ? 3 : (a.index === hoveredIdx ? 2 : (a.isGold ? 1 : 0))
        const pb = b.index === selectedIdx ? 3 : (b.index === hoveredIdx ? 2 : (b.isGold ? 1 : 0))
        if (pb !== pa) return pb - pa
        return b.sz - a.sz
      }})
    const placedBoxes = []
    for (const n of labelCandidates) {{
      const isSelected = n.index === selectedIdx
      const isHovered = n.index === hoveredIdx
      const frontFade = Math.max(0.42, Math.min(1.0, (n.sz + 1.15) / 1.9))
      const fontPx = Math.round((isSelected ? 12.5 : 11) * dpr)
      ctx.font = (isSelected ? '700 ' : '600 ') + fontPx + 'px monospace'
      const text = '@' + n.data.login
      const tw = ctx.measureText(text).width
      const tx = n.sx + n.sr * 1.5 + 5 * dpr
      const ty = n.sy + 4 * dpr
      const bx1 = tx - 4 * dpr
      const by1 = ty - fontPx - 2 * dpr
      const bx2 = tx + tw + 6 * dpr
      const by2 = ty + 4 * dpr
      if (bx2 > w - 12 * dpr || by1 < 12 * dpr || by2 > h - 42 * dpr) {{
        if (!isSelected && !isHovered) continue
      }}
      const collides = placedBoxes.some((b) => !(bx2 < b.x1 || bx1 > b.x2 || by2 < b.y1 || by1 > b.y2))
      if (collides && !isSelected && !isHovered) continue
      placedBoxes.push({{ x1: bx1, y1: by1, x2: bx2, y2: by2 }})
      ctx.textAlign = 'left'
      ctx.fillStyle = isSelected ? '#FDE68A' : 'rgba(248, 250, 252, ' + (0.90 * frontFade).toFixed(3) + ')'
      ctx.fillText(text, tx, ty)
    }}
  }}

  function findHitNode(clientX, clientY) {{
    if (!nebulaCanvas) return -1
    const rect = nebulaCanvas.getBoundingClientRect()
    const dpr = Math.min(window.devicePixelRatio || 1, 2)
    const mx = (clientX - rect.left) * dpr
    const my = (clientY - rect.top) * dpr
    let best = -1
    let bestDist = 26 * dpr
    for (const n of nebulaNodes) {{
      const dist = Math.hypot(mx - n.sx, my - n.sy)
      if (dist < bestDist) {{
        bestDist = dist
        best = n.index
      }}
    }}
    return best
  }}

  if (nebulaCanvas) {{
    nebulaCanvas.addEventListener('pointerdown', (ev) => {{
      isDragging = true
      dragMoved = false
      dragStartX = ev.clientX
      dragStartY = ev.clientY
      targetRotY = null
      targetRotX = null
      nebulaCanvas.classList.add('dragging')
      if (nebulaCanvas.setPointerCapture) {{
        try {{ nebulaCanvas.setPointerCapture(ev.pointerId) }} catch (_) {{}}
      }}
    }})
    nebulaCanvas.addEventListener('pointermove', (ev) => {{
      if (isDragging) {{
        const dx = ev.clientX - dragStartX
        const dy = ev.clientY - dragStartY
        if (Math.abs(dx) > 3 || Math.abs(dy) > 3) dragMoved = true
        dragStartX = ev.clientX
        dragStartY = ev.clientY
        rotY += dx * 0.0075
        rotX = Math.max(-0.95, Math.min(0.95, rotX + dy * 0.0055))
        velY = dx * 0.0018
        velX = dy * 0.0012
      }} else {{
        hoveredIdx = findHitNode(ev.clientX, ev.clientY)
      }}
    }})
    const endDrag = (ev) => {{
      if (!isDragging) return
      isDragging = false
      nebulaCanvas.classList.remove('dragging')
      if (!dragMoved) {{
        const hit = findHitNode(ev.clientX, ev.clientY)
        if (hit >= 0) selectContributor(hit, true)
      }}
    }}
    nebulaCanvas.addEventListener('pointerup', endDrag)
    nebulaCanvas.addEventListener('pointercancel', () => {{
      isDragging = false
      nebulaCanvas.classList.remove('dragging')
    }})
    nebulaCanvas.addEventListener('pointerleave', () => {{
      hoveredIdx = -1
    }})
  }}

  if (zoomInBtn) zoomInBtn.addEventListener('click', () => {{ zoomLevel = Math.min(1.55, zoomLevel + 0.16) }})
  if (zoomOutBtn) zoomOutBtn.addEventListener('click', () => {{ zoomLevel = Math.max(0.72, zoomLevel - 0.16) }})
  if (zoomResetBtn) {{
    zoomResetBtn.addEventListener('click', () => {{
      zoomLevel = 1.0
      rotY = 0.35
      rotX = 0.18
      targetRotY = null
      targetRotX = null
    }})
  }}

  for (const chip of contribChips) {{
    chip.addEventListener('click', () => {{
      const login = String(chip.dataset.login || '').toLowerCase()
      const idx = nebulaNodes.findIndex((n) => n.data.login.toLowerCase() === login)
      if (idx >= 0) {{
        if (nebulaSearchMsg) nebulaSearchMsg.textContent = ''
        selectContributor(idx, true)
      }}
    }})
  }}

  if (nebulaSearch) {{
    nebulaSearch.addEventListener('input', () => {{
      const q = nebulaSearch.value.trim().toLowerCase()
      if (!q) {{
        if (nebulaSearchMsg) nebulaSearchMsg.textContent = ''
        return
      }}
      let idx = nebulaNodes.findIndex((n) => n.data.login.toLowerCase() === q)
      if (idx < 0) idx = nebulaNodes.findIndex((n) => n.data.login.toLowerCase().includes(q))
      if (idx >= 0) {{
        if (nebulaSearchMsg) nebulaSearchMsg.textContent = ''
        selectContributor(idx, true)
      }} else if (nebulaSearchMsg) {{
        nebulaSearchMsg.textContent = COPY.nebulaNoMatch
      }}
    }})
  }}

  if (nebulaCanvas && 'IntersectionObserver' in window) {{
    const nio = new IntersectionObserver((entries) => {{
      for (const en of entries) nebulaVisible = en.isIntersecting
    }}, {{ threshold: 0.05 }})
    nio.observe(nebulaCanvas)
  }}

  function nebulaLoop() {{
    if (nebulaVisible) renderNebulaFrame()
    requestAnimationFrame(nebulaLoop)
  }}

  /* 10K Pioneer Card Studio (16:9 & 3:4 offline HD Canvas, never tainted) */
  const studioInput = document.getElementById('studio-handle')
  const studioCanvas = document.getElementById('studio-canvas')
  const studioStatus = document.getElementById('studio-status')
  const studioRenderBtn = document.getElementById('studio-render-btn')
  const studioDownloadBtn = document.getElementById('studio-download-btn')
  const studioCopyBtn = document.getElementById('studio-copy-btn')
  const ratioButtons = Array.from(document.querySelectorAll('.ratio-btn[data-ratio]'))

  let cardRatio = '16:9'
  let cardRenderSeq = 0
  let lastCardTag = '10K PIONEER'
  const avatarCache = Object.create(null)

  function drawCardArtwork(handleRaw, avatarImg) {{
    if (!studioCanvas) return
    const isPortrait = cardRatio === '3:4'
    const W = isPortrait ? 1200 : 1600
    const H = isPortrait ? 1600 : 900
    studioCanvas.width = W
    studioCanvas.height = H
    studioCanvas.classList.toggle('portrait', isPortrait)
    const ctx = studioCanvas.getContext('2d')
    if (!ctx) return

    const cleanHandle = String(handleRaw || '').trim().replace(/^@+/, '')
    const displayHandle = cleanHandle || 'Pioneer'
    const matched = CONTRIBUTORS.find((c) => c.login.toLowerCase() === cleanHandle.toLowerCase())
    const isCore = Boolean(matched)
    const pioneerNo = String(1001 + (fnvHash(displayHandle) % 8999))
    const stampDate = new Date().toISOString().slice(0, 10)
    const badgeLabel = isCore ? COPY.studioBadgeCore : (COPY.studioBadgePioneer + ' #' + pioneerNo)
    lastCardTag = badgeLabel

    if (studioStatus) {{
      studioStatus.classList.toggle('is-core', isCore)
      studioStatus.textContent = isCore
        ? COPY.studioStatusCore.replace('{{commits}}', fmtNum(matched.contributions))
        : COPY.studioStatusPioneer.replace('{{num}}', pioneerNo)
    }}

    /* Deep obsidian gradient base */
    const bg = ctx.createLinearGradient(0, 0, W, H)
    bg.addColorStop(0, '#05070B')
    bg.addColorStop(0.5, '#0B1019')
    bg.addColorStop(1, '#06080E')
    ctx.fillStyle = bg
    ctx.fillRect(0, 0, W, H)

    /* Aurora and champagne gold atmosphere */
    const g1 = ctx.createRadialGradient(W * 0.16, H * 0.16, 20, W * 0.16, H * 0.16, W * 0.62)
    g1.addColorStop(0, isCore ? 'rgba(245, 196, 81, 0.24)' : 'rgba(56, 189, 248, 0.22)')
    g1.addColorStop(1, 'rgba(5, 6, 8, 0)')
    ctx.fillStyle = g1
    ctx.fillRect(0, 0, W, H)

    const g2 = ctx.createRadialGradient(W * 0.86, H * 0.84, 20, W * 0.86, H * 0.84, W * 0.56)
    g2.addColorStop(0, isCore ? 'rgba(56, 189, 248, 0.18)' : 'rgba(245, 196, 81, 0.16)')
    g2.addColorStop(1, 'rgba(5, 6, 8, 0)')
    ctx.fillStyle = g2
    ctx.fillRect(0, 0, W, H)

    /* Seeded starfield and orbital arcs */
    const rng = mulberry32(fnvHash(displayHandle) ^ 10000)
    let ki = 0
    while (ki < 160) {{
      const sx = rng() * W
      const sy = rng() * H
      const sr = 0.9 + rng() * 2.1
      ctx.beginPath()
      ctx.arc(sx, sy, sr, 0, Math.PI * 2)
      ctx.fillStyle = ki % 5 === 0 ? 'rgba(245, 196, 81, 0.55)' : 'rgba(226, 232, 240, 0.34)'
      ctx.fill()
      ki += 1
    }}

    ctx.save()
    ctx.strokeStyle = isCore ? 'rgba(245, 196, 81, 0.20)' : 'rgba(56, 189, 248, 0.18)'
    ctx.lineWidth = 2
    ctx.beginPath()
    ctx.arc(W * 0.82, H * 0.22, W * 0.36, 0, Math.PI * 2)
    ctx.stroke()
    ctx.beginPath()
    ctx.arc(W * 0.18, H * 0.86, W * 0.30, 0, Math.PI * 2)
    ctx.stroke()
    ctx.restore()

    /* Inner frosted glass frame */
    const pad = isPortrait ? 64 : 56
    drawRoundedRect(ctx, pad, pad, W - pad * 2, H - pad * 2, 38)
    ctx.fillStyle = 'rgba(11, 15, 23, 0.72)'
    ctx.fill()
    ctx.strokeStyle = isCore ? 'rgba(245, 196, 81, 0.42)' : 'rgba(255, 255, 255, 0.14)'
    ctx.lineWidth = 2
    ctx.stroke()

    /* Top brand bar */
    ctx.textAlign = 'left'
    ctx.fillStyle = '#F8FAFC'
    ctx.font = '800 ' + (isPortrait ? 34 : 30) + 'px -apple-system, BlinkMacSystemFont, sans-serif'
    ctx.fillText('NX2Apple', pad + 48, pad + 78)

    ctx.fillStyle = 'rgba(148, 163, 184, 0.86)'
    ctx.font = '600 ' + (isPortrait ? 22 : 20) + 'px monospace'
    ctx.textAlign = 'right'
    ctx.fillText('10,000 STARS MILESTONE', W - pad - 48, pad + 76)

    /* Avatar or geometric aurora ring fallback */
    const avR = isPortrait ? 132 : 104
    const avX = isPortrait ? W * 0.5 : pad + 188
    const avY = isPortrait ? pad + 310 : H * 0.49

    ctx.save()
    ctx.beginPath()
    ctx.arc(avX, avY, avR + 10, 0, Math.PI * 2)
    const ringGrad = ctx.createLinearGradient(avX - avR, avY - avR, avX + avR, avY + avR)
    ringGrad.addColorStop(0, isCore ? '#FDE68A' : '#38BDF8')
    ringGrad.addColorStop(1, isCore ? '#F5C451' : '#2DD4BF')
    ctx.strokeStyle = ringGrad
    ctx.lineWidth = 6
    ctx.stroke()

    ctx.beginPath()
    ctx.arc(avX, avY, avR, 0, Math.PI * 2)
    ctx.clip()
    if (avatarImg) {{
      ctx.drawImage(avatarImg, avX - avR, avY - avR, avR * 2, avR * 2)
    }} else {{
      const avBg = ctx.createRadialGradient(avX - avR * 0.25, avY - avR * 0.25, 10, avX, avY, avR)
      avBg.addColorStop(0, isCore ? '#2D2412' : '#13283B')
      avBg.addColorStop(1, '#090D14')
      ctx.fillStyle = avBg
      ctx.fillRect(avX - avR, avY - avR, avR * 2, avR * 2)
      ctx.strokeStyle = isCore ? 'rgba(245, 196, 81, 0.45)' : 'rgba(56, 189, 248, 0.45)'
      ctx.lineWidth = 3
      ctx.beginPath()
      ctx.arc(avX, avY, avR * 0.68, 0, Math.PI * 2)
      ctx.stroke()
      ctx.textAlign = 'center'
      ctx.fillStyle = isCore ? '#FDE68A' : '#E0F2FE'
      ctx.font = '800 ' + (isPortrait ? 78 : 64) + 'px monospace'
      ctx.fillText(displayHandle.slice(0, 2).toUpperCase(), avX, avY + (isPortrait ? 26 : 22))
    }}
    ctx.restore()

    /* Identity block */
    const textX = isPortrait ? W * 0.5 : pad + 356
    const textAlign = isPortrait ? 'center' : 'left'
    ctx.textAlign = textAlign

    const pillW = isPortrait ? 430 : 390
    const pillH = 54
    const pillX = isPortrait ? (W - pillW) / 2 : textX
    const pillY = isPortrait ? avY + avR + 68 : pad + 188
    drawRoundedRect(ctx, pillX, pillY, pillW, pillH, 999)
    ctx.fillStyle = isCore ? 'rgba(245, 196, 81, 0.20)' : 'rgba(56, 189, 248, 0.16)'
    ctx.fill()
    ctx.strokeStyle = isCore ? '#F5C451' : '#38BDF8'
    ctx.lineWidth = 2
    ctx.stroke()
    ctx.textAlign = 'center'
    ctx.fillStyle = isCore ? '#FDE68A' : '#BAE6FD'
    ctx.font = '800 22px monospace'
    ctx.fillText(badgeLabel, pillX + pillW / 2, pillY + 35)

    ctx.textAlign = textAlign
    ctx.fillStyle = '#F8FAFC'
    ctx.font = '800 ' + (isPortrait ? 68 : 66) + 'px -apple-system, BlinkMacSystemFont, sans-serif'
    ctx.fillText('@' + displayHandle, textX, pillY + (isPortrait ? 142 : 136))

    ctx.fillStyle = 'rgba(203, 213, 225, 0.88)'
    ctx.font = '600 ' + (isPortrait ? 30 : 28) + 'px -apple-system, BlinkMacSystemFont, sans-serif'
    const subLine = isCore
      ? (COPY.lang === 'zh' ? matched.role_zh + ' · ' + fmtNum(matched.contributions) + ' 次提交' : matched.role_en + ' · ' + fmtNum(matched.contributions) + ' Commits')
      : (COPY.lang === 'zh' ? '原生 Metal 跨平台生态见证者' : 'Witness of the Native Metal Milestone')
    ctx.fillText(subLine, textX, pillY + (isPortrait ? 204 : 192))

    /* Portrait mid-card milestone telemetry band for optical balance */
    if (isPortrait) {{
      const bandY = pillY + 258
      const bandW = W - pad * 2 - 96
      const bandX = pad + 48
      drawRoundedRect(ctx, bandX, bandY, bandW, 118, 22)
      ctx.fillStyle = 'rgba(255, 255, 255, 0.035)'
      ctx.fill()
      ctx.strokeStyle = 'rgba(255, 255, 255, 0.10)'
      ctx.lineWidth = 1.5
      ctx.stroke()

      const cols = [
        {{ v: fmtCompactK(REPO.desktop_downloads || 300192), l: COPY.lang === 'zh' ? '桌面端下载' : 'DOWNLOADS' }},
        {{ v: '-' + String(REPO.engine_shrink_pct || 60) + '%', l: COPY.lang === 'zh' ? '包体瘦身' : 'ENGINE SIZE' }},
        {{ v: String(REPO.languages_count || 10), l: COPY.lang === 'zh' ? '支持语言' : 'LANGUAGES' }}
      ]
      let mi = 0
      while (mi < cols.length) {{
        const mx = bandX + (bandW / 3) * (mi + 0.5)
        ctx.textAlign = 'center'
        ctx.fillStyle = mi === 0 ? '#FDE68A' : '#E0F2FE'
        ctx.font = '800 34px monospace'
        ctx.fillText(cols[mi].v, mx, bandY + 56)
        ctx.fillStyle = 'rgba(148, 163, 184, 0.88)'
        ctx.font = '600 18px -apple-system, BlinkMacSystemFont, sans-serif'
        ctx.fillText(cols[mi].l, mx, bandY + 92)
        mi += 1
      }}
    }}

    /* Big 10,000 Star hallmark */
    const bigY = isPortrait ? H - pad - 236 : H - pad - 150
    ctx.textAlign = textAlign
    ctx.fillStyle = '#F5C451'
    ctx.font = '800 ' + (isPortrait ? 112 : 84) + 'px monospace'
    ctx.fillText('10,000 ★', textX, bigY)

    /* Bottom metadata footer */
    ctx.beginPath()
    ctx.moveTo(pad + 48, H - pad - 110)
    ctx.lineTo(W - pad - 48, H - pad - 110)
    ctx.strokeStyle = 'rgba(255, 255, 255, 0.12)'
    ctx.lineWidth = 1.5
    ctx.stroke()

    ctx.textAlign = 'left'
    ctx.fillStyle = 'rgba(148, 163, 184, 0.90)'
    ctx.font = '600 22px monospace'
    ctx.fillText('github.com/LNPANDY/NX2Apple', pad + 48, H - pad - 56)

    ctx.textAlign = 'right'
    ctx.fillText(stampDate + ' · v' + String(REPO.latest_version || '1.5.4'), W - pad - 48, H - pad - 56)

    /* Guard against tainted canvas SecurityError */
    try {{
      studioCanvas.toDataURL('image/png')
    }} catch (_) {{
      if (avatarImg) drawCardArtwork(handleRaw, null)
    }}
  }}

  function renderCardWithHandle() {{
    const handle = studioInput ? studioInput.value.trim().replace(/^@+/, '') : ''
    cardRenderSeq += 1
    const seq = cardRenderSeq

    if (!/^[A-Za-z0-9-]{{1,39}}$/.test(handle)) {{
      drawCardArtwork(handle, null)
      return
    }}
    const matched = CONTRIBUTORS.find((c) => c.login.toLowerCase() === handle.toLowerCase())
    const src = matched
      ? ('https://avatars.githubusercontent.com/u/' + String(matched.id) + '?v=4&s=240')
      : ('https://avatars.githubusercontent.com/' + encodeURIComponent(handle) + '?size=240')
    if (avatarCache[src]) {{
      drawCardArtwork(handle, avatarCache[src])
      return
    }}
    drawCardArtwork(handle, null)
    const img = new Image()
    img.crossOrigin = 'anonymous'
    let settled = false
    const timer = setTimeout(() => {{ settled = true }}, 6000)
    img.onload = () => {{
      clearTimeout(timer)
      if (settled) return
      settled = true
      avatarCache[src] = img
      if (seq === cardRenderSeq) drawCardArtwork(handle, img)
    }}
    img.onerror = () => {{
      clearTimeout(timer)
      settled = true
    }}
    img.src = src
  }}

  let inputDebounce = 0
  if (studioInput) {{
    studioInput.addEventListener('input', () => {{
      if (inputDebounce) clearTimeout(inputDebounce)
      inputDebounce = setTimeout(renderCardWithHandle, 260)
    }})
    studioInput.addEventListener('keydown', (ev) => {{
      if (ev.key === 'Enter') {{
        ev.preventDefault()
        renderCardWithHandle()
      }}
    }})
  }}
  if (studioRenderBtn) studioRenderBtn.addEventListener('click', renderCardWithHandle)

  for (const btn of ratioButtons) {{
    btn.addEventListener('click', () => {{
      cardRatio = btn.dataset.ratio === '3:4' ? '3:4' : '16:9'
      for (const other of ratioButtons) other.classList.toggle('active', other === btn)
      renderCardWithHandle()
    }})
  }}

  if (studioDownloadBtn && studioCanvas) {{
    studioDownloadBtn.addEventListener('click', () => {{
      const cleanName = (studioInput ? studioInput.value.trim().replace(/[^A-Za-z0-9_-]/g, '') : '') || 'pioneer'
      const suffix = cardRatio === '3:4' ? '3x4' : '16x9'
      const filename = 'nx2apple-10k-' + cleanName.toLowerCase() + '-' + suffix + '.png'
      const finish = (href, revoke) => {{
        const a = document.createElement('a')
        a.href = href
        a.download = filename
        document.body.appendChild(a)
        a.click()
        a.remove()
        if (revoke) setTimeout(() => URL.revokeObjectURL(href), 1000)
        showToast(COPY.studioSaved)
      }}
      if (typeof studioCanvas.toBlob === 'function') {{
        studioCanvas.toBlob((blob) => {{
          if (!blob) return
          finish(URL.createObjectURL(blob), true)
        }}, 'image/png')
      }} else {{
        finish(studioCanvas.toDataURL('image/png'), false)
      }}
    }})
  }}

  if (studioCopyBtn) {{
    studioCopyBtn.addEventListener('click', () => {{
      const txt = COPY.studioShareText.replace('{{tag}}', lastCardTag)
      if (navigator.clipboard && navigator.clipboard.writeText) {{
        navigator.clipboard.writeText(txt).catch(() => {{}})
      }}
      showToast(COPY.studioCopied)
    }})
  }}

  /* Initial hydration */
  renderHeroState(false)
  hydrateLiveRepoStats()
  if (MILESTONES.length > 0) setTimelineActive(MILESTONES.length - 1)
  if (nebulaNodes.length > 0) selectContributor(0, false)
  renderCardWithHandle()
  renderNebulaFrame()
  requestAnimationFrame(nebulaLoop)

  window.addEventListener('resize', () => {{
    if (nebulaVisible) renderNebulaFrame()
  }})
}})()
"""


def render_10k_page(
    data: dict[str, object],
    lang: str,
    base_url: str,
    icon_uri: str,
    cf_beacon_token: str = '',
    google_site_verification: str = bp.DEFAULT_GOOGLE_SITE_VERIFICATION,
    video_href: str = '',
) -> str:
    strings = UI_10K_STRINGS[lang]
    repo: dict[str, object] = data['repo']  # type: ignore[assignment]
    history: list[dict[str, object]] = data['star_history']  # type: ignore[assignment]
    milestones: list[dict[str, object]] = data['milestones']  # type: ignore[assignment]
    contributors: list[dict[str, object]] = data['contributors']  # type: ignore[assignment]

    base = base_url.rstrip('/')
    canonical = f'{base}/zh/10k/' if lang == 'zh' else f'{base}/10k/'
    en_alt = f'{base}/10k/'
    zh_alt = f'{base}/zh/10k/'
    en_href = '../../10k/?lang=en' if lang == 'zh' else './'
    zh_href = './' if lang == 'zh' else '../zh/10k/'
    portal_href = '../'

    stars = int(repo['stars'])
    target_stars = int(repo['target_stars'])
    forks = int(repo['forks'])
    commits = int(repo['commits'])
    desktop_dl = int(repo['desktop_downloads'])
    mac_dl = int(repo['mac_downloads'])
    win_dl = int(repo['win_downloads'])
    mac_pct = round((mac_dl / max(1, desktop_dl)) * 100)
    win_pct = max(1, 100 - mac_pct)
    shrink_pct = int(repo['engine_shrink_pct'])
    size_before = float(repo['engine_size_before_mb'])
    size_after = float(repo['engine_size_after_mb'])
    after_width_pct = round((size_after / max(1.0, size_before)) * 100, 1)
    saved_mb = int(repo['unpacked_saved_mb'])
    upstream_profiles = int(repo['upstream_profiles'])
    upstream_url = str(repo['upstream_url'])
    languages_count = int(repo['languages_count'])

    favicon_tag = f'<link rel="icon" type="image/png" href="{html.escape(icon_uri, quote=True)}">' if icon_uri else ''
    clean_gsc = bp.normalize_google_site_verification(google_site_verification)
    gsc_meta_tag = (
        f'<meta name="google-site-verification" content="{html.escape(clean_gsc, quote=True)}">\n'
        if clean_gsc
        else ''
    )
    brand_img = (
        f'<img class="brand-icon" src="{html.escape(icon_uri, quote=True)}" alt="NX2Apple icon">'
        if icon_uri
        else '<div class="brand-fallback" aria-hidden="true">nx</div>'
    )

    star_svg = '<svg viewBox="0 0 16 16" aria-hidden="true"><path d="M8 .25a.75.75 0 0 1 .673.418l1.882 3.815 4.21.612a.75.75 0 0 1 .416 1.279l-3.046 2.97.719 4.192a.751.751 0 0 1-1.088.791L8 12.347l-3.766 1.98a.75.75 0 0 1-1.088-.79l.72-4.194L.818 6.374a.75.75 0 0 1 .416-1.28l4.21-.611L7.327.668A.75.75 0 0 1 8 .25Z"></path></svg>'
    spark_svg = '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.6" aria-hidden="true"><path d="M8 1.5 9.8 6.2 14.5 8 9.8 9.8 8 14.5 6.2 9.8 1.5 8 6.2 6.2 8 1.5Z"></path></svg>'
    search_svg = '<svg viewBox="0 0 16 16" fill="currentColor" aria-hidden="true"><path d="M10.68 11.74a6 6 0 0 1-7.922-8.982 6 6 0 0 1 8.982 7.922l3.04 3.04a.749.749 0 0 1-.326 1.275.749.749 0 0 1-.734-.215ZM11.5 7a4.499 4.499 0 1 0-8.997 0A4.499 4.499 0 0 0 11.5 7Z"></path></svg>'
    arrow_svg = '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.7" aria-hidden="true"><path d="M4.5 11.5 11.5 4.5M6 4.5h5.5V10"></path></svg>'

    timeline_svg, curve_points = build_timeline_svg(history, target_stars)

    ms_cards_parts: list[str] = []
    for idx, ms in enumerate(milestones):
        title = str(ms['title_zh'] if lang == 'zh' else ms['title_en'])
        desc = str(ms['desc_zh'] if lang == 'zh' else ms['desc_en'])
        highlights = list(ms['highlights_zh'] if lang == 'zh' else ms['highlights_en'])  # type: ignore[arg-type]
        stars_n = int(ms['stars_at'])
        if lang == 'en' and stars_n == 1:
            stars_label = '1 star'
        else:
            stars_label = strings['timeline_stars_label'].format(stars=format_comma(stars_n))
        chips_html = ''.join(f'<span class="ms-chip">{html.escape(str(h))}</span>' for h in highlights)
        active_cls = ' active' if idx == len(milestones) - 1 else ''
        ms_cards_parts.append(
            f'<article class="ms-card{active_cls}" data-ms-idx="{idx}">'
            f'<div class="ms-top">'
            f'<div class="ms-meta"><span class="ms-tag">{html.escape(str(ms["tag"]))}</span>'
            f'<span class="ms-date">{html.escape(str(ms["date"]))}</span></div>'
            f'<span class="ms-stars">{html.escape(stars_label)}</span>'
            f'</div>'
            f'<h3>{html.escape(title)}</h3>'
            f'<p>{html.escape(desc)}</p>'
            f'<div class="ms-chips">{chips_html}</div>'
            f'<a class="ms-link" href="{html.escape(str(ms["url"]), quote=True)}" target="_blank" rel="noopener noreferrer">'
            f'<span>{html.escape(strings["timeline_open_release"])}</span>{arrow_svg}</a>'
            f'</article>'
        )

    quick_contribs = contributors[:7]
    chips_parts: list[str] = []
    for idx, c in enumerate(quick_contribs):
        active_cls = ' active' if idx == 0 else ''
        login = str(c['login'])
        chips_parts.append(
            f'<button type="button" class="contrib-chip{active_cls}" data-login="{html.escape(login, quote=True)}">@{html.escape(login)}</button>'
        )

    first_c = contributors[0] if contributors else {'login': 'LNPANDY', 'id': 90243050, 'contributions': 1, 'html_url': bp.REPO_URL, 'role_en': 'Founder & Lead', 'role_zh': '发起人与主维护者'}
    first_login = str(first_c['login'])
    first_role = str(first_c['role_zh'] if lang == 'zh' else first_c['role_en'])
    first_commits = format_comma(int(first_c['contributions']))
    first_orbit = '核心架构' if (lang == 'zh' and first_login.lower() == 'v0lumehi') else ('Core Architecture' if first_login.lower() == 'v0lumehi' else ('开源同行者' if lang == 'zh' else 'Open Source'))
    first_url = str(first_c['html_url'])

    ring_circ = round(2 * math.pi * 86, 2)
    pct_init = min(100.0, (stars / max(1, target_stars)) * 100.0)
    ring_offset = round(ring_circ * (1.0 - pct_init / 100.0), 2)
    remaining_init = max(0, target_stars - stars)

    client_payload = {
        'repo': repo,
        'star_history': history,
        'milestones': milestones,
        'contributors': contributors,
        'curve_points': curve_points,
    }
    data_json = bp.safe_json_for_script(client_payload)
    css = build_css_10k()
    head_lang_tag = f'<script>{build_head_lang_script_10k()}</script>\n' if lang == 'en' else ''
    js = build_js_10k(lang, strings)
    beacon_tag = bp.render_cf_beacon_script(cf_beacon_token)

    bento_a_desc = strings['bento_a_desc'].format(before=size_before, after=size_after, saved=saved_mb)
    bento_a_after = strings['bento_a_after'].format(pct=shrink_pct)
    bento_a_saved = strings['bento_a_saved'].format(saved=saved_mb)
    bento_d_desc = strings['bento_d_desc'].format(profiles=upstream_profiles)
    bento_d_profiles = strings['bento_d_profiles'].format(profiles=upstream_profiles)

    video_sound_label = '开启声音' if lang == 'zh' else 'Unmute'
    video_fs_label = '有声全屏' if lang == 'zh' else 'Fullscreen with Sound'
    video_attr = f' data-default-video="{html.escape(video_href, quote=True)}"' if video_href else ''

    return f"""<!doctype html>
<html lang="{html.escape(strings['html_lang'], quote=True)}">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="index, follow">
{gsc_meta_tag}<title>{html.escape(strings['page_title'])}</title>
<meta name="description" content="{html.escape(strings['meta_desc'], quote=True)}">
<meta property="og:title" content="{html.escape(strings['page_title'], quote=True)}">
<meta property="og:description" content="{html.escape(strings['meta_desc'], quote=True)}">
<meta property="og:type" content="website">
<meta property="og:url" content="{html.escape(canonical, quote=True)}">
<link rel="canonical" href="{html.escape(canonical, quote=True)}">
<link rel="alternate" hreflang="en" href="{html.escape(en_alt, quote=True)}">
<link rel="alternate" hreflang="zh-Hans" href="{html.escape(zh_alt, quote=True)}">
<link rel="alternate" hreflang="x-default" href="{html.escape(en_alt, quote=True)}">
{favicon_tag}
{head_lang_tag}<style>{css}</style>
</head>
<body data-mode="sprint">
<header class="topbar">
  <div class="wrap topbar-inner">
    <a class="brand" href="{html.escape(portal_href, quote=True)}">
      {brand_img}
      <span class="brand-text"><b>NX2Apple</b><span>{html.escape(strings['brand_sub'])}</span></span>
    </a>
    <nav class="top-nav" aria-label="Sections">
      <a class="nav-link portal-link" href="{html.escape(portal_href, quote=True)}">{html.escape(strings['nav_portal'])}</a>
      <a class="nav-link" href="#timeline">{html.escape(strings['nav_timeline'])}</a>
      <a class="nav-link" href="#nebula">{html.escape(strings['nav_nebula'])}</a>
      <a class="nav-link" href="#studio">{html.escape(strings['nav_studio'])}</a>
    </nav>
    <div class="top-actions">
      <div class="lang-switch">
        <a id="lang-switch-en" class="lang-btn{' active' if lang == 'en' else ''}" href="{html.escape(en_href, quote=True)}">{html.escape(strings['lang_en'])}</a>
        <a id="lang-switch-zh" class="lang-btn{' active' if lang == 'zh' else ''}" href="{html.escape(zh_href, quote=True)}">{html.escape(strings['lang_zh'])}</a>
      </div>
      <a class="star-btn" href="{html.escape(bp.REPO_URL, quote=True)}" target="_blank" rel="noopener noreferrer">
        {star_svg}
        <span class="star-cta-label">{html.escape(strings['star_cta'])}</span>
        <span id="top-star-val" class="star-pill-val">{format_comma(stars)}</span>
      </a>
    </div>
  </div>
</header>

<main>
  <section class="hero wrap">
    <div class="hero-top">
      <div class="hero-copy">
        <h1 id="hero-title" class="hero-title">{html.escape(strings['hero_title_sprint'])}</h1>
        <p id="hero-lead" class="hero-lead">{html.escape(strings['hero_lead_sprint'])}</p>
        <div class="hero-pills">
          <span class="hero-pill-item">{html.escape(strings['hero_pill_1'])}</span>
          <span class="hero-pill-item">{html.escape(strings['hero_pill_2'])}</span>
          <span class="hero-pill-item">{html.escape(strings['hero_pill_3'])}</span>
        </div>
        <div class="hero-controls">
          <button id="mode-toggle-btn" type="button" class="mode-toggle-btn">
            {spark_svg}
            <span id="mode-toggle-label">{html.escape(strings['toggle_to_celebrate'])}</span>
          </button>
          <a class="ghost-cta" href="{html.escape(portal_href, quote=True)}">
            <span>{html.escape(strings['nav_portal'])}</span>
            {arrow_svg}
          </a>
        </div>
      </div>

      <div class="crest-stage">
        <div id="crest-card" class="crest-card">
          <div class="crest-glare" aria-hidden="true"></div>
          <canvas id="crest-burst-canvas" class="crest-burst-canvas" aria-hidden="true"></canvas>
          <div class="crest-body">
            <div class="crest-status-chip">
              <span class="crest-dot" aria-hidden="true"></span>
              <span id="crest-status">{html.escape(strings['badge_sprint_status'])}</span>
            </div>
            <div class="crest-ring-wrap">
              <svg class="crest-ring-svg" viewBox="0 0 204 204" aria-hidden="true">
                <defs>
                  <linearGradient id="crestGradSprint" x1="0%" y1="0%" x2="100%" y2="100%">
                    <stop offset="0%" stop-color="#2DD4BF"></stop>
                    <stop offset="100%" stop-color="#38BDF8"></stop>
                  </linearGradient>
                  <linearGradient id="crestGradGold" x1="0%" y1="0%" x2="100%" y2="100%">
                    <stop offset="0%" stop-color="#FDE68A"></stop>
                    <stop offset="100%" stop-color="#F5C451"></stop>
                  </linearGradient>
                </defs>
                <circle class="crest-ring-track" cx="102" cy="102" r="86"></circle>
                <circle id="crest-ring-progress" class="crest-ring-progress" cx="102" cy="102" r="86" stroke-dasharray="{ring_circ}" stroke-dashoffset="{ring_offset}"></circle>
              </svg>
              <div class="crest-ring-center">
                <span class="crest-star-mark">{star_svg}</span>
                <span id="crest-number" class="crest-number">{format_comma(stars)}</span>
                <span id="crest-target" class="crest-target">/ {format_comma(target_stars)}</span>
              </div>
            </div>
            <div class="crest-foot">
              <span id="crest-foot-left">{html.escape(strings['badge_to_go'].format(left=format_comma(remaining_init)))}</span>
              <strong id="crest-foot-right">{pct_init:.1f}%</strong>
            </div>
          </div>
        </div>
      </div>
    </div>

    <div id="optional-video-slot" class="optional-video-slot"{video_attr} hidden>
      <video id="stage-video" class="stage-video" controls muted playsinline preload="metadata"></video>
      <div class="video-slot-bar">
        <button id="video-sound-btn" type="button" class="video-slot-btn">{html.escape(video_sound_label)}</button>
        <button id="video-fs-btn" type="button" class="video-slot-btn">{html.escape(video_fs_label)}</button>
      </div>
    </div>

    <div class="metrics-strip glass-panel">
      <div class="metric-cell">
        <span id="metric-stars-val" class="metric-val">{format_comma(stars)}</span>
        <span class="metric-label">{html.escape(strings['metric_stars'])}</span>
      </div>
      <div class="metric-cell">
        <span class="metric-val">{format_compact_k(desktop_dl)}</span>
        <span class="metric-label">{html.escape(strings['metric_downloads'])}</span>
      </div>
      <div class="metric-cell">
        <span class="metric-val">{format_comma(commits)}</span>
        <span class="metric-label">{html.escape(strings['metric_commits'])}</span>
      </div>
      <div class="metric-cell">
        <span id="metric-forks-val" class="metric-val">{format_comma(forks)}</span>
        <span class="metric-label">{html.escape(strings['metric_forks'])}</span>
      </div>
      <div class="metric-cell">
        <span class="metric-val">{languages_count}</span>
        <span class="metric-label">{html.escape(strings['metric_languages'])}</span>
      </div>
    </div>
  </section>

  <section id="timeline" class="section-block wrap">
    <div class="section-header">
      <h2>{html.escape(strings['timeline_heading'])}</h2>
      <p>{html.escape(strings['timeline_lead'])}</p>
    </div>
    <div class="timeline-grid">
      <div class="timeline-sticky glass-panel">
        <div class="curve-head">
          <h3>{html.escape(strings['timeline_curve_title'])}</h3>
          <div class="curve-readout">
            <div id="curve-readout-stars" class="curve-readout-stars">{format_comma(stars)} ★</div>
            <div id="curve-readout-meta" class="curve-readout-meta">v{html.escape(str(repo['latest_version']))} · {html.escape(str(history[-1]['date']))}</div>
          </div>
        </div>
        <div class="curve-svg-wrap">{timeline_svg}</div>
      </div>
      <div class="timeline-cards">
        {''.join(ms_cards_parts)}
      </div>
    </div>
  </section>

  <section id="nebula" class="section-block wrap">
    <div class="section-header">
      <h2>{html.escape(strings['nebula_heading'])}</h2>
      <p>{html.escape(strings['nebula_lead'])}</p>
    </div>
    <div class="nebula-toolbar">
      <label class="nebula-search-wrap">
        {search_svg}
        <input id="nebula-search" type="search" autocomplete="off" spellcheck="false" placeholder="{html.escape(strings['nebula_search_placeholder'], quote=True)}">
      </label>
      <div class="nebula-chips">
        {''.join(chips_parts)}
      </div>
    </div>
    <div class="nebula-layout">
      <div class="nebula-stage">
        <canvas id="nebula-canvas" class="nebula-canvas" aria-label="{html.escape(strings['nebula_heading'], quote=True)}"></canvas>
        <div class="nebula-overlay-bottom">
          <span class="nebula-hint-pill">{html.escape(strings['nebula_drag_hint'])}</span>
          <div class="nebula-zoom-controls">
            <button id="nebula-zoom-out" type="button" class="zoom-btn" aria-label="{html.escape(strings['nebula_zoom_out'], quote=True)}">-</button>
            <button id="nebula-zoom-in" type="button" class="zoom-btn" aria-label="{html.escape(strings['nebula_zoom_in'], quote=True)}">+</button>
            <button id="nebula-reset" type="button" class="zoom-btn">{html.escape(strings['nebula_reset'])}</button>
          </div>
        </div>
      </div>
      <aside class="contrib-card glass-panel">
        <div class="contrib-card-top">
          <div class="contrib-head">
            <div class="contrib-avatar-wrap">
              <img id="contrib-avatar" class="contrib-avatar" alt="{html.escape(first_login, quote=True)}">
              <div id="contrib-avatar-fallback" class="contrib-avatar-fallback" aria-hidden="true">{html.escape(first_login[:2].upper())}</div>
            </div>
            <div class="contrib-ident">
              <div id="contrib-login" class="contrib-login">@{html.escape(first_login)}</div>
              <div id="contrib-role" class="contrib-role">{html.escape(first_role)}</div>
            </div>
          </div>
          <div class="contrib-stats">
            <div class="contrib-stat-box">
              <span>{html.escape(strings['nebula_commits_label'])}</span>
              <strong id="contrib-commits">{first_commits}</strong>
            </div>
            <div class="contrib-stat-box">
              <span>{html.escape(strings['nebula_orbit_label'])}</span>
              <strong id="contrib-orbit">{html.escape(first_orbit)}</strong>
            </div>
          </div>
          <div class="contrib-note">{html.escape(strings['nebula_drag_hint'])}</div>
          <div id="nebula-search-msg" class="contrib-search-msg" aria-live="polite"></div>
        </div>
        <a id="contrib-profile-link" class="contrib-cta" href="{html.escape(first_url, quote=True)}" target="_blank" rel="noopener noreferrer">
          <span>{html.escape(strings['nebula_profile_cta'])}</span>
          {arrow_svg}
        </a>
      </aside>
    </div>
  </section>

  <section id="engineering" class="section-block wrap">
    <div class="section-header">
      <h2>{html.escape(strings['bento_heading'])}</h2>
      <p>{html.escape(strings['bento_lead'])}</p>
    </div>
    <div class="bento-grid">
      <article class="bento-card glass-panel bento-span-5">
        <div>
          <h3>{html.escape(strings['bento_a_title'])}</h3>
          <p>{html.escape(bento_a_desc)}</p>
        </div>
        <div class="size-bars">
          <div class="bar-row">
            <div class="bar-meta"><span>{html.escape(strings['bento_a_before'])}</span><strong>{size_before:.1f} MB</strong></div>
            <div class="bar-track"><div class="bar-fill-old" style="width: 100%"></div></div>
          </div>
          <div class="bar-row">
            <div class="bar-meta"><span>{html.escape(bento_a_after)}</span><strong>{size_after:.1f} MB</strong></div>
            <div class="bar-track"><div class="bar-fill-new" style="width: {after_width_pct}%"></div></div>
          </div>
        </div>
        <span class="saved-pill">{html.escape(bento_a_saved)}</span>
      </article>

      <article class="bento-card glass-panel bento-span-7">
        <div>
          <h3>{html.escape(strings['bento_b_title'])}</h3>
          <p>{html.escape(strings['bento_b_desc'])}</p>
        </div>
        <div class="flow-diagram">
          <span class="flow-node">{html.escape(strings['bento_b_node_1'])}</span>
          <span class="flow-arrow" aria-hidden="true">→</span>
          <span class="flow-node gold">{html.escape(strings['bento_b_node_2'])}</span>
        </div>
        <ul class="feature-list">
          <li><span class="feature-dot" aria-hidden="true"></span><span>{html.escape(strings['bento_b_f1'])}</span></li>
          <li><span class="feature-dot" aria-hidden="true"></span><span>{html.escape(strings['bento_b_f2'])}</span></li>
          <li><span class="feature-dot" aria-hidden="true"></span><span>{html.escape(strings['bento_b_f3'])}</span></li>
          <li><span class="feature-dot" aria-hidden="true"></span><span>{html.escape(strings['bento_b_f4'])}</span></li>
        </ul>
      </article>

      <article class="bento-card glass-panel bento-span-5">
        <div>
          <h3>{html.escape(strings['bento_c_title'])}</h3>
          <p>{html.escape(strings['bento_c_desc'])}</p>
        </div>
        <div class="size-bars">
          <div class="bar-row">
            <div class="bar-meta"><span>{html.escape(strings['bento_c_mac'])}</span><strong>{format_comma(mac_dl)} ({mac_pct}%)</strong></div>
            <div class="bar-track"><div class="bar-fill-gold" style="width: {mac_pct}%"></div></div>
          </div>
          <div class="bar-row">
            <div class="bar-meta"><span>{html.escape(strings['bento_c_win'])}</span><strong>{format_comma(win_dl)} ({win_pct}%)</strong></div>
            <div class="bar-track"><div class="bar-fill-new" style="width: {win_pct}%"></div></div>
          </div>
        </div>
      </article>

      <article class="bento-card glass-panel bento-span-7">
        <div>
          <h3>{html.escape(strings['bento_d_title'])}</h3>
          <p>{html.escape(bento_d_desc)}</p>
        </div>
        <div class="saved-pill">{html.escape(bento_d_profiles)} · seedds/nxnative</div>
        <div class="bento-actions">
          <a class="primary-btn" href="{html.escape(portal_href, quote=True)}">{html.escape(strings['bento_d_portal_cta'])}</a>
          <a class="secondary-btn" href="{html.escape(upstream_url, quote=True)}" target="_blank" rel="noopener noreferrer">{html.escape(strings['bento_d_upstream_cta'])}</a>
        </div>
      </article>
    </div>
  </section>

  <section id="studio" class="section-block wrap">
    <div class="section-header">
      <h2>{html.escape(strings['studio_heading'])}</h2>
      <p>{html.escape(strings['studio_lead'])}</p>
    </div>
    <div class="studio-grid">
      <div class="studio-form glass-panel">
        <div class="field-group">
          <label class="field-label" for="studio-handle">{html.escape(strings['studio_input_label'])}</label>
          <input id="studio-handle" class="studio-input" type="text" maxlength="39" autocomplete="off" spellcheck="false" value="LNPANDY" placeholder="{html.escape(strings['studio_input_placeholder'], quote=True)}">
        </div>
        <div class="field-group">
          <span class="field-label">{html.escape(strings['studio_ratio_label'])}</span>
          <div class="ratio-group">
            <button type="button" class="ratio-btn active" data-ratio="16:9"><span>{html.escape(strings['studio_ratio_169'])}</span></button>
            <button type="button" class="ratio-btn" data-ratio="3:4"><span>{html.escape(strings['studio_ratio_34'])}</span></button>
          </div>
        </div>
        <div id="studio-status" class="studio-status" aria-live="polite"></div>
        <div class="studio-actions">
          <button id="studio-render-btn" type="button" class="secondary-btn">{html.escape(strings['studio_generate'])}</button>
          <button id="studio-download-btn" type="button" class="primary-btn">{html.escape(strings['studio_download'])}</button>
          <button id="studio-copy-btn" type="button" class="secondary-btn">{html.escape(strings['studio_copy'])}</button>
        </div>
      </div>
      <div class="studio-preview-shell glass-panel">
        <canvas id="studio-canvas" class="studio-canvas" width="1600" height="900" aria-label="{html.escape(strings['studio_heading'], quote=True)}"></canvas>
      </div>
    </div>
  </section>
</main>

<footer>
  <div class="wrap footer-inner">
    <div class="footer-links">
      <a href="{html.escape(portal_href, quote=True)}">{html.escape(strings['footer_back'])}</a>
      <a href="{html.escape(bp.REPO_URL, quote=True)}" target="_blank" rel="noopener noreferrer">GitHub</a>
      <a href="{html.escape(upstream_url, quote=True)}" target="_blank" rel="noopener noreferrer">seedds/nxnative</a>
    </div>
    <div>{html.escape(strings['footer_notice'])}</div>
  </div>
</footer>

<div id="toast" class="toast" role="status" aria-live="polite"></div>
<script id="nx-10k-data" type="application/json">{data_json}</script>
<script>{js}</script>
{beacon_tag}</body>
</html>
"""


def build_10k_pages(
    repo_root: Path,
    out_dir: Path,
    base_url: str = bp.DEFAULT_BASE_URL,
    icon_uri: str = '',
    *,
    cf_beacon_token: str = '',
    google_site_verification: str = bp.DEFAULT_GOOGLE_SITE_VERIFICATION,
) -> dict[str, object]:
    """Generate /10k/index.html, /zh/10k/index.html and /10k/milestone.json."""
    clean_beacon = bp.normalize_cf_beacon_token(cf_beacon_token)
    clean_gsc = bp.normalize_google_site_verification(google_site_verification)
    data = load_milestone_data(repo_root)

    en_dir = out_dir / '10k'
    zh_dir = out_dir / 'zh/10k'
    en_dir.mkdir(parents=True, exist_ok=True)
    zh_dir.mkdir(parents=True, exist_ok=True)

    has_video = (en_dir / 'milestone_10k.mp4').is_file()
    en_video_href = 'milestone_10k.mp4' if has_video else DEFAULT_MILESTONE_VIDEO_URL
    zh_video_href = '../../10k/milestone_10k.mp4' if has_video else DEFAULT_MILESTONE_VIDEO_URL

    (en_dir / 'index.html').write_text(
        render_10k_page(
            data,
            'en',
            base_url,
            icon_uri,
            cf_beacon_token=clean_beacon,
            google_site_verification=clean_gsc,
            video_href=en_video_href,
        ),
        encoding='utf-8',
    )
    (zh_dir / 'index.html').write_text(
        render_10k_page(
            data,
            'zh',
            base_url,
            icon_uri,
            cf_beacon_token=clean_beacon,
            google_site_verification=clean_gsc,
            video_href=zh_video_href,
        ),
        encoding='utf-8',
    )
    (en_dir / 'milestone.json').write_text(
        json.dumps(data, ensure_ascii=False, indent=2) + '\n',
        encoding='utf-8',
    )
    return data
