#!/bin/bash
# Says if CI already passed for this exact commit on a branch of a release or of a landing.
#   .github/scripts/ci-passed.sh <commit>      prints "true" or "false"
# main moves forward to a commit that release-next or land-pr-<number> tested, with the same workflow file and
# scripts. A second run would test the same bytes again. Only a push run of this repo counts, so no pull
# request and no fork can answer here. Without a clear answer it prints "false", and every job runs.
# It needs gh with a token that reads actions, GITHUB_REPOSITORY, and jq.
set -euo pipefail
commit=$1
[[ "$commit" =~ ^[0-9a-f]{40}$ ]] || { echo "ci-passed.sh: not a full commit ID" >&2; exit 2; }
runs=$(gh api "repos/$GITHUB_REPOSITORY/actions/workflows/ci.yml/runs?event=push&head_sha=$commit&per_page=100") || runs='{}'
jq -r --arg c "$commit" --arg r "$GITHUB_REPOSITORY" '
  [.workflow_runs[]? | select(.event == "push" and .head_sha == $c and .head_repository.full_name == $r
    and .status == "completed" and .conclusion == "success"
    and (.head_branch == "release-next" or (.head_branch | test("^land-pr-[0-9]+$"))))] | length > 0' <<<"$runs" || echo false
