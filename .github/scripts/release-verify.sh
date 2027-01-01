#!/bin/bash
# Decides if a commit of main is a release that GitHub gets files for.
#   .github/scripts/release-verify.sh <commit> <notes file> [published]
# It writes release=true or release=false to $GITHUB_OUTPUT, and for a release also version=, commit=, and the notes.
#   no release subject                 exit 0, release=false
#   a release that is published        exit 0, release=false
#   a release with a problem           exit 1
# With "published", it is the other way around: only a good release that is published gives release=true, and
# everything else is exit 1. The workflow app-store uses this.
# The rules are those of agent-sign-update: is_release, verify, and check_revoked. The keys come from the
# trusted release before this one, so a commit does not vouch for its own new key. Only the first release of
# this project has no release before it, and this script names it. The version must also be higher than the last one, and the key must still be on main.
# Only the line of first parents can have a release before this one. Another person can put a commit with a
# release subject and a key of their own into a branch, and the merge brings it to main.
# So main must keep its releases on that line: "allowed-signers.sh --tip" checks this before a push.
# Run it in a full clone. It needs gh with a token that reads the repo, and jq.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck disable=SC1091
. "$here/release-lib.sh"
commit=$1 notes=$2 mode=${3:-} repo=$GITHUB_REPOSITORY
marker="Agent Sign release: "
# Release 1.0.0. Only release_test.sh names another one.
first=${AGENT_SIGN_FIRST_RELEASE:-d22e8f3849b0a7a07526c30f67cab1f99bac56b4}
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

subject() { g cat-file commit "$1" | awk 'body && !n++ { print } /^$/ { body = 1 }'; }
is_release() { [[ "$(subject "$1")" == "$marker"*[![:space:]]* ]]; }
version_of() { subject "$1" | awk '{ print $4 }'; }
# keeps <commit> <release>: true when the allowed_signers of the commit holds the key that signed the release.
keeps() {
  signers "$1" "$T/at"
  signed "$2" "$T/at"
}
# revoked <release> <base>: true when a trusted commit between the two removed the key that signed the
# release. The same two steps as "check_revoked" in agent-sign-update.
revoked() {
  local c removed=""
  g rev-list --reverse --topo-order --full-history "$2..$1" -- allowed_signers >"$T/changes" || die "cannot list the commits"
  while read -r c; do
    [ "$c" = "$1" ] || keeps "$c" "$1" || removed=1
  done <"$T/changes"
  [ -n "$removed" ] || return 1
  cp "$T/base" "$T/trusted"
  g rev-list --reverse --topo-order "$2..$1" >"$T/commits" || die "cannot list the commits"
  while read -r c; do
    [ "$c" != "$1" ] || continue
    signed "$c" "$T/trusted" || continue
    keeps "$c" "$1" || return 0
    { echo; cat "$T/at"; } >>"$T/trusted"
  done <"$T/commits"
  return 1
}
# trusted <release> <base>: true when the release counts. Else the reason is in $why. An empty base: there
# is no trusted release before it.
trusted() {
  why="no key in its own allowed_signers signed it"
  signers "$1" "$T/own"
  signed "$1" "$T/own" || return 1
  [ -n "$2" ] || return 0
  why="no key in the allowed_signers of the last release $2 signed it"
  signers "$2" "$T/base"
  signed "$1" "$T/base" || return 1
  why="a later signed commit revoked the key that signed it"
  ! revoked "$1" "$2"
}
# ci_passed: true when the job "check" passed in a run of ci.yml for the push of this commit to main.
ci_passed() {
  local id ids ok
  ids=$(gh api "repos/$repo/actions/workflows/ci.yml/runs?event=push&branch=main&head_sha=$commit&per_page=100" |
    jq -r --arg c "$commit" --arg r "$repo" '.workflow_runs[] | select(.event == "push" and .head_branch == "main"
      and .head_sha == $c and .head_repository.full_name == $r) | .id') || die "cannot read the runs of ci"
  for id in $ids; do
    ok=$(gh api "repos/$repo/actions/runs/$id/jobs?per_page=100" |
      jq 'any(.jobs[]; .name == "check" and .conclusion == "success")') || die "cannot read the jobs of run $id"
    [ "$ok" != true ] || return 0
  done
  return 1
}

is_commit "$commit" || die "the commit must have 40 lower-case hex digits"
fetch_main
if ! is_release "$commit"; then
  [ "$mode" != published ] || die "$commit is not a release"
  notice "$commit is not a release. There is nothing to publish."
  echo "release=false" >>"$GITHUB_OUTPUT"
  exit 0
fi
ci_passed || die "the job check of ci did not pass for the push of $commit to main"

# First the release alone. So when git cannot check signatures at all, the script stops here.
trusted "$commit" "" || die "refuse the release $commit: $why"
g rev-list --first-parent "$commit" >"$T/line"
grep -qxF "$first" "$T/line" || die "the first release $first is not on the line of first parents of $commit"
base="" last=""
# The releases of the line from the first one on.
g rev-list --first-parent --reverse --fixed-strings --grep="$marker" "$commit" | sed -n "/^$first\$/,\$p" >"$T/releases"
while read -r c; do
  [ "$c" != "$commit" ] || continue
  is_release "$c" || continue
  if ! trusted "$c" "$base"; then
    echo "ignore the release $c: $why"
    continue
  fi
  base=$c
  v=$(version_of "$c")
  if is_version "$v"; then last=$v; fi
done <"$T/releases"
[ -n "$base" ] || [ "$commit" = "$first" ] || die "the first release $first has no good signature"
# The releases on GitHub say if this script missed one. A release that came later does not matter.
"$here/release-publish.sh" published >"$T/published" || { cat "$T/published"; exit 1; }
while read -r v c; do
  g merge-base --is-ancestor "$c" refs/remotes/origin/main 2>/dev/null || die "the published release v$v is on $c, which is not on main"
  if [ "$commit" = "$first" ] || g merge-base --is-ancestor "$commit" "$c"; then continue; fi
  g merge-base --is-ancestor "$c" "$base" || die "the last trusted release $base is older than the published release v$v"
done <"$T/published"
trusted "$commit" "$base" || die "refuse the release $commit: $why"
if [ -n "$base" ]; then
  echo "the last release is $base${last:+, version $last}"
else
  notice "This is the first release, so no earlier key vouches for it."
fi
version=$(version_of "$commit")
is_version "$version" || die "the release $commit has no version of 1 to 3 numbers"
[ -z "$last" ] || newer "$version" "$last" || die "version $version is not higher than the last version $last"

state=$("$here/release-publish.sh" state "$version" "$commit") || { echo "$state"; exit 1; }
if [ "$mode" = published ]; then
  [ "$state" = published ] || die "version $version is not published"
elif [ "$state" = published ]; then
  notice "Version $version is published from $commit. There is nothing to do."
  echo "release=false" >>"$GITHUB_OUTPUT"
  exit 0
fi

main_has_key

# The text below "## <version>" or "## <version>, <date>". Its links are relative to the root of the repo.
g cat-file blob "$commit:CHANGELOG.md" 2>/dev/null >"$T/changelog" || : >"$T/changelog"
# A heading in a block of code is no heading. A fence ends with at least as many of the same characters.
awk -v version="$version" '
  match($0, /^ ? ? ?(```+|~~~+)/) {
    mark = substr($0, 1, RLENGTH); sub(/^ */, "", mark)
    if (fence == "") fence = mark
    else if (index(mark, fence) == 1 && substr($0, RLENGTH + 1) ~ /^[ \t]*$/) fence = ""
  }
  fence == "" && /^## / { on = ($2 "" == version "" || $2 == version ","); next }
  on && (n || NF) { n++; print }' "$T/changelog" |
  sed -E "s,\]\(([A-Za-z0-9_./-]+(#[^)]*)?)\),](https://github.com/$repo/blob/$commit/\1),g" >"$notes"
if [ ! -s "$notes" ]; then
  # The release commit is on main, so nobody can add the heading now. Do not stop for it.
  echo "::warning::CHANGELOG.md has no text below the heading of version $version"
  echo "See [CHANGELOG.md](https://github.com/$repo/blob/$commit/CHANGELOG.md)." >"$notes"
fi
cat >>"$notes" <<NOTES

---

Built from the commit $commit. Before you use a file,
[check the download](https://github.com/$repo/blob/main/docs/operations.md#check-a-download).
NOTES
printf '%s\n' release=true "version=$version" "commit=$commit" >>"$GITHUB_OUTPUT"
notice "$commit is the release $version."
