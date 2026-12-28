#!/bin/bash
# Decides if a commit of main is a release that GitHub gets files for.
#   .github/scripts/release-verify.sh <commit> <notes file>
# It writes release=true or release=false to $GITHUB_OUTPUT, and for a release also version=, commit=, and the notes.
#   no release subject                 exit 0, release=false
#   a release that is published        exit 0, release=false
#   a release with a problem           exit 1
# The rules are those of agent-sign-update: is_release, verify, and check_revoked. The keys come from the
# trusted release before this one, so a commit does not vouch for its own new key. The first release has only
# its own keys. The version must also be higher than the last one.
# It needs a full clone with origin/main, gh with a token that reads the repo, and jq.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck disable=SC1091
. "$here/release-lib.sh"
commit=$1 notes=$2 repo=$GITHUB_REPOSITORY
marker="Agent Sign release: "
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

g() { GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_NO_REPLACE_OBJECTS=1 git "$@"; }
# signed <commit> <allowed_signers>: when git cannot finish the check, that is no answer.
signed() {
  local rc=0
  g -c gpg.format=ssh -c "gpg.ssh.allowedSignersFile=$2" -c gpg.minTrustLevel=fully \
    -c gpg.ssh.program=/usr/bin/ssh-keygen -c gpg.program=/bin/false \
    -c gpg.openpgp.program=/bin/false -c gpg.x509.program=/bin/false verify-commit "$1" >/dev/null 2>&1 || rc=$?
  [ "$rc" -le 1 ] || die "cannot check the signature of $1: git ended with $rc"
  return "$rc"
}
subject() { g cat-file commit "$1" | awk 'body && !n++ { print } /^$/ { body = 1 }'; }
is_release() { [[ "$(subject "$1")" == "$marker"*[![:space:]]* ]]; }
version_of() { subject "$1" | awk '{ print $4 }'; }
# keeps <commit> <release>: true when the allowed_signers of the commit holds the key that signed the release.
keeps() {
  g cat-file blob "$1:allowed_signers" >"$T/at" 2>/dev/null || : >"$T/at"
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
  g cat-file blob "$1:allowed_signers" >"$T/own" 2>/dev/null || return 1
  signed "$1" "$T/own" || return 1
  [ -n "$2" ] || return 0
  why="no key in the allowed_signers of the last release $2 signed it"
  g cat-file blob "$2:allowed_signers" >"$T/base" || die "cannot read the allowed_signers of $2"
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
g merge-base --is-ancestor "$commit" refs/remotes/origin/main 2>/dev/null || die "$commit is not on main"
if ! is_release "$commit"; then
  notice "$commit is not a release. There is nothing to publish."
  echo "release=false" >>"$GITHUB_OUTPUT"
  exit 0
fi
ci_passed || die "the job check of ci did not pass for the push of $commit to main"

base="" last="" why=""
g rev-list --reverse --topo-order --fixed-strings --grep="$marker" "$commit" >"$T/releases"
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
if [ "$state" = published ]; then
  notice "Version $version is published from $commit. There is nothing to do."
  echo "release=false" >>"$GITHUB_OUTPUT"
  exit 0
fi

# The text below "## <version>" or "## <version>, <date>". Its links are relative to the root of the repo.
g cat-file blob "$commit:CHANGELOG.md" 2>/dev/null >"$T/changelog" || : >"$T/changelog"
awk -v version="$version" '
  /^## / { on = ($2 == version || $2 == version ","); next }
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
