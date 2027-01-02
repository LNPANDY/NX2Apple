"""Permanent upstream-sync contract tests and Windows P0/P1 hardening regressions.

All non-Qt tests in this module run with zero PySide6 dependency so the headless
Ubuntu `launcher-qt` CI job executes every contract guard on every PR.
"""
from __future__ import annotations

import ast
import contextlib
import importlib.util
import json
import os
import plistlib
import re
import sys
import tempfile
import textwrap
import types
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
ENGINE = ROOT / 'engine'
sys.path.insert(0, str(ROOT / 'frontend-qt'))

HAS_QT = importlib.util.find_spec('PySide6') is not None


class BuildQtWorkflowContractTests(unittest.TestCase):
    """Guard `.github/workflows/build-qt.yml` against packaging and shell-tool drift."""

    def setUp(self) -> None:
        self.wf_path = ROOT / '.github' / 'workflows' / 'build-qt.yml'
        self.wf_text = self.wf_path.read_text(encoding='utf-8')

    def test_spirv_cross_commit_parser_matches_engine_build_sh(self) -> None:
        build_sh = ENGINE / 'dm' / 'gfx' / 'tools' / 'spirv_cross_bin' / 'build.sh'
        self.assertTrue(build_sh.is_file(), f'missing {build_sh}; run tools/engine.py sync')
        # Mirror the exact sed pattern used in build-qt.yml:
        #   COMMIT=$(sed -n 's/^COMMIT=\([^ #]*\).*/\1/p' engine-tree/dm/gfx/tools/spirv_cross_bin/build.sh)
        self.assertIn(
            r"COMMIT=$(sed -n 's/^COMMIT=\([^ #]*\).*/\1/p' engine-tree/dm/gfx/tools/spirv_cross_bin/build.sh)",
            self.wf_text,
        )
        matches = re.findall(r'^COMMIT=([^ #\r\n]+)', build_sh.read_text(encoding='utf-8'), re.M)
        self.assertEqual(len(matches), 1, f'expected single COMMIT pin in {build_sh}, got {matches!r}')
        self.assertRegex(matches[0], r'^[0-9a-f]{40}$', f'invalid 40-char SHA: {matches[0]!r}')

    def test_workflow_bundles_arm32_xlate_and_zstd_wheel_without_bare_unzip(self) -> None:
        self.assertIn('arm32_xlate.exe', self.wf_text)
        self.assertIn('engine-tree/dm/tools/arm32_xlate_bin/arm32_xlate.exe', self.wf_text)
        self.assertIn('cygpath -m', self.wf_text)
        self.assertIn('-name "arm32_xlate.exe" -print -quit', self.wf_text)
        self.assertNotIn('-name "arm32_xlate.exe" | head', self.wf_text)
        self.assertIn('backports.zstd', self.wf_text)
        for lineno, line in enumerate(self.wf_text.splitlines(), 1):
            stripped = line.lstrip()
            if stripped.startswith('#'):
                continue
            self.assertIsNone(
                re.search(r'(?<![A-Za-z0-9_.-])unzip(?![A-Za-z0-9_.-])', line),
                f'build-qt.yml:{lineno} invokes bare `unzip` (use Python zipfile on Windows): {line}',
            )


class UpstreamXcrunToolContractTests(unittest.TestCase):
    """Every `xcrun` tool invoked by upstream build scripts must map in `xcrun_shim.find()`."""

    # Pure dev/lint/macOS-only helper scripts not executed in the Windows iOS build pipeline.
    EXCLUDED_SCRIPTS = frozenset({
        'scripts/check_ci.py',
        'scripts/regress.py',
        'scripts/bug_report.py',
        'dm/tools/lint_c.py',
        'dm/tools/native_c.py',
        'dm/gfx/tools/vk_gro.py',
    })

    def _scan_xcrun_tools(self) -> set[str]:
        found: set[str] = set()
        roots = (
            ENGINE / 'scripts',
            ENGINE / 'dm' / 'gfx' / 'tools',
            ENGINE / 'dm' / 'tools',
        )
        for base in roots:
            if not base.is_dir():
                continue
            for py_file in sorted(base.rglob('*.py')):
                if 'tests' in py_file.parts:
                    continue
                rel = py_file.relative_to(ENGINE).as_posix()
                if rel in self.EXCLUDED_SCRIPTS:
                    continue
                tree = ast.parse(py_file.read_text(encoding='utf-8', errors='replace'), filename=rel)
                for node in ast.walk(tree):
                    if not isinstance(node, (ast.List, ast.Tuple)) or not node.elts:
                        continue
                    first = node.elts[0]
                    if not (isinstance(first, ast.Constant) and first.value == 'xcrun'):
                        continue
                    i = 1
                    elts = node.elts
                    while i < len(elts):
                        el = elts[i]
                        if isinstance(el, ast.Constant) and isinstance(el.value, str):
                            tok = el.value
                            if tok in ('-sdk', '--sdk'):
                                i += 2
                                continue
                            if tok in ('-f', '--find'):
                                if i + 1 < len(elts):
                                    nxt = elts[i + 1]
                                    if isinstance(nxt, ast.Constant) and isinstance(nxt.value, str) and not nxt.value.startswith('-'):
                                        found.add(nxt.value)
                                break
                            if tok.startswith('-'):
                                i += 1
                                continue
                            found.add(tok)
                            break
                        i += 1
        return found

    def test_all_upstream_xcrun_tools_are_mapped_in_xcrun_shim(self) -> None:
        from nspb_qt.win import toolchain as tc
        from nspb_qt.win import xcrun_shim

        tools = self._scan_xcrun_tools()
        self.assertIn('metal', tools)
        self.assertIn('metallib', tools)
        self.assertIn('metal-pack', tools)
        self.assertIn('metal-tt', tools)

        fake_metal = Path('/fake/metal/tool.exe')
        fake_llvm = Path('/fake/llvm/tool.exe')
        with mock.patch.object(tc, 'metal_tool', return_value=fake_metal) as m_metal, \
                mock.patch.object(tc, 'llvm_tool', return_value=fake_llvm), \
                mock.patch.object(tc, 'ensure_ld64_lld', return_value=(fake_llvm, '')):
            for tool in sorted(tools):
                resolved = xcrun_shim.find('iphoneos', tool)
                self.assertIsNotNone(resolved, f'xcrun_shim.find() has no Windows mapping for `{tool}`')
                if tool.startswith('metal'):
                    m_metal.assert_any_call(tool, 'iphoneos') if tool != 'metal-tt' else m_metal.assert_any_call('metal-tt')


class BuildIpaToBuildAppParityContractTests(unittest.TestCase):
    """Assert key assets handled by `build_ipa.sh` are also implemented in `build_app.py`."""

    REQUIRED_TOKENS = (
        'pso_manifest.tsv.gz',
        '*.exefs.tsv',
        'msl/gl',
        'romfs_programs',
        'DMTitleID',
        'DM_ENTITLEMENTS',
        'DM_IOS_ROMFS_OVERLAY',
        'pso-gpus',
    )

    def test_required_assets_present_in_both_build_ipa_sh_and_build_app_py(self) -> None:
        sh_text = (ENGINE / 'dm' / 'ios' / 'tools' / 'build_ipa.sh').read_text(encoding='utf-8')
        py_text = (ROOT / 'frontend-qt' / 'nspb_qt' / 'win' / 'build_app.py').read_text(encoding='utf-8')
        for token in self.REQUIRED_TOKENS:
            self.assertIn(token, sh_text, f'upstream build_ipa.sh no longer mentions {token!r}')
            self.assertIn(token, py_text, f'Windows build_app.py is missing parity support for {token!r}')


class UpstreamNativeCAndDylibContractTests(unittest.TestCase):
    """Fail when upstream introduces an unreviewed native C compile or POSIX `.dylib` load."""

    # Explicitly audited upstream files and their Windows handling status.
    KNOWN_ALLOWLIST: dict[str, str] = {
        'scripts/build_ipa_from_nsp.py': 'ensure_arm32_xlate overridden by bundled arm32_xlate.exe; mtl_arch/clonefile macOS-only',
        'scripts/merge_prewarm_seeds.py': 'maintainer offline seed merge script (macOS/Linux)',
        'scripts/regress.py': 'maintainer regression harness (macOS-only)',
        'dm/tools/aes.py': 'CommonCrypto fast path guarded by sys.platform == darwin; pure-Python fallback on Windows',
        'dm/tools/arm32_thumb.py': 'invokes clang -target armv7-none-eabi (covered by driver TOOL_PATHS llvm/bin)',
        'dm/tools/native_c.py': 'optional C accelerator; gracefully returns None and falls back to pure Python on Windows',
        'dm/tools/proc_group.py': 'libproc guarded by sys.platform == darwin; driver replaces Group with _WinProcGroup',
        'dm/tools/vol_space.py': 'CoreFoundation/statfs64 guarded by sys.platform == darwin',
        'dm/gfx/tools/dmsh_mtlcache.py': 'uses getattr(CDLL(None), "clonefile", None); safe fallback on Windows',
        'dm/gfx/tools/split/formats.py': 'known TODO: VFS3 libzstd.dylib loader (Windows fallback via backports.zstd pending)',
        'dm/gfx/tools/forge.py': 'optional liblzo2.dylib loader for Forge archives',
        'dm/gfx/tools/lzham.py': 'on-demand clang++ shared library for LZHAM archives',
        'dm/gfx/tools/vk_gro.py': 'macOS-only xcrun clang++ helper',
    }

    def test_no_unreviewed_native_c_compile_or_dylib_load_in_engine_tools(self) -> None:
        roots = (
            ENGINE / 'scripts',
            ENGINE / 'dm' / 'tools',
            ENGINE / 'dm' / 'gfx' / 'tools',
        )
        discovered: dict[str, list[str]] = {}
        for base in roots:
            if not base.is_dir():
                continue
            for py_file in sorted(base.rglob('*.py')):
                if 'tests' in py_file.parts or 'ampere_orin' in py_file.parts:
                    continue
                rel = py_file.relative_to(ENGINE).as_posix()
                tree = ast.parse(py_file.read_text(encoding='utf-8', errors='replace'), filename=rel)
                hits: list[str] = []
                for node in ast.walk(tree):
                    if isinstance(node, (ast.List, ast.Tuple)):
                        str_vals = [
                            el.value for el in node.elts
                            if isinstance(el, ast.Constant) and isinstance(el.value, str)
                        ]
                        if ('clang' in str_vals or 'clang++' in str_vals) and '-o' in str_vals:
                            hits.append(f'L{node.lineno}: native compile {str_vals[:6]!r}')
                    elif isinstance(node, ast.Call):
                        fn = node.func
                        if isinstance(fn, ast.Attribute) and fn.attr == 'CDLL':
                            hits.append(f'L{node.lineno}: CDLL(...)')
                        elif isinstance(fn, ast.Name) and fn.id == 'CDLL':
                            hits.append(f'L{node.lineno}: CDLL(...)')
                    elif isinstance(node, ast.Constant) and isinstance(node.value, str) and '.dylib' in node.value:
                        # Ignore module/function docstrings
                        if len(node.value) < 120 and '\n' not in node.value:
                            hits.append(f'L{node.lineno}: dylib {node.value!r}')
                if hits:
                    discovered[rel] = sorted(set(hits))

        self.assertIn('scripts/build_ipa_from_nsp.py', discovered)
        self.assertIn('dm/gfx/tools/split/formats.py', discovered)

        unexpected = {k: v for k, v in discovered.items() if k not in self.KNOWN_ALLOWLIST}
        self.assertEqual(
            unexpected,
            {},
            'Unreviewed native C compilation or POSIX .dylib load added upstream; '
            'audit Windows impact and register in KNOWN_ALLOWLIST:\n'
            + json.dumps(unexpected, indent=2),
        )


class WinP0P1HardeningBehaviorTests(unittest.TestCase):
    """Positive and negative behavioral tests for every Windows P0/P1 fix."""

    def test_arm32_xlate_c_windows_binary_stdin_and_lf_fixups(self) -> None:
        src = (ENGINE / 'dm' / 'tools' / 'arm32_xlate.c').read_text(encoding='utf-8')
        self.assertIn('_setmode(_fileno(stdin), _O_BINARY)', src)
        self.assertIn('fopen(p_fix, "wb")', src)
        self.assertNotIn('fopen(p_fix, "w")', src)
        self.assertNotIn('__builtin_popcount(', src)

    def test_driver_ensure_arm32_xlate_prefers_bundled_then_compiles_exe_and_errors_without_clang(self) -> None:
        from nspb_qt.win import driver, toolchain as tc

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            repo = root / 'engine'
            (repo / 'dm' / 'tools').mkdir(parents=True)
            (repo / 'dm' / 'host').mkdir(parents=True)
            (repo / 'dm' / 'tools' / 'arm32_xlate.c').write_text('int main(void){return 0;}\n', encoding='utf-8')
            (repo / 'dm' / 'host' / 'arm32.h').write_text('/* hdr */\n', encoding='utf-8')

            class _BuildError(RuntimeError):
                pass

            mod = types.SimpleNamespace(
                BuildError=_BuildError,
                say=lambda *_a, **_kw: None,
                run=lambda cmd, log, *a, **kw: None,
                ensure_arm32_xlate=lambda *a, **kw: None,
                fingerprint=lambda *_a, **_kw: 'fp-abc123',
                reused=lambda kf, key: key if kf.is_file() and kf.read_text(encoding='utf-8').strip() == key else None,
            )
            with mock.patch.object(driver, '_UPSTREAM_RUN', None):
                driver.patch(mod, repo)

            # 1) Bundled arm32_xlate.exe takes priority without invoking clang.
            bundled = repo / 'dm' / 'tools' / 'arm32_xlate_bin' / 'arm32_xlate.exe'
            bundled.parent.mkdir(parents=True)
            bundled.write_bytes(b'MZ')
            with mock.patch.object(tc, 'llvm_tool', side_effect=AssertionError('should not look up clang')):
                got = mod.ensure_arm32_xlate(repo, root / 'dst', root / 'logs')
            self.assertEqual(got, bundled)

            # 2) Without bundled exe, compiles to .partial.exe and atomically renames to .exe, then reuses cache.
            bundled.unlink()
            seen_cmds: list[list[str]] = []

            def _fake_run(cmd, log, *a, **kw):
                seen_cmds.append([str(c) for c in cmd])
                out_idx = cmd.index('-o') + 1
                Path(cmd[out_idx]).write_bytes(b'MZ-built')

            mod.run = _fake_run
            with mock.patch.object(tc, 'llvm_tool', return_value=Path('C:/llvm/bin/clang.exe')):
                got2 = mod.ensure_arm32_xlate(repo, root / 'dst', root / 'logs')
                got3 = mod.ensure_arm32_xlate(repo, root / 'dst', root / 'logs')
            self.assertEqual(got2, root / 'dst' / 'arm32_xlate.exe')
            self.assertEqual(got3, got2)
            self.assertEqual(len(seen_cmds), 1)
            self.assertRegex(seen_cmds[0][-1], r'arm32_xlate\.partial\.\d+\.exe$')
            self.assertEqual(got2.read_bytes(), b'MZ-built')

            # 3) Negative: compile failure cleans partial file and wraps BuildError with log path and hint.
            fail_dst = root / 'dst_fail'

            def _failing_run(cmd, log, *a, **kw):
                out_idx = cmd.index('-o') + 1
                Path(cmd[out_idx]).write_bytes(b'PARTIAL')
                raise _BuildError('clang exited 1')

            mod.run = _failing_run
            with mock.patch.object(tc, 'llvm_tool', return_value=Path('C:/llvm/bin/clang.exe')):
                with self.assertRaises(_BuildError) as ctx:
                    mod.ensure_arm32_xlate(repo, fail_dst, root / 'logs')
            self.assertIn('build_arm32_xlate.log', str(ctx.exception))
            self.assertIn('LLVM-MinGW', str(ctx.exception))
            self.assertEqual(list(fail_dst.glob('arm32_xlate.partial*.exe')), [])

            # 4) Negative: neither bundled nor clang -> BuildError.
            with mock.patch.object(tc, 'llvm_tool', return_value=None):
                with self.assertRaises(_BuildError):
                    mod.ensure_arm32_xlate(repo, root / 'dst_missing', root / 'logs')

    def test_xcrun_shim_routes_metal_pack_and_stages_non_ascii_paths(self) -> None:
        from nspb_qt.win import toolchain as tc
        from nspb_qt.win import xcrun_shim

        fake_pack = Path('/fake/metal/metal-pack.exe')
        with mock.patch.object(tc, 'metal_tool', return_value=fake_pack) as m_tool:
            self.assertEqual(xcrun_shim.find('iphoneos', 'metal-pack'), fake_pack)
            m_tool.assert_called_once_with('metal-pack', 'iphoneos')

        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            weird_dir = base / '中文 dir'
            weird_dir.mkdir()
            p1 = weird_dir / 'part1.mtl4a'
            p2 = weird_dir / 'part2.mtl4a'
            out = weird_dir / 'merged.mtl4a'
            p1.write_bytes(b'PART1')
            p2.write_bytes(b'PART2')

            seen: list[tuple[list[str], str | None]] = []

            def _fake_run(cmd, cwd=None, **_kw):
                seen.append(([str(x) for x in cmd], cwd))
                o_idx = cmd.index('-o') + 1
                out_p = (Path(cwd) / cmd[o_idx]) if cwd else Path(cmd[o_idx])
                out_p.write_bytes(b'MERGED')
                return types.SimpleNamespace(returncode=0)

            with mock.patch.object(tc, 'metal_tool', return_value=fake_pack), \
                    mock.patch.object(xcrun_shim.subprocess, 'run', side_effect=_fake_run):
                rc = xcrun_shim.main(['-sdk', 'iphoneos', 'metal-pack', '-nthreads', '1', str(p1), str(p2), '-o', str(out)])
            self.assertEqual(rc, 0)
            self.assertEqual(out.read_bytes(), b'MERGED')
            self.assertEqual(len(seen), 1)
            cmd, cwd = seen[0]
            self.assertIsNotNone(cwd)
            for arg in cmd[1:]:
                self.assertTrue(arg.isascii() and ' ' not in arg, f'non-ASCII/space arg leaked to metal-pack: {arg!r}')

            # Cross-volume os.replace OSError falls back cleanly to shutil.copyfile.
            out_xdev = weird_dir / 'merged_xdev.mtl4a'
            with mock.patch.object(tc, 'metal_tool', return_value=fake_pack), \
                    mock.patch.object(xcrun_shim.subprocess, 'run', side_effect=_fake_run), \
                    mock.patch.object(xcrun_shim.os, 'replace', side_effect=OSError(18, 'EXDEV')):
                rc_xdev = xcrun_shim.main(['-sdk', 'iphoneos', 'metal-pack', '-nthreads', '1', str(p1), '-o', str(out_xdev)])
            self.assertEqual(rc_xdev, 0)
            self.assertEqual(out_xdev.read_bytes(), b'MERGED')

            # Pure ASCII space-free path runs directly without staging.
            ascii_dir = base / 'ascii_only'
            ascii_dir.mkdir()
            ap1 = ascii_dir / 'a1.mtl4a'
            aout = ascii_dir / 'aout.mtl4a'
            ap1.write_bytes(b'A1')
            seen.clear()
            with mock.patch.object(tc, 'metal_tool', return_value=fake_pack), \
                    mock.patch.object(xcrun_shim.subprocess, 'run', side_effect=_fake_run):
                rc2 = xcrun_shim.main(['-sdk', 'iphoneos', 'metal-pack', '-nthreads', '1', str(ap1), '-o', str(aout)])
            self.assertEqual(rc2, 0)
            self.assertIsNone(seen[0][1])

    def test_build_app_entitlements_resolution_exefs_tables_info_plist_and_pso_gpus(self) -> None:
        from nspb_qt.win import build_app

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            gd = root / 'game_dir'
            gd.mkdir()

            # Default entitlements
            self.assertEqual(
                build_app.resolve_entitlements(gd, {}),
                {'com.apple.developer.kernel.increased-memory-limit': True},
            )
            # Profile app.entitlements (extended-virtual-addressing)
            prof_ent = {
                'com.apple.developer.kernel.increased-memory-limit': True,
                'com.apple.developer.kernel.extended-virtual-addressing': True,
            }
            (gd / 'app.entitlements').write_bytes(plistlib.dumps(prof_ent, fmt=plistlib.FMT_XML))
            self.assertEqual(build_app.resolve_entitlements(gd, {}), prof_ent)

            # DM_ENTITLEMENTS explicit relative path overrides profile
            custom_ent = {'com.apple.developer.kernel.increased-memory-limit': True, 'custom.flag': True}
            (root / 'custom.entitlements').write_bytes(plistlib.dumps(custom_ent, fmt=plistlib.FMT_XML))
            self.assertEqual(
                build_app.resolve_entitlements(gd, {'DM_ENTITLEMENTS': 'custom.entitlements'}, cwd=root),
                custom_ent,
            )
            # Empty DM_ENTITLEMENTS disables entitlements
            self.assertIsNone(build_app.resolve_entitlements(gd, {'DM_ENTITLEMENTS': ''}))
            # NSPB_ENTITLEMENTS=0 disables entitlements
            self.assertIsNone(build_app.resolve_entitlements(gd, {'NSPB_ENTITLEMENTS': '0'}))
            # Missing explicit DM_ENTITLEMENTS fails fast
            with self.assertRaises(SystemExit):
                build_app.resolve_entitlements(gd, {'DM_ENTITLEMENTS': str(root / 'missing.entitlements')})

            # _copy_patched_tables copies *.exefs.tsv
            patched = root / 'patched'
            dmres = root / 'dmres'
            patched.mkdir()
            dmres.mkdir()
            (patched / 'main.fixups.tsv').write_text('# fix\n', encoding='utf-8')
            (patched / 'main.exefs.tsv').write_text('# exefs\n', encoding='utf-8')
            build_app._copy_patched_tables(patched, dmres)
            self.assertTrue((dmres / 'main.exefs.tsv').is_file())

            # info_plist writes DMTitleID
            pl = build_app.info_plist(
                bundle_id='org.nxnative.test', name='Test', version='1.0',
                category='public.app-category.games', show_fps='NO', lang='en-US',
                sdk_ver='26.0', sdk_build='23A', icons=False, executable='DmIOS',
                deployment='26.0', title_id='0400A3A01EE4C000',
            )
            self.assertEqual(pl.get('DMTitleID'), '0400A3A01EE4C000')
            self.assertIn('microphone', pl.get('NSMicrophoneUsageDescription', '').lower())
            self.assertIn('Payload/DmIOS.app/romfs_programs', build_app.PACK_SKIPS)
            # Universal host reads dm/game_profile.tsv at run time and must not shadow dm/host/game_profile.h
            build_app_src = Path(build_app.__file__).read_text(encoding='utf-8')
            self.assertIn("dmres / 'game_profile.tsv'", build_app_src)
            self.assertNotIn("'header', gd, gp_h_tmp", build_app_src)

            # build_pso_archive delegates to `game.py pso-gpus` without a game ID (upstream f7e37e30a)
            (gd / 'shader_pairs.tsv').write_text('pair\n', encoding='utf-8')
            captured_cmds: list[list[str]] = []

            def _fake_pso_run(cmd, env=None, **_kw):
                captured_cmds.append([str(c) for c in cmd])
                out_p = Path(cmd[cmd.index('--out') + 1])
                out_p.mkdir(parents=True, exist_ok=True)
                return types.SimpleNamespace(returncode=0, stdout='', stderr='')

            with mock.patch.object(build_app, 'py', return_value='applegpu_g19p') as m_py, \
                    mock.patch.object(build_app.subprocess, 'run', side_effect=_fake_pso_run), \
                    mock.patch.object(build_app.pbc, 'clean_pso_batches'):
                pso_res = build_app.build_pso_archive(
                    ENGINE, root / 'work', '0100000000010000', gd, lambda *_a: '',
                    'nvn', root / 'msl', 'deadbeef', {'DM_PSO_GPUS': 'applegpu_g19p'},
                )
            self.assertIsNotNone(pso_res)
            m_py.assert_called_once()
            self.assertEqual(m_py.call_args.args[1:], ('pso-gpus',))
            self.assertEqual(captured_cmds[0][captured_cmds[0].index('--gpu') + 1], 'applegpu_g19p')

            # Negative: game.py pso-gpus returns 'none' -> skips pso_offline.py (default when DM_PSO_GPUS is unset)
            with mock.patch.object(build_app, 'py', return_value='none'), \
                    mock.patch.object(build_app.subprocess, 'run', side_effect=AssertionError('must not run')):
                self.assertIsNone(build_app.build_pso_archive(
                    ENGINE, root / 'work', '0100000000010000', gd, lambda *_a: '',
                    'nvn', root / 'msl', 'deadbeef', {},
                ))

            # Fallback without game.py: ignores retired pso_mtl4 / pso_gpu / DM_PSO_DEFAULT_GPU and honors DM_PSO_GPUS only
            empty_repo = root / 'no_game_py_repo'
            empty_repo.mkdir()
            with mock.patch.object(build_app.subprocess, 'run', side_effect=AssertionError('must not run')):
                self.assertIsNone(build_app.build_pso_archive(
                    empty_repo, root / 'work', '0100000000010000', gd,
                    lambda k, d='': 'on' if k == 'pso_mtl4' else ('g18p' if k == 'pso_gpu' else d),
                    'nvn', root / 'msl', 'deadbeef', {'DM_PSO_DEFAULT_GPU': 'applegpu_g19p'},
                ))

    def test_build_app_main_pso_manifest_gz_supplemental_gl_and_romfs_programs(self) -> None:
        from nspb_qt.win import build_app, toolchain as tc

        def _run_case(*, with_gz: bool, gl_cap_bytes: bytes, create_gl_lib: bool, with_romfs_progs: bool, fw_only: bool):
            with tempfile.TemporaryDirectory() as td:
                root = Path(td)
                w = root / 'work'
                gd = root / 'profile'
                patched = w / 'build' / 'patched_v0'
                romfs = w / 'data' / 'v0' / 'RomFS'
                msl_ios = w / 'build' / 'ios' / 'dmsh_b'
                sdk = root / 'iPhoneOS.sdk'
                (sdk / 'System' / 'Library' / 'Frameworks').mkdir(parents=True)
                gd.mkdir(parents=True)
                patched.mkdir(parents=True)
                romfs.mkdir(parents=True)
                (romfs / 'marker.bin').write_bytes(b'ok')
                (w / 'data' / 'v0' / 'control.nacp').write_bytes(b'\x00' * 0x4000)
                (gd / 'game.tsv').write_text('name\tTest\n', encoding='utf-8')
                (gd / 'shader_map.tsv').write_text('# map\n', encoding='utf-8')
                (gd / 'c1_full.tsv').write_text('# chain b-abc inputs deadbeef\n', encoding='utf-8')
                if with_gz:
                    (gd / 'pso_manifest.tsv.gz').write_bytes(b'\x1f\x8bGZ')
                (gd / 'pso_manifest.tsv').write_bytes(b'PLAIN\n')
                if gl_cap_bytes is not None:
                    (gd / 'gl_capture.tsv').write_bytes(gl_cap_bytes)
                (patched / 'main.fixups.tsv').write_text('# fix\n', encoding='utf-8')
                (patched / 'main.patched.bin').write_bytes(b'BIN')
                (patched / 'main.exefs.tsv').write_text('# exefs\n', encoding='utf-8')
                if with_romfs_progs:
                    rp = romfs.parent / 'romfs_programs'
                    rp.mkdir()
                    (rp / '0.img').write_bytes(b'S1')
                if create_gl_lib:
                    (msl_ios / 'gl').mkdir(parents=True)
                    (msl_ios / 'gl' / 'gl_shaders.metallib').write_bytes(b'MTLB')
                    (msl_ios / 'gl' / 'gl_shaders.tsv').write_text('hdr\n', encoding='utf-8')
                (msl_ios / 'b-abc').mkdir(parents=True, exist_ok=True)
                (msl_ios / 'b-abc' / '0_b.metallib').write_bytes(b'MTLB')
                (msl_ios / 'b-abc' / 'inputs.tsv').write_text('game\t0100000000010000\ninputs\tdeadbeef\n', encoding='utf-8')

                fake_repo = root / 'repo'
                (fake_repo / 'dm' / 'gfx' / 'nvn').mkdir(parents=True)
                (fake_repo / 'dm' / 'gfx' / 'nvn' / 'dmsh_chain.h').write_text('#define DMSH_CHAIN "abc"\n', encoding='utf-8')
                (fake_repo / 'dm' / 'host').mkdir(parents=True)
                (fake_repo / 'dm' / 'host' / 'main.c').write_text('int main(void){return 0;}\n', encoding='utf-8')
                (fake_repo / 'dm' / 'ios' / 'Sources').mkdir(parents=True)
                (fake_repo / 'dm' / 'ios' / 'framework').mkdir(parents=True)
                for fn in ('DmGameMarker.m', 'ShellGlue.m'):
                    (fake_repo / 'dm' / 'ios' / 'framework' / fn).write_text('// stub\n', encoding='utf-8')
                for fn in ('front_ios.m', 'DmGamepad.m', 'CloudSaves.m', 'DataBookmark.m'):
                    (fake_repo / 'dm' / 'ios' / 'Sources' / fn).write_text('// stub\n', encoding='utf-8')

                class _FakeProf:
                    dir = gd

                    def get(self, k, default=''):
                        return {
                            'package': 'v0',
                            'ipa': 'out.ipa',
                            'modules': 'main',
                            'romfs_marker': 'marker.bin',
                            'app_category': 'public.app-category.games',
                            'zip_store': '',
                        }.get(k, default)

                    def modules_in(self, _p):
                        return ['main']

                fake_gm = types.SimpleNamespace(load=lambda _g: _FakeProf(), _nspb_patched=True)
                saved_gm = sys.modules.get('game')
                sys.modules['game'] = fake_gm
                pack_cmds: list[list[str]] = []
                dmres_seen: dict[str, list[str]] = {}
                plist_seen: dict[str, object] = {}

                def _fake_py(*a, **_kw):
                    script = Path(str(a[0])).name
                    if script == 'dmsh_chain.py':
                        return 'deadbeef'
                    if script == 'game.py' and len(a) > 1 and a[1] == 'header':
                        Path(a[3]).write_text('// h\n', encoding='utf-8')
                        return ''
                    if script == 'game.py' and len(a) > 1 and a[1] == 'profile':
                        Path(a[3]).write_text('k\tv\n', encoding='utf-8')
                        return ''
                    if script == 'gen_embed.py':
                        Path(a[2]).write_text('// s\n', encoding='utf-8')
                        return ''
                    if script == 'settings.py':
                        Path(a[4]).write_text('{"settings": []}\n', encoding='utf-8')
                        return 'ok'
                    if script == 'nacp.py':
                        return '1.0' if '--version' in a else 'Test Game'
                    if script == 'gen_manifest.py':
                        Path(a[1]).write_text('{"ok": true}\n', encoding='utf-8')
                        return ''
                    return ''

                def _fake_subproc_run(cmd, **_kw):
                    cmd_s = [str(c) for c in cmd]
                    if any(c.endswith('pack_ipa.py') for c in cmd_s):
                        pack_cmds.append(cmd_s)
                        app_dir = w / 'build' / 'ios' / 'win' / 'Payload' / 'DmIOS.app'
                        dmres_seen['files'] = sorted(p.name for p in (app_dir / 'dm').iterdir())
                        plist_seen.update(plistlib.loads((app_dir / 'Info.plist').read_bytes()))
                        Path(cmd_s[2]).write_bytes(b'PK')
                    return types.SimpleNamespace(returncode=0, stdout='', stderr='')

                fw_dir = root / 'fw_out'
                env_patch = {
                    'NSPB_REPO': str(fake_repo),
                    'GAME': '0100000000010000',
                    'W': str(w),
                    'DM_FRAMEWORK_ONLY': str(fw_dir) if fw_only else '',
                }
                try:
                    with contextlib.ExitStack() as stack:
                        stack.enter_context(mock.patch.dict(os.environ, env_patch, clear=False))
                        stack.enter_context(mock.patch.object(build_app, 'py', side_effect=_fake_py))
                        stack.enter_context(mock.patch.object(build_app, 'romfs_has', return_value=True))
                        stack.enter_context(mock.patch.object(build_app, 'shader_lib_has', return_value=True))
                        stack.enter_context(mock.patch.object(build_app, 'shader_lib_stamp_lines', return_value=['game\t0100000000010000', 'inputs\tdeadbeef']))
                        stack.enter_context(mock.patch.object(build_app, 'shader_lib_real_path', return_value=msl_ios / 'b-abc'))
                        stack.enter_context(mock.patch.object(build_app, 'build_pso_archive', return_value=None))
                        stack.enter_context(mock.patch.object(build_app, 'host_sources', return_value=([], [])))
                        stack.enter_context(mock.patch.object(build_app, 'framework_list', return_value=[]))
                        stack.enter_context(mock.patch.object(build_app, 'compat_rt_needed', return_value=False))
                        stack.enter_context(mock.patch.object(build_app, 'compile_all', return_value=[]))
                        stack.enter_context(mock.patch.object(build_app, 'link'))
                        stack.enter_context(mock.patch.object(build_app, 'link_framework'))
                        stack.enter_context(mock.patch.object(build_app, '_build_shared_fonts'))
                        stack.enter_context(mock.patch.object(build_app.fix_ipa_modes, 'fix', return_value='ok'))
                        stack.enter_context(mock.patch.object(tc, 'ios_sdk', return_value=sdk))
                        stack.enter_context(mock.patch.object(tc, 'llvm_tool', return_value=root / 'clang.exe'))
                        stack.enter_context(mock.patch.object(tc, 'ensure_ld64_lld', return_value=(root / 'ld64.lld.exe', '')))
                        stack.enter_context(mock.patch.object(tc, 'sdk_version', return_value=('26.0', '23A')))
                        stack.enter_context(mock.patch.object(tc, 'std_font', return_value=root / 'std.ttf'))
                        stack.enter_context(mock.patch.object(tc, 'letter_font', return_value=root / 'let.ttf'))
                        stack.enter_context(mock.patch.object(build_app.subprocess, 'run', side_effect=_fake_subproc_run))
                        rc = build_app.main([str(root / 'out.ipa')])
                    msl_cache = None
                    trailer_entries: list[str] = []
                    trailer_info = None
                    if fw_only:
                        dm_dir = fw_dir / 'DmGame0100000000010000.framework' / 'dm'
                        dmres_seen['files'] = sorted(p.name for p in dm_dir.iterdir())
                        msl_cache = json.loads((fw_dir / '.msl-cache' / '0100000000010000.json').read_text(encoding='utf-8'))
                        # End-to-end consumer check: feed .msl-cache lib_path into real romfs_image.append_msl()
                        # and verify the final shared-shell RomFS.img DMMSLTR1 trailer holds both NVN and GL shaders.
                        tools_dir = str(ENGINE / 'dm' / 'tools')
                        if tools_dir not in sys.path:
                            sys.path.insert(0, tools_dir)
                        import romfs_image
                        out_img = root / 'shell_romfs.img'
                        romfs_image.pack(str(romfs), str(out_img))
                        romfs_image.append_msl(
                            str(out_img),
                            msl_cache['lib_path'],
                            gfx_api=msl_cache['gfx_api'],
                            chain=msl_cache['chain'] or None,
                        )
                        trailer_info = romfs_image.inspect_msl(str(out_img))
                        with open(out_img, 'rb') as rf:
                            listing = romfs_image._validate_and_list_slice(
                                rf, trailer_info['msl_offset'], trailer_info['msl_size'], str(out_img),
                            )
                        trailer_entries = sorted(k for k, (is_dir, _o, _s) in listing.items() if not is_dir)
                    return rc, dmres_seen.get('files', []), pack_cmds, plist_seen, msl_cache, trailer_info, trailer_entries
                finally:
                    if saved_gm is None:
                        sys.modules.pop('game', None)
                    else:
                        sys.modules['game'] = saved_gm

        # Negative: non-empty gl_capture.tsv without msl/gl fails fast.
        with self.assertRaises(SystemExit):
            _run_case(with_gz=True, gl_cap_bytes=b'row1\n', create_gl_lib=False, with_romfs_progs=False, fw_only=False)

        # Positive standalone IPA: prefers .gz over .tsv, packs msl/gl & romfs_programs, copies *.exefs.tsv, sets DMTitleID.
        rc, dm_files, pack_cmds, pl, _, _, _ = _run_case(
            with_gz=True, gl_cap_bytes=b'row1\n', create_gl_lib=True, with_romfs_progs=True, fw_only=False,
        )
        self.assertEqual(rc, 0)
        self.assertIn('pso_manifest.tsv.gz', dm_files)
        self.assertNotIn('pso_manifest.tsv', dm_files)
        self.assertIn('main.exefs.tsv', dm_files)
        self.assertEqual(pl.get('DMTitleID'), '0100000000010000')
        self.assertTrue(any(a.startswith('Payload/DmIOS.app/msl/gl=') for a in pack_cmds[0]))
        self.assertTrue(any(a.startswith('Payload/DmIOS.app/romfs_programs=') for a in pack_cmds[0]))

        # Positive fallback without .gz and empty gl_capture.tsv
        rc2, dm_files2, pack_cmds2, _, _, _, _ = _run_case(
            with_gz=False, gl_cap_bytes=b'', create_gl_lib=False, with_romfs_progs=False, fw_only=False,
        )
        self.assertEqual(rc2, 0)
        self.assertIn('pso_manifest.tsv', dm_files2)
        self.assertFalse(any(a.startswith('Payload/DmIOS.app/msl/gl=') for a in pack_cmds2[0]))

        # Positive shared shell framework: prefers .gz, writes no dead JSON keys, and embeds both NVN and gl/* into DMMSLTR1.
        rc3, dm_files3, _, _, msl_cache, trailer_info, trailer_entries = _run_case(
            with_gz=True, gl_cap_bytes=b'row1\n', create_gl_lib=True, with_romfs_progs=False, fw_only=True,
        )
        self.assertEqual(rc3, 0)
        self.assertIn('pso_manifest.tsv.gz', dm_files3)
        self.assertNotIn('pso_manifest.tsv', dm_files3)
        self.assertIsNotNone(msl_cache)
        self.assertNotIn('supplemental_gl', msl_cache)
        self.assertEqual(trailer_info['gfx_api'], 'nvn')
        self.assertEqual(trailer_info['chain'], 'b-abc')
        self.assertIn('b-abc/0_b.metallib', trailer_entries)
        self.assertIn('gl/gl_shaders.metallib', trailer_entries)
        self.assertIn('gl/gl_shaders.tsv', trailer_entries)

    def test_launcher_m_parity_launch_keys_saved_choices_and_fps_filter(self) -> None:
        src = (ROOT / 'frontend-qt' / 'nspb_qt' / 'win' / 'ios' / 'Launcher.m').read_text(encoding='utf-8')
        self.assertIn('extern int front_screen_max_fps(void);', src)
        self.assertIn('extern void front_ios_quit(void);', src)
        self.assertIn('nspb_offered_options', src)
        self.assertIn('DM_FPS_TARGET', src)
        self.assertIn('front_screen_max_fps() >= 120', src)
        self.assertIn('DM_ENV_LAUNCH_KEYS', src)
        self.assertIn('DM_SAVED_CHOICES', src)
        self.assertIn('ignoreSaved', src)

        # In-game menu parity: DM_SAVED_CHOICES=0 and numeric range default comparison in nspb_shell_menu_pick
        m_pick = re.search(r'static void nspb_shell_menu_pick\([^)]*\)\s*\{.*?\n\}', src, re.S)
        self.assertIsNotNone(m_pick)
        assert m_pick is not None
        self.assertIn('DM_SAVED_CHOICES', m_pick.group(0))
        self.assertIn('fabs(a - b) < 1e-6', m_pick.group(0))

        # In-game menu parity: nspb_game_menu_items merges DM_ENV_LAUNCH_KEYS into fixedSet and wires front_ios_quit
        m_items = re.search(r'static NSArray<UIMenuElement \*> \*nspb_game_menu_items\(void\)\s*\{.*?\n\}', src, re.S)
        self.assertIsNotNone(m_items)
        assert m_items is not None
        self.assertIn('DM_ENV_LAUNCH_KEYS', m_items.group(0))
        self.assertIn('front_ios_quit()', m_items.group(0))
        self.assertIn('nspb_game_menu_text(6, @"Quit Game")', m_items.group(0))

        # Reverse contract against GameMenu.swift: slot 6 is quitGame and slot 7 is currentSetInEnvFile
        self.assertNotIn('nspb_game_menu_text(6, @"%@, set in env.txt")', src)
        self.assertEqual(src.count('nspb_game_menu_text(7, @"%@, set in env.txt")'), 4)
        gm_swift = ENGINE / 'dm' / 'ios' / 'Sources' / 'GameMenu.swift'
        if gm_swift.is_file():
            gm_src = gm_swift.read_text(encoding='utf-8')
            m_enum = re.search(r'enum GameMenuText:.*?case\s+([^\n]+)', gm_src, re.S)
            self.assertIsNotNone(m_enum)
            assert m_enum is not None
            cases = [c.strip() for c in m_enum.group(1).split(',')]
            self.assertEqual(cases, [
                'moreSettings', 'controllerLayout', 'tap', 'fixedSetting',
                'screenshot', 'touchControls', 'quitGame', 'currentSetInEnvFile',
            ])

    def test_driver_shim_and_build_app_extra_dirs_env_and_json_array_contract(self) -> None:
        from nspb_qt.win import build_app, driver, shim

        if not (ENGINE / 'scripts' / 'build_ipa_from_nsp.py').is_file():
            self.skipTest('engine/ not synced')

        json_val = json.dumps([r'C:\Games\Semi;Folder\Prof1', r'D:\[Brackets]\Prof2', ''])
        plain_val = r'C:\Games\Prof1;D:\Games\Prof2'
        expected_json = [r'C:\Games\Semi;Folder\Prof1', r'D:\[Brackets]\Prof2']
        expected_plain = [r'C:\Games\Prof1', r'D:\Games\Prof2']

        # 1. driver.load_upstream() -> gamemod.extra_dirs(env) + JSON array encoding
        mod = driver.load_upstream(ENGINE)
        self.assertEqual([str(p) for p in mod.gamemod.extra_dirs({'DM_GAMES_DIR': plain_val})], expected_plain)
        self.assertEqual([str(p) for p in mod.gamemod.extra_dirs({'DM_GAMES_DIR': json_val})], expected_json)
        with mock.patch.dict(os.environ, {'DM_GAMES_DIR': json_val}, clear=False):
            self.assertEqual([str(p) for p in mod.gamemod.extra_dirs()], expected_json)

        # 2. shim._SITECUSTOMIZE_SRC -> _patch_game_module() -> extra_dirs(env) + JSON array encoding
        src = shim._SITECUSTOMIZE_SRC
        m_split = re.search(
            r'(?m)^([ \t]*)def _split_dm_games_dir\(raw\):.*?(?=^\1class |^\1def |\Z)',
            src,
            re.S,
        )
        m_patch = re.search(
            r'(?m)^([ \t]*)def _patch_game_module\(mod\):.*?(?=^\1def |\Z)',
            src,
            re.S,
        )
        self.assertIsNotNone(m_split)
        self.assertIsNotNone(m_patch)
        assert m_split is not None and m_patch is not None
        ns: dict[str, object] = {'os': os, 'json': json}
        exec(textwrap.dedent(m_split.group(0)) + '\n' + textwrap.dedent(m_patch.group(0)), ns)
        fake_gm = types.SimpleNamespace(Path=Path)
        ns['_patch_game_module'](fake_gm)
        self.assertEqual([str(p) for p in fake_gm.extra_dirs({'DM_GAMES_DIR': plain_val})], expected_plain)
        self.assertEqual([str(p) for p in fake_gm.extra_dirs({'DM_GAMES_DIR': json_val})], expected_json)
        with mock.patch.dict(os.environ, {'DM_GAMES_DIR': json_val}, clear=False):
            self.assertEqual([str(p) for p in fake_gm.extra_dirs()], expected_json)

        # 3. build_app -> _patch_game_module_extra_dirs() -> extra_dirs(env) + JSON array encoding
        fake_ba_gm = types.SimpleNamespace(Path=Path)
        build_app._patch_game_module_extra_dirs(fake_ba_gm)
        self.assertEqual([str(p) for p in fake_ba_gm.extra_dirs({'DM_GAMES_DIR': plain_val})], expected_plain)
        self.assertEqual([str(p) for p in fake_ba_gm.extra_dirs({'DM_GAMES_DIR': json_val})], expected_json)
        with mock.patch.dict(os.environ, {'DM_GAMES_DIR': json_val}, clear=False):
            self.assertEqual([str(p) for p in fake_ba_gm.extra_dirs()], expected_json)

    def test_win_cdll_none_guard_protects_dmsh_mtlcache_and_pack_ipa(self) -> None:
        import ctypes
        import importlib.util
        from nspb_qt.win import driver, shim

        if not (ENGINE / 'dm' / 'gfx' / 'tools' / 'dmsh_mtlcache.py').is_file():
            self.skipTest('engine/ not synced')

        class _FakeWinCDLL:
            def __init__(self, name, *args, **kwargs):
                if name is None or ('/' not in name and '\\' not in name and not isinstance(name, str)):
                    raise TypeError("argument of type 'NoneType' is not iterable")
                self.name = name

        def _load_fresh(path: Path, mod_name: str):
            spec = importlib.util.spec_from_file_location(mod_name, path)
            assert spec is not None and spec.loader is not None
            mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(mod)
            return mod

        # Negative check: without the Windows guard, importing dmsh_mtlcache under Windows CDLL(None) raises TypeError.
        with mock.patch.object(ctypes, 'CDLL', _FakeWinCDLL):
            with self.assertRaises(TypeError):
                _load_fresh(ENGINE / 'dm' / 'gfx' / 'tools' / 'dmsh_mtlcache.py', '_test_dmsh_mtlcache_unguarded')

        # 1. driver._install_cdll_none_stub() protects dmsh_mtlcache import and pack_ipa.clone fallback.
        with mock.patch.object(ctypes, 'CDLL', _FakeWinCDLL):
            driver._install_cdll_none_stub()
            mtlcache = _load_fresh(ENGINE / 'dm' / 'gfx' / 'tools' / 'dmsh_mtlcache.py', '_test_dmsh_mtlcache_guarded')
            self.assertIsNone(mtlcache._clonefile)
            pack_ipa = _load_fresh(ENGINE / 'dm' / 'ios' / 'tools' / 'pack_ipa.py', '_test_pack_ipa_guarded')
            self.assertFalse(pack_ipa.clone(types.SimpleNamespace(fileno=lambda: 0), Path('out.ipa')))
            real_dll = ctypes.CDLL('kernel32.dll')
            self.assertIsInstance(real_dll, _FakeWinCDLL)
            self.assertEqual(real_dll.name, 'kernel32.dll')

        # 2. Regression (#2006): driver._install_cdll_none_stub() must work when ctypes.CDLL is already
        #    a plain function (e.g. wrapped by shim.py sitecustomize or a third-party hook), without
        #    raising `TypeError: function() argument 'code' must be code, not str`.
        def _prewrapped_func_cdll(name, *args, **kwargs):
            return _FakeWinCDLL(name, *args, **kwargs)

        with mock.patch.object(ctypes, 'CDLL', _prewrapped_func_cdll):
            driver._install_cdll_none_stub()
            self.assertIsNone(getattr(ctypes.CDLL(None, use_errno=True), 'clonefile', None))
            with self.assertRaises(AttributeError):
                _ = ctypes.CDLL(None, use_errno=True).fclonefileat
            self.assertEqual(ctypes.CDLL('kernel32.dll').name, 'kernel32.dll')

        # 3. shim._SITECUSTOMIZE_SRC must assign ctypes.CDLL exactly once, mark it _nspb_none_safe,
        #    and compose cleanly when driver._install_cdll_none_stub() runs right after sitecustomize.
        cdll_assigns = re.findall(r'(?m)^\s*(?:_?ctypes)\.CDLL\s*=', shim._SITECUSTOMIZE_SRC)
        self.assertEqual(len(cdll_assigns), 1, f'Expected single ctypes.CDLL hook in sitecustomize, got {cdll_assigns!r}')
        m_block = re.search(
            r'(?m)^([ \t]*)class _NoLib:.*?^\1ctypes\.CDLL = _cdll',
            shim._SITECUSTOMIZE_SRC,
            re.S,
        )
        self.assertIsNotNone(m_block)
        assert m_block is not None
        with mock.patch.object(ctypes, 'CDLL', _FakeWinCDLL):
            ns: dict[str, object] = {}
            exec(textwrap.dedent(m_block.group(0)), ns)
            self.assertTrue(getattr(ctypes.CDLL, '_nspb_none_safe', False))
            installed_cdll = ctypes.CDLL
            driver._install_cdll_none_stub()
            self.assertIs(ctypes.CDLL, installed_cdll)
            self.assertIsNone(getattr(ctypes.CDLL(None, use_errno=True), 'clonefile', None))
            with self.assertRaises(AttributeError):
                _ = ctypes.CDLL(None, use_errno=True).fclonefileat
            self.assertTrue(hasattr(ctypes.CDLL('/usr/lib/libSystem.B.dylib'), 'CCCrypt'))
            self.assertEqual(ctypes.CDLL('msvcrt.dll').name, 'msvcrt.dll')

    def test_shim_dm_allow_other_metal_filters_both_macosx_and_iphoneos(self) -> None:
        from nspb_qt.win import shim

        # Extract and verify `_patch_tool_lock_module` from the generated sitecustomize source.
        ns: dict[str, object] = {'os': os}
        src = shim._SITECUSTOMIZE_SRC
        m = re.search(
            r'(?m)^([ \t]*)def _patch_tool_lock_module\(mod\):.*?(?=^\1def |\Z)',
            src,
            re.S,
        )
        self.assertIsNotNone(m)
        exec(textwrap.dedent(m.group(0)), ns)
        patch_fn = ns['_patch_tool_lock_module']

        fake_mod = types.SimpleNamespace(
            check_tools=lambda: [
                'metal_macosx: mismatch',
                'metal_iphoneos: mismatch',
                'spirv-cross: mismatch',
                'other: broken',
            ]
        )
        patch_fn(fake_mod)

        with mock.patch.dict(os.environ, {'DM_ALLOW_OTHER_METAL': '1', 'DM_ALLOW_SYSTEM_SPIRV_CROSS': '0'}, clear=False):
            got = fake_mod.check_tools()
        self.assertEqual(got, ['spirv-cross: mismatch', 'other: broken'])

        with mock.patch.dict(os.environ, {'DM_ALLOW_OTHER_METAL': '0', 'DM_ALLOW_SYSTEM_SPIRV_CROSS': '0'}, clear=False):
            got_strict = fake_mod.check_tools()
        self.assertIn('metal_macosx: mismatch', got_strict)
        self.assertIn('metal_iphoneos: mismatch', got_strict)

    def test_toolchain_check_all_rejects_failed_clang_compile_probe(self) -> None:
        from nspb_qt.win import toolchain as tc

        with mock.patch.object(tc, 'load_config', return_value={}), \
                mock.patch.object(tc, 'probe_dotnet', return_value=tc.Probe('dotnet', '.NET', 'ok', '10')), \
                mock.patch.object(tc, 'probe_vcredist', return_value=None), \
                mock.patch.object(tc, 'llvm_dir', return_value=Path('C:/llvm')), \
                mock.patch.object(tc, 'llvm_tool', return_value=Path('C:/llvm/bin/clang.exe')), \
                mock.patch.object(tc, 'llvm_version', return_value=('', 'silent exit 1')), \
                mock.patch.object(tc, 'ensure_ld64_lld', return_value=(Path('C:/llvm/bin/ld64.lld.exe'), '')), \
                mock.patch.object(tc, 'ios_sdk', return_value=None), \
                mock.patch.object(tc, 'metal_dir', return_value=None), \
                mock.patch.object(tc, 'metal_tool', return_value=None), \
                mock.patch.object(tc, 'find_exe', return_value=None), \
                mock.patch.object(tc, 'std_font', return_value=None), \
                mock.patch.object(tc, 'letter_font', return_value=None):
            # Negative: clang_compiles returns (False, reason) -> MUST be 'wrong' (previously misclassified as 'ok').
            with mock.patch.object(tc, 'clang_compiles', return_value=(False, 'access denied')):
                probes = {p.id: p for p in tc.check_all(deep=True)}
            self.assertEqual(probes['llvm'].state, 'wrong')
            self.assertIn('access denied', probes['llvm'].detail)

            # Positive: clang_compiles returns (True, ...) -> 'ok' even when --version failed.
            with mock.patch.object(tc, 'clang_compiles', return_value=(True, 'compiled')):
                probes_ok = {p.id: p for p in tc.check_all(deep=True)}
            self.assertEqual(probes_ok['llvm'].state, 'ok')

    @unittest.skipUnless(HAS_QT, 'requires PySide6')
    def test_cheatslips_dialog_refresh_status_uses_status_dot_set_color(self) -> None:
        os.environ.setdefault('QT_QPA_PLATFORM', 'offscreen')
        from PySide6.QtWidgets import QApplication
        from nspb_qt import cheatslips, sheets, style

        app = QApplication.instance() or QApplication([])
        self.assertIsNotNone(app)
        fake_model = types.SimpleNamespace(t=lambda k, *a: k)
        with mock.patch.object(cheatslips, 'has_token', return_value=False):
            dlg = sheets.CheatSlipsTokenDialog(fake_model)
        try:
            self.assertEqual(dlg.status_dot._color, style.NEUTRAL_DOT)
            with mock.patch.object(cheatslips, 'has_token', return_value=True):
                dlg._refresh_status()
            self.assertEqual(dlg.status_dot._color, style.GREEN)
        finally:
            dlg.close()

    def test_oodle_emu_matches_upstream_hle_oodle_legacy_lzna_protocol(self) -> None:
        import ctypes
        import io
        import struct
        from nspb_qt.win import oodle_emu

        # 1) Upstream contract: verify hle_oodle.c legacy_lzna wire format is mirrored in oodle_emu.
        hle_src = (ENGINE / 'dm' / 'host' / 'hle_oodle.c').read_text(encoding='utf-8')
        self.assertIn('hdr[1] >> 63', hle_src)
        self.assertIn('!legacy_lzna', hle_src)

        # 2) NativeOodleDll.decompress forwards fuzzSafe = 0 for legacy_lzna, 1 otherwise.
        native_calls: list[tuple] = []

        def fake_native_fn(comp, cl, out_buf, rl, fuzz_safe, *_rest):
            native_calls.append((bytes(comp), cl, rl, fuzz_safe))
            ctypes.memmove(out_buf, b'Z' * rl, rl)
            return rl

        ndll = oodle_emu.NativeOodleDll.__new__(oodle_emu.NativeOodleDll)
        ndll._fn = fake_native_fn
        ndll._scratch_n = 1024
        ndll._scratch = ctypes.create_string_buffer(1024)
        ndll._out_cap = 1024
        ndll._out_buf = ctypes.create_string_buffer(1024)
        self.assertEqual(ndll.decompress(b'abc', 4, legacy_lzna=False), b'ZZZZ')
        self.assertEqual(ndll.decompress(b'def', 3, legacy_lzna=True), b'ZZZ')
        self.assertEqual([c[3] for c in native_calls], [1, 0])

        # 3) Emulated Decoder.run forwards fuzz_safe = 0 when legacy_lzna=True, 1 when False.
        emu_calls: list[tuple] = []

        class _FakeEmu:
            heap_size = 1024
            initial_heap_size = 1024

            def heap_reset(self, _mark):
                pass

            def write(self, _addr, _data):
                pass

            def read(self, _addr, n):
                return b'Q' * n

            def call_fast(self, fn, c, cl, r, rl, fuzz_safe, *_rest, **_kw):
                emu_calls.append((fn, cl, rl, fuzz_safe))
                return rl

        dec = oodle_emu.Decoder.__new__(oodle_emu.Decoder)
        dec.native_dll = None
        dec.kind = 'OodleLZ_Decompress'
        dec.fn = 0x1000
        dec.m = _FakeEmu()
        dec.mark = 0
        dec.in_cap = 1024
        dec.out_cap = 0x20000
        dec.in_buf = 0x2000
        dec.out_buf = 0x3000
        dec._oodle_stack = b'\x00' * 48
        self.assertEqual(dec.run(b'12', 5, legacy_lzna=False), b'QQQQQ')
        self.assertEqual(dec.run(b'34', 6, legacy_lzna=True), b'QQQQQQ')
        self.assertEqual([c[3] for c in emu_calls], [1, 0])

        # 4) serve() strips the bit-63 legacy_lzna flag instead of dying on request-too-large.
        seen_serve: list[tuple[bytes, int, bool]] = []

        class _StubDec:
            kind = 'OodleLZ_Decompress'
            using_native_dll = False
            mod_name = 'main'
            off = 0x1234

            def run(self, comp: bytes, rl: int, *, legacy_lzna: bool = False):
                seen_serve.append((comp, rl, legacy_lzna))
                return b'X' * rl

        req_normal = struct.pack('<QQ', 2, 3) + b'ab'
        req_lzna = struct.pack('<QQ', 3, 4 | (1 << 63)) + b'cde'
        in_buf = io.BytesIO(req_normal + req_lzna)
        out_buf = io.BytesIO()
        fake_stdin = types.SimpleNamespace(buffer=in_buf)
        fake_stdout = types.SimpleNamespace(buffer=out_buf)
        with mock.patch.object(sys, 'stdin', fake_stdin), mock.patch.object(sys, 'stdout', fake_stdout):
            rc = oodle_emu.serve(_StubDec())
        self.assertEqual(rc, 0)
        self.assertEqual(seen_serve, [(b'ab', 3, False), (b'cde', 4, True)])
        expected_out = struct.pack('<Q', 3) + b'XXX' + struct.pack('<Q', 4) + b'XXXX'
        self.assertEqual(out_buf.getvalue(), expected_out)

    def test_driver_split_shaders_preserves_oodle_for_vc_img_dlc_and_probe_errors(self) -> None:
        from nspb_qt.win import driver, oodle_emu

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            rom_img = root / 'RomFS.img'
            rom_img.write_bytes(b'DMROMFS1')
            dlc_img = root / 'dlc.img'
            dlc_img.write_bytes(b'DMROMFS1')
            main_nso = root / 'main'
            main_nso.write_bytes(b'NSO0' + bytes(0x80))

            recorded_oodles: list[object] = []

            def fake_orig_split(py_, repo_, roms, mains, pkg, env, logs, g,
                                provisional=False, oodle=None, *a, **kw):
                recorded_oodles.append(oodle)
                return 'pkg-key'

            def make_mod(dec_fn):
                pg = types.SimpleNamespace(decoder_sources=dec_fn)
                return types.SimpleNamespace(
                    pg=pg,
                    say=lambda *a, **kw: None,
                    run=lambda *a, **kw: 0,
                    split_shaders=fake_orig_split,
                    BuildError=RuntimeError,
                )

            dummy_oodle = lambda: {'DM_OODLE_HOST': 'host'}

            # 1) Visual Concepts / Oodle pack in RomFS.img keeps oodle even if has_decoder() is False.
            mod1 = make_mod(lambda roots, mains=(): {'oodle_packs': (True, 'Visual Concepts'), 'ue_legacy': (False, '')})
            with mock.patch.object(driver, '_UPSTREAM_RUN', None), \
                    mock.patch.object(oodle_emu, 'has_decoder', return_value=False):
                driver.patch(mod1, ENGINE)
                mod1.split_shaders(Path(sys.executable), ENGINE, [rom_img], [main_nso], Path('pkg'), {}, Path('logs'), None, False, dummy_oodle)
            self.assertIsNotNone(recorded_oodles[-1])

            # 2) Oodle pack only in DLC root keeps oodle.
            mod2 = make_mod(lambda roots, mains=(): {'oodle_packs': (str(dlc_img) in [str(r) for r in roots], ''), 'ue_legacy': (False, '')})
            with mock.patch.object(driver, '_UPSTREAM_RUN', None), \
                    mock.patch.object(oodle_emu, 'has_decoder', return_value=False):
                driver.patch(mod2, ENGINE)
                mod2.split_shaders(Path(sys.executable), ENGINE, [rom_img], [main_nso], Path('pkg'), {}, Path('logs'), None, False, dummy_oodle, [dlc_img])
            self.assertIsNotNone(recorded_oodles[-1])

            # 3) Probe exception must conservatively keep oodle rather than silently clearing it to None.
            def boom_dec(*_a, **_kw):
                raise OSError('probe failed')

            mod3 = make_mod(boom_dec)
            with mock.patch.object(driver, '_UPSTREAM_RUN', None), \
                    mock.patch.object(oodle_emu, 'has_decoder', return_value=False):
                driver.patch(mod3, ENGINE)
                mod3.split_shaders(Path(sys.executable), ENGINE, [rom_img], [main_nso], Path('pkg'), {}, Path('logs'), None, False, dummy_oodle)
            self.assertIsNotNone(recorded_oodles[-1])

            # 4) Confirmed pure Zlib ue_legacy with no oodle_packs and no decoder still clears oodle.
            mod4 = make_mod(lambda roots, mains=(): {'oodle_packs': (False, ''), 'ue_legacy': (True, '')})
            with mock.patch.object(driver, '_UPSTREAM_RUN', None), \
                    mock.patch.object(oodle_emu, 'has_decoder', return_value=False):
                driver.patch(mod4, ENGINE)
                mod4.split_shaders(Path(sys.executable), ENGINE, [rom_img], [main_nso], Path('pkg'), {}, Path('logs'), None, False, dummy_oodle)
            self.assertIsNone(recorded_oodles[-1])

    def test_win_dotnet_invocations_disable_node_reuse_and_shared_compilation(self) -> None:
        from nspb_qt.win import driver, toolchain as tc

        # 1) Behavioral check on build_nx_extract and find_nx_extract (#2017).
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            repo = root / 'engine'
            (repo / 'dm' / 'tools' / 'nx_extract').mkdir(parents=True)
            (repo / 'dm' / 'tools' / 'nx_extract' / 'Program.cs').write_text('class P{}', encoding='utf-8')
            (repo / 'dm' / 'tools' / 'nx_extract' / 'nx_extract.csproj').write_text('<Project/>', encoding='utf-8')
            seen: list[tuple[list[str], dict]] = []

            def fake_run(cmd, log, env=None, **_kw):
                seen.append(([str(x) for x in cmd], dict(env or {})))
                out_idx = cmd.index('-o') + 1
                Path(cmd[out_idx], 'nx_extract.exe').write_bytes(b'MZ')

            mod = types.SimpleNamespace(
                say=lambda *a, **kw: None,
                run=fake_run,
                rmtree=lambda p: None,
                BuildError=RuntimeError,
                nx_extract_source_sha=lambda _r: '',
            )
            with mock.patch.object(driver, '_UPSTREAM_RUN', None), \
                    mock.patch.object(tc, 'dotnet_dir', return_value=Path('C:/dotnet')), \
                    mock.patch.object(tc, 'csc_tool_args', return_value=[]), \
                    mock.patch.object(tc, 'tools_dir', return_value=root / 'tools'):
                driver.patch(mod, repo)
                mod.build_nx_extract(repo, root / 'work', root / 'logs', {})
                mod.find_nx_extract(repo, {})

            self.assertEqual(len(seen), 2)
            for cmd, env in seen:
                self.assertIn('-nodeReuse:false', cmd)
                self.assertIn('-p:UseSharedCompilation=false', cmd)
                self.assertEqual(env.get('MSBUILDDISABLENODEREUSE'), '1')
                self.assertEqual(env.get('DOTNET_CLI_UI_LANGUAGE'), 'en')

        # 2) Contract check on shim.py's dotnet publish call.
        shim_src = (ROOT / 'frontend-qt' / 'nspb_qt' / 'win' / 'shim.py').read_text(encoding='utf-8')
        self.assertIn("'-nodeReuse:false'", shim_src)
        self.assertIn("'-p:UseSharedCompilation=false'", shim_src)
        self.assertIn("'MSBUILDDISABLENODEREUSE': '1'", shim_src)
        self.assertIn("'DOTNET_CLI_UI_LANGUAGE': 'en'", shim_src)

    def test_win_subprocess_text_calls_always_use_errors_replace(self) -> None:
        pkg_dir = ROOT / 'frontend-qt' / 'nspb_qt'
        offenders: list[str] = []
        for py_file in sorted(pkg_dir.rglob('*.py')):
            tree = ast.parse(py_file.read_text(encoding='utf-8'), filename=str(py_file))
            for node in ast.walk(tree):
                if not isinstance(node, ast.Call):
                    continue
                fn_name = getattr(node.func, 'attr', getattr(node.func, 'id', ''))
                if fn_name not in ('run', 'Popen', 'check_output', '_run'):
                    continue
                kws = {k.arg: k.value for k in node.keywords if k.arg}
                is_text = (
                    (isinstance(kws.get('text'), ast.Constant) and kws['text'].value is True)
                    or (isinstance(kws.get('universal_newlines'), ast.Constant) and kws['universal_newlines'].value is True)
                    or ('encoding' in kws)
                )
                if is_text and 'errors' not in kws:
                    rel = py_file.relative_to(pkg_dir).as_posix()
                    offenders.append(f'{rel}:{node.lineno} ({fn_name})')
        self.assertEqual(
            offenders,
            [],
            'Every text-mode subprocess call under nspb_qt/ must specify errors="replace" '
            'to avoid GBK UnicodeDecodeError on Chinese Windows (#2017): ' + ', '.join(offenders),
        )

    def test_daily_health_workflow_avoids_sigpipe_and_logs_host_steps(self) -> None:
        wf = (ROOT / '.github' / 'workflows' / 'daily-health.yml').read_text(encoding='utf-8')
        self.assertNotIn("ls engine/dm/games | grep '^0100' | head -1", wf)
        self.assertIn("os.listdir(\"engine/dm/games\")", wf)
        self.assertIn("} 2>&1 | tee -a check.log", wf)
        games_dir = ENGINE / 'dm' / 'games'
        if games_dir.is_dir():
            picked = sorted(d for d in os.listdir(games_dir) if d.startswith('0100'))[0]
            self.assertTrue(picked.startswith('0100'))

    def test_build_app_romfs_overlay_windows_drives_order_and_validation(self) -> None:
        from nspb_qt.win import build_app

        self.assertIn('Payload/DmIOS.app/mods', build_app.PACK_SKIPS)
        self.assertEqual(
            build_app._split_romfs_overlays(r'C:\mods\a:D:\mods\b'),
            [r'C:\mods\a', r'D:\mods\b'],
        )
        self.assertEqual(
            build_app._split_romfs_overlays(r'C:/mods/a' + chr(59) + r'D:/mods/b'),
            [r'C:/mods/a', r'D:/mods/b'],
        )
        self.assertEqual(
            build_app._split_romfs_overlays(':/tmp/first::/tmp/second:'),
            ['/tmp/first', '/tmp/second'],
        )
        with self.assertRaises(SystemExit):
            build_app._split_romfs_overlays('/tmp/bad\npath')

        with tempfile.TemporaryDirectory() as td:
            m1 = Path(td, 'mod_first')
            m2 = Path(td, 'mod_second')
            m1.mkdir()
            m2.mkdir()
            maps = build_app.resolve_romfs_overlay_maps(f'{m1}:{m2}')
            self.assertEqual(maps, [('000', m1.resolve()), ('001', m2.resolve())])
            with self.assertRaises(SystemExit):
                build_app.resolve_romfs_overlay_maps(f'{m1}:{Path(td, "missing_mod")}')

    def test_build_app_dep_newer_reads_utf8_non_ascii_paths(self) -> None:
        from nspb_qt.win import build_app

        with tempfile.TemporaryDirectory() as td:
            sub = Path(td, '中文路径_header')
            sub.mkdir()
            hdr = sub / 'demo.h'
            obj = Path(td, 'unit.o')
            dep = obj.with_suffix('.d')
            obj.write_bytes(b'\x00')
            hdr.write_text('// utf8\n', encoding='utf-8')
            dep.write_text(f'{obj}: {hdr}\n', encoding='utf-8')
            os.utime(obj, (1000, 1000))
            os.utime(hdr, (2000, 2000))
            self.assertTrue(build_app._dep_newer(obj))
            os.utime(obj, (3000, 3000))
            self.assertFalse(build_app._dep_newer(obj))

    def test_utf8_encoding_forced_in_platform_util_shim_and_driver(self) -> None:
        from nspb_qt import platform_util as pu
        from nspb_qt.win import driver, shim

        with mock.patch.dict(os.environ, {'PYTHONUTF8': '0', 'PYTHONIOENCODING': 'cp936'}, clear=False):
            cenv = pu.child_env()
            self.assertEqual(cenv['PYTHONUTF8'], '1')
            self.assertEqual(cenv['PYTHONIOENCODING'], 'utf-8:replace')

            senv = shim.build_env()
            self.assertEqual(senv['PYTHONUTF8'], '1')
            self.assertEqual(senv['PYTHONIOENCODING'], 'utf-8:replace')

        self.assertIn("if 'b' not in mode:", shim._SITECUSTOMIZE_SRC)
        self.assertIn("encoding = 'utf-8'", shim._SITECUSTOMIZE_SRC)

        calls: list[tuple[str, str]] = []

        class _ReconfStream:
            def reconfigure(self, *, encoding: str = '', errors: str = '') -> None:
                calls.append((encoding, errors))

        class _PlainStream:
            pass

        with mock.patch.object(sys, 'stdout', _ReconfStream()), \
                mock.patch.object(sys, 'stderr', _PlainStream()):
            driver._ensure_utf8_stdio()
        self.assertEqual(calls, [('utf-8', 'replace')])

    def test_driver_packed_romfs_patch_is_idempotent_and_forwards_trinity_overlay(self) -> None:
        from nspb_qt.win import driver

        events: list[tuple[str, object]] = []

        def orig_packed_romfs(src, dst, *extra, trinity_overlay=None, **kw):
            events.append(('orig', (src, dst, extra, kw)))
            if trinity_overlay is not None:
                return trinity_overlay('src_val', 'ov_val')
            return 'plain'

        mod = types.SimpleNamespace(
            say=lambda *a, **kw: None,
            run=lambda *a, **kw: None,
            rmtree=lambda p: None,
            BuildError=RuntimeError,
            packed_romfs=orig_packed_romfs,
        )
        with mock.patch.object(driver, '_UPSTREAM_RUN', None):
            driver.patch(mod, ENGINE)
            first_wrapped = mod.packed_romfs
            driver.patch(mod, ENGINE)

        self.assertIs(mod._nspb_orig_packed_romfs, orig_packed_romfs)
        self.assertIsNot(first_wrapped, orig_packed_romfs)
        self.assertEqual(mod.packed_romfs('a', 'b', 'c', flag=True), 'plain')
        self.assertEqual(len(events), 1)
        self.assertEqual(events[0], ('orig', ('a', 'b', ('c',), {'flag': True})))

        cb_seen: list[tuple[str, str]] = []

        def my_cb(s, o):
            cb_seen.append((s, o))
            return 'trinity_ok'

        self.assertEqual(mod.packed_romfs('a', 'b', trinity_overlay=my_cb), 'trinity_ok')
        self.assertEqual(cb_seen, [('src_val', 'ov_val')])
        self.assertEqual(len(events), 2)

    def test_model_start_build_calls_find_shell_template_with_allow_build_false(self) -> None:
        model_src = (ROOT / 'frontend-qt' / 'nspb_qt' / 'model.py').read_text(encoding='utf-8')
        tree = ast.parse(model_src, filename='model.py')
        calls: list[tuple[int, bool | None]] = []
        for node in ast.walk(tree):
            if not isinstance(node, ast.Call):
                continue
            fn = node.func
            name = fn.attr if isinstance(fn, ast.Attribute) else (fn.id if isinstance(fn, ast.Name) else '')
            if name != 'find_shell_template':
                continue
            allow_kw = next((k.value for k in node.keywords if k.arg == 'allow_build'), None)
            val = allow_kw.value if isinstance(allow_kw, ast.Constant) else None
            calls.append((node.lineno, val))
        self.assertGreaterEqual(len(calls), 2)
        for lineno, val in calls:
            self.assertIs(
                val,
                False,
                f'model.py:{lineno} calls find_shell_template without allow_build=False on UI thread',
            )


    def test_shim_patches_split_compression_oodle_supposed_and_uepak_engines(self) -> None:
        import subprocess
        from nspb_qt.win import shim

        with tempfile.TemporaryDirectory() as td:
            old_local = os.environ.get('LOCALAPPDATA')
            os.environ['LOCALAPPDATA'] = td
            try:
                env = shim.build_env(python_exe=sys.executable)
                sd = shim.shim_dir()
                sc = (sd / 'sitecustomize.py').read_text(encoding='utf-8').replace(
                    "if os.name == 'nt'", "if True", 1)
                (sd / 'sitecustomize.py').write_text(sc, encoding='utf-8')
                env.pop('DM_OODLE_HOST', None)
                env.pop('DM_OODLE_MODULES', None)
                probe = (
                    'import os, struct, sys\n'
                    f'sys.path.insert(0, {str(ENGINE / "dm/gfx/tools")!r})\n'
                    f'sys.path.insert(0, {str(ENGINE / "dm/tools")!r})\n'
                    'from split import compression as C, engines as E\n'
                    'import uepak\n'
                    'assert getattr(C.oodle_supposed, "_nspb_patched", False), "split.compression not patched"\n'
                    'assert C.oodle_supposed(b"\\x8c\\x0b\\x00\\x00", 128) is None\n'
                    'fp = (struct.pack("<I", 1) + b"\\x11" * 20 + struct.pack("<I", 1) '
                    '+ struct.pack("<I", 8) + b"\\x8c\\x0b\\x00\\x00\\x01\\x02\\x03\\x04" '
                    '+ struct.pack("<IB", 30650, 0))\n'
                    'out = []\n'
                    'E.ue_inline_shaders(fp, "/Fake.pak#Test.uexp", out)\n'
                    'assert out == [], out\n'
                    'print("SPLIT_SHIM_OK")\n'
                )
                r = subprocess.run([sys.executable, '-c', probe], env=env,
                                   capture_output=True, text=True, timeout=30)
                self.assertEqual(r.returncode, 0, f'stdout={r.stdout}\nstderr={r.stderr}')
                self.assertIn('SPLIT_SHIM_OK', r.stdout)
            finally:
                if old_local is None:
                    os.environ.pop('LOCALAPPDATA', None)
                else:
                    os.environ['LOCALAPPDATA'] = old_local

    def test_host_sources_includes_all_nvn_objc_units(self) -> None:
        from nspb_qt.win import build_app

        with tempfile.TemporaryDirectory() as td:
            files, _incs = build_app.host_sources(ENGINE, Path(td))
            names = {p.name for p in files}
            expected_nvn = {p.name for p in (ENGINE / 'dm' / 'gfx' / 'nvn').glob('*.m')}
            self.assertGreaterEqual(len(expected_nvn), 8)
            for fname in (
                'nvn_arch_file.m',
                'nvn_device.m',
                'nvn_mem.m',
                'nvn_present.m',
                'nvn_pso.m',
                'nvn_shader.m',
                'nvn_tex_mtl.m',
                'nvn_mtl.m',
            ):
                self.assertIn(fname, expected_nvn)
                self.assertIn(fname, names, f'build_app.host_sources() missed {fname}')


if __name__ == '__main__':
    unittest.main()
