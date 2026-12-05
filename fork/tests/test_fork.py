import json
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
import unittest.mock
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'fork'))
import rewrite  # noqa: E402
import sync  # noqa: E402

FORK = rewrite.load()


def git(cwd, *args):
    return subprocess.run(['git', *args], cwd=cwd, capture_output=True, text=True, check=True).stdout.strip()


class Rules(unittest.TestCase):
    def test_replace_turns_upstream_text_into_ours_once(self):
        rule = rewrite.Replace('a', 'old', 'new')
        self.assertEqual(rule.apply('x old y'), 'x new y')
        self.assertEqual(rule.apply('x new y'), 'x new y')

    def test_a_rule_that_adds_to_upstream_text_adds_once(self):
        rule = rewrite.Replace('a', 'top\n', 'top\nmore\n')
        once = rule.apply('top\nrest')
        self.assertEqual(rule.apply(once), 'top\nmore\nrest')

    def test_a_rule_that_matches_neither_text_is_stale(self):
        with self.assertRaises(rewrite.Stale):
            rewrite.Replace('a', 'old', 'new').apply('something else')
        with self.assertRaises(rewrite.Stale):
            rewrite.Replace('a', 'old', 'new').apply('old and old')

    def test_every_replaces_each_occurrence(self):
        self.assertEqual(rewrite.Replace('a', 'o', 'n', every=True).apply('o o'), 'n n')

    def test_the_version_adds_the_revision_once(self):
        line = 'static let appVersion = "1.5.4"'
        once = rewrite.Version(3).apply(line)
        self.assertEqual(once, 'static let appVersion = "1.5.4.3"')
        self.assertEqual(rewrite.Version(3).apply(once), once)
        self.assertEqual(rewrite.upstream_version(once), '1.5.4')

    def test_the_series_ends_with_the_fork_patches(self):
        tail = rewrite.SeriesTail(['9000-x.patch']).apply('a.patch\nb.patch\n')
        self.assertEqual(tail, 'a.patch\nb.patch\n9000-x.patch\n')
        self.assertEqual(rewrite.SeriesTail(['9000-x.patch']).apply(tail), tail)

    def test_the_tree_has_every_rule_applied(self):
        changed, stale = rewrite.run(rewrite.rules(FORK), write=False)
        self.assertEqual((changed, stale), ([], []))

    def test_the_fork_version_is_a_release_version(self):
        version = f'{rewrite.upstream_version()}.{FORK["revision"]}'
        self.assertRegex(version, r'^\d+\.\d+\.\d+\.\d+$')

    def test_the_public_key_is_the_one_the_app_carries(self):
        pub = (ROOT / 'frontend/engine-signing.pub').read_text(encoding='utf-8').split()[-1]
        self.assertEqual(pub, FORK['public_key'])


class Texts(unittest.TestCase):
    def test_every_language_has_every_text_of_the_fork(self):
        files = sorted((ROOT / 'fork/l10n').glob('*.json'))
        english = set(json.loads((ROOT / 'fork/l10n/en.json').read_text(encoding='utf-8')))
        self.assertEqual({f.stem for f in files}, {f.stem for f in (ROOT / 'frontend/l10n').glob('*.json')}, 'one file per launcher language')
        for f in files:
            texts = json.loads(f.read_text(encoding='utf-8'))
            self.assertEqual(set(texts), english, f.name)
            for key, text in texts.items():
                self.assertNotIn(';', text, f'{f.name} {key}')

    def test_the_fork_texts_are_lines_of_the_language_files(self):
        rule = rewrite.Texts('en')
        merged = json.loads(rule.apply(json.dumps({'_language': {'name': 'English'}, 'a.b': 'x'})))
        self.assertEqual(merged['a.b'], 'x')
        self.assertEqual(merged['nextendo.signIn'], 'Sign in')
        self.assertEqual(rule.apply(rule.apply('{"a": "b"}')), rule.apply('{"a": "b"}'))


class Secrets(unittest.TestCase):
    def test_the_shell_log_never_shows_a_token(self):
        main = (ROOT / 'frontend-ios/Shell/App/ShellMain.m').read_text(encoding='utf-8')
        self.assertNotIn('fprintf(stderr, "boot: %s=%s\\n", keys[i], values[i]);', main)
        self.assertIn('secret ? "(set)" : values[i]', main)
        self.assertIn('"_TOKEN"', main)
class Icon(unittest.TestCase):
    def test_the_icon_has_every_asset_it_names(self):
        icon = json.loads((ROOT / 'fork/icon/AppIcon.icon/icon.json').read_text(encoding='utf-8'))
        names = set(re.findall(r'"image-name"\s*:\s*"([^"]+)"', json.dumps(icon, indent=1)))
        self.assertTrue(names, 'icon.json names its layers')
        for app in ('frontend', 'frontend-ios'):
            for name in names:
                self.assertTrue((ROOT / app / 'AppIcon.icon/Assets' / name).is_file(), f'{app}: {name}')


class Releases(unittest.TestCase):
    def test_an_upstream_release_is_followed_once_when_main_is_at_it(self):
        plan = sync.release_plan('v1.5.4', '1.5.4', 2, ['v1.5.3.1'])
        self.assertEqual(plan, {'release': 'final', 'version': '1.5.4.2', 'upstream_tag': 'v1.5.4'})
        self.assertEqual(sync.release_plan('v1.5.4', '1.5.4', 2, ['v1.5.4.1'])['release'], 'none')

    def test_a_release_main_has_moved_past_is_missed(self):
        self.assertEqual(sync.release_plan('v1.5.4', '1.5.5', 1, [])['release'], 'missed')
        self.assertEqual(sync.release_plan('v1.5.4', '1.5.5', 1, ['v1.5.4.1'])['release'], 'none')
        self.assertEqual(sync.release_plan('v1.5.4', '1.5.5', 1, [], skipped=['v1.5.4'])['release'], 'none', 'a skipped release is not missed')

    def test_no_final_release_upstream_or_one_main_has_not_reached(self):
        self.assertEqual(sync.release_plan('', '1.5.4', 1, [])['release'], 'none')
        self.assertEqual(sync.release_plan('v1.5.4-rc2', '1.5.4', 1, [])['release'], 'none')
        self.assertEqual(sync.release_plan('v1.6.0', '1.5.4', 1, [])['release'], 'none')

    def test_the_next_candidate_counts_up(self):
        self.assertEqual(sync.next_rc('1.5.4.1', []), 'v1.5.4.1-rc1')
        self.assertEqual(sync.next_rc('1.5.4.1', ['v1.5.4.1-rc1', 'v1.5.4.1-rc3', 'v1.5.4-rc9', 'v1.5.4.10-rc7']), 'v1.5.4.1-rc4')


class Issue(unittest.TestCase):
    def run_issue(self, open_issues):
        calls = []

        def gh(*args, check=True):
            calls.append(args)
            out = json.dumps(open_issues) if args[:2] == ('issue', 'list') else ''
            return subprocess.CompletedProcess(args, 0, out, '')

        real, sync.gh = sync.gh, gh
        self.addCleanup(setattr, sync, 'gh', real)
        with tempfile.TemporaryDirectory() as tmp:
            body = Path(tmp, 'issue.md')
            body.write_text('The fork sync stopped.\n', encoding='utf-8')
            with unittest.mock.patch('sys.stdout'):
                self.assertEqual(sync.main(['issue', str(body)]), 0)
        return calls[-1]

    def test_a_failed_sync_opens_the_issue(self):
        call = self.run_issue([])
        self.assertEqual(call[:2], ('issue', 'create'))
        self.assertIn('The fork sync stopped.', call[call.index('--body') + 1])

    def test_a_second_failure_comments_on_the_open_issue(self):
        call = self.run_issue([{'number': 7, 'title': sync.ISSUE_TITLE}])
        self.assertEqual(call[:3], ('issue', 'comment', '7'))


class Merge(unittest.TestCase):
    """The daily merge on a copy of this checkout: upstream's side is the tree before the fork's first commit."""

    def setUp(self):
        added = git(ROOT, 'log', '--diff-filter=A', '--format=%H', '--', 'fork/fork.json').splitlines()
        if not added:
            self.skipTest('fork/fork.json is not committed in this checkout')
        self.base = git(ROOT, 'rev-parse', added[-1] + '^')
        self.tmp = Path(tempfile.mkdtemp())
        self.repo = self.tmp / 'repo'
        git(self.tmp, 'clone', '-q', '--no-hardlinks', str(ROOT), str(self.repo))
        git(self.repo, 'checkout', '-q', '-B', 'ours', git(ROOT, 'rev-parse', 'HEAD'))
        for f in ('fork', ):
            shutil.rmtree(self.repo / f, ignore_errors=True)
            shutil.copytree(ROOT / f, self.repo / f, ignore=shutil.ignore_patterns('__pycache__'))
        git(self.repo, 'config', 'user.name', 'test')
        git(self.repo, 'config', 'user.email', 'test@localhost')
        git(self.repo, 'add', '-A')
        git(self.repo, 'commit', '-q', '--allow-empty', '-m', 'the fork as checked out')
        git(self.repo, 'checkout', '-q', '-b', 'theirs', self.base)

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def upstream_commit(self, path, edit):
        f = self.repo / path
        f.write_text(edit(f.read_text(encoding='utf-8')), encoding='utf-8')
        git(self.repo, 'commit', '-q', '-am', f'upstream edits {path}')

    def merge(self):
        git(self.repo, 'checkout', '-q', 'ours')
        r = subprocess.run([sys.executable, str(self.repo / 'fork/sync.py'), 'merge', '--upstream-ref', 'theirs'],
                           cwd=self.repo, capture_output=True, text=True)
        kv, lines = {}, iter(r.stdout.splitlines())
        for line in lines:
            if '<<' in line:
                key, end = line.split('<<', 1)
                kv[key] = '\n'.join(iter(lambda: next(lines), end))
            elif '=' in line:
                key, value = line.split('=', 1)
                kv[key] = value
        return r, kv

    def test_a_new_upstream_version_merges_with_the_revision_from_one(self):
        self.upstream_commit(rewrite.APP_VERSION_FILE, lambda t: re.sub(r'appVersion = "[\d.]+"', 'appVersion = "9.8.7"', t))
        r, kv = self.merge()
        self.assertEqual(kv.get('changed'), 'yes', r.stderr)
        text = (self.repo / rewrite.APP_VERSION_FILE).read_text(encoding='utf-8')
        self.assertIn('appVersion = "9.8.7.1"', text)
        self.assertEqual(json.loads((self.repo / 'fork/fork.json').read_text())['revision'], 1)
        check = subprocess.run([sys.executable, str(self.repo / 'fork/rewrite.py'), 'check'], cwd=self.repo, capture_output=True, text=True)
        self.assertEqual(check.returncode, 0, check.stderr)
        self.assertEqual(git(self.repo, 'status', '--porcelain'), '')

    def test_a_new_upstream_line_in_a_ruled_file_is_rewritten(self):
        path = 'frontend/Sources/NXLauncher/UpdateSheet.swift'
        self.upstream_commit(path, lambda t: t + f'let page = "https://github.com/{FORK["upstream"]}/releases/tag/x"\n')
        r, kv = self.merge()
        self.assertEqual(kv.get('changed'), 'yes', r.stderr)
        self.assertNotIn(f'github.com/{FORK["upstream"]}/releases/tag/', (self.repo / path).read_text(encoding='utf-8'))

    def test_a_conflict_no_rule_covers_stops_and_leaves_the_tree_clean(self):
        git(self.repo, 'checkout', '-q', 'ours')
        (self.repo / 'GAMES.md').write_text('fork line\n', encoding='utf-8')
        git(self.repo, 'commit', '-q', '-am', 'fork edits GAMES')
        git(self.repo, 'checkout', '-q', 'theirs')
        self.upstream_commit('GAMES.md', lambda t: 'upstream line\n')
        r, kv = self.merge()
        self.assertEqual(r.returncode, 1)
        self.assertEqual(kv.get('changed'), 'conflict')
        self.assertEqual(kv.get('report'), '- GAMES.md: a conflict no rule covers')
        self.assertEqual(git(self.repo, 'status', '--porcelain'), '')

    def test_the_readmes_stay_the_forks_whatever_upstream_does(self):
        self.upstream_commit('README.md', lambda t: t + 'upstream news\n')
        git(self.repo, 'rm', '-q', 'README.de.md')
        (self.repo / 'README.ja.md').write_text('upstream Japanese\n', encoding='utf-8')
        git(self.repo, 'add', 'README.ja.md')
        git(self.repo, 'commit', '-q', '-m', 'upstream edits, deletes and adds READMEs')
        r, kv = self.merge()
        self.assertEqual(kv.get('changed'), 'yes', r.stderr)
        for name in ('README.md', 'README.de.md', 'README.ja.md'):
            self.assertEqual((self.repo / name).read_bytes(), (ROOT / 'fork/readme' / name).read_bytes(), name)
        self.assertEqual(git(self.repo, 'status', '--porcelain'), '')

    def test_a_file_the_fork_drops_stays_gone_when_upstream_edits_it(self):
        self.upstream_commit('CONTRIBUTING.zh-CN.md', lambda t: t + 'upstream news\n')
        self.upstream_commit('CONTRIBUTING.md', lambda t: t + 'upstream news\n')
        r, kv = self.merge()
        self.assertEqual(kv.get('changed'), 'yes', r.stderr)
        self.assertFalse((self.repo / 'CONTRIBUTING.zh-CN.md').exists())
        self.assertEqual((self.repo / 'CONTRIBUTING.md').read_bytes(), (ROOT / 'fork/CONTRIBUTING.md').read_bytes())
        self.assertEqual(git(self.repo, 'status', '--porcelain'), '')

    def test_upstream_deleting_a_ruled_file_stops_as_a_stale_rule(self):
        path = 'frontend/Sources/NXCore/Uninstall.swift'
        git(self.repo, 'checkout', '-q', 'ours')
        (self.repo / path).write_text((self.repo / path).read_text(encoding='utf-8') + '// the fork\n', encoding='utf-8')
        git(self.repo, 'commit', '-q', '-am', 'fork edits the file')
        git(self.repo, 'checkout', '-q', 'theirs')
        git(self.repo, 'rm', '-q', path)
        git(self.repo, 'commit', '-q', '-m', 'upstream deletes it')
        r, kv = self.merge()
        self.assertEqual(r.returncode, 1)
        self.assertEqual(kv.get('changed'), 'conflict')
        self.assertEqual(kv.get('report'), f'- {path}: upstream deleted a file a rule rewrites')
        self.assertEqual(git(self.repo, 'status', '--porcelain'), '')

    def test_nothing_new_upstream(self):
        git(self.repo, 'checkout', '-q', 'theirs')
        git(self.repo, 'reset', '-q', '--hard', self.base)
        r, kv = self.merge()
        self.assertEqual(kv.get('changed'), 'no', r.stderr)


if __name__ == '__main__':
    unittest.main()
