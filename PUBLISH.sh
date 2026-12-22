#!/usr/bin/env bash
# Publish this repo to GitHub (one-time setup).
#
#   ./PUBLISH.sh                 # create private repo "portable-vibe-cli" and push
#   ./PUBLISH.sh my-repo --public # custom name / public visibility
#
# Requires the gh CLI authenticated (gh auth login). Without gh, it prints the
# manual git commands instead.
set -euo pipefail
cd "$(dirname "$0")"

REPO="${1:-portable-vibe-cli}"
VIS="${2:---private}"

if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  git init -b main 2>/dev/null || { git init; git branch -M main; }
  git add -A
  git -c user.name="${GIT_AUTHOR_NAME:-$(id -un)}" -c user.email="${GIT_AUTHOR_EMAIL:-$(id -un)@localhost}" \
    commit -q -m "Portable vibe-cli builder + release CI"
fi

if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
  gh repo create "$REPO" "$VIS" --source=. --push
  echo "Done: https://github.com/$(gh api user --jq .login)/$REPO"
  echo "The workflow runs on the push and publishes the first release automatically."
else
  cat <<EOF
gh CLI is not authenticated. Either run 'gh auth login' and re-run this script, or:

  1. Create the repo at https://github.com/new (name: $REPO, private or public)
  2. Then run:
       cd $(pwd)
       git remote add origin git@github.com:YOUR_GITHUB_USER/$REPO.git
       git push -u origin main

The push triggers the workflow, which builds and publishes the first release.
EOF
  exit 1
fi
