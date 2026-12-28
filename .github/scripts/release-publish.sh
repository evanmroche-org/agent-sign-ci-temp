#!/bin/bash
# Publishes the files of a release on GitHub. It never changes a published release.
#   .github/scripts/release-publish.sh state <version> <commit>
#       Prints "published" when the release is complete, and "none" when it is not published yet. A tag on
#       another commit, or a published release with other files, is an error.
#   .github/scripts/release-publish.sh published
#       Prints "<version> <commit>" for each published release with a tag v<version>.
#   .github/scripts/release-publish.sh sums <folder> <version>
#       Checks that the folder has each file of the release and no other one, and writes SHA256SUMS.
#   .github/scripts/release-publish.sh publish <folder> <version> <commit> <notes file>
#       Makes a draft, uploads, compares what GitHub holds with SHA256SUMS, and publishes the draft.
#       After a run that stopped, run it again: it replaces the draft of that run. Run it in a full clone,
#       because it looks at the newest main just before it publishes the draft.
# It needs gh, GITHUB_REPOSITORY, and jq. "publish" needs a token that can write contents.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck disable=SC1091
. "$here/release-lib.sh"
repo=$GITHUB_REPOSITORY
wait=${AGENT_SIGN_RELEASE_WAIT:-3}
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

# tag_commit: the commit of the tag, or nothing.
tag_commit() {
  local type sha line
  line=$(gh api "repos/$repo/git/matching-refs/tags/$tag" |
    jq -r --arg r "refs/tags/$tag" '.[] | select(.ref == $r) | "\(.object.type) \(.object.sha)"') || die "cannot read the tags"
  [ -n "$line" ] || return 0
  read -r type sha <<<"$line"
  if [ "$type" = tag ]; then
    sha=$(gh api "repos/$repo/git/tags/$sha" | jq -r .object.sha) || die "cannot read the tag $tag"
  fi
  echo "$sha"
}
# releases: every release that this token can see, as one JSON list. Only a token that can write sees drafts.
releases() { gh api --paginate "repos/$repo/releases?per_page=100" | jq -s 'flatten(1)'; }
# with_tag <true|false>: the IDs of the drafts, or of the published release, with this tag.
with_tag() {
  releases | jq -r --arg t "$tag" --argjson d "$1" '.[] | select(.tag_name == $t and .draft == $d) | .id'
}
# download <release id>: puts what GitHub holds in $T/held, and checks that it is each file and no other one.
download() {
  local id name
  rm -rf "$T/held"
  mkdir "$T/held"
  gh api --paginate "repos/$repo/releases/$1/assets?per_page=100" | jq -s 'flatten(1)' >"$T/assets.json" || return 1
  { assets "$version"; echo SHA256SUMS; } | sort >"$T/want"
  jq -r '.[] | select(.state == "uploaded") | .name' "$T/assets.json" | sort >"$T/names"
  cmp -s "$T/want" "$T/names" || return 1
  jq -r '.[] | "\(.id) \(.name)"' "$T/assets.json" >"$T/ids"
  while read -r id name; do
    gh api -H "Accept: application/octet-stream" "repos/$repo/releases/assets/$id" >"$T/held/$name" </dev/null || return 1
  done <"$T/ids"
  check_sums "$T/held"
}
# check_sums <folder>: true when SHA256SUMS lists each file of the release, and each one matches.
check_sums() {
  sed -nE 's/^[0-9a-f]{64}  //p' "$1/SHA256SUMS" | sort >"$T/listed" || return 1
  assets "$version" | cmp -s - "$T/listed" || return 1
  (cd "$1" && sha256 -c SHA256SUMS >/dev/null 2>&1)
}
# state: sets $state to "none" or "published".
state() {
  local at id
  at=$(tag_commit) || die "cannot read the tag $tag"
  if [ -n "$at" ] && [ "$at" != "$commit" ]; then die "the tag $tag is on $at, not on $commit"; fi
  tagged=$at state=none
  id=$(with_tag false) || die "cannot read the releases"
  [ -n "$id" ] || return 0
  [ -n "$at" ] || die "the published release $tag has no tag"
  download "$id" || die "the published release $tag does not have the files that this script makes. Nothing changed"
  state=published
}
cmd_published() {
  local t
  releases | jq -r '.[] | select(.draft == false) | .tag_name' >"$T/tags" || die "cannot read the releases"
  while read -r tag; do
    is_version "${tag#v}" && [ "$tag" != "${tag#v}" ] || continue
    t=$(tag_commit </dev/null) || die "cannot read the tag $tag"
    [ -n "$t" ] || die "the published release $tag has no tag"
    echo "${tag#v} $t"
  done <"$T/tags"
}
# highest: true when no published release has a higher version.
highest() {
  local t
  releases | jq -r '.[] | select(.draft == false) | .tag_name' >"$T/tags" || die "cannot read the releases"
  while read -r t; do
    if is_version "${t#v}" && newer "${t#v}" "$version"; then return 1; fi
  done <"$T/tags"
}

cmd_sums() {
  local f
  (cd "$dir" && ls -A) | grep -vx SHA256SUMS | sort >"$T/names" || true
  assets "$version" | cmp -s - "$T/names" || { cat "$T/names"; die "the folder does not have exactly the files of a release"; }
  while read -r f; do
    if [ ! -f "$dir/$f" ] || [ -L "$dir/$f" ] || [ ! -s "$dir/$f" ]; then die "$f is not a file with data"; fi
  done <"$T/names"
  # shellcheck disable=SC2046 # the names have no spaces
  (cd "$dir" && sha256 $(assets "$version") >SHA256SUMS)
  cat "$dir/SHA256SUMS"
}

cmd_publish() {
  local id latest files=() f
  check_sums "$dir" || die "the files do not match SHA256SUMS"
  state
  if [ "$state" = published ]; then
    notice "$tag is published from $commit. Nothing changed."
    return 0
  fi
  releases | jq -r --arg t "$tag" '.[] | select(.tag_name == $t and .draft) | "\(.id) \(.author.login)"' >"$T/drafts" ||
    die "cannot read the releases"
  while read -r id f; do
    [ "$f" = "github-actions[bot]" ] || die "a person made the draft $id for $tag. Delete it, then run this again"
    echo "delete the draft $id of an earlier run"
    gh api -X DELETE "repos/$repo/releases/$id" </dev/null
  done <"$T/drafts"

  files=("$dir/SHA256SUMS")
  while read -r f; do files+=("$dir/$f"); done < <(assets "$version")
  # GitHub refuses a target with other workflow files than main has, also when the tag is there. So name the
  # target only when GitHub must make the tag.
  if [ -n "$tagged" ]; then set -- --verify-tag; else set -- --target "$commit"; fi
  gh release create "$tag" --repo "$repo" --draft --title "Agent Sign $version" --notes-file "$notes" "$@" "${files[@]}" ||
    die "cannot make the draft. After a 403, main has other workflow files than $commit. Then push the tag by hand and run this again: git push origin $commit:refs/tags/$tag"

  # The list can be some seconds behind.
  for _ in 1 2 3 4 5; do
    id=$(with_tag true) || die "cannot read the releases"
    [ -z "$id" ] || break
    sleep "$wait"
  done
  [[ "$id" =~ ^[0-9]+$ ]] || die "cannot find one draft for $tag"
  download "$id" || die "GitHub does not hold the files of the draft $id as they were built"
  cmp -s "$dir/SHA256SUMS" "$T/held/SHA256SUMS" || die "GitHub holds another SHA256SUMS"
  # The upload took some time. So look again at what can change: the keys on main, and the tag.
  fetch_main
  main_has_key
  tagged=$(tag_commit) || die "cannot read the tag $tag"
  if [ -n "$tagged" ] && [ "$tagged" != "$commit" ]; then die "the tag $tag is on $tagged, not on $commit"; fi
  if highest; then latest=true; else latest=false; fi
  gh api -X PATCH "repos/$repo/releases/$id" -F draft=false -f make_latest="$latest" >/dev/null
  for _ in 1 2 3 4 5; do
    tagged=$(tag_commit) || die "cannot read the tag $tag"
    [ -z "$tagged" ] || break
    sleep "$wait"
  done
  [ "$tagged" = "$commit" ] || die "$tag is published, but its tag is on ${tagged:-no commit}, not on $commit"
  notice "Published $tag from $commit."
}

cmd=${1:-}
case "$cmd" in
  state) version=$2 commit=$3 ;;
  sums) dir=$2 version=$3 commit="" ;;
  publish) dir=$2 version=$3 commit=$4 notes=$5 ;;
  published) cmd_published; exit 0 ;;
  *) die "usage: release-publish.sh state|published|sums|publish" ;;
esac
is_version "$version" || die "bad version"
if [ "$cmd" != sums ] && ! is_commit "$commit"; then die "bad commit"; fi
tag=v$version
case "$cmd" in
  state) state; echo "$state" ;;
  sums) cmd_sums ;;
  publish) cmd_publish ;;
esac
