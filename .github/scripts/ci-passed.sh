#!/bin/bash
# Says if CI already passed for a commit, so that its jobs do not have to run again.
#   .github/scripts/ci-passed.sh <commit>                  prints "true" or "false"
#   .github/scripts/ci-passed.sh --pull-request <commit>   the same, for the merge on a branch land-pr-<number>
# The first form is for main, which moves forward to a commit that release-next or land-pr-<number> tested, with
# the same workflow file and scripts. Only a push run of this repo counts there, so no pull request can answer.
# The second form takes the run of the pull request that the commit merges. That run must have tested exactly the
# files of the commit, with the workflow file and scripts too. Its job "changes" kept the ID of their tree as the
# name of an artifact. Only a branch of this repo counts, and only when the owner started the run: no fork and no
# bot. The run says nothing about the commit itself, so the job "landed" checks the signature and the history.
# Without a clear answer it prints "false", and every job runs.
# It needs gh with a token that reads actions, GITHUB_REPOSITORY, and jq. The second form needs git too.
set -euo pipefail
form=push
if [ "${1:-}" = --pull-request ]; then form=pull_request; shift; fi
commit=${1:-}
[[ "$commit" =~ ^[0-9a-f]{40}$ ]] || { echo "ci-passed.sh: not a full commit ID" >&2; exit 2; }
api="repos/$GITHUB_REPOSITORY/actions"

if [ "$form" = push ]; then
  runs=$(gh api "$api/workflows/ci.yml/runs?event=push&head_sha=$commit&per_page=100") || runs='{}'
  jq -r --arg c "$commit" --arg r "$GITHUB_REPOSITORY" '
    [.workflow_runs[]? | select(.event == "push" and .head_sha == $c and .head_repository.full_name == $r
      and .status == "completed" and .conclusion == "success"
      and (.head_branch == "release-next" or (.head_branch | test("^land-pr-[0-9]+$"))))] | length > 0' <<<"$runs" || echo false
  exit 0
fi

no() { echo "ci-passed.sh: $1, so every job runs" >&2; echo false; exit 0; }
parents=$(git rev-list --no-walk --parents "$commit") || no "git does not know the commit"
read -r -a parents <<<"$parents"
[ "${#parents[@]}" = 3 ] || no "the commit does not merge one branch"
head=${parents[2]}
# The subject of a release changes the version in each build.
subject=$(git log -1 --no-show-signature --format=%s "$commit") || no "git cannot read the commit"
[[ "$subject" != "Agent Sign release: "* ]] || no "the commit is a release"
tree=$(git rev-parse --verify "$commit^{tree}") || no "git cannot read the files of the commit"

runs=$(gh api "$api/workflows/ci.yml/runs?event=pull_request&head_sha=$head&per_page=100") || no "GitHub did not list the runs"
ids=$(jq -r --arg c "$head" --arg r "$GITHUB_REPOSITORY" '($r | split("/")[0]) as $owner
  | .workflow_runs[]? | select(.event == "pull_request" and .head_sha == $c and .head_repository.full_name == $r
    and .actor.login == $owner and .triggering_actor.login == $owner
    and .status == "completed" and .conclusion == "success") | .id' <<<"$runs") || no "the list of the runs is not readable"
for id in $ids; do
  kept=$(gh api "$api/runs/$id/artifacts?name=tree-$tree&per_page=100") || continue
  if jq -e --arg n "tree-$tree" 'any(.artifacts[]?; .name == $n and .expired == false)' <<<"$kept" >/dev/null; then
    echo "ci-passed.sh: run $id of the pull request tested the same files" >&2
    echo true
    exit 0
  fi
done
no "no green run of the pull request tested these files"
