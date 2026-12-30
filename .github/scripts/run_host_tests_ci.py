#!/usr/bin/env python3
"""Build and run every dm/host/tests target in CI with isolated parallel execution.

1. Compiles every binary reachable from `make run` in parallel (`make -j`).
2. Queries `make -n run` (with freshly built prerequisite libs marked old via `-o`)
   to extract the exact list of runtime commands from dm/host/tests/Makefile so no
   new upstream host test can ever be skipped.
3. Runs isolated tests concurrently, each with its own private TMPDIR and
   DM_GUEST_FILE_DIR so tests never collide on fixed temp filenames or guest files.
4. Runs timing- and scheduler-sensitive tests serially after the parallel wave so
   CPU contention cannot cause flaky timing failures.
5. Hard-asserts that 100% of discovered commands executed and succeeded.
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

BUILD_BIN_RE = re.compile(r'-o\s+(build/[A-Za-z0-9_]+)(?=$|\s)')   # the t_* tests, and a helper a test runs (build/arm32_xlate)
EXTERNAL_MAKE_RE = re.compile(r'^(?:/[^\s]*/)?make\s+-C\s+\.\.\s+(.+)$')
TMPDIR_PREFIX_RE = re.compile(r'TMPDIR=(?:"[^"]*"|\'[^\']*\'|\S+)')
GUEST_DIR_RE = re.compile(r'DM_GUEST_FILE_DIR=(?:"[^"]*"|\'[^\']*\'|\S+)')

# Tests with tight sleep/scheduler/audio timing assertions run serially after the parallel wave.
SERIAL_TEST_NAMES = (
    't_arbitrate_lock',
    't_audio',
    't_audio_device',
    't_audio_spsc',
    't_clockwait',
    't_handoff_wait',
    't_notify_sched',
    't_output_stream',
    't_pause',
    't_pause_stress',
    't_pollwait',
    't_preempt',
    't_scheduler_config',
    't_sync_wait',
)

# Heavier isolated tests start first to avoid tail latency.
HEAVY_TEST_PREFIXES = (
    't_svc_memory',
    'test_memory_profile.py',
    't_codec_video',
    't_movie_',
    't_vorbis',
)

SERIAL_TOKEN_RE = re.compile(
    r'(?:^|[/\s"\'])(?:' + '|'.join(re.escape(name) for name in SERIAL_TEST_NAMES) + r')(?=$|[\s"\'])'
)


def extract_build_binaries(dry_run_output: str) -> list[str]:
    """Extract all binaries linked into build/ during `make -n run`: the t_* tests and helpers such as arm32_xlate."""
    bins: list[str] = []
    seen: set[str] = set()
    for line in dry_run_output.splitlines():
        for m in BUILD_BIN_RE.finditer(line):
            target = m.group(1)
            if target not in seen:
                seen.add(target)
                bins.append(target)
    return bins


def extract_external_prereqs(dry_run_output: str, game: str) -> list[str]:
    """Dynamically discover parent-Makefile FORCE prerequisites (gen/* archives and game_profile.h)."""
    prereqs: list[str] = []
    seen: set[str] = set()
    for raw in dry_run_output.splitlines():
        m = EXTERNAL_MAKE_RE.match(raw.strip())
        if not m:
            continue
        for tok in m.group(1).split():
            if '=' in tok or tok.startswith('-'):
                continue
            rel = f'../gen/{game}/game_profile.h' if tok == 'game_profile' else f'../{tok}'
            if rel not in seen:
                seen.add(rel)
                prereqs.append(rel)
    return prereqs


def extract_run_commands(dry_run_output: str) -> list[str]:
    """Extract runtime test commands from post-build `make -n run` output."""
    commands: list[str] = []
    for raw in dry_run_output.splitlines():
        line = raw.strip()
        if not line or line.startswith('#'):
            continue
        if re.match(r'^mkdir\s+-p\s+"?[^"]+/(?:gf|tmp)-[^"/]+"?$', line):
            continue
        if line.startswith(('clang ', 'cc ', 'mkdir ', 'rm ', 'ar ')):
            raise AssertionError(f'Unexpected build command left in post-build `make -n run`: {line}')
        if re.match(r'^(/[^\s]*/)?make\s+-C\s+\.\.', line):
            continue
        if 'games/game.py header ' in line:
            continue
        commands.append(line)
    if not commands:
        raise ValueError('No test commands discovered from `make -n run`')
    return commands


def is_serial_command(cmd: str) -> bool:
    return bool(SERIAL_TOKEN_RE.search(cmd))


def command_weight(cmd: str) -> int:
    for idx, prefix in enumerate(HEAVY_TEST_PREFIXES):
        if prefix in cmd:
            return 100 - idx * 10
    return 10


def partition_commands(commands: list[str]) -> tuple[list[tuple[int, str]], list[tuple[int, str]]]:
    """Split indexed commands into (parallel, serial) with strict 100% coverage invariant."""
    parallel: list[tuple[int, str]] = []
    serial: list[tuple[int, str]] = []
    for idx, cmd in enumerate(commands):
        if is_serial_command(cmd):
            serial.append((idx, cmd))
        else:
            parallel.append((idx, cmd))
    parallel.sort(key=lambda item: (-command_weight(item[1]), item[0]))
    if len(parallel) + len(serial) != len(commands):
        raise AssertionError('Host test command partition lost or duplicated entries')
    return parallel, serial


def isolate_command(cmd: str, isolated_tmp: Path, guest_dir: Path) -> str:
    """Redirect inline TMPDIR and DM_GUEST_FILE_DIR assignments to per-command private folders."""
    out = TMPDIR_PREFIX_RE.sub(f'TMPDIR="{isolated_tmp}"', cmd)
    out = GUEST_DIR_RE.sub(f'DM_GUEST_FILE_DIR="{guest_dir}"', out)
    return out


def run_one_command(
    idx: int,
    cmd: str,
    tests_dir: Path,
    base_tmp: Path,
) -> dict[str, object]:
    cmd_tmp = base_tmp / f'cmd-{idx}'
    guest_dir = cmd_tmp / 'guest'
    guest_dir.mkdir(parents=True, exist_ok=True)
    isolated_cmd = isolate_command(cmd, cmd_tmp, guest_dir)
    env = os.environ.copy()
    env['TMPDIR'] = str(cmd_tmp)
    t0 = time.monotonic()
    proc = subprocess.run(
        ['/bin/bash', '-e', '-o', 'pipefail', '-c', isolated_cmd],
        cwd=tests_dir,
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
    )
    elapsed = time.monotonic() - t0
    return {
        'idx': idx,
        'cmd': cmd,
        'returncode': proc.returncode,
        'output': proc.stdout,
        'elapsed': elapsed,
    }


def run_host_tests(tests_dir: Path, game: str, jobs: int) -> int:
    t_start = time.monotonic()

    # Step 1: Discover all binaries needed by `run` and compile them in parallel.
    pre_dry = subprocess.run(
        ['make', f'GAME={game}', '-n', 'run'],
        cwd=tests_dir,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        check=True,
    )
    bins = extract_build_binaries(pre_dry.stdout)
    if bins:
        print(f'Building {len(bins)} host test binaries with -j{jobs}...', flush=True)
        subprocess.run(
            ['make', f'GAME={game}', f'-j{jobs}', *bins],
            cwd=tests_dir,
            check=True,
        )

    # Step 2: Query exact runtime commands with freshly built parent-Makefile prerequisites treated as current.
    old_args: list[str] = []
    for rel in extract_external_prereqs(pre_dry.stdout, game):
        if (tests_dir / rel).exists():
            old_args.extend(['-o', rel])
    post_dry = subprocess.run(
        ['make', f'GAME={game}', '-n', *old_args, 'run'],
        cwd=tests_dir,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        check=True,
    )
    commands = extract_run_commands(post_dry.stdout)
    parallel_cmds, serial_cmds = partition_commands(commands)
    print(
        f'Discovered {len(commands)} host test commands '
        f'({len(parallel_cmds)} parallel with {jobs} workers, {len(serial_cmds)} serial)',
        flush=True,
    )

    results: list[dict[str, object]] = []
    with tempfile.TemporaryDirectory(prefix='nx-host-tests-') as tmp_root:
        tmp_base = Path(tmp_root)
        if parallel_cmds:
            with concurrent.futures.ThreadPoolExecutor(max_workers=jobs) as pool:
                futs = [
                    pool.submit(run_one_command, idx, cmd, tests_dir, tmp_base)
                    for idx, cmd in parallel_cmds
                ]
                for fut in concurrent.futures.as_completed(futs):
                    results.append(fut.result())
        for idx, cmd in serial_cmds:
            results.append(run_one_command(idx, cmd, tests_dir, tmp_base))

    # Hard assertion: every discovered command ran exactly once.
    executed_ids = {int(r['idx']) for r in results}  # type: ignore[arg-type]
    if executed_ids != set(range(len(commands))):
        print(
            f'::error::Host test coverage mismatch: executed {len(executed_ids)} of {len(commands)} commands',
            flush=True,
        )
        return 1

    results.sort(key=lambda r: int(r['idx']))  # type: ignore[arg-type]
    failed = 0
    for r in results:
        cmd = str(r['cmd'])
        rc = int(r['returncode'])  # type: ignore[arg-type]
        out = str(r['output'])
        elapsed = float(r['elapsed'])  # type: ignore[arg-type]
        print(f'{cmd}  ({elapsed:.2f}s)', flush=True)
        if out:
            sys.stdout.write(out)
            if not out.endswith('\n'):
                sys.stdout.write('\n')
            sys.stdout.flush()
        if rc != 0:
            print(f'::error::host test failed (exit {rc}): {cmd}', flush=True)
            failed = 1

    total_elapsed = time.monotonic() - t_start
    print(f'Completed {len(results)}/{len(commands)} host test commands in {total_elapsed:.1f}s', flush=True)
    return failed


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description='Build and run dm/host/tests in parallel for CI.')
    parser.add_argument('--game', required=True, help='Base game title ID (GAME=...)')
    parser.add_argument('--tests-dir', default='.', help='Path to dm/host/tests directory')
    parser.add_argument('--jobs', type=int, default=os.cpu_count() or 4, help='Parallel workers')
    args = parser.parse_args(argv)
    return run_host_tests(Path(args.tests_dir), args.game, max(1, args.jobs))


if __name__ == '__main__':
    sys.exit(main())
