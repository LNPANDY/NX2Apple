#!/usr/bin/env python3
"""Daily follow-up of NX2Apple: merge upstream main, keep the fork's rules applied, report what blocks.

  python3 fork/sync.py merge [--upstream-ref REF]   merge REF (default upstream/main) into HEAD; prints changed=yes|no|conflict|stale
  python3 fork/sync.py release-plan                 what the scheduled run should release (prints key=value lines)
  python3 fork/sync.py next-rc VERSION              the next free vVERSION-rcN tag
  python3 fork/sync.py issue BODY_FILE              open or update the one fork-sync issue, print its link
  python3 fork/sync.py close-issue URL              close the fork-sync issue after a green run
  python3 fork/sync.py workflows                    disable every workflow fork.json does not list
"""
import json
import os
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'fork'))
import rewrite  # noqa: E402

ISSUE_TITLE = 'Fork sync needs a look'
FINAL = re.compile(r'^v(\d+\.\d+\.\d+)$')


def git(*args, check=True):
    return subprocess.run(['git', *args], cwd=ROOT, capture_output=True, text=True, check=check)


def gh(*args, check=True):
    return subprocess.run(['gh', *args], cwd=ROOT, capture_output=True, text=True, check=check)


def fork():
    return json.loads((ROOT / 'fork/fork.json').read_text(encoding='utf-8'))


def out(**kv):
    """Print key=value lines, and add them to the step's outputs (a value of several lines as a heredoc)."""
    lines = ''.join(f'{k}<<EOF\n{v}\nEOF\n' if '\n' in str(v) else f'{k}={v}\n' for k, v in kv.items())
    sys.stdout.write(lines)
    target = os.environ.get('GITHUB_OUTPUT')
    if target:
        with open(target, 'a', encoding='utf-8') as f:
            f.write(lines)


def unmerged():
    """The conflicted files, each with the stages the index has of it (1 base, 2 ours, 3 theirs)."""
    stages = {}
    for line in git('ls-files', '--unmerged', '-z').stdout.split('\0'):
        if line:
            meta, path = line.split('\t', 1)
            stages.setdefault(path, set()).add(int(meta.split()[2]))
    return stages


def resolve_conflicts(rules):
    """Take upstream's side of every conflicted file the rules cover, for the rules to be applied again. Returns
    (taken, left, gone): the files taken, the conflicts no rule covers, and the covered files upstream deleted."""
    covered = set(rewrite.paths(rules))
    owned = {rule.path for rule in rules if isinstance(rule, rewrite.Copy)}
    dropped = {rule.path for rule in rules if isinstance(rule, rewrite.Gone)}
    taken, left, gone = [], [], []
    for path, stages in sorted(unmerged().items()):
        if path not in covered:
            left.append(path)
        elif path in dropped:
            git('rm', '-q', '--force', '--', path)
            taken.append(path)
        elif path in owned:
            # a whole file of the fork's: whatever upstream did to its own, the rule writes the fork's again
            (ROOT / path).write_bytes(next(r for r in rules if r.path == path and isinstance(r, rewrite.Copy)).apply_bytes(None))
            git('add', '--', path)
            taken.append(path)
        elif 3 not in stages:
            gone.append(path)
        else:
            git('checkout', '--theirs', '--', path)
            taken.append(path)
    return taken, left, gone


def reset_revision(before_version):
    """A new upstream version starts the fork's revision again at 1."""
    data = fork()
    if rewrite.upstream_version() != before_version and data['revision'] != 1:
        data['revision'] = 1
        (ROOT / 'fork/fork.json').write_text(json.dumps(data, indent=2) + '\n', encoding='utf-8')
        return True
    return False


def cmd_merge(args):
    ref = args[args.index('--upstream-ref') + 1] if '--upstream-ref' in args else 'upstream/main'
    if git('merge-base', '--is-ancestor', ref, 'HEAD', check=False).returncode == 0:
        out(changed='no')
        return 0
    before = rewrite.upstream_version()
    sha = git('rev-parse', ref).stdout.strip()
    if git('merge', '--no-ff', '--no-commit', ref, check=False).returncode != 0:
        taken, left, gone = resolve_conflicts(rewrite.rules(rewrite.load(ROOT)))
        if left or gone:
            git('merge', '--abort', check=False)
            report = [f'- {p}: a conflict no rule covers' for p in left] + [f'- {p}: upstream deleted a file a rule rewrites' for p in gone]
            print('\n'.join(report), file=sys.stderr)
            out(changed='conflict', report='\n'.join(report))
            return 1
        print('took upstream for ' + ', '.join(taken) + ' and applied the rules again')
    reset_revision(before)
    _, stale = rewrite.run(rewrite.rules(rewrite.load(ROOT)))
    if stale:
        git('merge', '--abort', check=False)
        report = [f'- stale rule: {s}' for s in stale]
        print('\n'.join(report), file=sys.stderr)
        out(changed='stale', report='\n'.join(report))
        return 1
    git('add', '-u')
    git('add', '--', *{rule.path for rule in rewrite.rules(rewrite.load(ROOT)) if isinstance(rule, rewrite.Copy)})
    git('commit', '--no-edit', '-m', f'fork: merge NX2Apple {sha[:12]}')
    out(changed='yes', upstream=sha)
    return 0


def releases(repo):
    r = gh('api', f'repos/{repo}/releases?per_page=100', '--jq', '.[] | [.tag_name, .prerelease, .draft] | @tsv', check=False)
    rows = [l.split('\t') for l in r.stdout.splitlines() if l.strip()]
    return {t: (p == 'true', d == 'true') for t, p, d in rows}


def upstream_latest(repo):
    r = gh('api', f'repos/{repo}/releases/latest', '--jq', '.tag_name', check=False)
    return r.stdout.strip() if r.returncode == 0 else ''


def version_tuple(v):
    return tuple(int(x) for x in v.split('.'))


def release_plan(latest, base, revision, finals, skipped=()):
    """What to release, from NX2Apple's latest release tag, main's upstream version, the fork's revision and the fork's final
    release tags. The fork's build of an NX2Apple release goes out once, when main is at that version. When NX2Apple released a
    version main has already moved past (it bumped the version the same day), the plan says `missed`: that one needs a hand."""
    m = FINAL.match(latest)
    if not m:
        return {'release': 'none', 'reason': 'upstream has no final release'}
    upstream = m.group(1)
    if latest in skipped:
        return {'release': 'none', 'reason': f'{latest} is skipped (fork.json skipped_releases)'}
    followed = [t for t in finals if re.fullmatch(re.escape(f'v{upstream}.') + r'[1-9][0-9]*', t)]
    if followed:
        return {'release': 'none', 'reason': f'{latest} is followed by {followed[0]}'}
    if upstream == base:
        return {'release': 'final', 'version': f'{base}.{revision}', 'upstream_tag': latest}
    if version_tuple(upstream) < version_tuple(base):
        return {'release': 'missed', 'reason': f'upstream released {latest} but main is already at {base}'}
    return {'release': 'none', 'reason': f'upstream released {latest}, main is still at {base}'}


def cmd_release_plan(_args):
    data = fork()
    finals = [t for t, (pre, draft) in releases(data['repository']).items() if not pre and not draft]
    out(**release_plan(upstream_latest(data['upstream']), rewrite.upstream_version(), data['revision'], finals,
                       data.get('skipped_releases', [])))
    return 0


def next_rc(version, tags):
    n = [int(m.group(1)) for t in tags for m in [re.fullmatch(re.escape(f'v{version}-rc') + r'([1-9][0-9]*)', t)] if m]
    return f'v{version}-rc{max(n, default=0) + 1}'


def cmd_next_rc(args):
    tags = git('ls-remote', '--tags', 'origin').stdout.split()
    tags = [t[len('refs/tags/'):] for t in tags if t.startswith('refs/tags/') and not t.endswith('^{}')]
    print(next_rc(args[0], tags))
    return 0


def find_issue(repo):
    r = gh('issue', 'list', '-R', repo, '--state', 'open', '--search', f'"{ISSUE_TITLE}" in:title', '--json', 'number,title', check=False)
    for i in json.loads(r.stdout or '[]'):
        if i['title'] == ISSUE_TITLE:
            return str(i['number'])
    return ''


def cmd_issue(args):
    repo = fork()['repository']
    body = Path(args[0]).read_text(encoding='utf-8')
    n = find_issue(repo)
    if n:
        r = gh('issue', 'comment', n, '-R', repo, '--body', body)
    else:
        r = gh('issue', 'create', '-R', repo, '--title', ISSUE_TITLE, '--body', body)
    print(r.stdout.strip())
    return 0


def cmd_close_issue(args):
    repo = fork()['repository']
    n = find_issue(repo)
    if n:
        gh('issue', 'close', n, '-R', repo, '--comment', f'The sync went through again: {args[0]}')
        print(f'closed #{n}')
    return 0


def cmd_workflows(_args):
    data = fork()
    keep = set(data['workflows'])
    r = gh('api', f'repos/{data["repository"]}/actions/workflows?per_page=100', '--jq', '.workflows[] | [.id, .path, .state] | @tsv')
    for line in r.stdout.splitlines():
        wid, path, state = line.split('\t')
        name = path.rsplit('/', 1)[-1]
        if not path.startswith('.github/workflows/'):
            continue
        if name not in keep and state == 'active':
            gh('workflow', 'disable', wid, '-R', data['repository'])
            print(f'disabled {name}')
        elif name in keep and state.startswith('disabled'):
            gh('workflow', 'enable', wid, '-R', data['repository'])
            print(f'enabled {name}')
    return 0


COMMANDS = {'merge': cmd_merge, 'release-plan': cmd_release_plan, 'next-rc': cmd_next_rc, 'issue': cmd_issue,
            'close-issue': cmd_close_issue, 'workflows': cmd_workflows}


def main(argv):
    if not argv or argv[0] not in COMMANDS:
        print(__doc__, file=sys.stderr)
        return 2
    return COMMANDS[argv[0]](argv[1:])


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
