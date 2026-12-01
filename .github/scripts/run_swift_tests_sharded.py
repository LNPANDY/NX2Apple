#!/usr/bin/env python3
"""Run SwiftPM XCTest suites in parallel shards with strict coverage assertions.

Discovers every test case via `swift test --skip-build --list-tests`, distributes
isolated classes across parallel worker processes, runs shared-UserDefaults tests
serially after the parallel wave, and runs performance-sensitive tests alone at
the end. Any missing test class, duplicate assignment, or case-count mismatch
fails the run loudly.
"""
from __future__ import annotations

import argparse
import concurrent.futures
import os
import re
import subprocess
import sys
import tempfile
import time
from pathlib import Path

# Swift allows Unicode characters (including zero-width joiners/spaces such as \u200b) inside
# valid XCTest identifiers. Exclude whitespace, dots, slashes, parens, commas, colons, quotes,
# and brackets so Swift Testing `@Test` entries (`foo()` / `foo(x:)`) and nested classes (`A.B.C/t`)
# still fail closed in parse_list_tests.
IDENT_PART = r'[^\s./(),:\'"\[\]]+'
LIST_LINE_RE = re.compile(rf'^\s*({IDENT_PART}\.{IDENT_PART})/({IDENT_PART})\s*$')
# Any line matching a Swift test identifier shape (including Swift Testing `@Test` with `()` or nested suites)
# that is not matched by LIST_LINE_RE must fail closed rather than being silently skipped.
SUSPECT_TEST_LINE_RE = re.compile(rf'^\s*{IDENT_PART}(?:\.{IDENT_PART})+/\S+')
CASE_LINE_OBJC_RE = re.compile(
    rf"Test Case '-\[({IDENT_PART}\.{IDENT_PART}) ({IDENT_PART})\]'\s+(passed|failed|skipped)\b"
)
CASE_LINE_DOT_RE = re.compile(
    rf"Test Case '({IDENT_PART}\.{IDENT_PART})\.({IDENT_PART})'\s+(passed|failed|skipped)\b"
)
SUITE_SUMMARY_RE = re.compile(
    r"Test Suite '(?:All|Selected) tests' (?:passed|failed) at [^\n]*\n\s*Executed (\d+) tests?,"
)

# Performance benchmarks run alone after all other tests to avoid CPU contention noise.
PERF_CLASS_NAMES = frozenset({
    'LauncherPerformanceTests',
})

# Tests that write or inspect the shared UserDefaults.standard domain (com.apple.dt.xctest.tool)
# run together in one serial process after the parallel shards finish.
SERIAL_CLASS_NAMES = frozenset({
    'BuildNotificationsTests',
    'FrameTimesTests',
    'LibraryEmptyStateTests',
    'LocalizerTests',
    'ReturnAfterPlayTests',
    'SharedDefaultsGuardTests',
    'UninstallTests',
})

# Known slow UI test classes get high weights so greedy bin packing places them on distinct shards.
HEAVY_CLASS_WEIGHTS = {
    'GalleryCatalogTests': 1000,
    'LauncherControlWidthTests': 950,
}


def short_class_name(qualified: str) -> str:
    return qualified.split('.', 1)[1] if '.' in qualified else qualified


def parse_list_tests(output: str) -> dict[str, list[str]]:
    """Parse `swift test --list-tests` output into {Target.Class: [testMethod, ...]} (fail-closed)."""
    by_class: dict[str, list[str]] = {}
    seen: set[tuple[str, str]] = set()
    unrecognized: list[str] = []
    for line in output.splitlines():
        m = LIST_LINE_RE.match(line)
        if m:
            cls, method = m.group(1), m.group(2)
            key = (cls, method)
            if key in seen:
                continue
            seen.add(key)
            by_class.setdefault(cls, []).append(method)
            continue
        stripped = line.strip()
        if not stripped:
            continue
        # Fail closed on unrecognized test-like entries (e.g. Swift Testing `@Test` with `()` or nested classes).
        if SUSPECT_TEST_LINE_RE.match(stripped) and not stripped.startswith(('/', './', '../')) and '://' not in stripped:
            unrecognized.append(stripped)
    if unrecognized:
        raise ValueError(
            f'Unrecognized test entries in --list-tests (Swift Testing or nested suites are not yet supported): '
            f'{unrecognized[:5]} (total={len(unrecognized)})'
        )
    if not by_class:
        raise ValueError('No XCTest cases discovered from `swift test --list-tests` output')
    return by_class


def verify_plan(tests_by_class: dict[str, list[str]], plan: dict[str, object]) -> None:
    """Hard assertion: planned groups partition tests_by_class with zero omissions and zero duplicates."""
    parallel_shards: list[list[str]] = plan['parallel']  # type: ignore[assignment]
    serial_classes: list[str] = plan['serial']  # type: ignore[assignment]
    perf_classes: list[str] = plan['perf']  # type: ignore[assignment]

    all_groups = [*parallel_shards, serial_classes, perf_classes]
    assigned: list[str] = []
    for group in all_groups:
        assigned.extend(group)

    seen: set[str] = set()
    duplicates: list[str] = []
    for cls in assigned:
        if cls in seen:
            duplicates.append(cls)
        seen.add(cls)
    if duplicates:
        raise AssertionError(f'Duplicate test classes in shard plan: {sorted(set(duplicates))}')

    expected = set(tests_by_class.keys())
    missing = sorted(expected - seen)
    extra = sorted(seen - expected)
    if missing or extra:
        raise AssertionError(
            f'Shard plan mismatch against --list-tests (missing={missing}, extra={extra})'
        )

    expected_cases = sum(len(v) for v in tests_by_class.values())
    planned_cases = sum(len(tests_by_class[cls]) for cls in assigned)
    if planned_cases != expected_cases:
        raise AssertionError(
            f'Planned case count {planned_cases} != listed case count {expected_cases}'
        )


def plan_shards(tests_by_class: dict[str, list[str]], num_shards: int = 3) -> dict[str, object]:
    """Split classes into balanced parallel shards, a shared-defaults serial group, and a perf group."""
    if num_shards < 1:
        raise ValueError(f'num_shards must be >= 1, got {num_shards}')

    perf_classes: list[str] = []
    serial_classes: list[str] = []
    parallel_candidates: list[str] = []

    for cls in sorted(tests_by_class.keys()):
        short = short_class_name(cls)
        if short in PERF_CLASS_NAMES:
            perf_classes.append(cls)
        elif short in SERIAL_CLASS_NAMES:
            serial_classes.append(cls)
        else:
            parallel_candidates.append(cls)

    def class_weight(cls: str) -> int:
        short = short_class_name(cls)
        return HEAVY_CLASS_WEIGHTS.get(short, max(1, len(tests_by_class[cls])))

    ordered = sorted(parallel_candidates, key=lambda c: (-class_weight(c), -len(tests_by_class[c]), c))
    buckets: list[list[str]] = [[] for _ in range(num_shards)]
    loads = [0] * num_shards

    for cls in ordered:
        idx = min(range(num_shards), key=lambda i: (loads[i], len(buckets[i]), i))
        buckets[idx].append(cls)
        loads[idx] += class_weight(cls)

    parallel_shards = [sorted(b) for b in buckets if b]
    plan: dict[str, object] = {
        'parallel': parallel_shards,
        'serial': sorted(serial_classes),
        'perf': sorted(perf_classes),
    }
    verify_plan(tests_by_class, plan)
    return plan


def build_filter_regex(classes: list[str]) -> str:
    """Build an anchored SwiftPM --filter regex matching exactly the given Target.Class names."""
    if not classes:
        raise ValueError('Cannot build a filter regex for an empty class list')
    escaped = '|'.join(re.escape(cls) for cls in classes)
    return f'^(?:{escaped})/'


def parse_executed_cases(output: str) -> tuple[int | None, set[str]]:
    """Extract executed test cases and the XCTest suite summary count from output."""
    cases: set[str] = set()
    for pattern in (CASE_LINE_OBJC_RE, CASE_LINE_DOT_RE):
        for m in pattern.finditer(output):
            cases.add(f'{m.group(1)}/{m.group(2)}')
    summary_counts = [int(m.group(1)) for m in SUITE_SUMMARY_RE.finditer(output)]
    summary_total = sum(summary_counts) if summary_counts else None
    return summary_total, cases


def verify_group_execution(
    label: str,
    classes: list[str],
    tests_by_class: dict[str, list[str]],
    output: str,
) -> tuple[int, set[str]]:
    """Assert that every planned case in this group actually executed (fail-closed)."""
    expected_cases = {f'{cls}/{method}' for cls in classes for method in tests_by_class[cls]}
    summary_total, executed_cases = parse_executed_cases(output)
    if not executed_cases:
        raise AssertionError(
            f'{label}: parsed 0 individual Test Case lines (summary={summary_total}), expected {len(expected_cases)}'
        )
    missing = sorted(expected_cases - executed_cases)
    extra = sorted(executed_cases - expected_cases)
    if missing or extra:
        raise AssertionError(
            f'{label}: executed case set mismatch (missing={missing[:10]}, extra={extra[:10]}, '
            f'missing_total={len(missing)}, extra_total={len(extra)})'
        )
    if summary_total is None:
        raise AssertionError(
            f"{label}: missing XCTest 'Selected tests'/'All tests' summary line (parsed {len(executed_cases)} cases)"
        )
    if summary_total != len(expected_cases):
        raise AssertionError(
            f'{label}: summary reported {summary_total} executed cases, expected {len(expected_cases)}'
        )
    return summary_total, executed_cases


def run_group(
    label: str,
    classes: list[str],
    swift_bin: str,
    package_path: Path,
    tmpdir: Path,
) -> dict[str, object]:
    """Run one test group as an isolated `swift test --skip-build --filter ...` subprocess."""
    regex = build_filter_regex(classes)
    env = os.environ.copy()
    env['TMPDIR'] = str(tmpdir)
    t0 = time.monotonic()
    proc = subprocess.run(
        [swift_bin, 'test', '--skip-build', '--filter', regex],
        cwd=package_path,
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
    )
    elapsed = time.monotonic() - t0
    return {
        'label': label,
        'classes': classes,
        'regex': regex,
        'returncode': proc.returncode,
        'output': proc.stdout,
        'elapsed': elapsed,
    }


def _emit(text: str, log_fp) -> None:
    sys.stdout.write(text)
    if not text.endswith('\n'):
        sys.stdout.write('\n')
    sys.stdout.flush()
    if log_fp is not None:
        log_fp.write(text)
        if not text.endswith('\n'):
            log_fp.write('\n')
        log_fp.flush()


def run_suite(
    package_path: Path,
    num_shards: int = 3,
    skip_build: bool = False,
    swift_bin: str = 'swift',
    log_file: Path | None = None,
) -> int:
    log_fp = None
    try:
        if log_file is not None:
            log_file.parent.mkdir(parents=True, exist_ok=True)
            log_fp = log_file.open('w', encoding='utf-8')
    except OSError as exc:
        print(f'ERROR: failed to open log file {log_file}: {exc}', file=sys.stderr)
        return 1

    try:
        t_start = time.monotonic()
        if not skip_build:
            _emit('::group::swift build --build-tests', log_fp)
            build_proc = subprocess.run(
                [swift_bin, 'build', '--build-tests'],
                cwd=package_path,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
            )
            if build_proc.stdout:
                _emit(build_proc.stdout, log_fp)
            _emit('::endgroup::', log_fp)
            if build_proc.returncode != 0:
                _emit(f'::error::swift build --build-tests failed (exit {build_proc.returncode})', log_fp)
                return build_proc.returncode

        list_proc = subprocess.run(
            [swift_bin, 'test', '--skip-build', '--list-tests'],
            cwd=package_path,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
        )
        if list_proc.returncode != 0:
            if list_proc.stdout:
                _emit(list_proc.stdout, log_fp)
            _emit(f'::error::swift test --skip-build --list-tests failed (exit {list_proc.returncode})', log_fp)
            return list_proc.returncode

        tests_by_class = parse_list_tests(list_proc.stdout)
        plan = plan_shards(tests_by_class, num_shards=num_shards)
        parallel_shards: list[list[str]] = plan['parallel']  # type: ignore[assignment]
        serial_classes: list[str] = plan['serial']  # type: ignore[assignment]
        perf_classes: list[str] = plan['perf']  # type: ignore[assignment]

        total_listed = sum(len(v) for v in tests_by_class.values())
        _emit(
            f'Discovered {len(tests_by_class)} test classes ({total_listed} cases): '
            f'{len(parallel_shards)} parallel shard(s), '
            f'{len(serial_classes)} serial class(es), '
            f'{len(perf_classes)} perf class(es)',
            log_fp,
        )

        results: list[dict[str, object]] = []
        with tempfile.TemporaryDirectory(prefix='nx-swift-shards-') as tmp_root:
            tmp_base = Path(tmp_root)

            if parallel_shards:
                with concurrent.futures.ThreadPoolExecutor(max_workers=len(parallel_shards)) as pool:
                    futures = []
                    for idx, shard_classes in enumerate(parallel_shards, start=1):
                        shard_tmp = tmp_base / f'shard-{idx}'
                        shard_tmp.mkdir(parents=True, exist_ok=True)
                        futures.append(
                            pool.submit(
                                run_group,
                                f'shard-{idx}',
                                shard_classes,
                                swift_bin,
                                package_path,
                                shard_tmp,
                            )
                        )
                    for fut in futures:
                        results.append(fut.result())

            if serial_classes:
                serial_tmp = tmp_base / 'serial'
                serial_tmp.mkdir(parents=True, exist_ok=True)
                results.append(run_group('serial', serial_classes, swift_bin, package_path, serial_tmp))

            if perf_classes:
                perf_tmp = tmp_base / 'perf'
                perf_tmp.mkdir(parents=True, exist_ok=True)
                results.append(run_group('perf', perf_classes, swift_bin, package_path, perf_tmp))

        overall_rc = 0
        all_executed_cases: set[str] = set()
        total_executed_count = 0
        summary_lines: list[str] = []

        for res in results:
            label = str(res['label'])
            classes: list[str] = res['classes']  # type: ignore[assignment]
            rc = int(res['returncode'])  # type: ignore[arg-type]
            out = str(res['output'])
            elapsed = float(res['elapsed'])  # type: ignore[arg-type]

            _emit(f'::group::{label} ({len(classes)} classes, {elapsed:.1f}s)', log_fp)
            if out:
                _emit(out, log_fp)
            _emit('::endgroup::', log_fp)

            cov_err = None
            executed_count = 0
            try:
                executed_count, executed_set = verify_group_execution(label, classes, tests_by_class, out)
                all_executed_cases.update(executed_set)
                total_executed_count += executed_count
            except AssertionError as exc:
                cov_err = str(exc)

            status = 'PASS' if (rc == 0 and cov_err is None) else 'FAIL'
            summary_lines.append(
                f'  {label:<10} {status:<4} classes={len(classes):<4} cases={executed_count:<5} elapsed={elapsed:.1f}s'
            )
            if rc != 0:
                _emit(f'::error::{label} failed with exit code {rc}', log_fp)
                if overall_rc == 0:
                    overall_rc = rc
            if cov_err is not None:
                _emit(f'::error::Coverage assertion failed for {cov_err}', log_fp)
                if overall_rc == 0:
                    overall_rc = 1

        expected_all_cases = {f'{cls}/{method}' for cls, methods in tests_by_class.items() for method in methods}
        if overall_rc == 0 and (all_executed_cases != expected_all_cases or total_executed_count != total_listed):
            missing = sorted(expected_all_cases - all_executed_cases)
            _emit(
                f'::error::Global coverage assertion failed: executed {total_executed_count}/{total_listed}, '
                f'missing={missing[:10]} (total missing={len(missing)})',
                log_fp,
            )
            overall_rc = 1

        total_elapsed = time.monotonic() - t_start
        _emit('Shard test summary:', log_fp)
        for line in summary_lines:
            _emit(line, log_fp)
        _emit(
            f'Total: {total_executed_count}/{total_listed} cases across {len(tests_by_class)} classes '
            f'in {total_elapsed:.1f}s (exit={overall_rc})',
            log_fp,
        )
        return overall_rc
    finally:
        if log_fp is not None:
            log_fp.close()


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description='Run SwiftPM XCTest targets in parallel shards.')
    parser.add_argument('--package-path', default='.', help='Path to the SwiftPM package directory')
    parser.add_argument('--shards', type=int, default=3, help='Number of parallel shards for isolated classes')
    parser.add_argument('--skip-build', action='store_true', help='Skip `swift build --build-tests`')
    parser.add_argument('--swift', default='swift', help='Path or name of the swift executable')
    parser.add_argument('--log-file', default=None, help='Optional log file path to mirror all output')
    args = parser.parse_args(argv)
    return run_suite(
        package_path=Path(args.package_path),
        num_shards=args.shards,
        skip_build=args.skip_build,
        swift_bin=args.swift,
        log_file=Path(args.log_file) if args.log_file else None,
    )


if __name__ == '__main__':
    sys.exit(main())
