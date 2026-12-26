"""tools/engine.py on fixture repositories (LNPANDY/NX2Apple#214): sync builds engine/ from the pin and the series, one commit per
patch, and is a no-op while nothing changed; work made in engine/ is never thrown away; export turns it into a patch; offline and
broken cases name the fix; check and bump work on engine/; ripgrep still searches engine/. No network: upstream is a local
repository, reached through NX2APPLE_ENGINE_URL."""
import importlib
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
TOOLS = REPO / 'tools'
SRC = REPO / 'engine'   # made by `python3 tools/engine.py sync`
sys.path.insert(0, str(TOOLS))
E = importlib.import_module('engine')


def setUpModule():
    if not (SRC / 'AGENTS.md').is_file():
        raise RuntimeError('engine/ is missing: run `python3 tools/engine.py sync` first')

BASE_ENV = E.P.clean_env(GIT_AUTHOR_NAME='t', GIT_AUTHOR_EMAIL='t@example.invalid', GIT_COMMITTER_NAME='t', GIT_COMMITTER_EMAIL='t@example.invalid',
                         GIT_CONFIG_GLOBAL='/dev/null', GIT_CONFIG_SYSTEM='/dev/null')   # no GIT_DIR: a test must never reach the repository that runs it

HEADER = 'Upstream-Status: forwarded seedds/nxnative#475\nReason: the fork needs line 2\nIssue: LNPANDY/NX2Apple#1\n'


def git(cwd, *a, check=True):
    r = subprocess.run(['git', '-c', 'commit.gpgsign=false', *a], cwd=cwd, capture_output=True, text=True, env=BASE_ENV, check=False)
    if check and r.returncode: raise AssertionError(f'git {a}: {r.stderr}')
    return r.stdout.strip()


class Fixture(unittest.TestCase):
    """up/: upstream with one commit. repo/: the fork (tools/, .upstream-ref, patches/ with one patch made from a commit on up)."""
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix='test-engine-'))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.up = self.tmp / 'up'; self.up.mkdir()
        git(self.up, 'init', '-q', '-b', 'main')
        self.wu('dm/a.c', 'line1\nline2\nline3\nline4\nline5\nline6\nline7\n')
        self.wu('dm/b.c', 'b1\nb2\n')
        self.wu('.gitignore', 'dm/host/gen/\n')
        shutil.copy(SRC / 'AGENTS.md', self.up / 'AGENTS.md')
        git(self.up, 'add', '-A'); git(self.up, 'commit', '-q', '-m', 'upstream 1')
        self.up1 = git(self.up, 'rev-parse', 'HEAD')
        self.r = self.tmp / 'repo'; self.r.mkdir()
        git(self.r, 'init', '-q', '-b', 'main')
        (self.r / 'tools').mkdir()
        for f in ('engine.py', 'patches.py', 'bump_candidates.py'): shutil.copy(TOOLS / f, self.r / 'tools' / f)
        shutil.copy(REPO / '.ignore', self.r / '.ignore')
        (self.r / '.gitignore').write_text('/engine/\n__pycache__/\n')
        (self.r / '.upstream-ref').write_text(self.up1 + '\n')
        (self.r / 'patches').mkdir()
        self.add_patch('0001-line-2.patch', 'dm/a.c', 'line1\nline2 fork\nline3\nline4\nline5\nline6\nline7\n', 'Make line 2 the fork\'s')
        git(self.r, 'add', '-A'); git(self.r, 'commit', '-q', '-m', 'fork')
        self.env = dict(BASE_ENV, NX2APPLE_ENGINE_URL=str(self.up), PATCHES_TMP=str(self.tmp), NX2APPLE_NO_CANDIDATES='1')
        self.eng = self.r / 'engine'

    def wu(self, path, text, root=None):
        f = (root or self.up) / path; f.parent.mkdir(parents=True, exist_ok=True); f.write_text(text)

    def add_patch(self, name, path, text, subject, header=HEADER, base=None):
        """A patch made on a scratch clone of upstream at base (default: the pin), appended to the series."""
        wt = self.tmp / 'mk'
        shutil.rmtree(wt, True)
        git(self.tmp, 'clone', '-q', str(self.up), str(wt))
        git(wt, 'checkout', '-q', base or self.up1)
        self.wu(path, text, wt)
        git(wt, 'add', '-A'); git(wt, 'commit', '-q', '-m', f'{subject}\n\n{header}')
        patch = git(wt, 'format-patch', '--zero-commit', '--no-signature', '--stdout', '-1', 'HEAD') + '\n'
        (self.r / 'patches' / name).write_text(patch)
        s = self.r / 'patches/series'
        s.write_text((s.read_text() if s.exists() else '# order\n') + name + '\n')

    def tool(self, *a, expect=0, env=None):
        r = subprocess.run([sys.executable, str(self.r / 'tools/engine.py'), *a], cwd=self.r, capture_output=True, text=True, env=env or self.env, check=False)
        if expect is not None: self.assertEqual(r.returncode, expect, r.stdout + r.stderr)
        return r.stdout + r.stderr

    def up_commit(self, path, text, msg):
        self.wu(path, text); git(self.up, 'add', '-A'); git(self.up, 'commit', '-q', '-m', msg)
        return git(self.up, 'rev-parse', 'HEAD')


class EnsureRepo(Fixture):
    """The engine folder a failed first sync leaves behind: empty trees are the Windows case
    (git missing, the failure hit right after mkdir), and a retry must start over instead of
    stopping on the same line forever. A folder with real content still refuses."""

    def test_an_empty_leftover_folder_is_removed_and_the_repo_inited(self):
        (self.eng / 'sub').mkdir(parents=True)          # dirs only: no file anywhere
        E.ensure_repo(self.eng)
        self.assertTrue(E.is_repo(self.eng))
        self.assertTrue((self.eng / '.git').is_dir())

    def test_a_folder_with_a_real_file_still_refuses(self):
        (self.eng / 'sub').mkdir(parents=True)
        (self.eng / 'sub' / 'keep.txt').write_text('data')
        with self.assertRaises(E.Fail):
            E.ensure_repo(self.eng)
        self.assertFalse(E.is_repo(self.eng))
        self.assertTrue((self.eng / 'sub' / 'keep.txt').is_file())   # nothing deleted

    def test_a_real_symlink_is_left_alone(self):
        # macOS/Linux check symlinks out as symlinks; the walk must not treat one as junk
        (self.eng / 'usr/lib').mkdir(parents=True)
        (self.eng / 'usr/lib/libSystem.B.tbd').write_text('--- !tapi-tbd-v3\n')
        (self.eng / 'usr/lib/libSystem.tbd').symlink_to('libSystem.B.tbd')
        with self.assertRaises(E.Fail):
            E.ensure_repo(self.eng)
        self.assertTrue((self.eng / 'usr/lib/libSystem.tbd').is_symlink())



class Sync(Fixture):
    def test_sync_builds_the_pin_plus_one_commit_per_patch_and_the_generated_files(self):
        out = self.tool('sync')
        self.assertIn('ready, 1 patches', out)
        self.assertEqual((self.eng / 'dm/a.c').read_text().splitlines()[1], 'line2 fork')
        log = git(self.eng, 'log', '--format=%s').splitlines()
        self.assertEqual(log, [E.GENERATED_SUBJECT, "Make line 2 the fork's", 'upstream 1'])
        self.assertEqual((self.eng / 'dm/fork_patches.txt').read_text(), 'line-2\n')
        self.assertEqual(git(self.eng, 'rev-parse', '--abbrev-ref', 'HEAD'), 'nx2apple')
        self.assertEqual(git(self.eng, 'status', '--porcelain'), '')

    def test_sync_succeeds_when_global_autocrlf_is_true(self):
        # Windows sets core.autocrlf=true globally; checkout must not write CRLF and make `git am -3` fail on local changes
        env = dict(self.env, GIT_CONFIG_COUNT='1', GIT_CONFIG_KEY_0='core.autocrlf', GIT_CONFIG_VALUE_0='true')
        out = self.tool('sync', env=env)
        self.assertIn('ready, 1 patches', out)
        self.assertEqual(git(self.eng, 'config', '--local', '--get', 'core.autocrlf'), 'false')
        self.assertNotIn(b'\r\n', (self.eng / 'dm/a.c').read_bytes())

    def test_a_second_sync_is_a_no_op_and_quiet_prints_nothing(self):
        self.tool('sync')
        before = git(self.eng, 'rev-parse', 'HEAD')
        self.assertIn('up to date', self.tool('sync'))
        self.assertEqual(self.tool('--quiet', 'sync'), '')
        self.assertEqual(before, git(self.eng, 'rev-parse', 'HEAD'))
        self.tool('stale', expect=0)

    def test_the_outer_repository_does_not_see_engine(self):
        self.tool('sync')
        self.assertEqual(git(self.r, 'status', '--porcelain'), '')

    def test_a_changed_series_or_pin_makes_it_stale_and_sync_rebuilds(self):
        self.tool('sync')
        self.add_patch('0002-b.patch', 'dm/b.c', 'b1\nb2 fork\n', 'Change b2', header=HEADER.replace('#1', '#2'))
        self.assertIn('patches/ changed', self.tool('stale', expect=1))
        self.tool('sync')
        self.assertEqual((self.eng / 'dm/b.c').read_text(), 'b1\nb2 fork\n')
        up2 = self.up_commit('dm/c.c', 'c\n', 'upstream 2')
        (self.r / '.upstream-ref').write_text(up2 + '\n')
        self.assertIn('the pin moved', self.tool('stale', expect=1))
        self.tool('sync')
        self.assertTrue((self.eng / 'dm/c.c').is_file())
        self.assertEqual(git(self.eng, 'log', '--format=%s').splitlines()[-1], 'upstream 2')

    def test_ignored_build_products_survive_a_rebuild(self):
        self.tool('sync')
        self.wu('dm/host/gen/cache.o', 'x', self.eng)
        self.add_patch('0002-b.patch', 'dm/b.c', 'b1\nb2 fork\n', 'Change b2', header=HEADER.replace('#1', '#2'))
        self.tool('sync')
        self.assertTrue((self.eng / 'dm/host/gen/cache.o').is_file())

    def test_a_patch_that_does_not_apply_names_itself_and_its_reason(self):
        self.add_patch('0002-conflict.patch', 'dm/a.c', 'other\n', 'Conflicting', header=HEADER.replace('the fork needs line 2', 'a reason to show'))
        out = self.tool('sync', expect=2)
        self.assertIn('0002-conflict.patch does not apply', out); self.assertIn('a reason to show', out)
        self.assertFalse((self.eng / '.git' / 'rebase-apply').exists())

    def test_offline_names_the_fix_and_a_local_clone_needs_no_network(self):
        offline = dict(self.env, NX2APPLE_ENGINE_URL=str(self.tmp / 'nowhere'))
        out = self.tool('sync', expect=2, env=offline)
        self.assertIn('cannot fetch', out); self.assertIn('unreachable', out); self.assertIn('Check the connection', out)
        self.assertNotIn('--seed', out); self.assertFalse((self.eng / '.git' / 'nx2apple-stamp').exists())
        self.tool('stale', expect=1)
        local = self.tmp / 'local.git'
        git(self.tmp, 'clone', '-q', '--bare', '--depth', '1', 'file://' + str(self.up), str(local))
        out = self.tool('sync', env=dict(self.env, NX2APPLE_ENGINE_URL=str(local)))
        self.assertIn('engine: ready', out)
        self.tool('stale')

    def test_the_seed_option_is_gone(self):
        self.tool('--seed', str(self.tmp), 'sync', expect=2)

    def test_sync_appends_fork_settings_doc_idempotently(self):
        up2 = self.up_commit('docs/settings.md', '# Settings\n\nUpstream settings.\n', 'add settings doc')
        (self.r / '.upstream-ref').write_text(up2 + '\n', encoding='utf-8')
        (self.r / 'patches/fork_settings.md').write_text(
            '## NX2Apple Fork Settings\n\n### Shader prefetch\n\nFork details.\n',
            encoding='utf-8',
        )
        self.tool('sync')
        first = (self.eng / 'docs/settings.md').read_bytes()
        text = first.decode('utf-8')
        self.assertIn('Upstream settings.', text)
        self.assertIn('## NX2Apple Fork Settings', text)
        self.assertIn('### Shader prefetch', text)
        self.assertEqual(text.count(E.P.FORK_SETTINGS_BEGIN), 1)
        self.assertEqual(text.count(E.P.FORK_SETTINGS_END), 1)
        self.assertEqual(git(self.eng, 'status', '--porcelain'), '')

        self.tool('sync', '--force')
        second = (self.eng / 'docs/settings.md').read_bytes()
        self.assertEqual(first, second)
        self.assertEqual(git(self.eng, 'status', '--porcelain'), '')

    def test_sync_regenerates_player_env_h_with_fork_switches(self):
        env_script = (
            '#!/usr/bin/env python3\n'
            'import re, sys\n'
            'from pathlib import Path\n'
            'REPO = Path(__file__).resolve().parents[2]\n'
            'TSV = REPO / "docs/env_switches.tsv"\n'
            'HDR = REPO / "dm/ios/Sources/player_env.h"\n'
            'def build():\n'
            '    reads = sorted(set(re.findall(r"DM_[A-Z0-9_]+", (REPO / "dm/a.c").read_text())))\n'
            '    kept = {}\n'
            '    for l in TSV.read_text().splitlines()[1:]:\n'
            '        f = l.split("\\t")\n'
            '        if len(f) == 3: kept[f[0]] = (f[1], f[2])\n'
            '    rows = ["name\\tclass\\tmeaning\\n"] + [f"{k}\\t{kept[k][0]}\\t{kept[k][1]}\\n" for k in reads]\n'
            '    allowed = [k for k in reads if kept[k][0] in ("player", "path", "switch")]\n'
            '    hdr = "/* allowed: " + ",".join(allowed) + " */\\n"\n'
            '    return "".join(rows), hdr\n'
            'tsv, hdr = build()\n'
            'if "--check" in sys.argv:\n'
            '    sys.exit(0 if TSV.read_text() == tsv and HDR.read_text() == hdr else 1)\n'
            'TSV.write_text(tsv)\n'
            'HDR.parent.mkdir(parents=True, exist_ok=True)\n'
            'HDR.write_text(hdr)\n'
        )
        self.wu('dm/tools/env_switches.py', env_script)
        self.wu('docs/env_switches.tsv', 'name\tclass\tmeaning\nDM_UP_OPT\tplayer\tupstream option\n')
        self.wu('dm/ios/Sources/player_env.h', '/* allowed: DM_UP_OPT */\n')
        up2 = self.up_commit('dm/a.c', 'line1\n/* DM_UP_OPT */\nline3\nline4\nline5\nline6\nline7\n', 'add env_switches tool')
        (self.r / '.upstream-ref').write_text(up2 + '\n', encoding='utf-8')
        (self.r / 'patches/0001-line-2.patch').unlink()
        (self.r / 'patches/series').write_text('# order\n', encoding='utf-8')
        self.add_patch(
            '0001-fork-switches.patch',
            'dm/a.c',
            'line1\n/* DM_UP_OPT DM_FORK_PLAYER_OPT DM_FORK_DIAG_OPT */\nline3\nline4\nline5\nline6\nline7\n',
            'Add fork switches',
            base=up2,
        )
        (self.r / 'patches/fork_env_switches.tsv').write_text(
            'name\tclass\tmeaning\n'
            'DM_FORK_PLAYER_OPT\tplayer\tfork player switch\n'
            'DM_FORK_DIAG_OPT\tdiagnostic\tfork diagnostic switch\n',
            encoding='utf-8',
        )
        self.tool('sync')
        hdr = (self.eng / 'dm/ios/Sources/player_env.h').read_text(encoding='utf-8')
        self.assertIn('DM_UP_OPT', hdr)
        self.assertIn('DM_FORK_PLAYER_OPT', hdr)
        self.assertNotIn('DM_FORK_DIAG_OPT', hdr)
        self.assertEqual(git(self.eng, 'status', '--porcelain'), '')
        out = self.tmp / 'tree-player-env'
        self.tool('tree', '--out', str(out))
        self.assertEqual((out / 'dm/ios/Sources/player_env.h').read_text(encoding='utf-8'), hdr)


class Hook(Fixture):
    def test_the_session_hook_syncs_and_prints_one_line(self):
        out = self.tool('hook')
        self.assertEqual(len(out.strip().splitlines()), 1, out); self.assertIn('synced (engine/ is missing)', out)
        self.assertTrue((self.eng / 'dm/a.c').is_file())
        out = self.tool('hook')
        self.assertEqual(len(out.strip().splitlines()), 1, out); self.assertIn('up to date', out)

    def test_a_failed_sync_never_fails_the_hook(self):
        out = self.tool('hook', expect=0, env=dict(self.env, NX2APPLE_ENGINE_URL=str(self.tmp / 'nowhere')))
        self.assertEqual(len(out.strip().splitlines()), 1, out); self.assertIn('sync failed', out)


class LocalWork(Fixture):
    def commit_in_engine(self, path='dm/b.c', text='b1\nb2 engine\n', msg='Change b2 in engine'):
        self.wu(path, text, self.eng); git(self.eng, 'add', '-A'); git(self.eng, 'commit', '-q', '-m', msg)

    def test_sync_refuses_to_drop_a_commit_and_names_export(self):
        self.tool('sync')
        self.commit_in_engine()
        self.add_patch('0002-b.patch', 'dm/b.c', 'b1\nb2 fork\n', 'Unrelated', header=HEADER.replace('#1', '#2'))
        out = self.tool('sync', expect=2)
        self.assertIn('export', out); self.assertIn('1 commit(s)', out)
        self.assertEqual((self.eng / 'dm/b.c').read_text(), 'b1\nb2 engine\n')

    def conflict_patch(self):
        self.add_patch('0002-conflict.patch', 'dm/a.c', 'other\n', 'Conflicting')

    def fix_series(self):
        (self.r / 'patches/0002-conflict.patch').unlink()
        (self.r / 'patches/series').write_text('# order\n0001-line-2.patch\n')
        self.add_patch('0002-b.patch', 'dm/b.c', 'b1\nb2 fork\n', 'Fine', header=HEADER.replace('#1', '#2'))

    def test_a_failed_sync_leaves_engine_as_it_was_and_the_next_sync_needs_no_force(self):
        self.tool('sync')
        before, stamp = git(self.eng, 'rev-parse', 'HEAD'), (self.eng / '.git/nx2apple-stamp').read_text()
        self.conflict_patch()
        self.assertIn('does not apply', self.tool('sync', expect=2))
        self.assertEqual(git(self.eng, 'rev-parse', 'HEAD'), before)
        self.assertEqual((self.eng / '.git/nx2apple-stamp').read_text(), stamp)
        self.assertEqual(git(self.eng, 'status', '--porcelain'), '')
        self.fix_series()
        self.assertIn('engine: ready', self.tool('sync'))
        self.assertEqual((self.eng / 'dm/b.c').read_text(), 'b1\nb2 fork\n')

    def test_a_failed_first_sync_does_not_block_the_next(self):
        self.conflict_patch()
        self.tool('sync', expect=2)
        self.fix_series()
        self.assertIn('engine: ready', self.tool('sync'))

    def test_a_failed_sync_keeps_a_branch_the_user_was_on(self):
        self.tool('sync')
        git(self.eng, 'checkout', '-q', '-b', 'mine')
        self.conflict_patch()
        self.tool('sync', '--force', expect=2)
        self.assertEqual(git(self.eng, 'rev-parse', '--abbrev-ref', 'HEAD'), 'mine')

    def stuck(self):
        """What an older sync left after a conflict: the pin plus the patches that applied, committed by `git am`, with the old stamp."""
        self.tool('sync')
        git(self.eng, 'checkout', '-q', '--force', '-B', 'nx2apple', self.up1)
        env = {k: v for k, v in BASE_ENV.items() if not k.startswith('GIT_COMMITTER')}   # the committer comes from -c, as in patches.am
        subprocess.run(['git', '-c', 'user.name=patches.py', '-c', 'user.email=patches@localhost', '-c', 'commit.gpgsign=false', 'am', '-3', '--quiet',
                        str(self.r / 'patches/0001-line-2.patch')], cwd=self.eng, env=env, check=True)
        self.assertNotEqual(git(self.eng, 'rev-parse', 'HEAD'), (self.eng / '.git/nx2apple-stamp').read_text().split('head ')[1].strip())

    def test_commits_that_a_failed_older_sync_left_are_not_work(self):
        self.stuck()
        self.assertIn('engine: ready', self.tool('sync'))

    def test_a_real_commit_on_top_of_what_a_failed_sync_left_is_still_work(self):
        self.stuck()
        self.commit_in_engine()
        self.assertIn('commit(s) after the last sync', self.tool('sync', expect=2))
        self.assertEqual((self.eng / 'dm/b.c').read_text(), 'b1\nb2 engine\n')

    def test_sync_refuses_to_drop_an_uncommitted_change(self):
        self.tool('sync')
        self.wu('dm/b.c', 'dirty\n', self.eng)
        self.add_patch('0002-b.patch', 'dm/b.c', 'b1\nb2 fork\n', 'Unrelated', header=HEADER.replace('#1', '#2'))
        self.assertIn('changed or new file', self.tool('sync', expect=2))

    def test_force_keeps_the_work_on_a_backup_branch(self):
        self.tool('sync')
        self.commit_in_engine()
        out = self.tool('sync', '--force')
        self.assertIn('nx2apple-backup-', out)
        branch = next(b.strip() for b in git(self.eng, 'branch', '--format=%(refname:short)').splitlines() if b.startswith('nx2apple-backup-'))
        self.assertEqual(git(self.eng, 'log', '-1', '--format=%s', branch), 'Change b2 in engine')
        self.assertEqual((self.eng / 'dm/b.c').read_text(), 'b1\nb2\n')

    def test_export_writes_the_header_and_the_next_sync_rebuilds_with_it(self):
        self.tool('sync')
        self.commit_in_engine()
        out = self.tool('export', '--reason', 'r', '--issue', 'LNPANDY/NX2Apple#9')
        self.assertIn('wrote patches/0002-change-b2-in-engine.patch', out)
        text = (self.r / 'patches/0002-change-b2-in-engine.patch').read_text()
        for k in ('Upstream-Status: pending', 'Reason: r', 'Issue: LNPANDY/NX2Apple#9', 'Subject: [PATCH] Change b2 in engine'): self.assertIn(k, text)
        self.assertNotIn('fork_patches.txt', text)
        self.assertIn('0002-change-b2-in-engine.patch', (self.r / 'patches/series').read_text())
        self.tool('sync')
        self.assertEqual((self.eng / 'dm/b.c').read_text(), 'b1\nb2 engine\n')
        self.assertEqual((self.eng / 'dm/fork_patches.txt').read_text(), 'line-2\nchange-b2-in-engine\n')
        self.assertIn('ok.', self.tool('check'))

    def test_export_refuses_the_shader_chain(self):
        self.tool('sync')
        self.commit_in_engine('dm/gfx/nvn/dmsh_chain.h', 'x\n', 'Touch the chain')
        out = self.tool('export', expect=2)
        self.assertIn('shader chain', out)
        self.assertFalse((self.r / 'patches/0002-touch-the-chain.patch').exists())

    def test_export_excludes_settings_md(self):
        self.tool('sync')
        self.wu('dm/b.c', 'b1\nb2 engine\n', self.eng)
        self.wu('docs/settings.md', '# Settings\n\nLocal doc edit.\n', self.eng)
        git(self.eng, 'add', '-A')
        git(self.eng, 'commit', '-q', '-m', 'Change b2 and settings doc')
        out = self.tool('export', '--reason', 'r', '--issue', 'LNPANDY/NX2Apple#9')
        self.assertIn('wrote patches/0002-change-b2-and-settings-doc.patch', out)
        text = (self.r / 'patches/0002-change-b2-and-settings-doc.patch').read_text(encoding='utf-8')
        self.assertIn('dm/b.c', text)
        self.assertNotIn('docs/settings.md', text)

    def test_export_excludes_player_env_h(self):
        self.tool('sync')
        self.wu('dm/b.c', 'b1\nb2 engine\n', self.eng)
        self.wu('dm/ios/Sources/player_env.h', '/* regenerated */\n', self.eng)
        git(self.eng, 'add', '-A')
        git(self.eng, 'commit', '-q', '-m', 'Change b2 and player env header')
        out = self.tool('export', '--reason', 'r', '--issue', 'LNPANDY/NX2Apple#9')
        self.assertIn('wrote patches/0002-change-b2-and-player-env-header.patch', out)
        text = (self.r / 'patches/0002-change-b2-and-player-env-header.patch').read_text(encoding='utf-8')
        self.assertIn('dm/b.c', text)
        self.assertNotIn('dm/ios/Sources/player_env.h', text)


class CheckAndBump(Fixture):
    def test_check_passes_and_rejects_an_incomplete_header(self):
        self.assertIn('apply cleanly', self.tool('check'))
        self.add_patch('0002-b.patch', 'dm/b.c', 'b1\nb2 fork\n', 'No header', header='Upstream-Status: pending\n')
        out = self.tool('check', expect=1)
        self.assertIn('0002-b.patch: Reason is missing', out)

    def test_check_has_no_tree_comparison_any_more(self):
        self.assertIn('unrecognized arguments: --tree', self.tool('check', '--tree', expect=2))

    def test_check_rejects_a_patch_that_touches_the_shader_chain(self):
        self.add_patch('0002-chain.patch', 'dm/gfx/tools/dmsh_pull.py', 'x\n', 'Chain tool', header='Upstream-Status: pending\nReason: r\nIssue: LNPANDY/NX2Apple#4\n')
        out = self.tool('check', expect=1)
        self.assertIn('0002-chain.patch', out); self.assertIn('dm/gfx/tools/dmsh_pull.py', out); self.assertIn('shader chain', out)

    def test_check_rejects_a_patch_that_carries_a_generated_file(self):
        self.add_patch('0002-index.patch', 'docs/agents/game-patches.md', 'hand edit\n', 'Edit the index', header='Upstream-Status: fork-only\nReason: r\nIssue: LNPANDY/NX2Apple#1\n')
        out = self.tool('check', expect=1)
        self.assertIn('0002-index.patch', out); self.assertIn('generated', out)

    def test_check_rejects_a_patch_that_carries_env_switches_tsv(self):
        self.add_patch('0002-switches.patch', 'docs/env_switches.tsv', 'DM_X\tdebug\tdm/a.c\tx\n', 'Edit env switches', header='Upstream-Status: fork-only\nReason: r\nIssue: LNPANDY/NX2Apple#1\n')
        out = self.tool('check', expect=1)
        self.assertIn('0002-switches.patch', out); self.assertIn('docs/env_switches.tsv', out); self.assertIn('generated', out)

    def test_check_rejects_a_patch_that_carries_settings_md(self):
        self.add_patch('0002-settings.patch', 'docs/settings.md', '# Settings\n\nhand edit\n', 'Edit settings doc', header='Upstream-Status: fork-only\nReason: r\nIssue: LNPANDY/NX2Apple#1\n')
        out = self.tool('check', expect=1)
        self.assertIn('0002-settings.patch', out)
        self.assertIn('docs/settings.md', out)
        self.assertIn('generated', out)

    def test_check_rejects_a_patch_that_carries_player_env_h(self):
        self.add_patch('0002-player-env.patch', 'dm/ios/Sources/player_env.h', '/* hand edit */\n', 'Edit player env', header='Upstream-Status: fork-only\nReason: r\nIssue: LNPANDY/NX2Apple#1\n')
        out = self.tool('check', expect=1)
        self.assertIn('0002-player-env.patch', out)
        self.assertIn('dm/ios/Sources/player_env.h', out)
        self.assertIn('generated', out)

    def test_bump_drops_a_patch_upstream_took_and_moves_the_pin(self):
        self.tool('sync')
        up2 = self.up_commit('dm/a.c', 'line1\nline2 fork\nline3\nline4\nline5\nline6\nline7\n', 'upstream takes line 2')
        self.assertIn('landed upstream, dropped (1): line-2', self.tool('bump', '--dry', '--to', up2))
        self.assertEqual((self.r / '.upstream-ref').read_text().strip(), self.up1)
        self.tool('bump', '--to', 'main')
        self.assertEqual((self.r / '.upstream-ref').read_text().strip(), up2)
        self.assertFalse((self.r / 'patches/0001-line-2.patch').exists())
        self.tool('sync')
        self.assertEqual((self.eng / 'dm/fork_patches.txt').read_text(), '')

    def test_bump_ends_with_the_candidate_list_also_when_it_cannot_be_made(self):
        # LNPANDY/NX2Apple#464: the sync workflow cuts the pull request's table from the line `## Candidate commits` on. The lookup is off here
        # (no network in tests), so the section says why; the exit code stays 0.
        self.tool('sync')
        up2 = self.up_commit('dm/b.c', 'b1\nb2\nb3\n', 'upstream 2')
        for args in (('bump', '--dry', '--to', up2), ('bump', '--to', up2)):
            out = self.tool(*args)
            self.assertIn('\n## Candidate commits\n', out)
            self.assertIn('Not made: NX2APPLE_NO_CANDIDATES is set', out.split('## Candidate commits', 1)[1])
        out = self.tool('candidates', '--from', self.up1, '--to', up2)
        self.assertTrue(out.startswith('## Candidate commits'))


class Relink(Fixture):
    """The pages that link into seedds/nxnative (the engine's docs and images) follow the pin."""
    OLD = 'b' * 40

    def pages(self, sha):
        (self.r / 'README.md').write_text(f'[a](https://github.com/seedds/nxnative/blob/{sha}/docs/a.md) <img src="https://raw.githubusercontent.com/seedds/nxnative/{sha}/docs/images/x.jpg"> https://github.com/seedds/nxnative/issues\n')
        (self.r / 'CHANGELOG.md').write_text(f'history https://github.com/seedds/nxnative/blob/{sha}/docs/a.md\n')

    def test_check_names_a_page_that_links_to_another_commit_and_relink_fixes_it(self):
        self.pages(self.OLD)
        out = self.tool('check', expect=1)
        self.assertIn('README.md', out); self.assertIn('relink', out); self.assertNotIn('CHANGELOG.md', out)
        self.assertIn('README.md', self.tool('relink'))
        text = (self.r / 'README.md').read_text()
        self.assertEqual(text.count(self.up1), 2); self.assertIn('seedds/nxnative/issues', text)
        self.assertIn(self.OLD, (self.r / 'CHANGELOG.md').read_text())   # the history is left as it was
        self.assertIn('apply cleanly', self.tool('check'))
        self.assertIn('already current', self.tool('relink'))

    def test_a_bump_moves_the_links_with_the_pin(self):
        self.pages(self.up1)
        up2 = self.up_commit('dm/b.c', 'b1\nb2\nb3\n', 'upstream moves')
        self.assertIn('README.md', self.tool('bump', '--to', up2))
        self.assertIn(f'blob/{up2}/docs/a.md', (self.r / 'README.md').read_text())


class Search(unittest.TestCase):
    def test_the_repository_ignores_engine_for_git_but_not_for_ripgrep(self):
        self.assertIn('/engine/', (REPO / '.gitignore').read_text().splitlines())
        self.assertIn('!/engine/', (REPO / '.ignore').read_text().splitlines())

    @unittest.skipUnless(shutil.which('rg'), 'ripgrep is not installed')
    def test_a_search_from_the_root_finds_a_file_under_engine(self):
        tmp = Path(tempfile.mkdtemp(prefix='test-engine-rg-'))
        self.addCleanup(shutil.rmtree, tmp, True)
        git(tmp, 'init', '-q')
        shutil.copy(REPO / '.gitignore', tmp / '.gitignore'); shutil.copy(REPO / '.ignore', tmp / '.ignore')
        (tmp / 'engine/dm').mkdir(parents=True); (tmp / 'engine/dm/needle.c').write_text('engine_needle_7f3\n')
        self.assertEqual(git(tmp, 'status', '--porcelain', '--untracked-files=all').count('engine/'), 0)
        # the root named explicitly and stdin closed: with a pipe on stdin and no path, rg searches stdin (CI runners have one)
        r = subprocess.run(['rg', '-l', 'engine_needle_7f3', '.'], cwd=tmp, capture_output=True, text=True, check=False, stdin=subprocess.DEVNULL)
        self.assertEqual(r.stdout.strip(), './engine/dm/needle.c', r.stderr)


class Tree(Fixture):
    """The engine tree for players: engine/ at its last sync, no git, with the identity and a zip that is the same every time."""
    def make(self, name='out', zipname=None):
        out = self.tmp / name
        args = ['tree', '--out', str(out)] + (['--zip', str(self.tmp / zipname)] if zipname else [])
        return out, self.tool(*args)

    def test_the_tree_is_the_patched_engine_without_git_and_names_its_identity(self):
        self.tool('sync')
        out, said = self.make()
        self.assertEqual((out / 'dm/a.c').read_text(), 'line1\nline2 fork\nline3\nline4\nline5\nline6\nline7\n')   # the patch is in
        self.assertEqual((out / '.upstream-ref').read_text(), self.up1 + '\n')
        eid = (out / '.engine-id').read_text().strip()
        self.assertEqual(eid, self.up1 + '-' + E.stamp_key(self.r)[:12])
        self.assertRegex(eid, r'^[0-9a-f]{40}-[0-9a-f]{12}$')
        self.assertEqual(eid, E.engine_id(self.r)); self.assertIn(eid, said)
        self.assertIn('line-2', (out / 'dm/fork_patches.txt').read_text())
        self.assertTrue((out / 'AGENTS.md').is_file())
        manifest = out / '.engine-files'
        self.assertTrue(manifest.is_file())
        raw = manifest.read_bytes()
        self.assertNotIn(b'\r\n', raw)
        entries = raw.decode('utf-8').splitlines()
        self.assertEqual(entries, sorted(entries))
        self.assertIn('.engine-id', entries)
        self.assertIn('.upstream-ref', entries)
        self.assertIn('dm/a.c', entries)
        self.assertIn('dm/fork_patches.txt', entries)
        self.assertNotIn('.engine-files', entries)
        self.assertFalse((out / '.git').exists()); self.assertFalse((out / '.gitignore').exists())   # no history, no repository files
        self.assertFalse((out / 'tools').exists()); self.assertFalse((out / 'patches').exists())    # nothing of the fork

    def test_tree_manifest_updates_after_adding_bundled_windows_tools(self):
        self.tool('sync')
        out, _ = self.make()
        exe = out / 'dm/tools/nx_extract_bin/nx_extract.exe'
        exe.parent.mkdir(parents=True, exist_ok=True)
        exe.write_bytes(b'MZ')
        spv = out / 'dm/gfx/tools/spirv_cross_bin/spirv-cross.exe'
        spv.parent.mkdir(parents=True, exist_ok=True)
        spv.write_bytes(b'MZ')
        said = self.tool('tree-manifest', '--out', str(out))
        self.assertIn('entries', said)
        entries = (out / '.engine-files').read_text(encoding='utf-8').splitlines()
        self.assertIn('dm/tools/nx_extract_bin/nx_extract.exe', entries)
        self.assertIn('dm/gfx/tools/spirv_cross_bin/spirv-cross.exe', entries)
        self.assertNotIn('.engine-files', entries)
        not_tree = self.tmp / 'not-a-tree'
        not_tree.mkdir()
        self.tool('tree-manifest', '--out', str(not_tree), expect=2)

    def test_a_series_change_without_a_pin_move_changes_the_identity(self):
        self.tool('sync'); out, _ = self.make('one')
        self.add_patch('0002-b.patch', 'dm/b.c', 'b1\nb2 fork\n', 'Change b2', header=HEADER.replace('#1', '#2'))
        self.tool('sync'); out2, _ = self.make('two')
        a, b = (out / '.engine-id').read_text().strip(), (out2 / '.engine-id').read_text().strip()
        self.assertEqual(a[:40], b[:40]); self.assertNotEqual(a, b)

    def test_the_zip_is_deterministic_and_unpacks_to_the_tree(self):
        import hashlib, time, zipfile
        self.tool('sync')
        out, _ = self.make('one', 'one.zip')
        time.sleep(1.1)                                    # other modification times, same bytes
        for f in out.rglob('*'): os.utime(f, (time.time(), time.time()))
        out2, _ = self.make('two', 'two.zip')
        h = lambda n: hashlib.sha256((self.tmp / n).read_bytes()).hexdigest()
        self.assertEqual(h('one.zip'), h('two.zip'))
        with zipfile.ZipFile(self.tmp / 'one.zip') as z:
            names = z.namelist()
            self.assertEqual(names, sorted(names)); self.assertIn('.engine-id', names); self.assertIn('.upstream-date', names); self.assertIn('dm/a.c', names)
            self.assertEqual({i.date_time for i in z.infolist()}, {E.ZIP_TIME})
            self.assertEqual(z.read('.engine-id').decode(), (out / '.engine-id').read_text())
            self.assertEqual(z.read('.upstream-date').decode(), (out / '.upstream-date').read_text())

    def test_the_tree_records_the_pins_utc_commit_date(self):
        import datetime
        self.tool('sync')
        out, _ = self.make()
        ts = int(git(self.eng, 'log', '-1', '--format=%ct', self.up1))
        expected = datetime.datetime.fromtimestamp(ts, datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
        text = (out / '.upstream-date').read_text(encoding='utf-8').strip()
        self.assertRegex(text, r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$')
        self.assertEqual(text, expected)

    def test_executable_bits_and_symlinks_survive(self):
        import stat, zipfile
        self.wu('dm/run.sh', '#!/bin/sh\n'); os.chmod(self.up / 'dm/run.sh', 0o755)
        os.symlink('a.c', self.up / 'dm/link.c')
        up2 = self.up_commit('dm/c.c', 'c\n', 'upstream 2')
        (self.r / '.upstream-ref').write_text(up2 + '\n')
        self.tool('sync'); out, _ = self.make('out', 'e.zip')
        self.assertTrue(os.access(out / 'dm/run.sh', os.X_OK)); self.assertFalse(os.access(out / 'dm/a.c', os.X_OK))
        self.assertTrue((out / 'dm/link.c').is_symlink())
        with zipfile.ZipFile(self.tmp / 'e.zip') as z:
            self.assertEqual(stat.S_IMODE(z.getinfo('dm/run.sh').external_attr >> 16), 0o755)
            self.assertTrue(stat.S_ISLNK(z.getinfo('dm/link.c').external_attr >> 16))

    def test_a_stale_or_dirty_engine_makes_no_tree(self):
        self.tool('tree', '--out', str(self.tmp / 'o'), expect=2)           # no engine/ at all
        self.tool('sync')
        self.add_patch('0002-b.patch', 'dm/b.c', 'b1\nb2 fork\n', 'Change b2', header=HEADER.replace('#1', '#2'))
        self.assertIn('not a current sync', self.tool('tree', '--out', str(self.tmp / 'o'), expect=2))
        self.tool('sync')
        (self.eng / 'dm/a.c').write_text('local edit\n')
        self.assertIn('changes the release must not carry', self.tool('tree', '--out', str(self.tmp / 'o'), expect=2))
        self.assertFalse((self.tmp / 'o/.engine-id').exists())

    def test_it_will_not_empty_a_folder_that_is_not_an_earlier_tree(self):
        self.tool('sync')
        keep = self.tmp / 'precious'; keep.mkdir(); (keep / 'x').write_text('mine')
        self.assertIn('not an engine tree', self.tool('tree', '--out', str(keep), expect=2))
        self.assertEqual((keep / 'x').read_text(), 'mine')
        self.make('again'); self.make('again')                              # an earlier tree is replaced


class StampKey(Fixture):
    def test_the_qt_front_end_computes_the_same_key(self):
        sys.path.insert(0, str(REPO / 'frontend-qt'))
        qt_engine = importlib.import_module('nspb_qt.engine')
        self.tool('sync')
        self.assertEqual(qt_engine.stamp_key(self.r), E.stamp_key(self.r))
        self.assertEqual(qt_engine.engine_root(str(self.r)), str(self.eng))
        (self.r / 'patches/fork_env_switches.tsv').write_text('# name\tclass\twhere\tmeaning\nDM_TEST_SW\tdebug\tdm/a.c\ttest\n')
        self.assertEqual(qt_engine.stamp_key(self.r), E.stamp_key(self.r))
        self.assertTrue(qt_engine.is_stale(str(self.r)))
        self.assertIn('patches/ changed', self.tool('stale', expect=1))
        self.tool('sync')
        self.assertFalse(qt_engine.is_stale(str(self.r)))
        self.add_patch('0002-b.patch', 'dm/b.c', 'b1\nb2 fork\n', 'Change b2', header=HEADER.replace('#1', '#2'))
        self.assertTrue(qt_engine.is_stale(str(self.r)))

    def test_crlf_patch_and_switches_produce_same_stamp_key_and_engine_id(self):
        sys.path.insert(0, str(REPO / 'frontend-qt'))
        qt_engine = importlib.import_module('nspb_qt.engine')
        sw = self.r / 'patches/fork_env_switches.tsv'
        sw.write_bytes(b'name\tclass\tmeaning\nDM_TEST_SW\tdebug\ttest\n')

        lf_key = E.stamp_key(self.r)
        lf_eid = E.engine_id(self.r)
        self.assertEqual(qt_engine.stamp_key(self.r), lf_key)

        for rel in ('.upstream-ref', 'patches/series', 'patches/0001-line-2.patch', 'patches/fork_env_switches.tsv'):
            p = self.r / rel
            raw = p.read_bytes().replace(b'\r\n', b'\n')
            p.write_bytes(raw.replace(b'\n', b'\r\n'))
            self.assertIn(b'\r\n', p.read_bytes())

        self.assertEqual(E.stamp_key(self.r), lf_key)
        self.assertEqual(E.engine_id(self.r), lf_eid)
        self.assertEqual(qt_engine.stamp_key(self.r), lf_key)

        self.tool('sync')
        self.assertFalse(qt_engine.is_stale(str(self.r)))
        out = self.tmp / 'tree-crlf'
        self.tool('tree', '--out', str(out))
        self.assertEqual((out / '.engine-id').read_bytes(), (lf_eid + '\n').encode('utf-8'))

    def test_build_qt_workflow_disables_autocrlf_before_checkout(self):
        wf = (REPO / '.github' / 'workflows' / 'build-qt.yml').read_text(encoding='utf-8')
        win_part = wf.split('runs-on: windows-latest', 1)[1]
        cfg_pos = win_part.find('core.autocrlf false')
        co_pos = win_part.find('actions/checkout@')
        self.assertGreater(cfg_pos, -1, 'build-qt.yml Windows job must disable core.autocrlf')
        self.assertGreater(co_pos, cfg_pos, 'core.autocrlf false must run before actions/checkout')


if __name__ == '__main__':
    unittest.main()
