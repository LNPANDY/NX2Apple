"""Unit and contract tests for Amiibo library (pure-Python core + optional offscreen PySide6 dialog)."""
from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import re
import sys
import tempfile
import unittest
from unittest import mock

os.environ.setdefault('QT_QPA_PLATFORM', 'offscreen')

ROOT = Path(__file__).resolve().parents[2]
QT_DIR = ROOT / 'frontend-qt'
if str(QT_DIR) not in sys.path:
    sys.path.insert(0, str(QT_DIR))

from nspb_qt import amiibo as amiibo_mod  # noqa: E402
from nspb_qt import library as lib  # noqa: E402

try:
    from PySide6.QtCore import QEvent
    from PySide6.QtWidgets import QApplication
    HAS_QT = True
except ImportError:
    QApplication = None
    QEvent = None
    HAS_QT = False


SAMPLE_AMIIBO_JSON = {
    'amiibos': {
        '0x0181010100b40502': {
            'name': 'Isabelle - Winter',
            'release': {'na': '2016-03-18'},
        },
        '0x0100000000040002': {
            'name': 'Link - Rider',
            'release': {'na': '2017-03-03'},
        },
        '0x0000000000000003': {
            'name': 'Invalid Tail Byte',
            'release': {},
        },
        'not-a-hex-id': {
            'name': 'Malformed ID',
        },
        '0x0000000000000002': {
            'name': '',
        },
    },
    'amiibo_series': {
        '0x05': 'Animal Crossing',
        '0x00': 'Super Smash Bros.',
    },
    'game_series': {
        '0x018': 'Animal Crossing',
        '0x010': 'The Legend of Zelda',
    },
    'characters': {
        '0x0181': 'Isabelle',
        '0x0100': 'Link',
    },
    'types': {
        '0x01': 'Card',
        '0x00': 'Figure',
    },
}

SAMPLE_GAMES_INFO_JSON = {
    'amiibos': {
        '0x0181010100b40502': {
            'games3DS': [
                {
                    'gameID': ['01006F8002326000'],
                    'gameName': 'Ignored 3DS Entry',
                    'amiiboUsage': [{'Usage': '3DS only', 'write': False}],
                },
            ],
            'gamesSwitch': [
                {
                    'gameID': ['01006F8002326000'],
                    'gameName': 'Animal Crossing: New Horizons',
                    'amiiboUsage': [
                        {'Usage': 'Invite to Photopia; unlock poster', 'write': False},
                    ],
                },
            ],
            'gamesSwitch2': [
                {
                    'gameID': ['04008E001F098000'],
                    'gameName': 'Switch 2 Edition Test',
                    'amiiboUsage': [
                        {'Usage': 'Unlock bonus outfit', 'write': False},
                    ],
                },
            ],
        },
        '0x0100000000040002': {
            'gamesSwitch': [
                {
                    'gameID': ['01007EF00011E000', '0100F2C0115B6000'],
                    'gameName': 'Zelda',
                    'amiiboUsage': [{'Usage': 'Drop saddle and weapons', 'write': False}],
                },
            ],
        },
    },
}


class AmiiboGeneratorTests(unittest.TestCase):
    """Deterministic 540-byte NTAG215 generator and cross-platform byte vector contract."""

    def test_cross_platform_sha256_vector_isabelle_winter(self) -> None:
        raw = amiibo_mod.generate_ntag215_bytes('0181010100b40502')
        self.assertEqual(len(raw), 540)
        uid = raw[0x00:0x03] + raw[0x04:0x08]
        self.assertEqual(uid.hex(), '040cc18cf3d524')
        self.assertEqual(raw[0x03], 0x88 ^ uid[0] ^ uid[1] ^ uid[2])
        self.assertEqual(raw[0x08], uid[3] ^ uid[4] ^ uid[5] ^ uid[6])
        self.assertEqual(raw[0x09], 0x48)
        self.assertEqual(raw[0x0A:0x0C], b'\x0F\xE0')
        self.assertEqual(raw[0x0C:0x10], b'\xF1\x10\xFF\xEE')
        self.assertEqual(raw[0x10:0x13], b'\xA5\x01\x02')
        self.assertEqual(raw[0x54:0x5C].hex(), '0181010100b40502')
        self.assertEqual(
            hashlib.sha256(raw).hexdigest(),
            'c590b7452fd4118a1875822dc2424e1e3b1c75a4fa9964422d1e31df286a1e6c',
        )

    def test_id_normalization_accepts_prefix_and_uppercase_and_rejects_bad_ids(self) -> None:
        raw_upper = amiibo_mod.generate_ntag215_bytes('0X0181010100B40502')
        raw_lower = amiibo_mod.generate_ntag215_bytes('0181010100b40502')
        self.assertEqual(raw_upper, raw_lower)
        for bad in ('', '0181010100b40503', '0181010100b405', 'zzzzzzzzzzzzzz02', '0x0181010100b40500'):
            with self.assertRaises(ValueError, msg=f'Should reject {bad!r}'):
                amiibo_mod.generate_ntag215_bytes(bad)

    def test_filename_sanitization(self) -> None:
        self.assertEqual(
            amiibo_mod.sanitize_amiibo_filename('Isabelle - Winter', '0181010100b40502'),
            'Isabelle_Winter_00b405.bin',
        )
        self.assertEqual(
            amiibo_mod.sanitize_amiibo_filename('しずえ（冬服）', '0181010100b40502'),
            'amiibo_00b405.bin',
        )
        long_name = 'A' * 80
        sanitized = amiibo_mod.sanitize_amiibo_filename(long_name, '0181010100b40502')
        self.assertEqual(sanitized, ('A' * 48) + '_00b405.bin')
        trav = amiibo_mod.sanitize_amiibo_filename('../../evil:name\\here', '0181010100b40502')
        self.assertNotIn('/', trav)
        self.assertNotIn('\\', trav)
        self.assertNotIn(':', trav)
        self.assertNotIn('..', trav)
        self.assertTrue(trav.endswith('_00b405.bin'))


class AmiiboCatalogAndCacheTests(unittest.TestCase):
    """Catalog parsing, Title ID matching, TTL caching, force refresh, and offline fallback."""

    def test_parse_catalog_filters_invalid_and_matches_switch_and_switch2_tids(self) -> None:
        cat = amiibo_mod.parse_amiibo_catalog(SAMPLE_AMIIBO_JSON, SAMPLE_GAMES_INFO_JSON)
        self.assertEqual([e.id_hex for e in cat.entries], ['0181010100b40502', '0100000000040002'])

        acnh = cat.compatible_for('01006f8002326000')
        self.assertEqual(len(acnh), 1)
        isa = acnh[0]
        self.assertEqual(isa.id_hex, '0181010100b40502')
        self.assertEqual(isa.name, 'Isabelle - Winter')
        self.assertEqual(isa.character, 'Isabelle')
        self.assertEqual(isa.amiibo_series, 'Animal Crossing')
        self.assertEqual(isa.game_series, 'Animal Crossing')
        self.assertEqual(isa.amiibo_type, 'Card')
        self.assertEqual(isa.usage, 'Invite to Photopia, unlock poster')
        self.assertNotIn(';', isa.usage)

        sw2 = cat.compatible_for('04008E001F098000')
        self.assertEqual(len(sw2), 1)
        self.assertEqual(sw2[0].usage, 'Unlock bonus outfit')

        zelda = cat.compatible_for('01007EF00011E000')
        self.assertEqual([e.id_hex for e in zelda], ['0100000000040002'])
        self.assertEqual(cat.compatible_for('0100FFFFFFFFFFFF'), [])

    def test_cache_ttl_force_refresh_offline_fallback_and_never_cache_errors(self) -> None:
        payloads = {
            amiibo_mod.AMIIBO_JSON_URL: json.dumps(SAMPLE_AMIIBO_JSON).encode('utf-8'),
            amiibo_mod.GAMES_INFO_JSON_URL: json.dumps(SAMPLE_GAMES_INFO_JSON).encode('utf-8'),
        }
        calls: list[str] = []

        def ok_fetch(url: str) -> bytes:
            calls.append(url)
            return payloads[url]

        with tempfile.TemporaryDirectory() as td:
            cache_dir = Path(td) / 'cache'

            # 1. Failed/empty fetch must NOT poison cache
            def empty_fetch(url: str) -> bytes:
                return b'{"amiibos": {}}'

            with self.assertRaises(amiibo_mod.AmiiboCatalogError):
                amiibo_mod.load_catalog(cache_dir=cache_dir, fetcher=empty_fetch, now=1000.0)
            self.assertFalse((cache_dir / 'amiibo.json').exists())

            # 2. First valid fetch populates cache
            cat1 = amiibo_mod.load_catalog(cache_dir=cache_dir, fetcher=ok_fetch, now=1000.0)
            self.assertFalse(cat1.from_cache)
            self.assertEqual(len(calls), 2)

            # 3. Within 7-day TTL hits disk cache with zero network calls
            cat2 = amiibo_mod.load_catalog(
                cache_dir=cache_dir,
                fetcher=ok_fetch,
                now=1000.0 + amiibo_mod.CACHE_TTL_SECONDS - 10.0,
            )
            self.assertTrue(cat2.from_cache)
            self.assertFalse(cat2.stale_fallback)
            self.assertEqual(len(calls), 2)

            # 4. force_refresh=True bypasses fresh cache
            cat3 = amiibo_mod.load_catalog(
                cache_dir=cache_dir,
                force_refresh=True,
                fetcher=ok_fetch,
                now=1000.0 + 60.0,
            )
            self.assertFalse(cat3.from_cache)
            self.assertEqual(len(calls), 4)

            # 5. Expired cache + network failure falls back to stale cache cleanly
            def failing_fetch(_url: str) -> bytes:
                raise OSError('offline')

            cat4 = amiibo_mod.load_catalog(
                cache_dir=cache_dir,
                fetcher=failing_fetch,
                now=1000.0 + amiibo_mod.CACHE_TTL_SECONDS + 3600.0,
            )
            self.assertTrue(cat4.from_cache)
            self.assertTrue(cat4.stale_fallback)
            self.assertEqual(len(cat4.entries), 2)


class AmiiboLocalStorageAndValidationTests(unittest.TestCase):
    """Local `.bin` validation, import, listing, deletion, and path traversal protection."""

    def test_validate_bin_rejects_bad_size_magic_and_tail_byte(self) -> None:
        good = amiibo_mod.generate_ntag215_bytes('0181010100b40502')
        ok, aid = amiibo_mod.validate_amiibo_bin(good)
        self.assertTrue(ok)
        self.assertEqual(aid, '0181010100b40502')

        # Size boundary checks
        self.assertFalse(amiibo_mod.validate_amiibo_bin(good[:519])[0])
        self.assertTrue(amiibo_mod.validate_amiibo_bin(good[:520])[0])
        self.assertTrue(amiibo_mod.validate_amiibo_bin(good + (b'\x00' * (4096 - 540)))[0])
        self.assertFalse(amiibo_mod.validate_amiibo_bin(good + (b'\x00' * (4097 - 540)))[0])

        # Corrupt CC magic at 0x0C..0x10
        bad_cc = bytearray(good)
        bad_cc[0x0C] = 0x00
        self.assertFalse(amiibo_mod.validate_amiibo_bin(bytes(bad_cc))[0])

        # Corrupt Amiibo tail marker at 0x5B
        bad_tail = bytearray(good)
        bad_tail[0x5B] = 0x03
        self.assertFalse(amiibo_mod.validate_amiibo_bin(bytes(bad_tail))[0])

    def test_generate_import_list_remove_and_reject_traversal(self) -> None:
        cat = amiibo_mod.parse_amiibo_catalog(SAMPLE_AMIIBO_JSON, SAMPLE_GAMES_INFO_JSON)
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            dest = amiibo_mod.game_amiibo_dir('01006f8002326000', data_dir=root)
            self.assertEqual(dest, root / '01006F8002326000' / 'amiibo')

            # Generate from catalog
            written = amiibo_mod.generate_amiibo_to_dir(cat.compatible_for('01006F8002326000'), dest)
            self.assertEqual(len(written), 1)
            self.assertEqual(written[0].name, 'Isabelle_Winter_00b405.bin')

            # Import valid and invalid files
            src_good = root / 'link_custom.bin'
            src_good.write_bytes(amiibo_mod.generate_ntag215_bytes('0100000000040002'))
            src_bad = root / 'junk.bin'
            src_bad.write_bytes(b'not an amiibo' * 50)

            imported, errors = amiibo_mod.import_amiibo_bins([src_good, src_bad], dest)
            self.assertEqual([p.name for p in imported], ['link_custom.bin'])
            self.assertEqual(len(errors), 1)

            listed = amiibo_mod.list_local_amiibo(dest)
            self.assertEqual([f.filename for f in listed], ['Isabelle_Winter_00b405.bin', 'link_custom.bin'])

            # Path traversal rejections
            for evil in ('../escape.bin', 'sub/file.bin', 'sub\\file.bin', 'C:evil.bin', '.hidden.bin', 'note.txt'):
                with self.assertRaises(ValueError, msg=f'Should reject traversal {evil!r}'):
                    amiibo_mod.remove_local_amiibo(dest, evil)

            # Valid deletion
            self.assertTrue(amiibo_mod.remove_local_amiibo(dest, 'link_custom.bin'))
            self.assertEqual([f.filename for f in amiibo_mod.list_local_amiibo(dest)], ['Isabelle_Winter_00b405.bin'])

    def test_drive_copy_collects_local_amiibo_automatically(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            state_dir = root / 'state'
            archive_dir = root / 'archive'
            archive_dir.mkdir()
            (archive_dir / 'romfs.img').write_bytes(b'DMROMFS1' + b'\x00' * 64)

            tid = '01006F8002326000'
            amiibo_dir = amiibo_mod.game_amiibo_dir(tid, state_dir=state_dir)
            cat = amiibo_mod.parse_amiibo_catalog(SAMPLE_AMIIBO_JSON, SAMPLE_GAMES_INFO_JSON)
            amiibo_mod.generate_amiibo_to_dir(cat.compatible_for(tid), amiibo_dir)

            with mock.patch.object(lib, 'default_state_dir', return_value=state_dir):
                sizes, origins = lib.DriveCopy.collect_transfer_files(str(archive_dir), title_id=tid)
            self.assertIn('amiibo/Isabelle_Winter_00b405.bin', sizes)
            self.assertEqual(sizes['amiibo/Isabelle_Winter_00b405.bin'], 540)
            self.assertEqual(
                Path(origins['amiibo/Isabelle_Winter_00b405.bin']),
                amiibo_dir / 'Isabelle_Winter_00b405.bin',
            )


class AmiiboDeviceSyncTests(unittest.TestCase):
    """Device sync path mapping for standalone and shared shell bundles."""

    def test_remote_path_mapping_standalone_and_shared_shell(self) -> None:
        tid = '01006F8002326000'
        fname = 'Isabelle_Winter_00b405.bin'

        self.assertEqual(
            amiibo_mod.remote_amiibo_path('org.nxnative.01006f8002326000', tid, fname),
            '/Documents/amiibo/Isabelle_Winter_00b405.bin',
        )
        self.assertEqual(
            amiibo_mod.remote_amiibo_path('org.nxnative.01006f8002326000.TEAM123', tid, fname),
            '/Documents/amiibo/Isabelle_Winter_00b405.bin',
        )
        self.assertEqual(
            amiibo_mod.remote_amiibo_path('io.github.lumysia.nx2apple-online.shell', tid, fname),
            '/Documents/games/01006F8002326000/amiibo/Isabelle_Winter_00b405.bin',
        )
        self.assertEqual(
            amiibo_mod.remote_amiibo_path('io.github.lumysia.nx2apple-online.shell.TEAM123', tid, fname),
            '/Documents/games/01006F8002326000/amiibo/Isabelle_Winter_00b405.bin',
        )

        # Prefix collisions and unrelated bundles must be rejected
        for bad_bid in ('io.github.lumysia.nx2apple-online.shellx', 'org.nxnative.01007ef00011e000', 'com.apple.mobilesafari'):
            with self.assertRaises(ValueError):
                amiibo_mod.remote_amiibo_path(bad_bid, tid, fname)

    def test_devicectl_copy_command_never_removes_siblings(self) -> None:
        cmd = amiibo_mod.devicectl_copy_to_command(
            '/usr/bin/xcrun',
            'DEV-1',
            'io.github.lumysia.nx2apple-online.shell',
            '/tmp/Isabelle_Winter_00b405.bin',
            '/Documents/games/01006F8002326000/amiibo/Isabelle_Winter_00b405.bin',
        )
        self.assertNotIn('--remove-existing-content', cmd)
        self.assertIn('Documents/games/01006F8002326000/amiibo/Isabelle_Winter_00b405.bin', cmd)

    def test_sync_amiibo_to_device_standalone_shared_and_no_device(self) -> None:
        tid = '01006F8002326000'
        cat = amiibo_mod.parse_amiibo_catalog(SAMPLE_AMIIBO_JSON, SAMPLE_GAMES_INFO_JSON)
        fake_dev = type('Dev', (), {'identifier': 'UDID-1', 'name': 'Test iPhone'})()

        with tempfile.TemporaryDirectory() as td:
            dest = amiibo_mod.game_amiibo_dir(tid, data_dir=Path(td))
            amiibo_mod.generate_amiibo_to_dir(cat.compatible_for(tid), dest)

            # No device connected
            res_none = amiibo_mod.sync_amiibo_to_device(tid, dest, list_devices_fn=lambda: [])
            self.assertFalse(res_none.ok)
            self.assertTrue(res_none.no_device)

            # Shared shell push
            pushed_shell: list[tuple[str, str, str, str]] = []
            res_shell = amiibo_mod.sync_amiibo_to_device(
                tid,
                dest,
                prefer_shared=True,
                list_devices_fn=lambda: [fake_dev],
                list_apps_fn=lambda _d: [
                    amiibo_mod.InstalledDeviceApp('io.github.lumysia.nx2apple-online.shell.ABC', 'NX2Apple'),
                    amiibo_mod.InstalledDeviceApp('org.nxnative.01006f8002326000.ABC', 'ACNH'),
                ],
                push_file_fn=lambda d, b, s, dst: (pushed_shell.append((d, b, s, dst)) or True, ''),
            )
            self.assertTrue(res_shell.ok)
            self.assertEqual(res_shell.pushed_count, 1)
            self.assertEqual(
                pushed_shell[0][3],
                '/Documents/games/01006F8002326000/amiibo/Isabelle_Winter_00b405.bin',
            )

            # Standalone app push
            pushed_solo: list[tuple[str, str, str, str]] = []
            res_solo = amiibo_mod.sync_amiibo_to_device(
                tid,
                dest,
                prefer_shared=False,
                list_devices_fn=lambda: [fake_dev],
                list_apps_fn=lambda _d: [
                    amiibo_mod.InstalledDeviceApp('io.github.lumysia.nx2apple-online.shell.ABC', 'NX2Apple'),
                    amiibo_mod.InstalledDeviceApp('org.nxnative.01006f8002326000.ABC', 'ACNH'),
                ],
                push_file_fn=lambda d, b, s, dst: (pushed_solo.append((d, b, s, dst)) or True, ''),
            )
            self.assertTrue(res_solo.ok)
            self.assertEqual(res_solo.pushed_count, 1)
            self.assertEqual(pushed_solo[0][1], 'org.nxnative.01006f8002326000.ABC')
            self.assertEqual(
                pushed_solo[0][3],
                '/Documents/amiibo/Isabelle_Winter_00b405.bin',
            )


class AmiiboReverseContractTests(unittest.TestCase):
    """Reverse contract tests locking l10n keys and no-semicolon UI rules without PySide6."""

    def test_required_l10n_keys_match_all_qt_source_references(self) -> None:
        key_re = re.compile(r"""['"](amiibo\.[A-Za-z0-9_.]+)['"]""")
        dialog_src = (QT_DIR / 'nspb_qt' / 'amiibo_dialog.py').read_text(encoding='utf-8')
        ui_src = (QT_DIR / 'nspb_qt' / 'ui.py').read_text(encoding='utf-8')

        used_keys = set(key_re.findall(dialog_src)) | set(key_re.findall(ui_src))
        declared = set(amiibo_mod.REQUIRED_L10N_KEYS)
        self.assertEqual(len(amiibo_mod.REQUIRED_L10N_KEYS), 29)
        self.assertEqual(
            used_keys,
            declared,
            f'Mismatch between referenced amiibo.* keys and REQUIRED_L10N_KEYS: '
            f'missing={sorted(declared - used_keys)}, extra={sorted(used_keys - declared)}',
        )

        # Once Mac/l10n catalog adds amiibo.* keys, verify en.json & zh.json contain all 29 keys
        for lang_code in ('en', 'zh'):
            lang_path = ROOT / 'frontend' / 'l10n' / f'{lang_code}.json'
            if not lang_path.is_file():
                continue
            catalog = json.loads(lang_path.read_text(encoding='utf-8'))
            present_amiibo = {k for k in catalog if k.startswith('amiibo.')}
            if present_amiibo:
                missing_in_json = sorted(declared - present_amiibo)
                self.assertEqual(missing_in_json, [], f'{lang_code}.json missing amiibo keys: {missing_in_json}')

    def test_no_semicolons_in_user_facing_strings(self) -> None:
        core_src = (QT_DIR / 'nspb_qt' / 'amiibo.py').read_text(encoding='utf-8')
        # Exclude the defensive `.replace(';', ',')` sanitizer line itself
        for lineno, line in enumerate(core_src.splitlines(), start=1):
            if ".replace(';', ',')" in line:
                continue
            self.assertNotIn(';', line, f'Unexpected semicolon in amiibo.py:{lineno}')


@unittest.skipUnless(HAS_QT, 'PySide6 is not installed')
class AmiiboDialogOffscreenTests(unittest.TestCase):
    """Offscreen PySide6 dialog tests for AmiiboDialog rendering, generation, and close safety."""

    @classmethod
    def setUpClass(cls) -> None:
        cls.app = QApplication.instance() or QApplication([])

    def _delete(self, obj) -> None:
        obj.close()
        obj.deleteLater()
        self.app.sendPostedEvents(None, QEvent.DeferredDelete)
        self.app.processEvents()

    def test_dialog_generate_remove_and_stale_callback_guard(self) -> None:
        from nspb_qt.amiibo_dialog import AmiiboDialog

        class _StubModel:
            ipa_kind = 'shared'

            def t(self, key: str, *args: object) -> str:
                if args:
                    return f'{key}:{",".join(str(a) for a in args)}'
                return key

        cat = amiibo_mod.parse_amiibo_catalog(SAMPLE_AMIIBO_JSON, SAMPLE_GAMES_INFO_JSON)
        game = lib.LibraryGame(title_id='01006F8002326000', name='Animal Crossing: New Horizons')

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            dlg = AmiiboDialog(
                _StubModel(),  # type: ignore[arg-type]
                game,
                amiibo_dir=root / 'amiibo',
                cache_dir=root / 'cache',
                auto_load=False,
            )
            try:
                dlg._on_catalog_loaded(dlg._load_gen, cat, '')
                self.assertEqual(len(dlg._compatible_entries), 1)
                self.assertEqual(len(dlg._all_entries), 2)

                dlg._on_entry_toggled('0181010100b40502', True)
                self.assertEqual(dlg._selected_ids, {'0181010100b40502'})

                dlg._generate_selected()
                self.assertEqual(len(amiibo_mod.list_local_amiibo(root / 'amiibo')), 1)
                self.assertIn('amiibo.generatedDone:1', dlg.status_lbl.text())

                # Switch to local filter and remove
                dlg._on_filter_changed('local')
                dlg._remove_local_file('Isabelle_Winter_00b405.bin')
                self.assertEqual(len(amiibo_mod.list_local_amiibo(root / 'amiibo')), 0)

                # Generate All Compatible button generates all compatible entries directly
                dlg._select_all_compatible()
                self.assertEqual(len(amiibo_mod.list_local_amiibo(root / 'amiibo')), 1)
                self.assertIn('amiibo.generatedDone:1', dlg.status_lbl.text())

                # Closing invalidates stale callbacks
                old_gen = dlg._load_gen
                dlg.close()
                dlg._on_catalog_loaded(old_gen, None, 'stale error')
                self.assertNotIn('stale error', dlg.status_lbl.text())
            finally:
                self._delete(dlg)


if __name__ == '__main__':
    unittest.main()
