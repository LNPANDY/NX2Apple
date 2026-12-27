"""End-to-end headless tests for the Windows cheats pipeline (P0 packaging, P1 fetch/analyze/bake, P2 Launcher.m)."""
from __future__ import annotations

import io
import json
import os
from pathlib import Path
import re
import struct
import sys
import tempfile
import unittest
import urllib.error
import zipfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'frontend-qt'))

from nspb_qt import build_queue as bq
from nspb_qt import cheats as ch
from nspb_qt.win import build_app


class _FakeResponse:
    def __init__(self, body: bytes, status: int = 200) -> None:
        self._buf = io.BytesIO(body)
        self.status = status

    def read(self, n: int = -1) -> bytes:
        return self._buf.read(n)

    def __enter__(self) -> _FakeResponse:
        return self

    def __exit__(self, *_exc) -> None:
        return None


class WinCheatsPackagingTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_copy_patched_tables_copies_trampolines_and_bundled_cheats(self) -> None:
        patched = self.dir / 'patched'
        dmres = self.dir / 'dm'
        (patched / 'cheats').mkdir(parents=True)
        dmres.mkdir()

        (patched / 'main.fixups.tsv').write_text('# BUILD_ID\t0123456789ABCDEF\n', encoding='utf-8')
        (patched / 'cheat_trampolines.tsv').write_text(
            '# BUILD_ID\t0123456789ABCDEF\n# SLOTS_USED\t1\n', encoding='utf-8'
        )
        (patched / 'cheats' / '0123456789ABCDEF.txt').write_text(
            '[60 FPS]\n04000000 00001000 D503201F\n', encoding='utf-8'
        )
        (patched / 'cheats' / '.cheats-fetch.json').write_text('{"status":"found"}\n', encoding='utf-8')

        build_app._copy_patched_tables(patched, dmres)

        self.assertTrue((dmres / 'main.fixups.tsv').is_file())
        self.assertTrue((dmres / 'cheat_trampolines.tsv').is_file())
        self.assertTrue((dmres / 'cheats' / '0123456789ABCDEF.txt').is_file())
        self.assertTrue((dmres / 'cheats' / '.cheats-fetch.json').is_file())

        # Re-packing without patched/cheats cleans stale dm/cheats directory
        for item in list((patched / 'cheats').iterdir()):
            item.unlink()
        (patched / 'cheats').rmdir()
        build_app._copy_patched_tables(patched, dmres)
        self.assertFalse((dmres / 'cheats').exists())

    def test_launcher_m_exposes_in_game_cheats_submenu_and_keeps_stubs(self) -> None:
        src = (ROOT / 'frontend-qt/nspb_qt/win/ios/Launcher.m').read_text(encoding='utf-8')
        self.assertIn('nspb_cheats_submenu', src)
        self.assertIn('DM_CHEATS_MENU_TEXT', src)
        self.assertIn('memoryScannerMenu', src)
        self.assertIn('nspb_cheat_scanner_open', src)
        self.assertIn('dm_cheat_scanner_teardown', src)
        self.assertIn('nspb_cheat_scanner_teardown()', src)
        required_externs = (
            'dm_cheats_found',
            'dm_cheats_ncheats',
            'dm_cheat_name_at',
            'dm_cheat_kind_at',
            'dm_cheat_on_at',
            'dm_cheat_why_at',
            'dm_cheat_toggle',
            'dm_cheats_master',
            'dm_cheats_master_set',
            'dm_cheat_baked_kind_at',
        )
        for sym in required_externs:
            self.assertIn(sym, src, f'Launcher.m missing extern symbol {sym}')
        dm_h = ROOT / 'engine/dm/host/dm.h'
        if dm_h.is_file():
            hdr = dm_h.read_text(encoding='utf-8', errors='replace')
            for sym in required_externs:
                self.assertIn(sym, hdr, f'dm.h missing symbol {sym} referenced by Launcher.m')

    def test_win_cheat_scanner_wired_to_build_app_and_localized_keys(self) -> None:
        scanner_h = ROOT / 'frontend-qt/nspb_qt/win/ios/CheatScanner.h'
        scanner_m = ROOT / 'frontend-qt/nspb_qt/win/ios/CheatScanner.m'
        self.assertTrue(scanner_h.is_file(), 'missing CheatScanner.h')
        self.assertTrue(scanner_m.is_file(), 'missing CheatScanner.m')

        src = scanner_m.read_text(encoding='utf-8')
        launcher_src = (ROOT / 'frontend-qt/nspb_qt/win/ios/Launcher.m').read_text(encoding='utf-8')
        combined = src + '\n' + launcher_src

        # Wired into framework compile, gen_objc_namespace scan, and standalone compile
        build_app_src = (ROOT / 'frontend-qt/nspb_qt/win/build_app.py').read_text(encoding='utf-8')
        self.assertGreaterEqual(
            build_app_src.count("HERE / 'ios/CheatScanner.m'"),
            3,
            'CheatScanner.m must be included in framework sources, objc_namespace scan, and standalone sources',
        )

        # Matches every scanner bridge symbol declared in DmGameMenu.h
        scanner_syms = (
            'dm_menu_cheats_can_save',
            'dm_menu_cheats_build_id',
            'dm_menu_scan_start',
            'dm_menu_scan_refine',
            'dm_menu_scan_count',
            'dm_menu_scan_get',
            'dm_menu_scan_write',
            'dm_menu_scan_append_cheat',
            'dm_menu_scan_reset',
            'dm_menu_present_view_controller',
        )
        for sym in scanner_syms:
            self.assertIn(sym, src, f'CheatScanner.m missing scanner bridge symbol {sym}')
        menu_h = ROOT / 'engine/dm/ios/Sources/DmGameMenu.h'
        if menu_h.is_file():
            hdr = menu_h.read_text(encoding='utf-8', errors='replace')
            for sym in scanner_syms:
                self.assertIn(sym, hdr, f'DmGameMenu.h missing symbol {sym} referenced by CheatScanner.m')

        # Covers every localized key emitted by ShellCheatsMenuText (DM_CHEATS_MENU_TEXT)
        shell_menu_swift = ROOT / 'frontend-ios/Sources/ShellHost/ShellInGameMenu.swift'
        swift_src = shell_menu_swift.read_text(encoding='utf-8')
        m = re.search(r'public struct ShellCheatsMenuText[^{]*\{(.*?)\n\s*public static func build', swift_src, re.S)
        self.assertIsNotNone(m, 'could not locate ShellCheatsMenuText fields')
        assert m is not None
        swift_keys = re.findall(r'public let ([A-Za-z0-9_]+)\s*:\s*String', m.group(1))
        self.assertGreaterEqual(len(swift_keys), 35)
        for key in swift_keys:
            self.assertIn(f'@"{key}"', combined, f'Windows ObjC scanner/menu missing DM_CHEATS_MENU_TEXT key {key}')

    def test_launcher_m_exposes_shared_shell_in_game_menu_parity(self) -> None:
        src = (ROOT / 'frontend-qt/nspb_qt/win/ios/Launcher.m').read_text(encoding='utf-8')
        for token in (
            'DM_SHELL_MENU',
            'DM_ENV_FILE_KEYS',
            'dm_tv_connected',
            'initWithSuiteName:',
            'nspb_current_shell_menu',
            'nspb_shell_menu_row',
            'dm_menu_cheat_flags',
            'dm_menu_cheat_section',
        ):
            self.assertIn(token, src, f'Launcher.m missing shared-shell in-game menu token {token}')

        # Every live env declared by ShellInGameMenu.allowedEnvs must be whitelisted in Launcher.m
        shell_menu_swift = (ROOT / 'frontend-ios/Sources/ShellHost/ShellInGameMenu.swift').read_text(encoding='utf-8')
        m = re.search(r'public static let allowedEnvs:\s*\[String\]\s*=\s*\[(.*?)\]', shell_menu_swift, re.S)
        self.assertIsNotNone(m, 'could not locate ShellInGameMenu.allowedEnvs')
        assert m is not None
        allowed_envs = re.findall(r'"(DM_[A-Z0-9_]+)"', m.group(1))
        self.assertGreaterEqual(len(allowed_envs), 10)
        self.assertIn('DM_AUDIO_MUTE', allowed_envs)
        win_m = re.search(r'nspb_shell_menu_allowlist\(void\).*?@\[(.*?)\]', src, re.S)
        self.assertIsNotNone(win_m, 'could not locate nspb_shell_menu_allowlist in Launcher.m')
        assert win_m is not None
        win_envs = re.findall(r'@"(DM_[A-Z0-9_]+)"', win_m.group(1))
        self.assertEqual(set(win_envs), set(allowed_envs))
        self.assertIn('front_screenshot_take', src, 'Launcher.m missing in-game screenshot bridge')

    def test_launcher_m_exposes_in_game_amiibo_submenu_and_keeps_bridge(self) -> None:
        src = (ROOT / 'frontend-qt/nspb_qt/win/ios/Launcher.m').read_text(encoding='utf-8')
        self.assertIn('nspb_amiibo_submenu', src)
        self.assertIn('DM_AMIIBO_MENU_TEXT', src)
        self.assertIn('DmAmiiboAlertText', src)
        required_externs = (
            'dm_menu_has_nfp',
            'dm_menu_amiibo_name',
            'dm_menu_amiibo_remove',
            'dm_menu_amiibo_pick',
        )
        for sym in required_externs:
            self.assertIn(sym, src, f'Launcher.m missing amiibo symbol {sym}')
        menu_h = ROOT / 'engine/dm/ios/Sources/DmGameMenu.h'
        if menu_h.is_file():
            hdr = menu_h.read_text(encoding='utf-8', errors='replace')
            for sym in required_externs:
                self.assertIn(sym, hdr, f'DmGameMenu.h missing symbol {sym} referenced by Launcher.m')

    def test_launcher_m_mirrors_touch_controls_menu_and_drops_removed_pad_layout(self) -> None:
        src = (ROOT / 'frontend-qt/nspb_qt/win/ios/Launcher.m').read_text(encoding='utf-8')
        for removed in ('dm_pad_layout(', 'dm_pad_layout_offered', 'dm_pad_layout_set'):
            self.assertNotIn(removed, src, f'Launcher.m still references removed symbol {removed}')
        for required in (
            'dm_pad_tap(',
            'dm_pad_tap_offered(',
            'dm_pad_tap_set(',
            'dm_pad_custom_offered(',
            'dm_pad_swap_face(',
            'dm_pad_swap_face_set(',
            'dm_pad_control_shown(',
            'dm_pad_control_set(',
            'dm_pad_scale(',
            'dm_pad_scale_set(',
            'dm_pad_opacity(',
            'dm_pad_opacity_set(',
            'dm_pad_custom_changed(',
            'dm_pad_custom_reset(',
            'DM_TOUCH_MENU_TEXT',
            'nspb_touch_controls_menu',
            'nspb_game_menu_text(5, @"Touch controls")',
            'nspb_game_menu_text(6, @"Quit Game")',
            'nspb_game_menu_text(7, @"%@, set in env.txt")',
            'front_ios_quit();',
        ):
            self.assertIn(required, src, f'Launcher.m missing touch controls bridge token {required}')


class CheatsCoreAndFetchTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_read_build_id_falls_back_to_build_seed_nso_header(self) -> None:
        tid = '01007EF00011E000'
        seed_root = self.dir / 'build-seeds'
        nso = seed_root / tid / 'exefs' / 'main'
        nso.parent.mkdir(parents=True)
        bid_bytes = bytes.fromhex('DEADBEEFCAFEBABE0011223344556677')
        hdr = bytearray(0x60)
        hdr[0:4] = b'NSO0'
        hdr[0x40:0x50] = bid_bytes
        nso.write_bytes(bytes(hdr))

        got = ch.CheatFiles.read_build_id(title_id=tid, seed_root=seed_root)
        self.assertEqual(got, 'DEADBEEFCAFEBABE')

    def test_analyze_five_tier_capabilities_and_trampoline_metadata(self) -> None:
        tsv = (
            '# BUILD_ID\t0123456789ABCDEF\n'
            '# MAIN_RX_END\t0x200000\n'
            '# SLOTS_USED\t2\n'
            'row_type\tname\tcheat_key\tkind\tslot_id\tvariant_mask\ttarget_off\tpatched_word\tkey_mask\tdetail\n'
            'entry\t60 FPS\t[60 FPS]\tbaked_static\t0\t1\t0x1000\t0xD503201F\t0x0\t\n'
            'entry\tUnsafe Hook\t[Unsafe Hook]\tunsafe_code\t\t\t\t\t0x0\tUnbounded jump\n'
        )
        tramp = ch.CheatTrampolineMetadata.parse(tsv)
        self.assertEqual(tramp.build_id, '0123456789ABCDEF')
        self.assertEqual(tramp.main_rx_end, 0x200000)
        self.assertEqual(tramp.slots_used, 2)

        items = ch.CheatFiles.parse_txt(
            '[60 FPS]\n04000000 00001000 D503201F\n\n'
            '[Unbaked Code]\n04000000 00002000 52800020\n\n'
            '[Unsafe Hook]\n04000000 00003000 14000001\n\n'
            '[Max Rupees Data]\n04000000 00300000 0000270F\n\n'
            '[Fixed Heap]\n04100000 00050000 00000063\n\n'
            '[Broken]\nZZZZZZZZ\n'
        )
        caps = {
            it.name: ch.analyze_cheat_entry(it, main_rx_end=0x200000, trampolines=tramp).capability
            for it in items
        }
        self.assertEqual(caps['60 FPS'], ch.CAP_CODE_BAKED)
        self.assertEqual(caps['Unbaked Code'], ch.CAP_CODE_NEEDS_BAKE)
        self.assertEqual(caps['Unsafe Hook'], ch.CAP_UNSAFE_CODE)
        self.assertEqual(caps['Max Rupees Data'], ch.CAP_DATA_READY)
        self.assertEqual(caps['Fixed Heap'], ch.CAP_FIXED_HEAP)
        self.assertEqual(caps['Broken'], ch.CAP_MALFORMED)

    def test_fetch_online_preserves_user_file_and_supports_merge_and_replace(self) -> None:
        tid = '01007EF00011E000'
        bid = '0123456789ABCDEF'
        folder = str(self.dir / 'cheats' / tid)

        db_primary = {
            bid: {
                '{Master}': '04000000 00001000 D503201F\n',
                '[60 FPS]': '04000000 00002000 52800020\n',
            }
        }
        db_gfx = {
            bid: {
                '[No Fog]': '04000000 00003000 D503201F\n',
            }
        }

        def fake_open(req, timeout=5.0):
            url = req.full_url
            if '/cheats/' in url:
                return _FakeResponse(json.dumps(db_primary).encode('utf-8'))
            if '/cheats_gfx/' in url:
                return _FakeResponse(json.dumps(db_gfx).encode('utf-8'))
            raise urllib.error.HTTPError(url, 404, 'Not Found', {}, None)

        # 1. Fresh download writes <BID>.txt and receipt, never .enabled
        res1 = ch.fetch_online_cheats(tid, bid, folder, urlopen=fake_open)
        self.assertEqual(res1.status, 'found')
        self.assertEqual(res1.entry_count, 3)
        self.assertTrue((Path(folder) / f'{bid}.txt').is_file())
        self.assertFalse((Path(folder) / f'{bid}.enabled').exists())

        # 2. User edits local file -> subsequent fetch preserves it and returns candidate diff
        (Path(folder) / f'{bid}.txt').write_text(
            '[60 FPS]\n04000000 00002000 52800040\n\n'
            '[My Custom]\n04000000 00300000 00000009\n',
            encoding='utf-8',
        )
        res2 = ch.fetch_online_cheats(tid, bid, folder, urlopen=fake_open)
        self.assertEqual(res2.status, 'preserved')
        self.assertIsNotNone(res2.candidate)
        assert res2.candidate is not None
        self.assertIn('No Fog', res2.candidate.added_names)
        self.assertIn('60 FPS', res2.candidate.same_names)
        self.assertIn('My Custom', res2.candidate.local_only_names)

        # 3. Merge creates .bak and appends only new entries while keeping local edits
        added_cnt, bak_name = ch.apply_online_candidate(folder, res2.candidate, mode='merge')
        self.assertEqual(added_cnt, 2)  # {Master} + [No Fog]
        self.assertTrue((Path(folder) / bak_name).is_file())
        merged_text = (Path(folder) / f'{bid}.txt').read_text(encoding='utf-8')
        self.assertIn('[My Custom]', merged_text)
        self.assertIn('[No Fog]', merged_text)
        self.assertIn('52800040', merged_text)

        # 4. Network timeouts/errors return 'network_error' (distinct from HTTP 404 'not_found')
        def fake_timeout(req, timeout=5.0):
            raise TimeoutError('timed out')

        res3 = ch.fetch_online_cheats(tid, bid, str(self.dir / 'offline_dir'), urlopen=fake_timeout)
        self.assertEqual(res3.status, 'network_error')
        rec3 = ch.CheatFiles.load_fetch_receipt(str(self.dir / 'offline_dir'), bid)
        self.assertIsNotNone(rec3)
        assert rec3 is not None
        self.assertEqual(rec3.status, 'network_error')

        # 5. All sources returning HTTP 404 return 'not_found'
        def fake_404(req, timeout=5.0):
            raise urllib.error.HTTPError(req.full_url, 404, 'Not Found', {}, None)

        res4 = ch.fetch_online_cheats(tid, bid, str(self.dir / 'not_found_dir'), urlopen=fake_404)
        self.assertEqual(res4.status, 'not_found')

        # 6. Direct raw.githubusercontent.com timeout falls back to GitHub mirrors (e.g. ghfast.top)
        # and subsequent sources reuse the working mirror without re-stalling on direct.
        seen_urls: list[str] = []

        def fake_mirror_fallback(req, timeout=5.0):
            url = req.full_url
            seen_urls.append(url)
            if url.startswith('https://raw.githubusercontent.com/'):
                raise TimeoutError('direct raw.githubusercontent.com timed out')
            if url.startswith('https://ghfast.top/https://raw.githubusercontent.com/'):
                if '/cheats/' in url:
                    return _FakeResponse(json.dumps(db_primary).encode('utf-8'))
                raise urllib.error.HTTPError(url, 404, 'Not Found', {}, None)
            raise urllib.error.URLError('other mirror down')

        res5 = ch.fetch_online_cheats(tid, bid, str(self.dir / 'mirror_dir'), urlopen=fake_mirror_fallback)
        self.assertEqual(res5.status, 'found')
        self.assertEqual(res5.entry_count, 2)
        self.assertTrue(seen_urls[0].startswith('https://raw.githubusercontent.com/'))
        self.assertTrue(seen_urls[1].startswith('https://ghfast.top/https://raw.githubusercontent.com/'))
        # Sources 2, 3, and 4 (ibnux) started straight with the proven ghfast.top mirror
        self.assertEqual(len(seen_urls), 5)
        self.assertTrue(all(u.startswith('https://ghfast.top/') for u in seen_urls[2:]))

    def test_import_paths_supports_zip_with_tid_filtering_and_archive_safety(self) -> None:
        tid = '0100E65002BB8000'
        other_tid = '01007EF00011E000'
        bid_ok1 = 'E7F845093E8CBC68'
        bid_ok2 = '0123456789ABCDEF'
        bid_other = 'FEDCBA9876543210'
        dest = self.dir / 'cheats_dest'

        # 1. Valid zip with atmosphere/contents/<TID>/cheats/<BID>.txt and <TID>/cheats/<BID>.txt
        good_zip = self.dir / '1.6.15.13金手指.zip'
        with zipfile.ZipFile(good_zip, 'w') as zf:
            zf.writestr(f'{tid}/cheats/{bid_ok1}.txt', '[Inf Stamina]\n04000000 00001000 00000001\n')
            zf.writestr(f'atmosphere/contents/{tid}/cheats/{bid_ok2}.txt', '[60 FPS]\n04000000 00002000 00000001\n')
            zf.writestr(f'atmosphere/contents/{other_tid}/cheats/{bid_other}.txt', '[Other]\n04000000 00003000 00000001\n')
            zf.writestr('README.txt', 'notes')

        cnt, rejected = ch.CheatFiles.import_paths([str(good_zip)], str(dest), tid)
        self.assertEqual(cnt, 2)
        self.assertEqual(rejected, [])
        self.assertTrue((dest / f'{bid_ok1}.txt').is_file())
        self.assertTrue((dest / f'{bid_ok2}.txt').is_file())
        self.assertFalse((dest / f'{bid_other}.txt').exists())

        # 2. Traversal ('..', drive letter ':') and symlink entries are rejected wholesale with zero writes
        bad_bid = 'AABBCCDDEEFF0011'
        for name, member_path, is_sym in (
            ('traversal.zip', f'../{bad_bid}.txt', False),
            ('drive.zip', f'C:/{bad_bid}.txt', False),
            ('symlink.zip', f'{tid}/cheats/{bad_bid}.txt', True),
        ):
            zp = self.dir / name
            with zipfile.ZipFile(zp, 'w') as zf:
                zf.writestr(f'{tid}/cheats/{bid_ok1}.txt', '[Safe]\n04000000 00001000 00000001\n')
                zi = zipfile.ZipInfo(member_path)
                if is_sym:
                    zi.external_attr = (0o120777 << 16)
                    zf.writestr(zi, '../../secret.txt')
                else:
                    zf.writestr(zi, '[Evil]\n04000000 00001000 00000001\n')
            bad_dest = self.dir / f'dest_{name}'
            c_bad, r_bad = ch.CheatFiles.import_paths([str(zp)], str(bad_dest), tid)
            self.assertEqual(c_bad, 0)
            self.assertEqual(r_bad, [name])
            self.assertFalse((bad_dest / f'{bad_bid}.txt').exists())
            self.assertFalse((bad_dest / f'{bid_ok1}.txt').exists())

        # 3. Shared (entries, bytes) decompression quota rejects zip bombs atomically
        bomb_zip = self.dir / 'bomb.zip'
        with zipfile.ZipFile(bomb_zip, 'w', compression=zipfile.ZIP_DEFLATED) as zf:
            for idx in range(18):
                bid_i = f'{idx:016X}'
                zf.writestr(f'{tid}/cheats/{bid_i}.txt', b'0' * ch.FILE_MAX)
        bomb_dest = self.dir / 'dest_bomb'
        c_bomb, r_bomb = ch.CheatFiles.import_paths([str(bomb_zip)], str(bomb_dest), tid)
        self.assertEqual(c_bomb, 0)
        self.assertEqual(r_bomb, ['bomb.zip'])
        self.assertEqual(list(bomb_dest.glob('*.txt')), [])

        # 4. Individual oversized cheat file (> 4 MiB) is rejected
        big_zip = self.dir / 'big_entry.zip'
        with zipfile.ZipFile(big_zip, 'w', compression=zipfile.ZIP_DEFLATED) as zf:
            zf.writestr(f'{tid}/cheats/{bid_ok1}.txt', b'0' * (ch.FILE_MAX + 1))
        c_big, r_big = ch.CheatFiles.import_paths([str(big_zip)], str(self.dir / 'dest_big'), tid)
        self.assertEqual(c_big, 0)
        self.assertEqual(r_big, [f'{bid_ok1}.txt'])

        # 5. Encrypted / unsupported-method / corrupt-deflate .zip is rejected safely without crashing
        import zlib
        from unittest import mock as _mock
        enc_zip = self.dir / 'encrypted.zip'
        with zipfile.ZipFile(enc_zip, 'w') as zf:
            zf.writestr(f'{tid}/cheats/{bid_ok1}.txt', '[Enc]\n04000000 00001000 00000001\n')
        for exc in (
            RuntimeError('File is encrypted, password required for extraction'),
            NotImplementedError('That compression method is not supported'),
            zlib.error('Error -3 while decompressing data'),
        ):
            with _mock.patch.object(zipfile.ZipFile, 'open', side_effect=exc):
                c_enc, r_enc = ch.CheatFiles.import_paths([str(enc_zip)], str(self.dir / 'dest_enc'), tid)
            self.assertEqual(c_enc, 0)
            self.assertEqual(r_enc, ['encrypted.zip'])

    def test_selective_bake_filter_and_build_args_and_queue_roundtrip(self) -> None:
        tid = '01007EF00011E000'
        bid = '0123456789ABCDEF'
        state_dir = self.dir / 'state'
        work_dir = self.dir / 'work'
        cdir = Path(ch.CheatFiles.authoritative_dir(tid, state_dir=state_dir))
        cdir.mkdir(parents=True)
        (cdir / f'{bid}.txt').write_text(
            '{Master}\n04000000 00000100 D503201F\n\n'
            '[Keep Me]\n04000000 00001000 52800020\n\n'
            '[Skip Me]\n04000000 00002000 52800040\n',
            encoding='utf-8',
        )

        # Default mode: all safe cheats via --cheat-dir
        args_all, _ = ch.CheatFiles.prepare_build_cheat_args(
            title_id=tid,
            work_dir=str(work_dir),
            state_dir=state_dir,
            build_id=bid,
            auto_fetch=True,
            is_ios=True,
        )
        self.assertIn('--fetch-cheats', args_all)
        self.assertIn('--cheat-dir', args_all)
        self.assertNotIn('--cheat-file', args_all)

        # Selected mode: generates filtered file keeping {Master} + [Keep Me]
        ch.CheatFiles.save_bake_selection(str(cdir), bid, ch.BAKE_MODE_SELECTED, ['Keep Me'])
        args_sel, _ = ch.CheatFiles.prepare_build_cheat_args(
            title_id=tid,
            work_dir=str(work_dir),
            state_dir=state_dir,
            build_id=bid,
            auto_fetch=False,
            is_ios=True,
        )
        self.assertNotIn('--fetch-cheats', args_sel)
        self.assertIn('--cheat-file', args_sel)
        fidx = args_sel.index('--cheat-file')
        filtered = Path(args_sel[fidx + 1]).read_text(encoding='utf-8')
        self.assertIn('{Master}', filtered)
        self.assertIn('[Keep Me]', filtered)
        self.assertNotIn('[Skip Me]', filtered)

        # QueueEntry serialization round-trip keeps cheat fields and handles legacy dicts
        entry = bq.QueueEntry(
            title_id=tid,
            name='Zelda',
            base_path='/tmp/game.nsp',
            auto_fetch_cheats=False,
            cheat_dir=str(cdir),
            cheat_file=args_sel[fidx + 1],
        )
        restored = bq.QueueEntry.from_dict(entry.to_dict())
        self.assertIsNotNone(restored)
        assert restored is not None
        self.assertIs(restored.auto_fetch_cheats, False)
        self.assertEqual(restored.cheat_dir, str(cdir))
        self.assertEqual(restored.cheat_file, args_sel[fidx + 1])

        legacy = bq.QueueEntry.from_dict({'base_path': '/tmp/old.nsp'})
        self.assertIsNotNone(legacy)
        assert legacy is not None
        self.assertIsNone(legacy.auto_fetch_cheats)

    def test_parse_db_entries_strips_repeated_header_and_supports_list_bodies(self) -> None:
        # Mirrors real HamletDuFromage/switch-cheats-db JSON where each value repeats the [Name] header on line 1.
        payload = {
            '44BA37318C492264': {
                '[10,000,000 Gold]': '[10,000,000 Gold]\n580F0000 049d4b78\n780F0000 00000324\n640F0000 00000000 00989680\n\n',
                '{Master Code}': ['{master code}', '04000000 00001000 D503201F'],
                '[No Header Body]': '04000000 00002000 52800020\n',
                '[Header Only Empty]': '[Header Only Empty]\n',
            },
        }
        items = ch._parse_db_entries(payload, '44BA37318C492264')
        by_name = {it.name: it for it in items}
        self.assertEqual(set(by_name), {'10,000,000 Gold', 'Master Code', 'No Header Body'})
        self.assertEqual(
            by_name['10,000,000 Gold'].lines,
            ['580F0000 049d4b78', '780F0000 00000324', '640F0000 00000000 00989680'],
        )
        self.assertTrue(by_name['Master Code'].is_master)
        self.assertEqual(by_name['Master Code'].lines, ['04000000 00001000 D503201F'])
        self.assertEqual(by_name['No Header Body'].lines, ['04000000 00002000 52800020'])

    def test_l10n_keys_present_in_all_10_locales_without_semicolons(self) -> None:
        l10n_dir = ROOT / 'frontend/l10n'
        want_keys = (
            'cheats.bakeMode.title',
            'cheats.bakeMode.all',
            'cheats.bakeMode.selected',
            'cheats.bakeMode.note',
            'cheats.fastBakeWinHint.framework',
            'cheats.fastBakeWinHint.shared',
            'cheats.fastBakeWinHint.oneGame',
            'cheats.fetch.statusNetworkError',
            'cheats.fetch.detailNetworkError',
            'fail.noFastRefreshRomfs.what',
            'fail.noFastRefreshRomfs.next',
        )
        files = sorted(l10n_dir.glob('*.json'))
        self.assertEqual(len(files), 10)
        for p in files:
            data = json.loads(p.read_text(encoding='utf-8'))
            for k in want_keys:
                self.assertIn(k, data, f'{p.name} missing key {k}')
                val = data[k]
                self.assertTrue(isinstance(val, str) and val.strip())
                self.assertNotIn(';', val, f'{p.name}:{k} has semicolon')
                self.assertNotIn('；', val, f'{p.name}:{k} has full-width semicolon')
                self.assertNotIn('—', val, f'{p.name}:{k} has em-dash')

    def test_unbaked_code_and_long_utf8_keys_do_not_report_needs_bake(self) -> None:
        long_cjk = '无' * 50  # 150 UTF-8 bytes
        trunc_cjk = '无' * 42  # 126 UTF-8 bytes (<= 127)
        tsv = (
            '# BUILD_ID AABBCCDD11223344\n'
            '# MAIN_RX_END 0x100000\n'
            'row_type\tname\tcheat_key\tkind\tslot_id\tvariant_mask\ttarget_off\tpatched_word\tkey_mask\tdetail\n'
            f'entry\t{trunc_cjk}\t{trunc_cjk}\tbaked_static\t0\t0x1\t0x400\t0xd503201f\t0x0\t\n'
            'entry\tSkippedHook\tSkippedHook\tunbaked_code\t-1\t0x0\t0x500\t0xd503201f\t0x0\tconflict with rewriter site at 0x500\n'
        )
        meta = ch.CheatTrampolineMetadata.parse(tsv)
        txt = (
            f'[{long_cjk}]\n04000000 00000400 D503201F\n\n'
            '[SkippedHook]\n04000000 00000500 D503201F\n'
        )
        items = ch.CheatFiles.parse_txt(txt)
        self.assertEqual(len(items), 2)
        an0 = ch.analyze_cheat_entry(items[0], main_rx_end=0x100000, trampolines=meta)
        an1 = ch.analyze_cheat_entry(items[1], main_rx_end=0x100000, trampolines=meta)
        self.assertEqual(an0.capability, ch.CAP_CODE_BAKED)
        self.assertEqual(an1.capability, ch.CAP_UNBAKED_CODE)
        self.assertEqual(an1.unsafe_detail, 'conflict with rewriter site at 0x500')


if __name__ == '__main__':
    unittest.main()
