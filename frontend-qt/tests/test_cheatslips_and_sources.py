"""Tests for ibnux/switch-cheat source, other-build count, CheatSlips client/token storage, and 10-locale l10n."""
from __future__ import annotations

import io
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tempfile
import unittest
import urllib.error

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'frontend-qt'))

from nspb_qt import cheats as ch
from nspb_qt import cheatslips as cs
from nspb_qt import features as feat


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


class IbnuxAndOtherBuildsTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_default_timeout_is_12_seconds_and_ibnux_registered(self) -> None:
        self.assertEqual(ch.DEFAULT_FETCH_TIMEOUT, 12.0)
        labels = [label for label, _ in ch.FETCH_SOURCES]
        self.assertEqual(len(labels), 4)
        self.assertIn('ibnux/switch-cheat', labels)

    def test_ibnux_text_source_hits_with_mirror_fallback_and_master_ordering(self) -> None:
        tid = '01007EF00011E000'
        bid = '0123456789ABCDEF'
        folder = str(self.dir / 'cheats_ibnux')
        seen_urls: list[str] = []

        ibnux_txt = (
            '[Inf Rupees]\n04000000 00300000 0000270F\n\n'
            '{Master}\n04000000 00001000 D503201F\n\n'
            '[Broken]\nNOT_VALID_HEX\n'
        )

        def fake_open(req, timeout=12.0):
            url = req.full_url
            seen_urls.append(url)
            if url.startswith('https://raw.githubusercontent.com/'):
                raise TimeoutError('direct timed out')
            if url.startswith('https://ghfast.top/https://raw.githubusercontent.com/'):
                if f'/ibnux/switch-cheat/master/atmosphere/titles/{tid}/cheats/{bid.lower()}.txt' in url:
                    return _FakeResponse(ibnux_txt.encode('utf-8'))
                raise urllib.error.HTTPError(url, 404, 'Not Found', {}, None)
            raise urllib.error.URLError('mirror down')

        res = ch.fetch_online_cheats(tid, bid, folder, urlopen=fake_open, enable_cheatslips=False)
        self.assertEqual(res.status, 'found')
        self.assertEqual(res.entry_count, 2)
        self.assertEqual(res.sources, ['ibnux/switch-cheat'])
        written = (Path(folder) / f'{bid}.txt').read_text(encoding='utf-8')
        # {Master} must be placed before regular cheats
        self.assertTrue(written.startswith('{Master}\n'))
        self.assertIn('[Inf Rupees]', written)
        self.assertNotIn('[Broken]', written)
        self.assertTrue(any('ghfast.top' in u and 'ibnux/switch-cheat' in u for u in seen_urls))

    def test_other_available_build_count_collected_and_legacy_receipt_compatible(self) -> None:
        tid = '01007EF00011E000'
        bid = '0123456789ABCDEF'
        folder = str(self.dir / 'cheats_other_builds')

        db_primary = {
            'attribution': {'author': 'someone'},
            '1111222233334444': {'[60 FPS]': '04000000 00001000 D503201F\n'},
            'AAAA1111BBBB22220000000000000000': {'[God Mode]': '04000000 00002000 D503201F\n'},
            'not-a-build-id': {'[Ignored]': '04000000 00003000 D503201F\n'},
        }
        db_gbatemp = {
            '1111222233334444': {'[Duplicate Build]': '04000000 00001000 D503201F\n'},
            'FEDCBA9876543210': {'[Moon Jump]': '04000000 00004000 D503201F\n'},
        }

        def fake_open(req, timeout=12.0):
            url = req.full_url
            if '/cheats/' in url and url.endswith(f'{tid}.json'):
                return _FakeResponse(json.dumps(db_primary).encode('utf-8'))
            if '/cheats_gbatemp/' in url:
                return _FakeResponse(json.dumps(db_gbatemp).encode('utf-8'))
            raise urllib.error.HTTPError(url, 404, 'Not Found', {}, None)

        res = ch.fetch_online_cheats(tid, bid, folder, urlopen=fake_open, enable_cheatslips=False)
        self.assertEqual(res.status, 'not_found')
        self.assertEqual(res.other_available_build_count, 3)
        rec = ch.CheatFiles.load_fetch_receipt(folder, bid)
        self.assertIsNotNone(rec)
        assert rec is not None
        self.assertEqual(rec.other_available_build_count, 3)

        # Legacy receipt without new fields loads cleanly with default 0 / ''
        legacy_dir = self.dir / 'legacy_receipt'
        legacy_dir.mkdir()
        (legacy_dir / ch.RECEIPT_FILENAME).write_text(
            json.dumps({
                'schemaVersion': 1,
                'titleID': tid,
                'buildID': bid,
                'status': 'not_found',
                'sources': [],
                'checkedAt': '2026-01-01T00:00:00Z',
                'entryCount': 0,
                'sha256': '',
            }),
            encoding='utf-8',
        )
        legacy_rec = ch.CheatFiles.load_fetch_receipt(str(legacy_dir), bid)
        self.assertIsNotNone(legacy_rec)
        assert legacy_rec is not None
        self.assertEqual(legacy_rec.other_available_build_count, 0)
        self.assertEqual(legacy_rec.cheatslips_status, '')
        self.assertEqual(legacy_rec.cheatslips_count, 0)
        self.assertEqual(legacy_rec.cheatslips_url, '')


class CheatSlipsClientAndTokenTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_token_storage_isolated_permissions_and_never_in_receipt_or_state(self) -> None:
        state_dir = self.dir / 'isolated_state'
        secret_tok = 'cs_live_secret_token_987654321'

        self.assertFalse(cs.has_token(state_dir))
        self.assertIsNone(cs.load_token(state_dir))

        cs.save_token(secret_tok, state_dir=state_dir)
        self.assertTrue(cs.has_token(state_dir))
        self.assertEqual(cs.load_token(state_dir), secret_tok)

        tpath = cs.token_path(state_dir)
        self.assertEqual(tpath.name, 'cheatslips_token.dat')
        self.assertTrue(tpath.is_file())
        self.assertFalse((state_dir / 'state.json').exists())
        if sys.platform != 'win32':
            mode = stat.S_IMODE(tpath.stat().st_mode)
            self.assertEqual(mode, 0o600)
            self.assertTrue(tpath.read_bytes().startswith(cs.TOKEN_HEADER_PLAIN))

        # Diagnostics.redact strips accidental X-API-TOKEN headers and quoted JSON/dict reprs
        redacted = feat.Diagnostics.redact(
            f'Header X-API-TOKEN: {secret_tok}\n'
            f'{{"X-API-TOKEN": "{secret_tok}"}}\n'
            f"{{'x-api-token': '{secret_tok}'}}\n"
        )
        self.assertNotIn(secret_tok, redacted)
        self.assertIn('X-API-TOKEN: <redacted>', redacted)
        self.assertIn('"X-API-TOKEN": "<redacted>"', redacted)
        self.assertIn("'x-api-token': '<redacted>'", redacted)

        cs.clear_token(state_dir=state_dir)
        self.assertFalse(cs.has_token(state_dir))
        self.assertIsNone(cs.load_token(state_dir))

        with self.assertRaises(ValueError):
            cs.save_token('   ', state_dir=state_dir)

    def test_dpapi_struct_argtypes_and_empty_unprotect(self) -> None:
        import ctypes
        from unittest import mock

        fields = dict(cs._DATA_BLOB._fields_)
        self.assertIs(fields['cbData'], ctypes.c_uint32)
        self.assertIs(fields['pbData'], ctypes.POINTER(ctypes.c_char))

        # Empty ciphertext must short-circuit to None before touching WinDLL
        self.assertIsNone(cs._dpapi_unprotect(b''))

        class _FakeFn:
            def __init__(self, impl):
                self._impl = impl
                self.argtypes = None
                self.restype = None

            def __call__(self, *args):
                return self._impl(*args)

        class _FakeCrypt32:
            def __init__(self):
                self._bufs = []

                def _protect(in_p, _desc, _ent, _res, _prompt, _flags, out_p):
                    in_b = in_p._obj
                    raw = ctypes.string_at(in_b.pbData, in_b.cbData)
                    enc = b'ENC:' + raw
                    buf = ctypes.create_string_buffer(enc, len(enc))
                    self._bufs.append(buf)
                    out_p._obj.cbData = len(enc)
                    out_p._obj.pbData = ctypes.cast(buf, ctypes.POINTER(ctypes.c_char))
                    return 1

                def _unprotect(in_p, _desc, _ent, _res, _prompt, _flags, out_p):
                    in_b = in_p._obj
                    raw = ctypes.string_at(in_b.pbData, in_b.cbData)
                    plain = raw[4:] if raw.startswith(b'ENC:') else raw
                    buf = ctypes.create_string_buffer(plain, len(plain))
                    self._bufs.append(buf)
                    out_p._obj.cbData = len(plain)
                    out_p._obj.pbData = ctypes.cast(buf, ctypes.POINTER(ctypes.c_char))
                    return 1

                self.CryptProtectData = _FakeFn(_protect)
                self.CryptUnprotectData = _FakeFn(_unprotect)

        class _FakeKernel32:
            def __init__(self):
                self.freed = 0
                self.LocalFree = _FakeFn(self._free)

            def _free(self, _ptr):
                self.freed += 1
                return None

        fake_crypt32 = _FakeCrypt32()
        fake_kernel32 = _FakeKernel32()
        funcs = cs._configure_dpapi_dlls(fake_crypt32, fake_kernel32)
        self.assertEqual(len(fake_crypt32.CryptProtectData.argtypes), 7)
        self.assertIs(fake_crypt32.CryptProtectData.restype, ctypes.c_int)
        self.assertEqual(len(fake_crypt32.CryptUnprotectData.argtypes), 7)
        self.assertIs(fake_crypt32.CryptUnprotectData.restype, ctypes.c_int)
        self.assertEqual(fake_kernel32.LocalFree.argtypes, [ctypes.c_void_p])
        self.assertIs(fake_kernel32.LocalFree.restype, ctypes.c_void_p)

        with mock.patch.object(cs, '_get_dpapi_funcs', return_value=funcs):
            enc = cs._dpapi_protect(b'tok-dpapi-secret')
            self.assertEqual(enc, b'ENC:tok-dpapi-secret')
            dec = cs._dpapi_unprotect(enc)
            self.assertEqual(dec, b'tok-dpapi-secret')
            self.assertEqual(fake_kernel32.freed, 2)

    def test_slug_validation_and_safe_url(self) -> None:
        self.assertEqual(cs.safe_game_url('zelda-totk_1.0'), 'https://www.cheatslips.com/game/zelda-totk_1.0')
        for bad in ('', '.', '..', '../evil', 'a/b', 'foo bar', 'javascript:alert(1)', 'a?b=c'):
            self.assertEqual(cs.safe_game_url(bad), 'https://www.cheatslips.com/')
        self.assertTrue(cs.is_safe_cheatslips_url('https://www.cheatslips.com/game/zelda'))
        self.assertTrue(cs.is_safe_cheatslips_url('https://www.cheatslips.com:443/register'))
        for bad_url in (
            'http://www.cheatslips.com/game/zelda',
            'https://evil.example.com/game/zelda',
            'https://www.cheatslips.com.evil.com/game/zelda',
            'https://user:pass@www.cheatslips.com/game/zelda',
            'https://www.cheatslips.com:8443/game/zelda',
            'https://www.cheatslips.com/game/../admin',
            'https://www.cheatslips.com/game/%2e%2e/admin',
            'https://www.cheatslips.com/game\\evil',
            'https://www.cheatslips.com/game/a b',
            'https://www.cheatslips.com/game/a\x7fb',
        ):
            self.assertFalse(cs.is_safe_cheatslips_url(bad_url), f'Should reject {bad_url!r}')

    def test_login_for_token_success_and_failure_never_leaks_password(self) -> None:
        password = 'SuperSecretPassword!42'

        def fake_ok(req, timeout=12.0):
            self.assertEqual(req.full_url, 'https://www.cheatslips.com/api/v1/token')
            self.assertEqual(req.get_method(), 'POST')
            body = json.loads(req.data.decode('utf-8'))
            self.assertEqual(body['email'], 'user@example.com')
            self.assertEqual(body['password'], password)
            return _FakeResponse(json.dumps({'token': 'tok_abc_123'}).encode('utf-8'))

        tok = cs.login_for_token(' user@example.com ', password, urlopen=fake_ok)
        self.assertEqual(tok, 'tok_abc_123')

        def fake_fail(req, timeout=12.0):
            err_body = io.BytesIO(json.dumps({'message': 'Invalid credentials'}).encode('utf-8'))
            raise urllib.error.HTTPError(req.full_url, 401, 'Unauthorized', {}, err_body)

        with self.assertRaises(cs.CheatSlipsError) as ctx:
            cs.login_for_token('user@example.com', password, urlopen=fake_fail)
        self.assertIn('Invalid credentials', str(ctx.exception))
        self.assertNotIn(password, str(ctx.exception))

    def test_cheatslips_anonymous_probe_and_authenticated_fetch_and_errors(self) -> None:
        tid = '01007EF00011E000'
        bid = '0123456789ABCDEF'
        secret_tok = 'my_api_token_xyz'

        # 1. Anonymous probe with valid slug
        def fake_anon(req, timeout=12.0):
            if 'cheatslips.com' in req.full_url:
                self.assertIsNone(req.get_header('X-api-token'))
                payload = {
                    'slug': 'breath-of-the-wild',
                    'cheats': [
                        {'titles': ['60 FPS', 'Inf Stamina'], 'content': 'Please register to view cheats'},
                        {'titles': ['God Mode'], 'content': ''},
                    ],
                }
                return _FakeResponse(json.dumps(payload).encode('utf-8'))
            raise urllib.error.HTTPError(req.full_url, 404, 'Not Found', {}, None)

        folder_anon = str(self.dir / 'cs_anon')
        res_anon = ch.fetch_online_cheats(tid, bid, folder_anon, urlopen=fake_anon)
        self.assertEqual(res_anon.status, 'not_found')
        self.assertEqual(res_anon.cheatslips_status, 'available_needs_token')
        self.assertEqual(res_anon.cheatslips_count, 3)
        self.assertEqual(res_anon.cheatslips_url, 'https://www.cheatslips.com/game/breath-of-the-wild')
        rec_raw = (Path(folder_anon) / ch.RECEIPT_FILENAME).read_text(encoding='utf-8')
        self.assertNotIn(secret_tok, rec_raw)

        # 2. Anonymous probe with malicious slug falls back to origin root
        res_bad_slug = cs.fetch_cheatslips(
            tid,
            bid,
            urlopen=lambda req, timeout=12.0: _FakeResponse(
                json.dumps({'slug': '../../evil', 'cheats': [{'content': 'Please register'}]}).encode('utf-8')
            ),
        )
        self.assertEqual(res_bad_slug.status, 'available_needs_token')
        self.assertEqual(res_bad_slug.available_count, 1)
        self.assertEqual(res_bad_slug.page_url, 'https://www.cheatslips.com/')

        # 3. Authenticated fetch via isolated state_dir saves cheats with source 'CheatSlips' and never leaks token
        state_dir = self.dir / 'state_for_fetch'
        cs.save_token(secret_tok, state_dir=state_dir)

        def fake_authed(req, timeout=12.0):
            if 'cheatslips.com' in req.full_url:
                self.assertEqual(req.get_header('X-api-token'), secret_tok)
                payload = {
                    'slug': 'breath-of-the-wild',
                    'cheats': [
                        {
                            'titles': ['60 FPS'],
                            'content': '[60 FPS]\n04000000 00001000 D503201F\n',
                        },
                    ],
                }
                return _FakeResponse(json.dumps(payload).encode('utf-8'))
            raise urllib.error.HTTPError(req.full_url, 404, 'Not Found', {}, None)

        folder_auth = str(self.dir / 'cs_auth')
        res_auth = ch.fetch_online_cheats(tid, bid, folder_auth, urlopen=fake_authed, state_dir=state_dir)
        self.assertEqual(res_auth.status, 'found')
        self.assertEqual(res_auth.cheatslips_status, 'fetched')
        self.assertEqual(res_auth.sources, ['CheatSlips'])
        self.assertEqual(res_auth.entry_count, 1)
        self.assertTrue((Path(folder_auth) / f'{bid}.txt').is_file())
        receipt_text = (Path(folder_auth) / ch.RECEIPT_FILENAME).read_text(encoding='utf-8')
        self.assertNotIn(secret_tok, receipt_text)
        self.assertIn('"cheatSlipsStatus": "fetched"', receipt_text)

        # Receipt reader accepts both legacy "found" and canonical "fetched"
        legacy_cs_dir = self.dir / 'legacy_cs_found'
        legacy_cs_dir.mkdir()
        (legacy_cs_dir / ch.RECEIPT_FILENAME).write_text(
            json.dumps({'titleID': tid, 'buildID': bid, 'status': 'found', 'cheatSlipsStatus': 'found'}),
            encoding='utf-8',
        )
        loaded_cs = ch.CheatFiles.load_fetch_receipt(str(legacy_cs_dir), bid)
        self.assertIsNotNone(loaded_cs)
        assert loaded_cs is not None
        self.assertEqual(loaded_cs.cheatslips_status, 'fetched')

        # 4. 401 with token -> token_invalid; 401 anonymous -> not_found (not token_invalid)
        def fake_401(req, timeout=12.0):
            if 'cheatslips.com' in req.full_url:
                raise urllib.error.HTTPError(req.full_url, 401, 'Unauthorized', {}, None)
            raise urllib.error.HTTPError(req.full_url, 404, 'Not Found', {}, None)

        res_401 = ch.fetch_online_cheats(tid, bid, str(self.dir / 'cs_401'), urlopen=fake_401, cheatslips_token='bad')
        self.assertEqual(res_401.status, 'not_found')
        self.assertEqual(res_401.cheatslips_status, 'token_invalid')

        res_anon_401 = cs.fetch_cheatslips(tid, bid, token=None, urlopen=fake_401)
        self.assertEqual(res_anon_401.status, 'not_found')

        # 5. Authenticated token with empty/invalid non-placeholder entries -> not_found (not available_needs_token)
        res_empty_authed = cs.fetch_cheatslips(
            tid,
            bid,
            token=secret_tok,
            urlopen=lambda req, timeout=12.0: _FakeResponse(
                json.dumps({'slug': 'zelda', 'cheats': [{'titles': ['Bad'], 'content': '[Bad]\nZZZZ'}]}).encode('utf-8')
            ),
        )
        self.assertEqual(res_empty_authed.status, 'not_found')

        # 6. 429 -> rate_limited (preserving optional page_url)
        def fake_429(req, timeout=12.0):
            if 'cheatslips.com' in req.full_url:
                err_body = io.BytesIO(json.dumps({'slug': 'zelda-totk'}).encode('utf-8'))
                raise urllib.error.HTTPError(req.full_url, 429, 'Too Many Requests', {}, err_body)
            raise urllib.error.HTTPError(req.full_url, 404, 'Not Found', {}, None)

        res_429 = ch.fetch_online_cheats(tid, bid, str(self.dir / 'cs_429'), urlopen=fake_429)
        self.assertEqual(res_429.status, 'not_found')
        self.assertEqual(res_429.cheatslips_status, 'rate_limited')
        self.assertEqual(res_429.cheatslips_url, 'https://www.cheatslips.com/game/zelda-totk')

        # 7. Partial public network error + CheatSlips available keeps status='network_error' AND surfaces CheatSlips metadata
        def fake_partial_err_and_cs(req, timeout=12.0):
            if 'cheatslips.com' in req.full_url:
                return _FakeResponse(
                    json.dumps({'slug': 'zelda-totk', 'cheats': [{'titles': ['60 FPS'], 'content': 'Please register'}]}).encode('utf-8')
                )
            if '/cheats/' in req.full_url:
                raise TimeoutError('db timed out')
            raise urllib.error.HTTPError(req.full_url, 404, 'Not Found', {}, None)

        folder_partial = str(self.dir / 'cs_partial')
        res_partial = ch.fetch_online_cheats(tid, bid, folder_partial, urlopen=fake_partial_err_and_cs)
        self.assertEqual(res_partial.status, 'network_error')
        self.assertEqual(res_partial.cheatslips_status, 'available_needs_token')
        self.assertEqual(res_partial.cheatslips_url, 'https://www.cheatslips.com/game/zelda-totk')

        # 8. Existing local file still persists CheatSlips probe metadata while preserving sha256 protection
        folder_local = self.dir / 'cs_local_exists'
        folder_local.mkdir()
        (folder_local / f'{bid}.txt').write_text('[Local]\n04000000 00001000 00000001\n', encoding='utf-8')
        ch.CheatFiles.save_fetch_receipt(
            str(folder_local),
            ch.CheatFetchReceipt(title_id=tid, build_id=bid, status='found', sha256='keep-my-sha'),
        )
        res_local = ch.fetch_online_cheats(tid, bid, str(folder_local), urlopen=fake_anon)
        self.assertEqual(res_local.cheatslips_status, 'available_needs_token')
        rec_local = ch.CheatFiles.load_fetch_receipt(str(folder_local), bid)
        self.assertIsNotNone(rec_local)
        assert rec_local is not None
        self.assertEqual(rec_local.sha256, 'keep-my-sha')
        self.assertEqual(rec_local.cheatslips_status, 'available_needs_token')

    def test_merged_output_capped_at_file_max_and_parse_db_rejects_non_hex_keys(self) -> None:
        # _parse_db_entries must not match a non-hex key that only shares a 16-char prefix
        bad_payload = {
            '0123456789ABCDEF_not_hex': {'[Bad]': '04000000 00001000 D503201F\n'},
        }
        self.assertEqual(ch._parse_db_entries(bad_payload, '0123456789ABCDEF'), [])

        # Multi-source merge exceeding FILE_MAX is capped to <= FILE_MAX bytes
        tid = '01007EF00011E000'
        bid = '0123456789ABCDEF'
        big_line = '04000000 00001000 D503201F\n'
        big_body_1 = big_line * 95_000  # ~2.56 MiB
        big_body_2 = big_line * 95_000  # ~2.56 MiB -> combined > 4 MiB

        def fake_huge(req, timeout=12.0):
            url = req.full_url
            if '/cheats/' in url and url.endswith(f'{tid}.json'):
                return _FakeResponse(json.dumps({bid: {'[Part1]': big_body_1}}).encode('utf-8'))
            if '/cheats_gbatemp/' in url:
                return _FakeResponse(json.dumps({bid: {'[Part2]': big_body_2}}).encode('utf-8'))
            raise urllib.error.HTTPError(url, 404, 'Not Found', {}, None)

        folder = str(self.dir / 'huge_merge')
        res = ch.fetch_online_cheats(tid, bid, folder, urlopen=fake_huge, enable_cheatslips=False)
        self.assertEqual(res.status, 'found')
        self.assertEqual(res.entry_count, 1)
        written_bytes = (Path(folder) / f'{bid}.txt').read_bytes()
        self.assertLessEqual(len(written_bytes), ch.FILE_MAX)


class CheatGuidanceAndSortingTests(unittest.TestCase):
    def test_decide_cheatslips_guidance_all_branches(self) -> None:
        dummy_cand = ch.CheatOnlineCandidate(
            title_id='01007EF00011E000',
            build_id='0123456789ABCDEF',
            sources=['ibnux/switch-cheat'],
            raw_text='[Inf]\n04000000 00001000 00000001\n',
            entries=[],
        )
        # 1. Found -> never prompt
        self.assertIsNone(
            ch.decide_cheatslips_guidance(
                ch.CheatFetchOutcome(status='found', entry_count=3),
                has_token=False,
            )
        )
        # 2. Preserved with candidate -> never prompt
        self.assertIsNone(
            ch.decide_cheatslips_guidance(
                ch.CheatFetchOutcome(
                    status='preserved',
                    candidate=dummy_cand,
                    cheatslips_status='available_needs_token',
                    cheatslips_count=4,
                ),
                has_token=False,
            )
        )
        # 3. CheatSlips available_needs_token with count > 0 -> available_needs_token
        self.assertEqual(
            ch.decide_cheatslips_guidance(
                ch.CheatFetchOutcome(
                    status='not_found',
                    cheatslips_status='available_needs_token',
                    cheatslips_count=5,
                ),
                has_token=False,
            ),
            'available_needs_token',
        )
        # Preserved without candidate + CheatSlips available -> available_needs_token
        self.assertEqual(
            ch.decide_cheatslips_guidance(
                ch.CheatFetchOutcome(
                    status='preserved',
                    candidate=None,
                    cheatslips_status='available_needs_token',
                    cheatslips_count=2,
                ),
                has_token=False,
            ),
            'available_needs_token',
        )
        # Preserved without candidate and without CheatSlips match -> None
        self.assertIsNone(
            ch.decide_cheatslips_guidance(
                ch.CheatFetchOutcome(status='preserved', candidate=None),
                has_token=False,
            )
        )
        # 4. Token invalid -> token_invalid
        self.assertEqual(
            ch.decide_cheatslips_guidance(
                ch.CheatFetchOutcome(status='not_found', cheatslips_status='token_invalid'),
                has_token=True,
            ),
            'token_invalid',
        )
        self.assertEqual(
            ch.decide_cheatslips_guidance(
                ch.CheatFetchOutcome(status='network_error', cheatslips_status='token_invalid'),
                has_token=False,
            ),
            'token_invalid',
        )
        # 5. No token + not_found / network_error / offline -> suggest_token
        for st in ('not_found', 'network_error', 'offline'):
            self.assertEqual(
                ch.decide_cheatslips_guidance(ch.CheatFetchOutcome(status=st), has_token=False),
                'suggest_token',
                f'Expected suggest_token for status={st}',
            )
        # 6. Configured valid token + truly not_found / network_error / rate_limited -> None
        for st, cs_st in (
            ('not_found', ''),
            ('not_found', 'not_found'),
            ('not_found', 'rate_limited'),
            ('network_error', ''),
            ('offline', ''),
        ):
            self.assertIsNone(
                ch.decide_cheatslips_guidance(
                    ch.CheatFetchOutcome(status=st, cheatslips_status=cs_st),
                    has_token=True,
                ),
                f'Expected None for has_token=True status={st} cheatslips_status={cs_st}',
            )

    def test_sort_cheat_build_files_puts_current_first_and_sorts_others(self) -> None:
        def _bf(bid: str) -> ch.CheatBuildFile:
            return ch.CheatBuildFile(build_id=bid, path=f'/tmp/{bid}.txt', cheats=[], enabled=set())

        files = [_bf('CCCC000000000003'), _bf('AAAA000000000001'), _bf('BBBB000000000002')]
        ordered = ch.sort_cheat_build_files(files, 'bbbb000000000002')
        self.assertEqual(
            [bf.build_id for bf in ordered],
            ['BBBB000000000002', 'AAAA000000000001', 'CCCC000000000003'],
        )
        ordered_none = ch.sort_cheat_build_files(files, None)
        self.assertEqual(
            [bf.build_id for bf in ordered_none],
            ['AAAA000000000001', 'BBBB000000000002', 'CCCC000000000003'],
        )


class OnlineCheatsL10nAndNoPySide6Tests(unittest.TestCase):
    def test_all_10_locales_have_26_keys_matching_placeholders_and_no_forbidden_punct(self) -> None:
        l10n_dir = ROOT / 'frontend/l10n'
        files = sorted(l10n_dir.glob('*.json'))
        self.assertEqual(len(files), 10)

        expected_placeholders = {
            'cheats.fetch.fetchingDetail': [],
            'cheats.fetch.detailNotFound': [],
            'cheats.fetch.detailNotFoundOtherBuilds': ['%d'],
            'cheats.fetch.cheatSlipsAvailableTitle': ['%d'],
            'cheats.fetch.cheatSlipsAvailableDetail': [],
            'cheats.fetch.openCheatSlips': [],
            'cheats.fetch.configureCheatSlips': [],
            'cheats.fetch.cheatSlipsTokenInvalid': [],
            'cheats.fetch.cheatSlipsRateLimited': [],
            'cheats.cheatslips.title': [],
            'cheats.cheatslips.subtitle': [],
            'cheats.cheatslips.statusConfigured': [],
            'cheats.cheatslips.statusNotConfigured': [],
            'cheats.cheatslips.tokenLabel': [],
            'cheats.cheatslips.tokenPlaceholder': [],
            'cheats.cheatslips.loginSection': [],
            'cheats.cheatslips.emailPlaceholder': [],
            'cheats.cheatslips.passwordPlaceholder': [],
            'cheats.cheatslips.fetchTokenBtn': [],
            'cheats.cheatslips.saveTokenBtn': [],
            'cheats.cheatslips.clearTokenBtn': [],
            'cheats.cheatslips.registerLink': [],
            'cheats.cheatslips.loginFailed': ['%@'],
            'cheats.cheatslips.saved': [],
            'cheats.cheatslips.cleared': [],
            'cheats.cheatslips.emptyError': [],
        }
        self.assertEqual(len(expected_placeholders), 26)
        ph_re = re.compile(r'%[@ds]')

        for p in files:
            data = json.loads(p.read_text(encoding='utf-8'))
            keys = list(data.keys())
            self.assertEqual(keys, sorted(keys), f'{p.name} keys are not alphabetically sorted')
            for k, want_ph in expected_placeholders.items():
                self.assertIn(k, data, f'{p.name} missing key {k}')
                val = data[k]
                self.assertIsInstance(val, str)
                self.assertTrue(val.strip(), f'{p.name}:{k} is empty')
                self.assertNotIn(';', val, f'{p.name}:{k} has semicolon')
                self.assertNotIn('；', val, f'{p.name}:{k} has full-width semicolon')
                self.assertNotIn('—', val, f'{p.name}:{k} has em-dash')
                self.assertEqual(ph_re.findall(val), want_ph, f'{p.name}:{k} placeholder mismatch')

    def test_all_10_locales_have_8_guidance_and_layout_keys_with_valid_placeholders_and_punct(self) -> None:
        l10n_dir = ROOT / 'frontend/l10n'
        files = sorted(l10n_dir.glob('*.json'))
        self.assertEqual(len(files), 10)

        expected = {
            'cheats.otherFilesToggle': ['%d'],
            'cheats.fetch.failedAlertTitle': [],
            'cheats.fetch.failedAlertCheatSlipsFound': ['%d'],
            'cheats.fetch.failedAlertSuggestCheatSlips': [],
            'cheats.fetch.failedAlertTokenInvalid': [],
            'cheats.fetch.configureNow': [],
            'cheats.fetch.later': [],
            'cheats.fetch.suggestCheatSlipsInline': [],
        }
        self.assertEqual(len(expected), 8)
        ph_re = re.compile(r'%[@ds]')

        for p in files:
            data = json.loads(p.read_text(encoding='utf-8'))
            keys = list(data.keys())
            self.assertEqual(keys, sorted(keys), f'{p.name} keys are not alphabetically sorted')
            for k, want_ph in expected.items():
                self.assertIn(k, data, f'{p.name} missing key {k}')
                val = data[k]
                self.assertIsInstance(val, str)
                self.assertTrue(val.strip(), f'{p.name}:{k} is empty')
                self.assertNotIn(';', val, f'{p.name}:{k} has semicolon')
                self.assertNotIn('；', val, f'{p.name}:{k} has full-width semicolon')
                self.assertNotIn('—', val, f'{p.name}:{k} has em-dash')
                self.assertEqual(ph_re.findall(val), want_ph, f'{p.name}:{k} placeholder mismatch')

    def test_headless_imports_work_with_pyside6_hard_blocked(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            probe = Path(td) / 'probe_no_pyside6.py'
            probe.write_text(
                f"""import importlib.util
import sys

class _BlockPySide6Finder:
    def __init__(self, inner):
        self._inner = inner

    def find_spec(self, fullname, path=None, target=None):
        if fullname == 'PySide6' or fullname.startswith('PySide6.'):
            return None
        if hasattr(self._inner, 'find_spec'):
            return self._inner.find_spec(fullname, path, target)
        return None

    def __getattr__(self, name):
        return getattr(self._inner, name)

sys.meta_path[:] = [_BlockPySide6Finder(f) for f in sys.meta_path]
for mod in list(sys.modules):
    if mod == 'PySide6' or mod.startswith('PySide6.'):
        del sys.modules[mod]

assert importlib.util.find_spec('PySide6') is None, 'PySide6 was not blocked'

sys.path.insert(0, {str(ROOT / 'frontend-qt')!r})
from nspb_qt import cheats, cheatslips, features
assert cheats.DEFAULT_FETCH_TIMEOUT == 12.0
assert cheats.decide_cheatslips_guidance(
    cheats.CheatFetchOutcome(status='not_found'), has_token=False
) == 'suggest_token'
assert [bf.build_id for bf in cheats.sort_cheat_build_files(
    [
        cheats.CheatBuildFile('BBBB000000000002', '/tmp/b.txt', [], set()),
        cheats.CheatBuildFile('AAAA000000000001', '/tmp/a.txt', [], set()),
    ],
    'AAAA000000000001',
)] == ['AAAA000000000001', 'BBBB000000000002']
assert cheatslips.safe_game_url('zelda') == 'https://www.cheatslips.com/game/zelda'
assert 'X-API-TOKEN: <redacted>' in features.Diagnostics.redact('X-API-TOKEN: abc123')
print('NO_PYSIDE6_OK')
""",
                encoding='utf-8',
            )
            proc = subprocess.run(
                [sys.executable, str(probe)],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(proc.returncode, 0, f'stdout={proc.stdout}\nstderr={proc.stderr}')
            self.assertIn('NO_PYSIDE6_OK', proc.stdout)


if __name__ == '__main__':
    unittest.main()
