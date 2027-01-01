#!/bin/bash
# Says if a pull request is ready for the merge agent: see "Ready" in AGENTS.md.
#   .github/scripts/handover.sh <number>@<full commit>     exit 0, or exit 1 with the reason
# It compares the two lines "Preflight: <tree>" and "Audit: PASS <tree>" in the text of the pull request with the files
# of the commit. They catch a push after the tests. They prove nothing, because each agent can write them.
# It needs gh and jq.
set -euo pipefail
repo=evanmroche/agent-sign
no() { echo "$*"; exit 1; }
[[ "${1:-}" =~ ^[1-9][0-9]*@[0-9a-f]{40}$ ]] || no "usage: handover.sh <number>@<full commit>"
n=${1%@*} head=${1#*@}
pull=$(gh api "repos/$repo/pulls/$n" 2>/dev/null) || no "GitHub does not show it"
# CI takes the run of a batch as proof, because the owner started it. So a batch must not hide a fork or a bot.
# This says who opened the pull request. It does not say who wrote each commit.
why=$(jq -r --arg r "$repo" --arg h "$head" '($r | split("/")[0]) as $owner
  | if .state != "open" then "it is not open"
    elif .base.ref != "main" then "it is not for main"
    elif .head.repo.full_name != $r or .user.login != $owner then "it is not from the owner and this repo. Land it alone"
    elif .head.sha != $h then "it has another newest commit. Look at it, and name that one"
    else "" end' <<<"$pull") || no "the answer of GitHub is not readable"
[ -z "$why" ] || no "$why"
tree=$(gh api "repos/$repo/git/commits/$head" 2>/dev/null | jq -r '.tree.sha') || no "GitHub does not show its commit"
[[ "$tree" =~ ^[0-9a-f]{40}$ ]] || no "GitHub does not show its files"
text=$(jq -r '.body // ""' <<<"$pull" | tr -d '\r')
grep -qxF "Preflight: $tree" <<<"$text" || no "its text has no preflight of these files. Its agent must run preflight.sh"
grep -qE '^ *[-*] *[a-z0-9-]+: passed' <<<"$text" || no "its preflight has no list of jobs"
! grep -qE '^ *[-*] *[a-z0-9-]+: (FAILED|NOT RUN)' <<<"$text" || no "its preflight has a job that failed or did not run"
! grep -qF "Audit: FAIL $tree" <<<"$text" || no "its audit found a fault in these files"
grep -qxF "Audit: PASS $tree" <<<"$text" || no "its text has no passed audit of these files"
