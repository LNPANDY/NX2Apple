#!/bin/bash
set -euo pipefail
tag="$1"
for workflow in build-mac-app.yml build-qt.yml; do
  id=""
  for attempt in $(seq 60); do
    id=$(gh run list --workflow "$workflow" --branch "$tag" --json databaseId,event --jq '[.[] | select(.event == "push" or .event == "workflow_dispatch")][0].databaseId // empty')
    [ -n "$id" ] && break
    [ "$attempt" = 30 ] && gh workflow run "$workflow" --ref "$tag" && echo "$workflow did not start on the push of $tag: dispatched"
    sleep 10
  done
  [ -n "$id" ] || { echo "::error::$workflow did not start on $tag"; exit 1; }
  echo "$tag, $workflow: $GITHUB_SERVER_URL/$GITHUB_REPOSITORY/actions/runs/$id"
  gh run watch "$id" --exit-status --interval 60 > /dev/null || { echo "::error::$workflow failed on $tag: $GITHUB_SERVER_URL/$GITHUB_REPOSITORY/actions/runs/$id"; exit 1; }
done
if [ "$(gh release view "$tag" --json isDraft --jq .isDraft)" = true ]; then
  gh release edit "$tag" --draft=false --prerelease --latest=false
fi
echo "$tag is published"
