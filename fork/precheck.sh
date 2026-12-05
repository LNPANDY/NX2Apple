#!/bin/bash
# The fork's quick checks, which run on Linux in seconds: run them before a change to the strings, the rules, the patch queue or
# the p2p crate goes in. They catch what the macOS jobs would fail on late (unused keys, a semicolon, a word left in English).
# Usage: fork/precheck.sh (from anywhere in the checkout). Compares with origin/main for the patch queue and the p2p crate.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2
fail=0
step() { echo "== $1"; shift; "$@" || { echo "!! FAILED: $*"; fail=1; }; }

step "fork rules" python3 fork/rewrite.py check
step "fork tests" python3 -m unittest discover -s fork/tests -q
step "shell catalogs" python3 tools/l10n_shell_catalogs.py --check
step "Qt localization keys" bash -c 'cd frontend-qt && python3 -m unittest tests.test_localization_keys -q'

echo "== l10n design rules (no dash or semicolon) and new cognates"
python3 - <<'EOF' || fail=1
import json, glob, re, subprocess, sys
bad = []
fork = {p.split('/')[-1]: json.load(open(p, encoding='utf-8')) for p in glob.glob('fork/l10n/*.json')}
for name, d in fork.items():
    for k, v in d.items():
        if isinstance(v, str) and any(ch in v for ch in "—―–;；") and not re.search(r'&[a-z]+;', v):
            bad.append(f'{name} {k}: {v}')
en = fork.get('en.json', {})
same = []
for name, d in fork.items():
    if name == 'en.json':
        continue
    for k, v in d.items():
        if k.startswith('ios.') and en.get(k) == v and re.search(r'[A-Za-z]{3}', v):
            same.append(f'{name} {k}: {v}')
for b in bad:
    print('!! dash or semicolon:', b)
for s in same:
    print('?? same as English (cognates list in ShellStringsTests):', s)
sys.exit(1 if bad else 0)
EOF

if ! git diff --quiet origin/main -- patches .upstream-ref 2>/dev/null; then
  step "patch queue" python3 tools/engine.py check
fi
if ! git diff --quiet origin/main -- p2p 2>/dev/null; then
  step "p2p cargo test" bash -c 'cd p2p && cargo test -q 2>&1 | grep -E "test result|FAILED|error" ; exit ${PIPESTATUS[0]}'
fi
[ "$fail" = 0 ] && echo "precheck: ok" || { echo "precheck: FAILED"; exit 1; }
