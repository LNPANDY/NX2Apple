"""tools/patches.py, the library tools/engine.py is built on (LNPANDY/NX2Apple#123, #214): the headers of a patch, `status`, the
chain rule read from the engine's AGENTS.md, and the engine sources that carry the fork's patch list. The series itself is
applied and checked by tools/tests/test_engine.py. No game files, no network."""
import importlib.util, os, shutil, subprocess, sys, tempfile, unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
TOOL = REPO / 'tools/patches.py'
# The engine sources the tests read: engine/, made by `python3 tools/engine.py sync` (LNPANDY/NX2Apple#214)
SRC = REPO / 'engine'
spec = importlib.util.spec_from_file_location('patches_tool', TOOL)
P = importlib.util.module_from_spec(spec); spec.loader.exec_module(P)


def setUpModule():
    if not (SRC / 'AGENTS.md').is_file():
        raise RuntimeError('engine/ is missing: run `python3 tools/engine.py sync` first')


PATCH = """From 0000000000000000000000000000000000000000 Mon Sep 17 00:00:00 2001
From: t <t@example.invalid>
Date: Mon, 5 Oct 2026 10:00:00 +0000
Subject: [PATCH] Make line 2 the fork's

Why: a test.

%s
---
 dm/a.c | 2 +-
 1 file changed, 1 insertion(+), 1 deletion(-)

diff --git a/dm/a.c b/dm/a.c
--- a/dm/a.c
+++ b/dm/a.c
@@ -1 +1 @@
-x
+y
"""
HEADER = 'Upstream-Status: forwarded seedds/nxnative#475\nReason: the fork needs line 2\nIssue: LNPANDY/NX2Apple#1'


class Queue(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix='test-patches-'))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        (self.tmp / 'patches').mkdir()
        self.patch = self.tmp / 'patches/0001-line-2.patch'
        self.patch.write_text(PATCH % HEADER)
        (self.tmp / 'patches/series').write_text('# order\n0001-line-2.patch\n')

    def test_the_headers_are_read(self):
        p, = P.load(self.tmp)
        self.assertEqual((p.kind, p.reason, p.issue, p.files), ('forwarded', 'the fork needs line 2', 'LNPANDY/NX2Apple#1', ['dm/a.c']))
        self.assertEqual(p.problems(), [])

    def test_a_patch_without_a_header_has_problems(self):
        self.patch.write_text(PATCH % HEADER.replace('Reason: the fork needs line 2\n', ''))
        self.assertIn('Reason is missing', P.load(self.tmp)[0].problems())
        self.patch.write_text(PATCH % 'Upstream-Status: forwarded\nReason: r\nIssue: LNPANDY/NX2Apple#1')
        self.assertTrue(any('needs the upstream PR' in m for m in P.load(self.tmp)[0].problems()))

    def test_status_lists_the_patch(self):
        r = subprocess.run([sys.executable, str(TOOL), '--repo', str(self.tmp), 'status'], capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn('forwarded seedds/nxnative#475', r.stdout); self.assertIn('the fork needs line 2', r.stdout)

    def test_a_subject_with_a_non_ascii_character_is_read_as_git_log_prints_it(self):
        # format-patch writes it as RFC 2047 words, split over lines when long: refresh matches commits to patches by this text
        raw = '=?UTF-8?q?Cheats:=20the=20Atmosph=C3=A8re=20cheat=20engin?=\n =?UTF-8?q?e,=20its=20hooks?='
        self.assertEqual(P.Patch.decode_subject(raw), 'Cheats: the Atmosph\u00e8re cheat engine, its hooks')
        self.assertEqual(P.Patch.decode_subject('plain  subject'), 'plain subject')

    def test_the_commands_of_the_committed_tree_are_gone(self):
        r = subprocess.run([sys.executable, str(TOOL), '--repo', str(self.tmp), 'apply'], capture_output=True, text=True)
        self.assertEqual(r.returncode, 2)


def mkgit(cwd, *a):
    env = P.clean_env(GIT_AUTHOR_NAME='t', GIT_AUTHOR_EMAIL='t@example.invalid', GIT_COMMITTER_NAME='t', GIT_COMMITTER_EMAIL='t@example.invalid',
                      GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_SYSTEM=os.devnull)   # no GIT_DIR: a test must never reach the repository that runs it
    r = subprocess.run(['git', '-c', 'commit.gpgsign=false', *a], cwd=cwd, capture_output=True, text=True, env=env)
    if r.returncode: raise AssertionError(f'git {a}: {r.stderr}')
    return r.stdout.strip()


class ApplySeries(unittest.TestCase):
    """apply_series sorts a patch into applied, landed or conflicts (LNPANDY/NX2Apple#322)"""
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix='test-patches-'))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.wt = self.tmp / 'up'; self.wt.mkdir()
        mkgit(self.wt, 'init', '-q', '-b', 'main')
        self.write('a.c', 'a\nb\nc\nd\ne\nf\ng\n')
        mkgit(self.wt, 'add', '-A'); mkgit(self.wt, 'commit', '-q', '-m', 'base')

    def write(self, name, text): (self.wt / name).write_text(text)

    def patch_from(self, text, name):
        """a patch that turns the base a.c into `text`, made on a scratch clone"""
        mk = self.tmp / 'mk'
        shutil.rmtree(mk, True)
        mkgit(self.tmp, 'clone', '-q', str(self.wt), str(mk))
        (mk / 'a.c').write_text(text)
        mkgit(mk, 'commit', '-q', '-am', name)
        f = self.tmp / f'{name}.patch'
        f.write_text(mkgit(mk, 'format-patch', '--zero-commit', '--no-signature', '--stdout', '-1', 'HEAD') + '\n')
        return P.Patch(f)

    def test_a_patch_upstream_already_has_is_landed(self):
        p = self.patch_from('a\nB\nc\nd\ne\nf\ng\n', 'line2')
        self.write('a.c', 'a\nB\nc\nD\ne\nf\ng\n')   # the same change, plus one near it, so the patch does not apply as it is
        mkgit(self.wt, 'commit', '-q', '-am', 'upstream')
        applied, landed, conflicts = P.apply_series(self.wt, [p])
        self.assertEqual(([x.name for x, _ in applied], [x.name for x in landed], conflicts), ([], [p.name], []))

    def test_a_patch_the_three_way_merge_cannot_start_is_a_conflict(self):
        # the context is gone and the blobs of the patch are not in this repository: git has no base to merge with
        p = self.patch_from('a\nB\nc\nd\ne\nf\ng\n', 'line2')
        self.write('a.c', 'x\ny\nz\n')
        mkgit(self.wt, 'commit', '-q', '-am', 'upstream')
        text = '\n'.join('index 1234567..7654321 100644' if l.startswith('index ') else l for l in p.path.read_text().splitlines()) + '\n'
        p.path.write_text(text)
        applied, landed, conflicts = P.apply_series(self.wt, [p])
        self.assertEqual(([x.name for x, _ in applied], [x.name for x in landed]), ([], []))
        self.assertEqual([x.name for x, _ in conflicts], [p.name])
        self.assertIn('Patch failed', conflicts[0][1])


class ChainRule(unittest.TestCase):
    def test_the_chain_paths_come_from_the_engines_agents_md(self):
        g = P.chain_paths(SRC)
        for want in ('dm/gfx/nvn/dmsh_chain.h', 'dm/gfx/tools/dmsh_*', 'dm/gfx/tools/Program.cs', 'dm/gfx/tools/ios_metal.py', 'dm/gfx/tools/dmsh_chain.lock', 'dm/gfx/nvn/dmsh_abi.h'):
            self.assertIn(want, g)

    def test_hits(self):
        self.assertEqual(P.chain_hits(['dm/gfx/tools/dmsh_pull.py', 'dm/a.c', 'dm/gfx/nvn/dmsh_chain.h'], SRC),
                         ['dm/gfx/nvn/dmsh_chain.h', 'dm/gfx/tools/dmsh_pull.py'])


class ForkPatchList(unittest.TestCase):
    def test_the_mac_app_stamps_the_list_into_info_plist(self):
        """pack_app.py's DMForkPatches is dm/fork_patches.txt, comma-separated, and empty without the file"""
        sys.path.insert(0, str(SRC / 'dm/tools'))
        spec = importlib.util.spec_from_file_location('pack_app_under_test', SRC / 'dm/mac/pack_app.py')
        mod = importlib.util.module_from_spec(spec); spec.loader.exec_module(mod)
        self.tmp = Path(tempfile.mkdtemp(prefix='test-patches-')); self.addCleanup(shutil.rmtree, self.tmp, True)
        fake = self.tmp / 'dm/mac'; fake.mkdir(parents=True)
        mod.__file__ = str(fake / 'pack_app.py')
        self.assertEqual(mod.fork_patches(), '')
        (self.tmp / 'dm/fork_patches.txt').write_text('runtime-profile\nbc-cpu-decode\n')
        self.assertEqual(mod.fork_patches(), 'runtime-profile,bc-cpu-decode')
        args = type('A', (), dict(name='G', bundle_id=None, title_id='0100000000000000', version=None, package_version=None, category=None, marker=None, lang=None, settings=None))()
        self.assertEqual(mod.info_plist(args, '26.0', False)['DMForkPatches'], 'runtime-profile,bc-cpu-decode')

    def test_the_first_log_line_and_the_ios_key_are_in_the_sources(self):
        """a read of the sources, not a run: the iOS app and the Mac launcher write the line, project.yml carries the key"""
        self.assertIn('"fork patches: %s\\n"', (SRC / 'dm/ios/Sources/main.m').read_text())
        launcher = (SRC / 'dm/mac/launcher.c').read_text()
        self.assertIn('"fork patches: %s\\n"', launcher)
        self.assertIn('DMForkPatches: ${DM_FORK_PATCHES}', (SRC / 'dm/ios/project.yml').read_text())
        import re
        m = re.search(r'char\s+fork_patches\[(\d+)\]', launcher)
        self.assertIsNotNone(m, 'fork_patches buffer declaration missing in dm/mac/launcher.c')
        buf_size = int(m.group(1))
        joined_len = len(','.join((SRC / 'dm/fork_patches.txt').read_text().splitlines()))
        self.assertGreaterEqual(buf_size, 4096)
        self.assertGreater(buf_size, joined_len + 512)


class EnvSwitchesMerge(unittest.TestCase):
    def test_merge_overlays_fork_rows_onto_engine_table(self):
        self.tmp = Path(tempfile.mkdtemp(prefix='test-env-merge-'))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        root = self.tmp / 'repo'
        eng = self.tmp / 'engine'
        (root / 'patches').mkdir(parents=True)
        (eng / 'docs').mkdir(parents=True)
        (root / 'patches/fork_env_switches.tsv').write_text(
            'name\tclass\tmeaning\n'
            'DM_FORK_ALPHA\thost-interface\talpha description\n'
        )
        (eng / 'docs/env_switches.tsv').write_text(
            'name\tclass\tmeaning\n'
            'DM_UPSTREAM\tdebug\tupstream meaning\n'
        )
        P.merge_env_switches(root, eng)
        lines = (eng / 'docs/env_switches.tsv').read_text().splitlines()
        self.assertEqual(lines, [
            'name\tclass\tmeaning',
            'DM_FORK_ALPHA\thost-interface\talpha description',
            'DM_UPSTREAM\tdebug\tupstream meaning',
        ])


class SettingsDocMerge(unittest.TestCase):
    def test_generated_includes_settings_doc(self):
        self.assertIn('docs/settings.md', {o for o, _ in P.GENERATED})

    def test_merge_appends_fork_settings_idempotently(self):
        self.tmp = Path(tempfile.mkdtemp(prefix='test-settings-merge-'))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        root = self.tmp / 'repo'
        eng = self.tmp / 'engine'
        (root / 'patches').mkdir(parents=True)
        (eng / 'docs').mkdir(parents=True)
        (eng / 'docs/settings.md').write_text('# Settings\n\nUpstream body.\n', encoding='utf-8')
        (root / 'patches/fork_settings.md').write_text('## NX2Apple Fork Settings\n\n### Shader prefetch\n\nDetails.\n', encoding='utf-8')

        P.merge_settings_doc(root, eng)
        first = (eng / 'docs/settings.md').read_text(encoding='utf-8')
        self.assertIn('Upstream body.', first)
        self.assertIn('## NX2Apple Fork Settings', first)
        self.assertIn('### Shader prefetch', first)
        self.assertEqual(first.count(P.FORK_SETTINGS_BEGIN), 1)
        self.assertEqual(first.count(P.FORK_SETTINGS_END), 1)

        P.merge_settings_doc(root, eng)
        second = (eng / 'docs/settings.md').read_text(encoding='utf-8')
        self.assertEqual(first, second)

        (root / 'patches/fork_settings.md').write_text('## NX2Apple Fork Settings\n\n### Mix with other audio\n\nUpdated.\n', encoding='utf-8')
        P.merge_settings_doc(root, eng)
        third = (eng / 'docs/settings.md').read_text(encoding='utf-8')
        self.assertNotIn('### Shader prefetch', third)
        self.assertIn('### Mix with other audio', third)
        self.assertEqual(third.count(P.FORK_SETTINGS_BEGIN), 1)
        self.assertEqual(third.count(P.FORK_SETTINGS_END), 1)


class HostTestRules(unittest.TestCase):
    def test_sdk16_tests_keep_runtime_profile_linkage_after_refresh(self):
        r = subprocess.run(
            ['make', '-n', '-B', 'GAME=010015100B514000', 'build/t_language', 'build/t_shared_font'],
            cwd=SRC / 'dm/host/tests', capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        for name in ('t_language', 't_shared_font'):
            command = next(line for line in r.stdout.splitlines() if f'-o build/{name} ' in line)
            if name == 't_language':
                self.assertIn(f'{name}.c ../game_profile.c', command)
                self.assertIn('-fsanitize=address,undefined', command)
            else:
                self.assertIn(f'{name}.c', command)
        rules = (SRC / 'dm/host/tests/Makefile').read_text().splitlines()
        prerequisites = ' '.join(line for line in rules if line.startswith(('run:', 'run-core:')))
        for name in ('t_language', 't_input_map'):
            self.assertIn(f'$(B)/{name}', prerequisites)
            self.assertIn(f'\t$(B)/{name}', rules)


if __name__ == '__main__':
    unittest.main()
