#!/bin/bash
# Lands pull requests and makes a release: the steps of "For the owner" in CONTRIBUTING.md.
#   .github/scripts/release.sh [--dry-run] [--land <pull request>]... [<version>]
# It stops at the first thing that it does not expect. Start the same command again to go on: it finds what is
# done on GitHub, and it keeps a signed commit that is not pushed yet below refs/release-sh/.
# --dry-run asks for no signature and pushes nothing. It makes unsigned commits in a temporary worktree only.
# It never forces a push, and it moves main only after the job "check" passed for the same commit.
# It needs git, gh with a sign-in, jq, and the git signing of the owner.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck disable=SC1091
. "$here/release-lib.sh"
die() { echo "release.sh stops: $*" >&2; exit 1; }
usage() { die "usage: release.sh [--dry-run] [--land <pull request>]... [<version>]"; }
again="Then start the same command again"
repo=evanmroche/agent-sign
export GITHUB_REPOSITORY=$repo
pause=${AGENT_SIGN_RELEASE_WAIT:-20}
marker="Agent Sign release: "

subject_of() { git log -1 --no-show-signature --format=%s "$1"; }
contains() { git merge-base --is-ancestor "$2" "$1"; }
saved() { git rev-parse --verify -q "refs/release-sh/$1" || true; }
save() { [ -n "$dry" ] || git update-ref "refs/release-sh/$1" "$2"; }
forget() { [ -n "$dry" ] || git update-ref -d "refs/release-sh/$1"; }
# at <commit>: puts it in the temporary worktree.
at() { git -C "$W" switch -q --detach "$1"; }
fetch() { git fetch -q --no-tags origin "$@" || die "cannot fetch from GitHub"; }
new_main() { fetch +refs/heads/main:refs/remotes/origin/main; git rev-parse refs/remotes/origin/main; }
same_main() {
  local now
  [ -z "$dry" ] || return 0
  now=$(new_main)
  [ "$now" = "$main" ] || die "main moved to $now while this script worked. Look at that commit first"
}
# remote_at <branch>: its commit on GitHub, or nothing. Afterwards, git has the commit.
remote_at() {
  local c
  c=$(git ls-remote origin "refs/heads/$1" | cut -f 1) || die "cannot read the branches on GitHub"
  [ -z "$c" ] || fetch "refs/heads/$1"
  echo "$c"
}
in_the_way() { die "the branch $1 on GitHub has other commits. When you do not need them: git push origin --delete $1. $again"; }
push() { # <branch>: pushes $commit
  local old
  old=$(remote_at "$1")
  if [ "$old" = "$commit" ]; then echo "$1 on GitHub is already at $commit"; return; fi
  [ -z "$old" ] || contains "$commit" "$old" || in_the_way "$1"
  if [ -n "$dry" ]; then echo "dry run: push $commit to $1"; return; fi
  git push -q --no-follow-tags origin "$commit:refs/heads/$1" || die "GitHub did not take the push to $1"
  echo "pushed $commit to $1"
}
# wait_for <workflow> <event> <branch>: waits until its newest run for $commit is green. For ci, the job "check" too.
wait_for() {
  local none=0 run id status result url ok
  if [ -n "$dry" ]; then echo "dry run: wait for $1 on $3"; return; fi
  echo "wait for $1 on $3, commit $commit"
  while :; do
    run=$(gh api "repos/$repo/actions/workflows/$1/runs?event=$2&branch=$3&head_sha=$commit&per_page=100" 2>/dev/null |
      jq -r --arg e "$2" --arg b "$3" --arg c "$commit" --arg r "$repo" '[.workflow_runs[] | select(.event == $e
        and .head_branch == $b and .head_sha == $c and .head_repository.full_name == $r and .conclusion != "skipped")]
        | sort_by(.id) | last // empty | "\(.id) \(.status) \(.conclusion) \(.html_url)"') || run=""
    if [ -z "$run" ]; then
      none=$((none + 1))
      [ "$none" -lt 60 ] || die "GitHub shows no run of $1 on $3 for $commit. Look at https://github.com/$repo/actions"
    else
      none=0
      read -r id status result url <<<"$run"
      if [ "$status" = completed ]; then
        [ "$result" = success ] || die "$1 ended with $result: $url. Look at it, and run its failed jobs again. $again"
        [ "$1" = ci.yml ] || break
        ok=$(gh api "repos/$repo/actions/runs/$id/jobs?per_page=100" 2>/dev/null |
          jq 'any(.jobs[]; .name == "check" and .conclusion == "success")') || ok=""
        [ "$ok" != false ] || die "the job check did not pass: $url"
        [ "$ok" != true ] || break
      fi
    fi
    sleep "$pause"
  done
  echo "green: $url"
}
ask() { # <what the owner did>
  local answer=""
  if [ -n "$dry" ]; then echo "dry run: you confirm: $1"; return; fi
  printf '\a%s Type yes: ' "$1"
  read -r answer || true
  [ "$answer" = yes ] || die "you did not type yes, so nothing is signed. Start the same command again to go on"
}
# show <title>: the text of stdin, in a pager on a terminal. Other people wrote it, and it can hold escape codes.
show() {
  { echo "== $1"; tr -c '[:print:]\n\t' '?'; } >"$T/text"
  if [ -n "$dry" ]; then
    echo "dry run: you read: $1 ($(wc -l <"$T/text" | tr -d ' ') lines)"
  elif [ -t 0 ] && [ -t 1 ]; then
    # shellcheck disable=SC2086 # a pager can have options
    ${PAGER:-less} "$T/text"
  else
    cat "$T/text"
  fi
}
changes() { git diff --text --no-color --no-ext-diff --no-textconv "$@"; }
# sign <git command...>: makes the signed commit $subject in the worktree, on top of what is there.
sign() {
  local cmd=(env -u AGENT_SIGN_PREFER git -C "$W")
  [ -n "${key:-}" ] || cmd=(git -C "$W")
  if [ -n "$dry" ]; then
    echo "dry run: a signature with the subject: $subject"
    "${cmd[@]}" "$@" --no-gpg-sign -m "$subject" >/dev/null || die "git cannot make the commit"
  else
    echo
    echo "Now the approval card must show exactly this subject. Deny a card with another one:"
    echo "    $subject"
    [ -z "${key:-}" ] || echo "Only the last release decides who can sign this one. So use this key: ${key##* }"
    "${cmd[@]}" ${key:+-c gpg.format=ssh -c agent-sign.prefer= -c "user.signingkey=key::$key"} \
      "$@" -S -m "$subject" >/dev/null || {
      [ -z "$(git -C "$W" ls-files --unmerged)" ] || die "it has a conflict with main. Merge main into its branch"
      die "there is no signature. $again, and approve in time"
    }
  fi
  commit=$(git -C "$W" rev-parse HEAD)
  [ "$(subject_of "$commit")" = "$subject" ] || die "the new commit has another subject"
}
# tip: the checks of allowed-signers.sh for $commit.
tip() {
  [ -z "$dry" ] || return 0
  at "$commit"
  (cd "$W" && "$here/allowed-signers.sh" --tip) >"$T/tip" 2>&1 || { cat "$T/tip" >&2; die "allowed-signers.sh --tip refuses $commit"; }
}

land() { # <pull request>
  local n=$1 head old c state draft base sha
  echo
  echo "== Pull request $n"
  fetch "refs/pull/$n/head"
  head=$(git rev-parse FETCH_HEAD)
  if contains "$main" "$head"; then echo "It is already on main."; forget "land-$n"; return; fi
  read -r state draft base sha <<<"$(gh api "repos/$repo/pulls/$n" | jq -r '"\(.state) \(.draft) \(.base.ref) \(.head.sha)"')"
  [ "$state $draft $base" = "open false main" ] || die "pull request $n is not open, or is a draft, or is not for main"
  [ "$sha" = "$head" ] || die "pull request $n just got a new commit. Look at it. $again"
  subject="Merge pull request $n"
  old=$(remote_at "land-pr-$n") commit=""
  # A merge from an earlier start of this script counts when it merges the same two commits.
  for c in $old $(saved "land-$n"); do
    [ "$(git log -1 --no-show-signature --format='%P %s' "$c")" != "$main $head $subject" ] || commit=$c
  done
  if [ -z "$commit" ]; then
    [ -z "$old" ] || in_the_way "land-pr-$n"
    changes --stat "$main...$head" >"$T/stat"
    show "All files that pull request $n changes. Read the changes: https://github.com/$repo/pull/$n/files" <"$T/stat"
    changes "$main...$head" -- .github >"$T/diff"
    show "Its changes below .github. The next push runs them with the rights of this repo" <"$T/diff"
    ask "Did you read all changes of pull request $n, and each change below .github?"
    at "$main"
    key="" sign merge --no-ff "$head"
    save "land-$n" "$commit"
  fi
  tip
  push "land-pr-$n"
  wait_for ci.yml push "land-pr-$n"
  same_main
  tip
  push main
  main=$commit
  forget "land-$n"
}

# last_release: sets $last and $last_version to the newest release of $main that a key of the release before it signed.
last_release() {
  local c
  last=""
  git log --first-parent --reverse --no-show-signature --format='%H %s' "$main" >"$T/line"
  while read -r c; do
    if [ -z "$last" ]; then signers "$c" "$T/last"; fi
    signed "$c" "$T/last" || continue
    last=$c
    signers "$last" "$T/last"
  done < <(sed -n "s/^\([0-9a-f]*\) ${marker}[0-9].*/\1/p" "$T/line")
  [ -n "$last" ] || die "main has no signed release"
  last_version=$(subject_of "$last" | awk '{ print $4 }')
}
keys() { grep -v '^#' "$1" | sed -nE 's/^(.*[[:space:]])?((ssh|ecdsa|sk-ssh|sk-ecdsa)-[^[:space:]]+[[:space:]]+AAAA.*)$/\2/p' || true; }
# choose_key <commit>: a key that the last release does not trust yet cannot sign. When allowed_signers of the
# commit has such a key, sets $key to one that both have. Else $key is empty, and the settings of git decide.
choose_key() {
  local line
  key="" new=""
  signers "$1" "$T/now"
  keys "$T/last" | cut -d ' ' -f 1,2 >"$T/trusted"
  while read -r line; do
    if grep -qxF "$(cut -d ' ' -f 1,2 <<<"$line")" "$T/trusted"; then
      key=${key:-$line}
    else
      new=1
    fi
  done < <(keys "$T/now")
  [ -n "$key" ] || die "no key in allowed_signers can sign this release. See \"Replace a key\" in docs/operations.md"
  [ -n "$new" ] || key=""
}
# on_main <commit>: true when only commits to CHANGELOG.md, one after the other, are on top of $main.
on_main() {
  contains "$1" "$main" && [ -z "$(git rev-list --min-parents=2 "$main..$1")" ] &&
    [ -z "$(git diff --name-only "$main" "$1" -- . ':(exclude)CHANGELOG.md')" ]
}
# changelog: puts the version and the date of today in CHANGELOG.md of the worktree.
changelog() {
  local file=$W/CHANGELOG.md
  awk -v v="$version" -v day="$(date +%F)" '
    /^## / && ($2 == v "" || $2 == v ",") { has = 1 }
    { line[NR] = $0 }
    END {
      for (i = 1; i <= NR; i++) {
        split(line[i], w, " ")
        if (has && w[1] == "##" && (w[2] "" == v "" || w[2] == v ",")) print "## " v ", " day
        else if (!has && line[i] == "## Next release") print line[i] "\n\n## " v ", " day
        else print line[i]
      }
    }' "$file" >"$T/changelog"
  awk -v v="$version," '/^## / { on = $2 == v; next } on && NF { n++ } END { exit !n }' "$T/changelog" ||
    die "CHANGELOG.md has no text for version $version"
  cat "$T/changelog" >"$file"
  git -C "$W" diff --quiet || git -C "$W" -c commit.gpgsign=false commit -q -m "Name version $version in the changelog" CHANGELOG.md
}

release() {
  local old c
  echo
  echo "== Release $version"
  subject=$marker$version key=""
  commit=$(git log --first-parent --no-show-signature --format='%H %s' "$main" | awk -v s="$subject" 'substr($0, 42) == s && !n++ { print $1 }')
  if [ -n "$commit" ]; then
    echo "It is already on main: $commit"
    [ "$commit" = "$main" ] || echo "WARNING: main has a newer commit, so the updaters do not see this release."
  else
    last_release
    newer "$version" "$last_version" || die "version $version is not higher than the last version $last_version"
    old=$(remote_at release-next) commit=$main
    [ -z "$old" ] || contains "$main" "$old" || on_main "$old" || in_the_way release-next
    for c in $old $(saved "release-$version"); do
      if on_main "$c" && contains "$c" "$commit"; then commit=$c; fi
    done
    case "$(subject_of "$commit")" in
      "$subject") echo "Its signed commit is there: $commit" ;;
      "$marker"*) die "release-next has another release: $commit" ;;
      *)
        at "$commit"
        changelog
        commit=$(git -C "$W" rev-parse HEAD)
        push release-next
        wait_for ci.yml push release-next
        same_main
        # The script of the last release, because a newer commit of another person can change this list.
        git show "$last:.github/scripts/allowed-signers.sh" >"$T/since.sh"
        (cd "$W" && bash "$T/since.sh" --since-release) >"$T/since" || die "cannot list the changes since the last release"
        show "What the release installs" <"$T/since"
        changes "$last" "$commit" -- .github >"$T/diff"
        show "All changes below .github since release $last_version" <"$T/diff"
        ask "Did you read the list, each change that you did not know, and each change below .github?"
        choose_key "$commit"
        sign commit --allow-empty
        save "release-$version" "$commit" ;;
    esac
    # The updaters and release.yml take only a key of the last release. "--tip" looks at the keys of today.
    if [ -z "$dry" ] && ! signed "$commit" "$T/last"; then
      forget "release-$version"
      die "a key that release $last_version does not trust signed $commit, so no updater takes it. $again, and use another key"
    fi
    tip
    push release-next
    wait_for ci.yml push release-next
    same_main
    tip
    push main
    forget "release-$version"
  fi
  wait_for ci.yml push main
  wait_for release.yml workflow_run main
  if [ -n "$dry" ]; then echo "dry run: compare the files of v$version on GitHub with SHA256SUMS"; return; fi
  c=$("$here/release-publish.sh" state "$version" "$commit") && [ "$c" = published ] ||
    die "the workflow release is green, but v$version is not complete: $c. See https://github.com/$repo/releases"
  echo
  echo "Release $version is out, with all files and good checksums: https://github.com/$repo/releases/tag/v$version"
  echo "Next, on one relay: sudo agent-sign-update now && sudo agent-sign health"
  echo "Then on the Mac: agent-sign-desk update now"
  echo "Push nothing else to main until every part has the release."
}

dry="" version="" prs=()
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) dry=1 ;;
    --land) [[ "${2:-}" =~ ^[1-9][0-9]*$ ]] || usage; prs+=("$2"); shift ;;
    *) if [ -n "$version" ] || ! is_version "$1"; then usage; fi; version=$1 ;;
  esac
  shift
done
[ -n "$version" ] || [ "${#prs[@]}" -gt 0 ] || usage
for tool in git gh jq ssh-keygen; do command -v "$tool" >/dev/null || die "there is no $tool here"; done
cd "$(git rev-parse --show-toplevel)"
[ -z "$(git status --porcelain)" ] || die "this folder has changes. Commit them, or use a clean clone"
[ "$(git rev-parse --is-shallow-repository)" = false ] || die "this clone does not have the whole history. Run: git fetch --unshallow"
# GitHub follows an old name of the repo, so ask it for the present one.
while read -r url; do
  slug=$(sed -nE 's,^(https://|ssh://git@|git@)github\.com[:/]([^/]+/[^/]+)$,\2,p' <<<"${url%.git}")
  [ -n "$slug" ] && [ "$(gh api "repos/$slug" --jq .full_name)" = "$repo" ] || die "the remote origin is not $repo on GitHub"
done < <(git config --get-all remote.origin.url; git config --get-all remote.origin.pushurl || true)

T=$(mktemp -d)
W=$T/work
trap 'git worktree remove --force "$W" 2>/dev/null || true; rm -rf "$T"' EXIT
main=$(new_main) commit=$main
git worktree add -q --detach "$W" "$main"
for n in ${prs[@]+"${prs[@]}"}; do land "$n"; done
[ -z "$version" ] || release
[ -z "$dry" ] || echo "dry run: GitHub is as before."
