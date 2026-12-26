"""Tests for tools/verify_env_switches.py and the regenerated player_env.h allowlist contract."""
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[2]
TOOL = REPO / 'tools' / 'verify_env_switches.py'
ENGINE = REPO / 'engine'
TABLE = ENGINE / 'docs' / 'env_switches.tsv'
ENV_SWITCHES_TOOL = ENGINE / 'dm' / 'tools' / 'env_switches.py'
PLAYER_ENV_H = ENGINE / 'dm' / 'ios' / 'Sources' / 'player_env.h'


class VerifyEnvSwitchesTests(unittest.TestCase):
    def setUp(self):
        if not TABLE.is_file():
            self.skipTest('engine/ is missing: run `python3 tools/engine.py sync` first')

    def test_accepts_a_real_switch_and_rejects_an_invented_one(self):
        with tempfile.TemporaryDirectory() as d:
            good = Path(d, 'good.md')
            good.write_text('Set `DM_IMPORTS=1` to see the imports.\n', encoding='utf-8')
            r = subprocess.run([sys.executable, str(TOOL), str(good)], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

            bad = Path(d, 'bad.md')
            bad.write_text('Set `DM_LOG_UEMALLOC=1` to see the allocations.\n', encoding='utf-8')
            r = subprocess.run([sys.executable, str(TOOL), str(bad)], capture_output=True, text=True)
            self.assertEqual(r.returncode, 1, 'an invented switch must fail the check')
            self.assertIn('DM_LOG_UEMALLOC', r.stdout)

    def test_ignores_a_prefix_and_a_documented_family(self):
        with tempfile.TemporaryDirectory() as d:
            f = Path(d, 'prefixes.md')
            f.write_text('`DM_TEST_<key>` overrides, `DM_NVN_*` are graphics switches, `DM_MEMSTAT` is real.\n', encoding='utf-8')
            r = subprocess.run([sys.executable, str(TOOL), str(f)], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_player_env_header_in_sync_and_allows_fork_switches(self):
        if not ENV_SWITCHES_TOOL.is_file() or not PLAYER_ENV_H.is_file():
            self.skipTest('engine/ lacks dm/tools/env_switches.py or dm/ios/Sources/player_env.h')
        chk = subprocess.run(
            [sys.executable, str(ENV_SWITCHES_TOOL), '--check'],
            cwd=ENGINE,
            capture_output=True,
            text=True,
        )
        self.assertEqual(chk.returncode, 0, chk.stdout + chk.stderr)

        allowed_keys = [
            'DM_AUDIO_MIX',
            'DM_TOUCH_SIZE',
            'DM_TOUCH_SIZE_PORTRAIT',
            'DM_TOUCH_STICK',
            'DM_TOUCH_STICK_PORTRAIT',
            'DM_TOUCH_LAYOUT',
            'DM_AMIIBO_MENU_TEXT',
            'DM_CHEATS',
            'DM_CHEATS_ON',
            'DM_CHEATS_MENU_TEXT',
            'DM_CHEATS_WINDOW',
            'DM_SCREENSHOT_TEXT',
            'DM_SHELL_MENU',
            'DM_DISCONNECT_PAUSE',
            'DM_MTL_MAX_CONCURRENT_COMPILE',
            'DM_HUD_PER_LAYER',
            'DM_MAC_MENU_L10N',
            'DM_MAC_MENU_LANG',
            'DM_MAC_MENU_TEXT',
        ]
        blocked_keys = [
            'DM_SCREEN_ASPECT',
            'DM_NVN_TEX_MIP_SKIP',
            'DM_PROF_TEX_BC_CPU',
            'DM_BC6H_RGB9E5',
            'DM_NO_BC_ASTC',
            'DM_GPU_BC_ASTC',
            'DM_VIRTUAL_NMOUSE',
            'DM_UNKNOWN_FAKE_KEY',
            'MTL_SHADER_VALIDATION',
        ]

        header_text = PLAYER_ENV_H.read_text(encoding='utf-8')
        allowed_section = header_text[header_text.index('allowed[]'):header_text.index('allowed_prefixes[]')]
        for k in allowed_keys:
            self.assertIn(f'"{k}"', allowed_section, f'{k} missing from regenerated player_env.h allowed[]')
        for k in blocked_keys:
            self.assertNotIn(f'"{k}"', allowed_section, f'{k} must not appear in player_env.h allowed[]')

        cc = shutil.which('clang') or shutil.which('cc')
        if not cc:
            return
        with tempfile.TemporaryDirectory() as d:
            src = Path(d, 'check_player_env.c')
            bin_path = Path(d, 'check_player_env')
            checks = []
            for k in allowed_keys:
                checks.append(f'    if (dm_player_diagnostic_key("{k}") != 0) {{ fprintf(stderr, "blocked: {k}\\n"); return 1; }}')
            for k in blocked_keys:
                checks.append(f'    if (dm_player_diagnostic_key("{k}") == 0) {{ fprintf(stderr, "allowed: {k}\\n"); return 1; }}')
            src.write_text(
                '#include <stdio.h>\n'
                '#include "player_env.h"\n'
                'int main(void) {\n' + '\n'.join(checks) + '\n    return 0;\n}\n',
                encoding='utf-8',
            )
            comp = subprocess.run(
                [cc, '-Wall', '-Werror', f'-I{PLAYER_ENV_H.parent}', str(src), '-o', str(bin_path)],
                capture_output=True,
                text=True,
            )
            self.assertEqual(comp.returncode, 0, comp.stdout + comp.stderr)
            run = subprocess.run([str(bin_path)], capture_output=True, text=True)
            self.assertEqual(run.returncode, 0, run.stdout + run.stderr)


if __name__ == '__main__':
    unittest.main()
