#!/bin/bash
# Fetches Burrow (the friends and rooms library, its own repository) at the tag and commit fork/fork.json pins into burrow/,
# then builds its xcframework and Swift bindings there (burrow/apple.sh). BURROW_PROFILE=ci builds faster and bigger, for tests.
# --fetch-only stops after the checkout.
set -euo pipefail
cd "$(dirname "$0")/.."
read -r repo tag commit < <(python3 -c 'import json; b = json.load(open("fork/fork.json"))["burrow"]; print(b["repo"], b["tag"], b["commit"])')
if [ "$(git -C burrow rev-parse HEAD 2>/dev/null || true)" != "$commit" ]; then
  [ -d burrow/.git ] || git init -q burrow   # burrow/target may be there already, from the cache
  git -C burrow fetch -q --depth 1 "https://github.com/$repo.git" "refs/tags/$tag:refs/tags/$tag"
  got=$(git -C burrow rev-parse "refs/tags/$tag^{commit}")
  if [ "$got" != "$commit" ]; then
    echo "burrow: $tag is $got, fork/fork.json pins $commit" >&2
    exit 1
  fi
  git -C burrow -c advice.detachedHead=false checkout -q --force "$commit"
fi
[ "${1:-}" = --fetch-only ] && exit 0
burrow/apple.sh
