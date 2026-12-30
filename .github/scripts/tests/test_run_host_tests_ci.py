"""Tests for .github/scripts/run_host_tests_ci.py."""
import importlib.util
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
SCRIPT = ROOT / '.github/scripts/run_host_tests_ci.py'
SPEC = importlib.util.spec_from_file_location('run_host_tests_ci', SCRIPT)
assert SPEC is not None and SPEC.loader is not None
H = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(H)


class RunHostTestsCITests(unittest.TestCase):
    def test_extract_build_binaries_skips_object_files_and_deduplicates(self):
        dry = '\n'.join([
            'clang -O1 -c ../hle_os.c -o build/t_cheats_os.o',
            'clang -O1 -o build/t_cheats t_cheats.c build/t_cheats_os.o',
            'clang -O1 -o build/t_svc_memory t_svc_memory.c',
            'clang -O1 -o build/t_svc_memory t_svc_memory.c',
        ])
        self.assertEqual(H.extract_build_binaries(dry), ['build/t_cheats', 'build/t_svc_memory'])

    def test_extract_build_binaries_includes_helper_tools_the_run_target_builds(self):
        dry = '\n'.join([
            'clang -O1 -g -Wall -Werror -Wno-unused-function -I.. -o build/t_arm32_xlate t_arm32_xlate.c ../arm32_entry.S',
            'clang -O2 -Wall -Werror -Wno-unused-function -I.. -o build/arm32_xlate ../../tools/arm32_xlate.c',
        ])
        self.assertEqual(H.extract_build_binaries(dry), ['build/t_arm32_xlate', 'build/arm32_xlate'])

    def test_extract_external_prereqs_discovers_parent_make_artifacts_dynamically(self):
        dry = '\n'.join([
            '/usr/bin/make -C .. game_profile GAME=010015100B514000',
            '/usr/bin/make -C .. GAME=010015100B514000 gen/vpx/libvpx.a',
            '/usr/bin/make -C .. GAME=010015100B514000 gen/dav1d/libdav1d.a',
            'make -C .. GAME=010015100B514000 gen/future/libfuture.a',
        ])
        self.assertEqual(
            H.extract_external_prereqs(dry, '010015100B514000'),
            [
                '../gen/010015100B514000/game_profile.h',
                '../gen/vpx/libvpx.a',
                '../gen/dav1d/libdav1d.a',
                '../gen/future/libfuture.a',
            ],
        )

    def test_extract_run_commands_rejects_unbuilt_compiler_commands(self):
        with self.assertRaises(AssertionError):
            H.extract_run_commands('clang -O1 -o build/t_foo t_foo.c\nbuild/t_foo\n')
        with self.assertRaises(AssertionError):
            H.extract_run_commands('mkdir -p build\nbuild/t_foo\n')

    def test_extract_run_commands_skips_guest_file_dir_mkdir(self):
        dry = '\n'.join([
            'mkdir -p "/tmp/build/gf-single"',
            'DM_GUEST_FILE=1 DM_GUEST_FILE_DIR="/tmp/build/gf-single" build/t_svc_memory',
            'mkdir -p "/tmp/build/gf-64m"',
            'DM_GUEST_FILE=1 DM_GUEST_FILE_DIR="/tmp/build/gf-64m" DM_GUEST_FILE_CHUNK=64M build/t_svc_memory',
            'mkdir -p "/tmp/build/tmp-save-sync-0"',
            'TMPDIR="/tmp/build/tmp-save-sync-0" build/t_save_sync --shard 0',
        ])
        self.assertEqual(
            H.extract_run_commands(dry),
            [
                'DM_GUEST_FILE=1 DM_GUEST_FILE_DIR="/tmp/build/gf-single" build/t_svc_memory',
                'DM_GUEST_FILE=1 DM_GUEST_FILE_DIR="/tmp/build/gf-64m" DM_GUEST_FILE_CHUNK=64M build/t_svc_memory',
                'TMPDIR="/tmp/build/tmp-save-sync-0" build/t_save_sync --shard 0',
            ],
        )

    def test_partition_separates_timing_serial_and_prioritizes_memory_tests(self):
        cmds = [
            'build/t_language',
            'build/t_pause_stress --seconds 1',
            'build/t_svc_memory',
            'TMPDIR="/x/build" build/t_hid',
            'build/t_audio_spsc',
        ]
        parallel, serial = H.partition_commands(cmds)
        self.assertEqual([c for _, c in serial], ['build/t_pause_stress --seconds 1', 'build/t_audio_spsc'])
        self.assertEqual(parallel[0][1], 'build/t_svc_memory')
        self.assertEqual(len(parallel) + len(serial), len(cmds))

    def test_isolate_command_rewrites_tmpdir_and_guest_file_dir(self):
        cmd = 'DM_GUEST_FILE=1 DM_GUEST_FILE_DIR="/orig/build" TMPDIR="/orig/build" build/t_svc_memory'
        out = H.isolate_command(cmd, Path('/iso/t'), Path('/iso/g'))
        self.assertIn('TMPDIR="/iso/t"', out)
        self.assertIn('DM_GUEST_FILE_DIR="/iso/g"', out)
        self.assertNotIn('/orig/build', out)

    def _make_fake_clang(self, bin_dir: Path) -> None:
        import stat
        import sys
        fake = bin_dir / 'clang'
        fake.write_text(
            f"""#!{sys.executable}
import stat
import sys
from pathlib import Path

args = sys.argv[1:]
out = Path(args[args.index('-o') + 1])
src = Path(args[-1])
out.parent.mkdir(parents=True, exist_ok=True)
out.write_text(src.read_text(encoding='utf-8'), encoding='utf-8')
out.chmod(out.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
""",
            encoding='utf-8',
        )
        fake.chmod(fake.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)

    def test_end_to_end_synthetic_makefile_runs_every_command_with_isolated_dirs(self):
        import os
        from unittest import mock

        with tempfile.TemporaryDirectory(prefix='test-host-runner-') as tmp:
            root = Path(tmp)
            bin_dir = root / 'bin'
            bin_dir.mkdir()
            self._make_fake_clang(bin_dir)
            record = root / 'seen.txt'
            (root / 't_svc_memory.c').write_text(
                f'#!/bin/sh\necho "mem:$TMPDIR:$DM_GUEST_FILE_DIR" >> "{record}"\n',
                encoding='utf-8',
            )
            (root / 't_pause_stress.c').write_text(
                f'#!/bin/sh\necho "pause:$TMPDIR" >> "{record}"\n',
                encoding='utf-8',
            )
            (root / 'Makefile').write_text(
                '\n'.join([
                    '.PHONY: run memory',
                    'build/t_svc_memory: t_svc_memory.c',
                    '\tclang -O1 -o build/t_svc_memory t_svc_memory.c',
                    'build/t_pause_stress: t_pause_stress.c',
                    '\tclang -O1 -o build/t_pause_stress t_pause_stress.c',
                    'memory: build/t_svc_memory',
                    '\tDM_GUEST_FILE=1 DM_GUEST_FILE_DIR="/shared" build/t_svc_memory',
                    '\tDM_GUEST_FILE=1 DM_GUEST_FILE_DIR="/shared" build/t_svc_memory',
                    'run: memory build/t_pause_stress',
                    '\tTMPDIR="/shared" build/t_pause_stress --seconds 1',
                    '',
                ]),
                encoding='utf-8',
            )
            env = dict(os.environ, PATH=f'{bin_dir}{os.pathsep}{os.environ["PATH"]}')
            with mock.patch.dict(os.environ, env, clear=True):
                rc = H.run_host_tests(root, game='010015100B514000', jobs=2)
            self.assertEqual(rc, 0)
            lines = record.read_text(encoding='utf-8').splitlines()
            self.assertEqual(len(lines), 3)
            mem_lines = [line for line in lines if line.startswith('mem:')]
            self.assertEqual(len(mem_lines), 2)
            self.assertEqual(len(set(mem_lines)), 2, 'parallel memory commands must get distinct isolated directories')
            self.assertTrue(all('/shared' not in line for line in lines))

    def test_end_to_end_failing_command_returns_nonzero(self):
        import os
        from unittest import mock

        with tempfile.TemporaryDirectory(prefix='test-host-runner-fail-') as tmp:
            root = Path(tmp)
            bin_dir = root / 'bin'
            bin_dir.mkdir()
            self._make_fake_clang(bin_dir)
            (root / 't_fail.c').write_text('#!/bin/sh\nexit 3\n', encoding='utf-8')
            (root / 't_ok.c').write_text('#!/bin/sh\necho ok\n', encoding='utf-8')
            (root / 'Makefile').write_text(
                '\n'.join([
                    '.PHONY: run',
                    'build/t_fail: t_fail.c',
                    '\tclang -O1 -o build/t_fail t_fail.c',
                    'build/t_ok: t_ok.c',
                    '\tclang -O1 -o build/t_ok t_ok.c',
                    'run: build/t_fail build/t_ok',
                    '\tbuild/t_fail',
                    '\tbuild/t_ok',
                    '',
                ]),
                encoding='utf-8',
            )
            env = dict(os.environ, PATH=f'{bin_dir}{os.pathsep}{os.environ["PATH"]}')
            with mock.patch.dict(os.environ, env, clear=True):
                rc = H.run_host_tests(root, game='010015100B514000', jobs=2)
            self.assertNotEqual(rc, 0)


if __name__ == '__main__':
    unittest.main()
