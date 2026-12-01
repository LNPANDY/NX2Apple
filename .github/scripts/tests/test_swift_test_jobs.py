"""Run the Swift CI steps with a plain bash runner so failures never depend on runner defaults."""
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tempfile
import unittest

SCRIPTS_DIR = Path(__file__).resolve().parents[1]
WORKFLOW = Path(__file__).resolve().parents[2] / 'workflows/tests.yml'
BUILD_APP_WORKFLOW = Path(__file__).resolve().parents[2] / 'workflows/build-mac-app.yml'
STEPS = (
    ('launcher', 'Release build', 'frontend', 'launcher-build.log'),
    ('launcher', 'Tests', 'frontend', 'launcher-tests.log'),
    ('engine-checks', 'iOS shell package (frontend-ios, swift test)', 'frontend-ios', 'shell-package-tests.log'),
)


def step_script(job, name):
    lines = WORKFLOW.read_text().splitlines()
    start = lines.index(f'  {job}:') + 1
    end = next((i for i in range(start, len(lines)) if re.match(r'  [a-z][a-z-]*:', lines[i])), len(lines))
    step = lines.index(f'      - name: {name}', start, end)
    body = lines.index('        run: |', step, end) + 1
    stop = next((i for i in range(body, end) if lines[i] and not lines[i].startswith('          ')), end)
    return '\n'.join(line[10:] for line in lines[body:stop])


def make_fake_swift(bin_dir: Path, swift_status: int) -> None:
    fake = bin_dir / 'swift'
    fake.write_text(
        f"""#!{sys.executable}
import re
import sys

args = sys.argv[1:]
print('synthetic swift ' + ' '.join(args))
if '--list-tests' in args:
    print('NXCoreTests.SyntheticTests/testPass')
    sys.exit(0)
if '--filter' in args:
    pat = re.compile(args[args.index('--filter') + 1])
    if pat.search('NXCoreTests.SyntheticTests/testPass'):
        status = 'failed' if {swift_status} else 'passed'
        print(f"Test Case '-[NXCoreTests.SyntheticTests testPass]' {{status}} (0.01 seconds).")
        print(f"Test Suite 'Selected tests' {{status}} at 2026-12-01 00:00:00.000.")
        print(f"\\t Executed 1 test, with {{1 if {swift_status} else 0}} failures (0 unexpected) in 0.01 (0.01) seconds")
    sys.exit({swift_status})
sys.exit({swift_status})
""",
        encoding='utf-8',
    )
    fake.chmod(fake.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


class SwiftTestJobs(unittest.TestCase):
    def run_step(self, step, swift_status, broken_log=False):
        job, name, directory, log_name = step
        with tempfile.TemporaryDirectory(prefix='nx-swift-ci-') as folder:
            root = Path(folder)
            cwd = root / directory
            cwd.mkdir()
            (root / '.github').mkdir()
            (root / '.github/scripts').symlink_to(SCRIPTS_DIR)
            bin_dir = root / 'bin'
            bin_dir.mkdir()
            make_fake_swift(bin_dir, swift_status)
            if broken_log:
                (root / 'logs' / log_name).mkdir(parents=True)
            # Exercise the real workflow body without installing Swift or inheriting pipefail.
            env = {key: value for key, value in os.environ.items() if key not in ('SHELLOPTS', 'BASHOPTS', 'BASH_ENV')}
            env['BASH_ENV'] = '/dev/null'
            env['PATH'] = str(bin_dir) + os.pathsep + env.get('PATH', '/usr/bin:/bin')
            result = subprocess.run(['/bin/bash', '-e', '-c', step_script(job, name)],
                                    cwd=cwd, env=env, capture_output=True, text=True)
            log = root / 'logs' / log_name
            return result, log.read_text() if log.is_file() else None

    def test_a_swift_failure_fails_each_step_and_keeps_the_log(self):
        for step in STEPS:
            with self.subTest(step=step[:2]):
                result, log = self.run_step(step, 7)
                self.assertEqual(result.returncode, 7, result.stdout + result.stderr)
                self.assertIn('synthetic swift', log)

    def test_successful_swift_commands_succeed_and_keep_the_log(self):
        for step in STEPS:
            with self.subTest(step=step[:2]):
                result, log = self.run_step(step, 0)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn('synthetic swift', log)

    def test_a_log_write_failure_fails_each_step(self):
        for step in STEPS:
            with self.subTest(step=step[:2]):
                result, _ = self.run_step(step, 0, broken_log=True)
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_changes_skips_mac_launcher_for_qt_l10n_and_frontend_docs_only_prs(self):
        script = step_script('changes', 'Which areas changed')
        with tempfile.TemporaryDirectory(prefix='nx-changes-ci-') as folder:
            out_file = Path(folder) / 'out'
            for files, want_engine, want_launcher in (
                ('frontend-qt/nspb_qt/sheets.py\nfrontend/l10n/zh.json', 'false', 'false'),
                ('frontend/README.md\nfrontend/ARCHITECTURE.md', 'false', 'false'),
                ('frontend/tools/notes.md', 'false', 'true'),
                ('frontend/Sources/NX2Apple/DesignGallery/COVERAGE.md', 'false', 'true'),
                ('frontend/Sources/NXApp/LauncherView.swift', 'false', 'true'),
                ('.github/scripts/run_swift_tests_sharded.py', 'false', 'true'),
                ('.github/scripts/build_gfx_tests_ci.py', 'true', 'false'),
                ('.github/scripts/run_host_tests_ci.py', 'true', 'false'),
                ('patches/0001-x.patch', 'true', 'true'),
                ('README.md', 'false', 'false'),
            ):
                out_file.write_text('')
                fake_gh = f'gh() {{ printf "%s\\n" "{files}"; }}\n'
                env = {
                    'PATH': os.environ.get('PATH', '/usr/bin:/bin'),
                    'EVENT': 'pull_request',
                    'REPO': 'LNPANDY/NX2Apple',
                    'DEFAULT_BRANCH': 'main',
                    'HEAD_SHA': 'deadbeef',
                    'GITHUB_OUTPUT': str(out_file),
                }
                res = subprocess.run(['/bin/bash', '-e', '-c', fake_gh + script], env=env, capture_output=True, text=True)
                self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
                outputs = dict(line.split('=', 1) for line in out_file.read_text().splitlines() if '=' in line)
                self.assertEqual(outputs.get('engine'), want_engine, files)
                self.assertEqual(outputs.get('launcher'), want_launcher, files)

    def test_ready_for_review_removed_and_release_tags_stay_uncached_with_legacy_zips(self):
        for wf_path in (WORKFLOW, BUILD_APP_WORKFLOW):
            non_comment = '\n'.join(
                line for line in wf_path.read_text(encoding='utf-8').splitlines()
                if not line.lstrip().startswith('#')
            )
            self.assertNotIn('ready_for_review', non_comment, wf_path.name)
            self.assertIn('types: [opened, synchronize, reopened]', non_comment, wf_path.name)
        build_wf = BUILD_APP_WORKFLOW.read_text(encoding='utf-8')
        self.assertIn("if: ${{ !startsWith(github.ref, 'refs/tags/') }}", build_wf)
        self.assertIn('if [ "$KIND" = "rc" ] || [ "$KIND" = "final" ]; then', build_wf)


if __name__ == '__main__':
    unittest.main()
