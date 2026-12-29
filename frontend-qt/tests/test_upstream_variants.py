"""Tests for game-tuned upstream variants in `upstream_store` (no PySide6 required)."""
from __future__ import annotations

import re
import tempfile
import unittest
import zipfile
from pathlib import Path

from nspb_qt import upstream_store as us

ROOT = Path(__file__).resolve().parents[2]


class UpstreamVariantTests(unittest.TestCase):
    def test_archive_and_info_refs_urls_and_branches(self) -> None:
        self.assertNotIn('kidwithsword', us.ARCHIVE_URLS)
        self.assertNotIn('kidwithsword', us.INFO_REFS_URLS)
        self.assertNotIn('kidwithsword', us.BRANCH_NAMES)
        self.assertEqual(
            us.ARCHIVE_URLS['nolagkart'],
            'https://codeload.github.com/kingbumi31/no-lag-kart/zip/refs/heads/main',
        )
        self.assertEqual(us.BRANCH_NAMES['nolagkart'], 'main')
        self.assertEqual(us.upstream_display_name('kidwithsword'), 'Kid with Sword')
        self.assertEqual(us.upstream_display_name('nolagkart'), 'No Lag Kart')

    def test_parse_info_refs_rejects_retired_kidwithsword_and_parses_nolagkart(self) -> None:
        l_sha = 'a' * 40
        main_sha = 'b' * 40
        payload = (
            '001e# service=git-upload-pack\n'
            f'0000003f{main_sha} HEAD\x00multi_ack\n'
            f'003f{main_sha} refs/heads/main\n'
            f'003b{l_sha} refs/heads/L\n'
            '0000\n'
        )
        self.assertIsNone(us.parse_info_refs('kidwithsword', payload))

        nlk = us.parse_info_refs('nolagkart', payload)
        self.assertIsNotNone(nlk)
        assert nlk is not None
        self.assertEqual(nlk.commit, main_sha)
        self.assertEqual(nlk.version, main_sha[:7])

    def test_tuned_engines_for_title_id(self) -> None:
        self.assertEqual(us.tuned_engines_for_title_id('0400486024dec000'), ('macnativegames',))
        self.assertEqual(us.tuned_engines_for_title_id('0400C3F00006E000'), ('nolagkart',))
        self.assertEqual(us.tuned_engines_for_title_id('01007EF00011E000'), ('macnativegames',))
        self.assertEqual(us.tuned_engines_for_title_id('0100152000022000'), ())
        self.assertEqual(us.tuned_engines_for_title_id('bad'), ())

    def test_install_upstream_zip_rejects_retired_and_installs_active_variant(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / 'upstreams'
            zip_path = Path(tmp) / 'nlk.zip'
            commit = 'c' * 40
            with zipfile.ZipFile(zip_path, 'w') as zf:
                zf.writestr('no-lag-kart-main/dm/tools/nx_extract/Program.cs', '// cs\n')
                zf.writestr('no-lag-kart-main/scripts/build_ipa_from_nsp.py', '# build\n')
                zf.comment = commit.encode('utf-8')

            with self.assertRaises(us.UpstreamInstallError) as ctx:
                us.install_upstream_zip(zip_path, 'kidwithsword', root=root)
            self.assertEqual(ctx.exception.kind, 'unsupported')

            dest = us.install_upstream_zip(zip_path, 'nolagkart', root=root)
            self.assertEqual(dest, root / 'nolagkart')
            self.assertTrue(us.is_usable_upstream(str(dest), 'nolagkart'))
            receipt = us.read_local_receipt('nolagkart', str(dest))
            self.assertIsNotNone(receipt)
            assert receipt is not None
            self.assertEqual(receipt.commit, commit)
            self.assertEqual(receipt.version, commit[:7])

    def test_retired_kidwithsword_tree_is_rejected_while_display_name_preserved(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tree = Path(tmp) / 'kidwithsword'
            (tree / 'dm' / 'tools' / 'nx_extract').mkdir(parents=True)
            (tree / 'scripts').mkdir(parents=True)
            (tree / 'dm' / 'tools' / 'nx_extract' / 'Program.cs').write_text('// cs\n', encoding='utf-8')
            (tree / 'scripts' / 'build_ipa_from_nsp.py').write_text('# build\n', encoding='utf-8')

            self.assertEqual(us.upstream_display_name('kidwithsword'), 'Kid with Sword')
            self.assertFalse(us.is_usable_upstream(str(tree), 'kidwithsword'))
            self.assertIsNone(us.read_local_receipt('kidwithsword', str(tree)))

    def test_tuned_title_allowlists_match_mac_swift_sources(self) -> None:
        mng_swift = (ROOT / 'frontend' / 'Sources' / 'NXCore' / 'MacNativeGamesBuilder.swift').read_text(encoding='utf-8')
        up_swift = (ROOT / 'frontend' / 'Sources' / 'NXCore' / 'EngineUpstream.swift').read_text(encoding='utf-8')

        unified_block = re.search(r'static let unifiedTitleIDs\s*:\s*Set<String>\s*=\s*\[(.*?)\]', mng_swift, re.S)
        per_game_block = re.search(r'static let perGameTitleIDs\s*:\s*\[String:\s*PerGamePort\]\s*=\s*\[(.*?)\]', mng_swift, re.S)
        mkw_match = re.search(r'static let mkwSwitch2TitleID\s*=\s*"([0-9A-Fa-f]{16})"', up_swift)

        self.assertIsNotNone(unified_block)
        self.assertIsNotNone(per_game_block)
        self.assertIsNotNone(mkw_match)
        assert unified_block is not None and per_game_block is not None and mkw_match is not None

        mac_mng_ids = frozenset(
            tid.upper()
            for tid in (
                re.findall(r'"([0-9A-Fa-f]{16})"', unified_block.group(1))
                + re.findall(r'"([0-9A-Fa-f]{16})"\s*:', per_game_block.group(1))
            )
        )
        self.assertEqual(us.TUNED_TITLE_ALLOWLISTS['macnativegames'], mac_mng_ids)
        for ns2_tid in ('0400F2C0115B6000', '04007EF00011E000', '0400380020056000'):
            self.assertEqual(us.tuned_engines_for_title_id(ns2_tid), ('macnativegames',))
        self.assertEqual(us.TUNED_TITLE_ALLOWLISTS['nolagkart'], frozenset({mkw_match.group(1).upper()}))


if __name__ == '__main__':
    unittest.main()
