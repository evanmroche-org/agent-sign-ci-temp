#!/bin/bash
# Puts finished pull requests in one batch: one pull request, so one full CI run and one signature for all of them.
#   .github/scripts/batch.sh [--dry-run] <pull request>@<full commit>...
# It merges them into the branch "queue" on top of main, in the order that you give, and opens a pull request for it.
# When its job "check" is green, land it with release.sh --land. The merges in the batch have no signature, because the
# signed merge of the batch stands for them.
# It leaves out a pull request that it cannot take, and says why. It takes only the exact commit that you name, so a
# later push does not get in without a test. --dry-run pushes nothing.
# There is only one batch at a time: git makes the branch "queue" only when it is not there. It needs git 2.38, gh, and jq.
set -euo pipefail
die() { echo "batch.sh stops: $*" >&2; exit 1; }
most=3 # With more, one bad pull request stops too many good ones.
repo=evanmroche/agent-sign
dry=""
if [ "${1:-}" = --dry-run ]; then dry=1; shift; fi
[ $# -ge 2 ] && [ $# -le $most ] ||
  die "name 2 to $most pull requests, as <number>@<full commit>. One alone needs no batch: gh pr ready <number>"
seen=" "
for a; do
  [[ "$a" =~ ^[1-9][0-9]*@[0-9a-f]{40}$ ]] || die "this is not <number>@<full commit>: $a"
  [[ "$seen" != *" ${a%@*} "* ]] || die "pull request ${a%@*} is there two times"
  seen="$seen${a%@*} "
done
for tool in git gh jq; do command -v "$tool" >/dev/null || die "there is no $tool here"; done
cd "$(git rev-parse --show-toplevel)"
[ "$(git rev-parse --is-shallow-repository)" = false ] || die "this clone does not have the whole history. Run: git fetch --unshallow"

fetch() { git fetch -q --no-tags origin "$@"; }
# remote_at <branch>: its commit on GitHub, or nothing. Afterwards, git has the commit.
remote_at() {
  local c
  c=$(git ls-remote origin "refs/heads/$1" | cut -f 1) || die "cannot read the branches on GitHub"
  [ -z "$c" ] || fetch "refs/heads/$1" || die "cannot fetch $1"
  echo "$c"
}
fetch +refs/heads/main:refs/remotes/origin/main || die "cannot fetch main"
main=$(git rev-parse refs/remotes/origin/main)
on_main() { git merge-base --is-ancestor "$1" "$main"; }

# A landing or a release moves main, and then the batch needs a second full run.
old=$(remote_at queue)
[ -z "$old" ] || on_main "$old" ||
  die "a batch is open. Land it first, or close its pull request and then: git push origin --delete queue"
branches=$(git ls-remote origin 'refs/heads/land-pr-*' refs/heads/release-next | cut -f 2) || die "cannot read the branches on GitHub"
for b in $branches; do
  c=$(remote_at "${b#refs/heads/}")
  [ -z "$c" ] || on_main "$c" || die "${b#refs/heads/} is not on main yet. Wait for that landing or release"
done

T=$(mktemp -d)
W=$T/work
trap 'git worktree remove --force "$W" 2>/dev/null || true; rm -rf "$T"' EXIT
git worktree add -q --detach "$W" "$main"
out() { echo "left out: pull request $n: $1"; }
numbers=() list=""
for a; do
  n=${a%@*} head=${a#*@}
  gh api "repos/$repo/pulls/$n" >"$T/pull" || { out "GitHub does not show it"; continue; }
  # CI takes the run of the batch as proof, because the owner started it. So the batch must not hide a fork or a bot.
  # This says who opened the pull request. It does not say who wrote each commit.
  why=$(jq -r --arg r "$repo" --arg h "$head" '($r | split("/")[0]) as $owner
    | if .state != "open" then "it is not open"
      elif .base.ref != "main" then "it is not for main"
      elif .head.repo.full_name != $r or .user.login != $owner then "it is not from the owner and this repo. Land it alone"
      elif .head.sha != $h then "it has another newest commit. Look at it, and name that one"
      else "" end' <"$T/pull") || { out "the answer of GitHub is not readable"; continue; }
  [ -z "$why" ] || { out "$why"; continue; }
  fetch "refs/pull/$n/head" || { out "cannot fetch it"; continue; }
  [ "$(git rev-parse FETCH_HEAD)" = "$head" ] || { out "it just got a new commit"; continue; }
  ! on_main "$head" || { out "it is already on main"; continue; }
  tree=$(git merge-tree --write-tree "$main" "$head" 2>/dev/null) || { out "it has a conflict with main. Merge main into its branch"; continue; }
  tree=${tree%%$'\n'*}
  git diff --name-only --no-renames "$main" "$tree" -- .github allowed_signers >"$T/own" || die "git cannot compare pull request $n"
  [ ! -s "$T/own" ] || { out "it changes .github or allowed_signers. Land it alone"; continue; }
  if ! git -C "$W" merge -q --no-ff --no-gpg-sign -m "Merge pull request $n into the batch" "$head" >/dev/null 2>&1; then
    git -C "$W" merge --abort || die "git cannot merge pull request $n"
    out "it has a conflict with another one in this batch. Put it in the next batch"
    continue
  fi
  numbers+=("$n")
  list="$list- #$n at $head"$'\n'
done
[ "${#numbers[@]}" -gt 0 ] || die "no pull request is left"
[ "${#numbers[@]}" -gt 1 ] || die "only pull request ${numbers[0]} is left, and it needs no batch. Run: gh pr ready ${numbers[0]}"

batch=$(git -C "$W" rev-parse HEAD)
# Each one alone can be good, and the merge of them can still bring back an old version.
git diff --quiet --no-renames "$main" "$batch" -- .github allowed_signers ||
  die "together, these pull requests change .github or allowed_signers. Land them one by one"
title="Batch of pull requests ${numbers[*]}"
body="Lands these pull requests together, with one CI run and one signature:"$'\n\n'"$list"$'\n'"A newer commit in one of them is not in this batch."
echo "$title"
printf '%s' "$list"
if [ -n "$dry" ]; then echo "dry run: GitHub is as before."; exit 0; fi
# Git takes the push only when "queue" is still as this script saw it, so two batches cannot start together.
git push -q --no-follow-tags --force-with-lease="refs/heads/queue:$old" origin "$batch:refs/heads/queue" ||
  die "GitHub did not take the branch queue. Another batch can be there now"
url=$(gh pr create --repo "$repo" --base main --head queue --title "$title" --body "$body") || {
  git push -q origin --delete queue || true
  die "GitHub did not open the pull request"
}
echo "$url"
echo "Wait for its job check. Then: .github/scripts/release.sh --land ${url##*/}"
