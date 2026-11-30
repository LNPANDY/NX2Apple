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
        self.assertIn('dm_cheat_scanner_teardown', src)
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

        # 4. Offline degrades cleanly without raising
        def fake_offline(req, timeout=5.0):
            raise urllib.error.URLError('offline')

        res3 = ch.fetch_online_cheats(tid, bid, str(self.dir / 'offline_dir'), urlopen=fake_offline)
        self.assertEqual(res3.status, 'offline')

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


if __name__ == '__main__':
    unittest.main()
