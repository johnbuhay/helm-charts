#!/usr/bin/env bash
# Write index.json, a JSON copy of the Helm index.yaml, to the gh-pages branch,
# so browser clients can read the repository without a YAML parser.
# Commits and pushes only when the content changes, so it is safe to re-run.
# Needs git and yq v4 (both preinstalled on GitHub's Ubuntu runners).
#
# Usage: scripts/publish-index-json.sh   (from a clone with an "origin" remote)
set -euo pipefail

branch=gh-pages
work=$(mktemp -d)
trap 'git worktree remove --force "$work/pages" 2>/dev/null || true; rm -rf "$work"' EXIT

git fetch --quiet origin "$branch"
git worktree add --quiet --detach "$work/pages" FETCH_HEAD

yq -o=json -I=0 '.' "$work/pages/index.yaml" >"$work/pages/index.json"

git -C "$work/pages" add index.json
if git -C "$work/pages" diff --cached --quiet; then
  echo "index.json is current"
  exit 0
fi
git -C "$work/pages" commit --quiet -m "Update index.json"
git -C "$work/pages" push --quiet origin "HEAD:$branch"
echo "index.json published"
