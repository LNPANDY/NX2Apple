"""Tests for .github/scripts/run_swift_tests_sharded.py (plan invariants, isolation, and negative coverage checks)."""
import importlib.util
import json
import os
import stat
import sys
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / '.github/scripts/run_swift_tests_sharded.py'
SPEC = importlib.util.spec_from_file_location('run_swift_tests_sharded', SCRIPT)
assert SPEC is not None and SPEC.loader is not None
S = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(S)


def make_fake_swift(bin_dir: Path, cases: list[str], *, fail_build: int = 0, fail_case: str = '', skip_case: str = '', drop_case: str = '', omit_summary: bool = False, sleep_s: float = 0.0, record_file: Path | None = None) -> Path:
    """Create an executable fake `swift` script that emulates build, --list-tests, and --filter runs."""
    script = bin_dir / 'swift'
    config = {
        'cases': cases,
        'fail_build': fail_build,
        'fail_case': fail_case,
        'skip_case': skip_case,
        'drop_case': drop_case,
        'omit_summary': omit_summary,
        'sleep_s': sleep_s,
        'record_file': str(record_file) if record_file else '',
    }
    (bin_dir / 'fake_swift_cfg.json').write_text(json.dumps(config), encoding='utf-8')
    script.write_text(
        f"""#!{sys.executable}
import fcntl
import json
import os
import re
import sys
import time
from pathlib import Path

cfg = json.loads((Path(__file__).resolve().parent / 'fake_swift_cfg.json').read_text(encoding='utf-8'))
args = sys.argv[1:]

if args[:2] == ['build', '--build-tests']:
    print('Building for debugging...')
    if cfg['fail_build']:
        print('synthetic build error')
        sys.exit(cfg['fail_build'])
    print('Build complete!')
    sys.exit(0)

if '--list-tests' in args:
    print('Listing tests...')
    for item in cfg['cases']:
        print(item)
    sys.exit(0)

if '--filter' in args:
    idx = args.index('--filter')
    pattern = re.compile(args[idx + 1])
    matched = [c for c in cfg['cases'] if pattern.search(c)]
    t0 = time.monotonic()
    if cfg['sleep_s']:
        time.sleep(cfg['sleep_s'])
    t1 = time.monotonic()
    if cfg['record_file']:
        with open(cfg['record_file'], 'a', encoding='utf-8') as fp:
            fcntl.flock(fp.fileno(), fcntl.LOCK_EX)
            fp.write(json.dumps({{
                'filter': args[idx + 1],
                'matched': matched,
                'tmpdir': os.environ.get('TMPDIR', ''),
                't0': t0,
                't1': t1,
            }}) + '\\n')
            fcntl.flock(fp.fileno(), fcntl.LOCK_UN)
    failures = 0
    skipped = 0
    executed = 0
    for item in matched:
        if item == cfg['drop_case']:
            continue
        cls, method = item.split('/', 1)
        executed += 1
        if item == cfg['fail_case']:
            print(f"Test Case '-[{{cls}} {{method}}]' failed (0.01 seconds).")
            failures += 1
        elif item == cfg['skip_case']:
            print(f"Test Case '-[{{cls}} {{method}}]' skipped (0.001 seconds).")
            skipped += 1
        else:
            print(f"Test Case '-[{{cls}} {{method}}]' passed (0.01 seconds).")
    status = 'failed' if failures else 'passed'
    if not cfg['omit_summary']:
        print(f"Test Suite 'Selected tests' {{status}} at 2026-12-01 00:00:00.000.")
        if skipped:
            skip_word = 'test' if skipped == 1 else 'tests'
            print(f"\\t Executed {{executed}} tests, with {{skipped}} {{skip_word}} skipped and {{failures}} failures (0 unexpected) in 0.10 (0.10) seconds")
        else:
            print(f"\\t Executed {{executed}} tests, with {{failures}} failures (0 unexpected) in 0.10 (0.10) seconds")
    sys.exit(1 if failures else 0)

print(f'unexpected swift args: {{args}}', file=sys.stderr)
sys.exit(2)
""",
        encoding='utf-8',
    )
    script.chmod(script.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
    return script


class PlanAndVerifyTests(unittest.TestCase):
    def sample_tests(self):
        return {
            'NX2AppleTests.GalleryCatalogTests': ['testA', 'testB'],
            'NX2AppleTests.LauncherControlWidthTests': ['testWidth1', 'testWidth2'],
            'NX2AppleTests.LauncherPerformanceTests': ['testPerf1'],
            'NX2AppleTests.SharedDefaultsGuardTests': ['testEmpty'],
            'NX2AppleTests.LocalizerTests': ['testLang'],
            'NXCoreTests.AlphaTests': ['test1', 'test2', 'test3'],
            'NXCoreTests.BetaTests': ['test1', 'test2'],
            'NXModelTests.GammaTests': ['test1'],
        }

    def test_parse_list_tests_ignores_build_banner_and_deduplicates(self):
        raw = '\n'.join([
            'Building for debugging...',
            'Build complete! (1.20s)',
            'NXCoreTests.AlphaTests/testOne',
            'NXCoreTests.AlphaTests/testTwo',
            'NXCoreTests.AlphaTests/testOne',
            'NX2AppleTests.LauncherPerformanceTests/testPerf',
        ])
        parsed = S.parse_list_tests(raw)
        self.assertEqual(parsed, {
            'NXCoreTests.AlphaTests': ['testOne', 'testTwo'],
            'NX2AppleTests.LauncherPerformanceTests': ['testPerf'],
        })

    def test_parse_list_tests_raises_when_empty(self):
        with self.assertRaises(ValueError):
            S.parse_list_tests('Build complete!\n')

    def test_parse_list_tests_and_verify_execution_support_unicode_xctest_identifiers(self):
        zwsp_method = 'testDeviceControlReportsAFailureAndATool\u200bThatDoesNotStart'
        cls = 'NXCoreTests.DeviceToolsRunnerTests'
        parsed = S.parse_list_tests(f'Listing tests...\n{cls}/{zwsp_method}\n')
        self.assertEqual(parsed, {cls: [zwsp_method]})

        out = (
            f"Test Case '-[{cls} {zwsp_method}]' passed (0.01 seconds).\n"
            "Test Suite 'Selected tests' passed at 2026-12-01 00:00:00.000.\n"
            "\t Executed 1 test, with 0 failures (0 unexpected) in 0.01 (0.01) seconds\n"
        )
        count, cases = S.verify_group_execution('shard-1', [cls], parsed, out)
        self.assertEqual(count, 1)
        self.assertEqual(cases, {f'{cls}/{zwsp_method}'})

    def test_negative_parse_list_tests_fails_closed_on_swift_testing_and_nested_suites(self):
        for bad_line in (
            'NXCoreTests.SwiftTestingSuite/myTest()',
            'NXCoreTests.SwiftTestingSuite/paramTest(value:)',
            'NXCoreTests.Outer.InnerTests/testNested',
            'NXCoreTests.Unicode\u200bSuite/myTest()',
        ):
            with self.subTest(line=bad_line):
                raw = f'NXCoreTests.AlphaTests/testOne\n{bad_line}\n'
                with self.assertRaises(ValueError):
                    S.parse_list_tests(raw)

    def test_negative_verify_group_execution_fails_on_missing_summary_or_missing_cases(self):
        tests = {'NXCoreTests.AlphaTests': ['testOne', 'testTwo']}
        # Missing summary line -> must fail.
        no_summary = (
            "Test Case '-[NXCoreTests.AlphaTests testOne]' passed (0.01 seconds).\n"
            "Test Case '-[NXCoreTests.AlphaTests testTwo]' passed (0.01 seconds).\n"
        )
        with self.assertRaises(AssertionError):
            S.verify_group_execution('shard-1', ['NXCoreTests.AlphaTests'], tests, no_summary)

        # Summary present but individual Test Case lines absent -> must fail (never fake expected_cases).
        summary_only = (
            "Test Suite 'Selected tests' passed at 2026-12-01 00:00:00.000.\n"
            "\t Executed 2 tests, with 0 failures (0 unexpected) in 0.01 (0.01) seconds\n"
        )
        with self.assertRaises(AssertionError):
            S.verify_group_execution('shard-1', ['NXCoreTests.AlphaTests'], tests, summary_only)

        # Summary count disagrees with executed cases -> must fail.
        mismatch_summary = (
            "Test Case '-[NXCoreTests.AlphaTests testOne]' passed (0.01 seconds).\n"
            "Test Case '-[NXCoreTests.AlphaTests testTwo]' passed (0.01 seconds).\n"
            "Test Suite 'Selected tests' passed at 2026-12-01 00:00:00.000.\n"
            "\t Executed 1 test, with 0 failures (0 unexpected) in 0.01 (0.01) seconds\n"
        )
        with self.assertRaises(AssertionError):
            S.verify_group_execution('shard-1', ['NXCoreTests.AlphaTests'], tests, mismatch_summary)

    def test_plan_splits_heavy_classes_isolates_serial_and_perf_and_covers_all(self):
        tests = self.sample_tests()
        plan = S.plan_shards(tests, num_shards=3)
        self.assertEqual(plan['perf'], ['NX2AppleTests.LauncherPerformanceTests'])
        self.assertEqual(plan['serial'], ['NX2AppleTests.LocalizerTests', 'NX2AppleTests.SharedDefaultsGuardTests'])

        shards = plan['parallel']
        self.assertEqual(len(shards), 3)
        gallery_shard = next(i for i, s in enumerate(shards) if 'NX2AppleTests.GalleryCatalogTests' in s)
        width_shard = next(i for i, s in enumerate(shards) if 'NX2AppleTests.LauncherControlWidthTests' in s)
        self.assertNotEqual(gallery_shard, width_shard, 'GalleryCatalogTests and LauncherControlWidthTests must be on distinct shards')

        union = set(plan['perf']) | set(plan['serial'])
        for shard in shards:
            union.update(shard)
        self.assertEqual(union, set(tests.keys()))

    def test_negative_verify_plan_fails_if_a_class_is_missing_or_duplicated(self):
        tests = self.sample_tests()
        plan = S.plan_shards(tests, num_shards=3)

        # Negative test 1: intentionally drop one class from a shard -> must fail.
        dropped = {
            'parallel': [list(s) for s in plan['parallel']],
            'serial': list(plan['serial']),
            'perf': list(plan['perf']),
        }
        dropped['parallel'][0].pop()
        with self.assertRaises(AssertionError):
            S.verify_plan(tests, dropped)

        # Negative test 2: intentionally duplicate one class across shards -> must fail.
        duplicated = {
            'parallel': [list(s) for s in plan['parallel']],
            'serial': list(plan['serial']),
            'perf': list(plan['perf']),
        }
        duplicated['parallel'][1].append(duplicated['parallel'][0][0])
        with self.assertRaises(AssertionError):
            S.verify_plan(tests, duplicated)

    def test_filter_regex_matches_only_exact_target_and_class(self):
        regex = S.re.compile(S.build_filter_regex(['NXCoreTests.FooTests']))
        self.assertIsNotNone(regex.search('NXCoreTests.FooTests/testA'))
        self.assertIsNone(regex.search('NXCoreTests.FooTestsExtra/testA'))
        self.assertIsNone(regex.search('OtherTests.FooTests/testA'))


class EndToEndRunnerTests(unittest.TestCase):
    SAMPLE_CASES = [
        'NX2AppleTests.GalleryCatalogTests/testCatalog',
        'NX2AppleTests.LauncherControlWidthTests/testWidth',
        'NXCoreTests.AlphaTests/testOne',
        'NXCoreTests.BetaTests/testTwo',
        'NX2AppleTests.LocalizerTests/testLang',
        'NX2AppleTests.SharedDefaultsGuardTests/testClean',
        'NX2AppleTests.LauncherPerformanceTests/testPerf',
    ]

    def test_full_run_parallelizes_shards_runs_serial_then_perf_and_writes_log(self):
        with tempfile.TemporaryDirectory(prefix='test-swift-shard-') as tmp:
            root = Path(tmp)
            record = root / 'records.jsonl'
            log_file = root / 'logs/launcher-tests.log'
            fake = make_fake_swift(root, self.SAMPLE_CASES, sleep_s=0.25, record_file=record)

            t0 = time.monotonic()
            rc = S.run_suite(root, num_shards=3, skip_build=False, swift_bin=str(fake), log_file=log_file)
            elapsed = time.monotonic() - t0

            self.assertEqual(rc, 0)
            self.assertTrue(log_file.is_file())
            log_text = log_file.read_text(encoding='utf-8')
            self.assertIn('Total: 7/7 cases across 7 classes', log_text)

            entries = [json.loads(line) for line in record.read_text(encoding='utf-8').splitlines()]
            self.assertEqual(len(entries), 5)  # 3 parallel + 1 serial + 1 perf

            # All 3 parallel shards must have distinct private TMPDIR values.
            parallel_entries = entries[:3]
            serial_entry = entries[3]
            perf_entry = entries[4]
            self.assertEqual(len({e['tmpdir'] for e in parallel_entries}), 3)

            # All 3 parallel shards must overlap in wall-clock time (proving real concurrent execution).
            latest_parallel_start = max(e['t0'] for e in parallel_entries)
            earliest_parallel_end = min(e['t1'] for e in parallel_entries)
            self.assertLess(latest_parallel_start, earliest_parallel_end, 'parallel shards did not overlap concurrently')

            # Serial must start after all parallel shards finish, and perf must start after serial finishes.
            max_parallel_end = max(e['t1'] for e in parallel_entries)
            self.assertGreaterEqual(serial_entry['t0'] + 0.02, max_parallel_end)
            self.assertGreaterEqual(perf_entry['t0'] + 0.02, serial_entry['t1'])
            self.assertEqual(perf_entry['matched'], ['NX2AppleTests.LauncherPerformanceTests/testPerf'])

    def test_negative_dropped_case_fails_even_if_swift_exits_zero(self):
        with tempfile.TemporaryDirectory(prefix='test-swift-shard-drop-') as tmp:
            root = Path(tmp)
            log_file = root / 'logs/launcher-tests.log'
            fake = make_fake_swift(root, self.SAMPLE_CASES, drop_case='NXCoreTests.BetaTests/testTwo')
            rc = S.run_suite(root, num_shards=3, skip_build=True, swift_bin=str(fake), log_file=log_file)
            self.assertNotEqual(rc, 0)
            self.assertIn('Coverage assertion failed', log_file.read_text(encoding='utf-8'))

    def test_failing_case_fails_run_and_still_runs_remaining_groups(self):
        with tempfile.TemporaryDirectory(prefix='test-swift-shard-fail-') as tmp:
            root = Path(tmp)
            log_file = root / 'logs/launcher-tests.log'
            fake = make_fake_swift(root, self.SAMPLE_CASES, fail_case='NXCoreTests.AlphaTests/testOne')
            rc = S.run_suite(root, num_shards=3, skip_build=True, swift_bin=str(fake), log_file=log_file)
            self.assertNotEqual(rc, 0)
            log_text = log_file.read_text(encoding='utf-8')
            self.assertIn('NX2AppleTests.LauncherPerformanceTests', log_text)
            self.assertIn('FAIL', log_text)

    def test_skipped_case_counts_as_executed_and_passes_coverage(self):
        with tempfile.TemporaryDirectory(prefix='test-swift-shard-skip-') as tmp:
            root = Path(tmp)
            log_file = root / 'logs/launcher-tests.log'
            fake = make_fake_swift(root, self.SAMPLE_CASES, skip_case='NXCoreTests.BetaTests/testTwo')
            rc = S.run_suite(root, num_shards=3, skip_build=True, swift_bin=str(fake), log_file=log_file)
            self.assertEqual(rc, 0)
            log_text = log_file.read_text(encoding='utf-8')
            self.assertIn('skipped (0.001 seconds)', log_text)
            self.assertIn('Total: 7/7 cases across 7 classes', log_text)

    def test_negative_missing_selected_tests_summary_fails_run(self):
        with tempfile.TemporaryDirectory(prefix='test-swift-shard-nosum-') as tmp:
            root = Path(tmp)
            log_file = root / 'logs/launcher-tests.log'
            fake = make_fake_swift(root, self.SAMPLE_CASES, omit_summary=True)
            rc = S.run_suite(root, num_shards=3, skip_build=True, swift_bin=str(fake), log_file=log_file)
            self.assertNotEqual(rc, 0)
            self.assertIn('Coverage assertion failed', log_file.read_text(encoding='utf-8'))

    def test_unicode_zwsp_method_runs_end_to_end(self):
        cases = [
            'NXCoreTests.DeviceToolsRunnerTests/testDeviceControlReportsAFailureAndATool\u200bThatDoesNotStart',
            'NXCoreTests.AlphaTests/testOne',
        ]
        with tempfile.TemporaryDirectory(prefix='test-swift-shard-unicode-') as tmp:
            root = Path(tmp)
            log_file = root / 'logs/launcher-tests.log'
            fake = make_fake_swift(root, cases)
            rc = S.run_suite(root, num_shards=2, skip_build=True, swift_bin=str(fake), log_file=log_file)
            self.assertEqual(rc, 0)
            self.assertIn('Total: 2/2 cases across 2 classes', log_file.read_text(encoding='utf-8'))

    def test_build_failure_propagates_exit_code(self):
        with tempfile.TemporaryDirectory(prefix='test-swift-shard-bfail-') as tmp:
            root = Path(tmp)
            log_file = root / 'logs/launcher-tests.log'
            fake = make_fake_swift(root, self.SAMPLE_CASES, fail_build=7)
            rc = S.run_suite(root, num_shards=3, skip_build=False, swift_bin=str(fake), log_file=log_file)
            self.assertEqual(rc, 7)
            self.assertIn('synthetic build error', log_file.read_text(encoding='utf-8'))


if __name__ == '__main__':
    unittest.main()
