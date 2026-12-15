"""The script's early stops become hints (nspb_qt/build_failure.py, the SwiftUI app's BuildFailure.swift).

Pure Python, no Qt. frontend/Tests/Fixtures/build_failures.json holds the script's real message for every
pattern, shared with the Swift tests. A sync of scripts/ or dm/ that rewords a message fails here.

    python3 -m unittest frontend-qt/tests/test_build_failure_hints.py -v
"""
from __future__ import annotations

import errno
import importlib.util
import json
import os
import re
import sys
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'frontend-qt'))
os.environ.setdefault('QT_QPA_PLATFORM', 'offscreen')

from nspb_qt import build_failure as bf  # noqa: E402
from nspb_qt.i18n import Lang  # noqa: E402
from nspb_qt.l10n import TABLE  # noqa: E402

FIXTURES = json.loads((ROOT / 'frontend/Tests/Fixtures/build_failures.json').read_text(encoding='utf-8'))
# the table is the classifier's (the app target), the kinds and their override flags are NXCore's
SWIFT = ''.join((ROOT / 'frontend/Sources' / f).read_text(encoding='utf-8')
                for f in ('NXCore/BuildFailureClassifier.swift', 'NXCore/BuildFailureKind.swift'))


def fixture(pattern_id: str) -> dict:
    return next(f for f in FIXTURES if f['id'] == pattern_id)


class Classifier(unittest.TestCase):
    def test_every_pattern_has_its_real_message_and_matches_it(self):
        for pid, kind, pattern in bf.TABLE:
            with self.subTest(pattern=pid):
                f = fixture(pid)
                self.assertEqual(f['kind'], kind)
                self.assertTrue(re.search(pattern, f['text']), f'{pid} no longer matches its message')
                self.assertEqual(bf.classify(f['text']).kind, kind)
        self.assertEqual({f['id'] for f in FIXTURES}, {p[0] for p in bf.TABLE}, 'a fixture without a pattern')

    def test_every_kind_is_reachable(self):
        self.assertEqual({k for _, k, _ in bf.TABLE}, set(bf.KINDS))

    def test_the_engines_scripts_still_say_what_the_patterns_expect(self):
        """A sync that rewords a message must fail here, not turn a hint into the raw last line."""
        for f in FIXTURES:
            with self.subTest(pattern=f['id']):
                if f['source'] == 'errno':   # the system's own text, not the script's
                    self.assertEqual(os.strerror(errno.ENOSPC), f['fragment'])
                    continue
                if f['source'] == 'errno45':   # the system's text for ENOTSUP, which renamex_np answers on a volume without RENAME_SWAP
                    self.assertEqual(os.strerror(errno.ENOTSUP), f['fragment'])
                    continue
                if f['source'] == 'codesign':   # Apple's text, from a tool the script runs
                    continue
                there = f['fragment'] in (ROOT / 'engine' / f['source']).read_text(encoding='utf-8')
                if f.get('pending_sync'):
                    self.assertFalse(there, f"{f['id']} is in {f['source']} now: remove pending_sync ({f['pending_sync']}) from the fixture")
                else:
                    self.assertTrue(there, f"{f['id']}: {f['source']} no longer contains {f['fragment']!r}: update the pattern and the fixture")

    def test_the_failure_is_found_above_the_last_line(self):
        log = ("[3/9] extract\n[RED] the NSP is damaged: 2 files fail the NCA's hash check (x)\n"
               "---- last lines of /w/extract.log ----\n[RED] nx_extract exit code 3 (full output: /w/extract.log)\n")
        self.assertEqual(bf.classify(log).kind, bf.DAMAGED_NSP)

    def test_unknown_output_keeps_todays_behaviour(self):
        for log in ('', 'something odd happened', '[RED] the RomFS image failed',
                    '[RED] the NSP is damaged: 3 files written as read (--allow-damaged)',
                    '[RED] v131072: 3 file(s) whose bytes do not start as their names promise (a .zs file that is not a zstd stream), so the game files are damaged:\n  Tex/a.bntx.zs (216,015 bytes, starts 00000000)\npacked as they are (--allow-damaged)'):   # the note of a build that went on
            self.assertEqual(bf.classify(log), bf.Failure(bf.UNKNOWN), log)

    def test_the_game_of_a_32_bit_program_is_named_when_the_message_names_it(self):
        f = fixture('arm32.program')
        self.assertEqual(bf.classify(f['text']).game, f['game'])
        self.assertIsNone(bf.classify('[RED] ? (0100ABCD00000000) is a 32-bit ARM program (main.npdm)').game)
        self.assertIsNone(bf.classify('[RED] the shader translator does not run (x)').game)

    def test_the_table_is_the_swift_one(self):
        rows = re.findall(r'\("([\w.]+)", \.(\w+), "((?:[^"\\]|\\.)*)"\)', SWIFT)
        self.assertEqual(len(rows), len(bf.TABLE))
        for (sid, skind, spattern), (pid, kind, pattern) in zip(rows, bf.TABLE):
            self.assertEqual((sid, skind), (pid, kind))
            self.assertEqual(spattern.replace('\\\\', '\\'), pattern, pid)

    def test_the_swift_overrides_are_these(self):
        flags = dict(re.findall(r'case \.(\w+): return "(--allow-[\w-]+)"', SWIFT))
        self.assertEqual(flags, bf.OVERRIDE_FLAGS)

    def test_other_metal_matches_minimum_strict_and_legacy_wordings_without_matching_note(self):
        for msg in (
            "[RED] this Mac's Metal compiler is below the minimum 32023.920 (Xcode 27.0): metal_macosx Apple metal version 32023.883",
            "[RED] this Mac's Metal compiler is not the recommended tested one (dm/gfx/tools/dmsh_chain.lock): metal_macosx Apple metal version 32023.925",
            "[RED] this Mac's Metal compiler is not the one the shaders were tested with (dm/gfx/tools/dmsh_chain.lock): metal_macosx Apple metal version 32023.883",
        ):
            self.assertEqual(bf.classify(msg).kind, bf.OTHER_METAL, msg)
        note = "note: built with this Mac's compilers, not the recommended tested one (dmsh_chain.lock): metal_macosx Apple metal version 32023.921"
        self.assertEqual(bf.classify(note).kind, bf.UNKNOWN)


class Rows(unittest.TestCase):
    """The rows of issue #141: what sets each one, and that the text names the action."""

    def test_each_row_appears_for_its_log_line(self):
        for pid, kind in (('keys.missing', bf.KEYS), ('games.several', bf.SEVERAL_GAMES), ('games.noTitleID', bf.NO_TITLE_ID),
                          ('disk.low', bf.DISK_FULL), ('disk.full', bf.DISK_FULL)):
            self.assertEqual(bf.classify(fixture(pid)['text']).kind, kind, pid)
        self.assertEqual(bf.classify('copying: no such file: x').kind, bf.UNKNOWN)

    def test_the_older_several_games_message_still_classifies(self):   # the stable and experimental engine channels can still serve the text before the pin of cd859c38
        log = '[RED] more than one game in the folder, keep one game per folder: 0100000000010000, 01006F8002326000'
        self.assertEqual(bf.classify(log).kind, bf.SEVERAL_GAMES)

    def test_details(self):
        self.assertEqual(bf.classify(fixture('disk.low')['text']).detail, fixture('disk.low')['gb'])
        self.assertIsNone(bf.classify(fixture('disk.full')['text']).detail)
        log = 'skipping an empty file: a.nsp\n' + fixture('games.noTitleID')['text'] + '\n'
        self.assertEqual(bf.classify(log).detail, fixture('games.noTitleID')['folder'])
        stale = bf.classify(fixture('profile.stale')['text'])   # #553: a kept profile that lacks the selected update stops the build
        self.assertEqual((stale.kind, stale.detail), (bf.STALE_PROFILE, fixture('profile.stale')['folder']))

    def test_offline_pipelines_explain_low_space_and_keep_the_engine_estimate(self):
        for pid, gb in (('pso.low', '3'), ('pso.merge', '2.5'), ('pso.failed', None)):
            with self.subTest(pattern=pid):
                failure = bf.classify(fixture(pid)['text'])
                self.assertEqual(failure.kind, 'psoDiskFull')
                self.assertEqual(failure.detail, gb)
                self.assertIsNone(failure.flag)
        for code in ('en', 'zh', 'sv', 'de', 'fr', 'it'):
            for suffix in ('what', 'whatNeeds', 'next'):
                self.assertTrue(TABLE[f'fail.psoDiskFull.{suffix}'][code], code)
            self.assertIn('%@', TABLE['fail.psoDiskFull.whatNeeds'][code])
        self.assertEqual(bf.classify('[RED] pso_offline: metal-tt failed for applegpu_g18p (exit 1): compiler error').kind, bf.UNKNOWN)

    def test_apple_error_9120_and_lookalikes_across_all_languages(self):
        real_9120 = (
            "/tmp/shell/project/DmShell.xcodeproj: error: Failed to register bundle identifier: "
            "The app identifier \"org.nxnative.shell\" cannot be registered to your development team "
            "because it is not available. (9120) (in target 'DmShell' from project 'DmShell')\n"
            "/tmp/shell/project/DmShell.xcodeproj: error: No profiles for 'org.nxnative.shell' were found\n"
        )
        f = bf.classify(real_9120)
        self.assertEqual(f.kind, bf.APP_ID_LIMIT)
        self.assertIsNone(f.detail)

        with_reset = (
            'Error Domain=DVTPortalServiceErrorDomain Code=9120 '
            '"Your maximum App ID limit has been reached. You may create up to 10 App IDs every 7 days. '
            'The oldest App ID expires on 2026-11-18."'
        )
        f_reset = bf.classify(with_reset)
        self.assertEqual(f_reset.kind, bf.APP_ID_LIMIT)
        self.assertEqual(f_reset.detail, '2026-11-18')

        for lookalike in (
            '[240/9120] Compiling App ID shader pipeline...',
            'Communication with Apple failed on port 9120: connection reset',
            'error: clang frontend command failed with exit code 1 (pid 9120)',
            'error: Failed to register bundle identifier (91200)',
            'error: Failed to register bundle identifier: The app identifier "org.nxnative.shell" cannot be registered to your development team because it is not available.',
            "error: No profiles for 'org.nxnative.shell' were found",
            'ERROR: This device has reached the maximum number of installed apps using a free developer profile (code -36607).',
        ):
            self.assertNotEqual(bf.classify(lookalike).kind, bf.APP_ID_LIMIT, lookalike)

        for lang in Lang.all():
            for key in ('fail.appIDLimit.what', 'fail.appIDLimit.whatUntil', 'fail.appIDLimit.next'):
                text = TABLE[key][lang.code]
                self.assertTrue(text, f'{lang.code}:{key}')
                self.assertNotIn(';', text, f'{lang.code}:{key}')
                self.assertNotIn('；', text, f'{lang.code}:{key}')
                self.assertNotIn('nx2apple', text.lower(), f'{lang.code}:{key}')
            self.assertIn('%@', TABLE['fail.appIDLimit.whatUntil'][lang.code])
        self.assertEqual(bf.classify('pso_offline: applegpu_g18p: batch 1/2: ready (compiled)').kind, bf.UNKNOWN)

    def test_a_keys_file_that_cannot_be_read_is_known_from_the_file(self):
        log = '[RED] nx_extract exit code 1 (full output: /w/extract.log)'
        self.assertEqual(bf.classify(log, keys_readable=False).kind, bf.KEYS)
        self.assertEqual(bf.classify(log, keys_readable=True).kind, bf.UNKNOWN)
        self.assertEqual(bf.classify('[RED] the iOS SDK is not installed', keys_readable=False).kind, bf.IOS_SDK)

    def test_the_text_names_the_action(self):
        words = {bf.KEYS: ['Choose your prod.keys again'], bf.SEVERAL_GAMES: ['Move the other games'],
                 bf.NO_TITLE_ID: ['Rename the file', '0100XXXXXXXXXXXX', 'exact package', 'iCloud', 'Show folder'],
                 bf.DISK_FULL: ['Free up space', '_build']}
        for kind, ws in words.items():
            en = TABLE[f'fail.{kind}.next']['en']
            for w in ws:
                self.assertIn(w, en, kind)
        for key in ('fail.showFolder', 'fail.keys.button', 'fail.diskFull.whatNeeds'):
            self.assertIn(key, TABLE)
            self.assertTrue(TABLE[key]['sv'] and TABLE[key]['sv'] != TABLE[key]['en'], key)   # Swedish present
            self.assertTrue(TABLE[key]['de'] and TABLE[key]['de'] != TABLE[key]['en'], key)   # German present

    def test_a_missing_zbic_package_is_its_own_row(self):
        log = '[3/9] extract\n' + fixture('zbic.missing')['text'] + '\n'
        self.assertEqual(bf.classify(log).kind, bf.ZBIC)
        self.assertEqual(bf.classify('[RED] the zbic package decoded it').kind, bf.UNKNOWN)
        self.assertIn('pip install zbic', TABLE['fail.zbic.next']['en'])
        self.assertIn('zbic', TABLE['fail.zbic.button']['en'])

    def test_the_python_probe_and_the_venv_install_name_zbic(self):
        pkg = ROOT / 'frontend-qt/nspb_qt'
        self.assertIn('import lz4, capstone, fontTools, zbic, unicorn', (pkg / 'platform_util.py').read_text(encoding='utf-8'))
        model = (pkg / 'model.py').read_text(encoding='utf-8')
        self.assertIn("pkgs = ['lz4', 'capstone', 'unicorn', 'fonttools', 'zbic', 'nsz']", model)
        self.assertIn("'zbic', 'backports.zstd', 'nsz'", model)

    @unittest.skipIf(importlib.util.find_spec('PySide6') is None, 'PySide6 is not installed')
    def test_show_folder_opens_the_game_folder_and_for_a_full_disk_the_build_folder(self):
        import tempfile
        from nspb_qt.model import Model
        m = Model()
        m.lang = Lang('en')   # these assertions read English whatever the device language is
        with tempfile.TemporaryDirectory() as d:
            m.base_path = str(Path(d, 'game.nsp'))
            self.assertEqual(m.failure_folder(bf.Failure(bf.NO_TITLE_ID, detail='/x')), d)
            self.assertEqual(m.failure_folder(bf.Failure(bf.DISK_FULL)), d)
            Path(d, '0100F2C0115B6000_build').mkdir()
            self.assertEqual(m.failure_folder(bf.Failure(bf.DISK_FULL)), str(Path(d, '0100F2C0115B6000_build')))
        m.base_path = ''
        self.assertEqual(m.failure_folder(bf.Failure(bf.NO_TITLE_ID, detail='/x/y')), '/x/y')
        self.assertIn('40 GB', m.failure_what(bf.Failure(bf.DISK_FULL, detail='40')))

    def test_windows_missing_prereqs_and_no_ios_shaders_across_all_languages(self):
        vc_log = (
            "[RED] missing on this PC:\n"
            "  Visual C++ Redistributable (x64): missing (missing vcruntime140_1.dll, msvcp140.dll in C:\\Windows\\System32 "
            "— install Microsoft Visual C++ 2015-2022 Redistributable (x64): https://aka.ms/vs/17/release/vc_redist.x64.exe)"
        )
        f_vc = bf.classify(vc_log)
        self.assertEqual(f_vc.kind, bf.WIN_PREREQ)
        self.assertIn('vcruntime140_1.dll, msvcp140.dll', f_vc.detail or '')

        f_old_metal = bf.classify(
            "[RED] no iOS shader libraries in D:\\build\\b-0123 — installed Metal Developer Tools for Windows is too old"
        )
        self.assertEqual(f_old_metal.kind, bf.WIN_PREREQ)
        self.assertIn('Metal Developer Tools', f_old_metal.detail or '')

        f_07b = bf.classify('[RED] metal failed: metal.exe exited with 0xC000007B (32-bit/64-bit DLL mismatch)')
        self.assertEqual(f_07b.kind, bf.WIN_PREREQ)
        self.assertIn('0xC000007B', f_07b.detail or '')

        f_bare_sh = bf.classify(r'[RED] no iOS shader libraries in D:\build\01006F8002326000_build\shader\ios\b-0123456789ab')
        self.assertEqual(f_bare_sh.kind, bf.NO_IOS_SHADERS)
        self.assertIsNone(f_bare_sh.detail)

        f_reason_sh = bf.classify(
            r'[RED] no iOS shader libraries in D:\build\01006F8002326000_build\shader\ios\b-0123456789ab — all 64 shader compiles failed: unexpected AIR syntax'
        )
        self.assertEqual(f_reason_sh.kind, bf.NO_IOS_SHADERS)
        self.assertIn('all 64 shader compiles failed', f_reason_sh.detail or '')

        for lang in Lang.all():
            for key in (
                'dep.vcredist',
                'dep.vcredist.download',
                'dep.vcredist.hint',
                'fail.winPrereq.button',
                'fail.winPrereq.what',
                'fail.winPrereq.whatNamed',
                'fail.winPrereq.next',
                'fail.noIOSShaders.what',
                'fail.noIOSShaders.whatDetail',
                'fail.noIOSShaders.next',
            ):
                text = TABLE[key][lang.code]
                self.assertTrue(text, f'{lang.code}:{key}')
                self.assertNotIn(';', text, f'{lang.code}:{key}')
                self.assertNotIn('；', text, f'{lang.code}:{key}')
                self.assertNotIn('nx2apple', text.lower(), f'{lang.code}:{key}')
            self.assertIn('%@', TABLE['fail.winPrereq.whatNamed'][lang.code])
            self.assertIn('%@', TABLE['fail.noIOSShaders.whatDetail'][lang.code])

    def test_split_shader_tables_mismatch_classified_independently_across_all_languages(self):
        real_log = (
            "[5/8] shader split\n"
            "[RED] the split shader tables differ from game profile 01007EF00011E000's:\n"
            "  shader_facts.tsv: 0 row(s) only in the profile, 2 only in the split\n"
            "    split: 8e2cc2671cae6020\t{\"fout\":{\"0\":\"uint\"}}\n"
            "    split: 93aa5e22a8202409\t{\"fout\":{\"0\":\"uint\"}}\n"
            "Either these game files are not the versions the profile registers, or shader_split.py now reads "
            "them differently and the profile's tables were not split again "
            "(the split's tables: D:\\Games\\01007EF00011E000_build\\split\\tables)\n"
        )
        f = bf.classify(real_log)
        self.assertEqual(f.kind, bf.PROFILE_TABLES_MISMATCH)
        self.assertEqual(f.what_key, 'fail.profileTablesMismatch.what')
        self.assertEqual(f.next_key, 'fail.profileTablesMismatch.next')

        # Unrelated update-version mismatches must keep classifying as PROFILE_UPDATE_MISMATCH
        for upd_log in (
            'FAIL: game profile totk has no build for v131072 (it registers v0 1.0.0, v65536 1.1.0)',
            '[RED] requested version v720896 is not in the input folder',
        ):
            self.assertEqual(bf.classify(upd_log).kind, bf.PROFILE_UPDATE_MISMATCH, upd_log)

        for lang in Lang.all():
            for key in ('fail.profileTablesMismatch.what', 'fail.profileTablesMismatch.next'):
                text = TABLE[key][lang.code]
                self.assertTrue(text, f'{lang.code}:{key}')
                self.assertNotIn(';', text, f'{lang.code}:{key}')
                self.assertNotIn('；', text, f'{lang.code}:{key}')
                self.assertNotIn('nx2apple', text.lower(), f'{lang.code}:{key}')


class Override(unittest.TestCase):
    BASE = ['-m', 'x', '/in', '-k', '/k', '--progress', 'lines']

    def test_the_build_arguments_get_exactly_one_allow_flag(self):
        self.assertEqual(bf.arguments(self.BASE, None), self.BASE)
        for kind, flag in bf.OVERRIDE_FLAGS.items():
            args = bf.arguments(self.BASE, flag)
            self.assertEqual([a for a in args if a.startswith('--allow-')], [flag], kind)
            self.assertEqual(args[:-1], self.BASE)
        two = bf.arguments(self.BASE + ['--allow-damaged'], '--allow-other-metal')
        self.assertEqual([a for a in two if a.startswith('--allow-')], ['--allow-other-metal'])
        self.assertEqual(bf.arguments(self.BASE, '--platform'), self.BASE, 'not an override')

    def test_nothing_is_armed_until_the_confirmation(self):
        s = bf.OverrideState()
        self.assertTrue(s.request(bf.Failure(bf.OTHER_METAL)))
        self.assertIsNone(s.take())
        s.cancel()
        self.assertFalse(s.confirm())
        self.assertIsNone(s.take())

    def test_a_confirmed_override_serves_one_build_only(self):
        s = bf.OverrideState()
        s.request(bf.Failure(bf.DAMAGED_NSP))
        self.assertTrue(s.confirm())
        self.assertEqual(s.take(), '--allow-damaged')
        self.assertIsNone(s.take(), 'the next build runs without it')

    def test_a_stop_without_an_override_cannot_be_built_anyway(self):
        s = bf.OverrideState()
        for kind in (bf.ROSETTA, bf.TRANSLATOR, bf.IOS_SDK, bf.CLT_SELECTED, bf.A32_PROGRAM, bf.UNKNOWN):
            self.assertFalse(s.request(bf.Failure(kind)), kind)
        self.assertFalse(s.request(None))
        self.assertIsNone(s.confirming)


class Strings(unittest.TestCase):
    def test_every_hint_is_in_both_languages_without_semicolons(self):
        keys = ['fail.section', 'fail.buildAnyway', 'fail.confirm.title', 'fail.confirm.go', 'fail.confirm.cancel',
                'fail.override.note', 'fail.a32Program.whatNamed', 'fail.translator.button', 'fail.iosSDK.button',
                'fail.cltSelected.button', 'dep.metal.other', 'dep.fix.metalPin']
        keys += ['fail.retry', 'engine.syncing']
        for kind in bf.KINDS + ['engineOffline', 'engineSync']:   # the last two are the engine sync's rows (engine.py's failure_kind)
            keys += [f'fail.{kind}.what', f'fail.{kind}.next']
            if kind in bf.OVERRIDE_FLAGS:
                keys.append(f'fail.{kind}.risk')
        for key in keys:
            with self.subTest(key=key):
                self.assertIn(key, TABLE)
                row = TABLE[key]
                zh, en = row['zh'], row['en']   # the table carries more columns (Swedish, German)
                self.assertTrue(zh and en)
                for text in (zh, en):
                    self.assertNotIn(';', text)
                    self.assertNotIn('；', text)
                self.assertNotEqual(zh, en)

    def test_the_risk_text_states_the_risk_and_that_it_is_one_build(self):
        for kind in bf.OVERRIDE_FLAGS:
            en = TABLE[f'fail.{kind}.risk']['en']
            self.assertIn('untested', en)
            self.assertIn('one build', en)

    def test_the_hints_say_what_the_task_asks(self):
        self.assertIn('Xcode 27.2 (macOS 26.6 or later)', TABLE['fail.otherMetal.next']['en'])
        self.assertIn("32-bit and can't run on Apple silicon", TABLE['fail.a32Program.what']['en'])


try:
    from PySide6.QtCore import QEvent
    from PySide6.QtWidgets import QApplication, QMessageBox
except ImportError:          # the packaged app always has it; a bare python3 may not
    QApplication = None


@unittest.skipIf(QApplication is None, 'PySide6 is not installed')
class Window(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.app = QApplication.instance() or QApplication([])

    def _window(self, failure):
        from nspb_qt.model import Model
        from nspb_qt.ui import MainWindow
        m = Model()
        m.lang = Lang('en')   # these assertions read English whatever the device language is
        w = MainWindow(m)
        # A window left alive is destroyed by PySide after the QApplication at interpreter exit,
        # which segfaults. Delete it (and the model) while the app is still there.
        self.addCleanup(self._delete, m, w)
        w.show()
        m.failure = failure
        w._show_failure()
        return m, w

    def _delete(self, m, w):
        w.close()
        w.deleteLater()
        m.deleteLater()
        self.app.sendPostedEvents(None, QEvent.DeferredDelete)
        self.app.processEvents()

    def test_a_known_stop_shows_its_hint_and_the_buttons_it_has(self):
        m, w = self._window(bf.Failure(bf.OTHER_METAL))
        self.assertFalse(w.failure_box.isHidden())
        self.assertFalse(w.failure_anyway_btn.isHidden())
        self.assertTrue(w.failure_fix_btn.isHidden())
        m, w = self._window(bf.Failure(bf.TRANSLATOR))
        self.assertFalse(w.failure_fix_btn.isHidden())
        self.assertTrue(w.failure_anyway_btn.isHidden())
        m, w = self._window(bf.Failure(bf.ROSETTA))
        self.assertTrue(w.failure_fix_btn.isHidden() and w.failure_anyway_btn.isHidden())
        m, w = self._window(None)
        self.assertTrue(w.failure_box.isHidden())

    def test_build_anyway_builds_only_after_the_player_agrees(self):
        m, w = self._window(bf.Failure(bf.DAMAGED_NSP))
        with mock.patch.object(w, '_build_clicked') as build, \
                mock.patch.object(QMessageBox, 'question', return_value=QMessageBox.Cancel):
            w._build_anyway()
            build.assert_not_called()
            self.assertIsNone(m.override.take())
        with mock.patch.object(w, '_build_clicked') as build, \
                mock.patch.object(QMessageBox, 'question', return_value=QMessageBox.Yes) as ask:
            w._build_anyway()
            build.assert_called_once()
            self.assertIn('untested', ask.call_args.args[2])
            self.assertEqual(m.override.take(), '--allow-damaged')

    def test_win_prereq_card_shows_named_component_and_opens_settings(self):
        m, w = self._window(
            bf.Failure(bf.WIN_PREREQ, detail='Microsoft Visual C++ 2015-2022 Redistributable (x64) (vcruntime140_1.dll)')
        )
        self.assertFalse(w.failure_box.isHidden())
        self.assertFalse(w.failure_fix_btn.isHidden())
        self.assertEqual(w.failure_fix_btn.text(), m.t('fail.winPrereq.button'))
        self.assertIn('vcruntime140_1.dll', w.failure_what.text())
        self.assertTrue(w.failure_anyway_btn.isHidden())
        with mock.patch.object(w, '_switch_page') as switch:
            w._fix_failure()
            switch.assert_called_once_with('settings')


if __name__ == '__main__':
    unittest.main()
