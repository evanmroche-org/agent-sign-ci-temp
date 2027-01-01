#!/bin/bash
# Tests the release scripts in throwaway repos, with throwaway keys and a stand-in for gh.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
for tool in git ssh-keygen jq; do
  command -v $tool >/dev/null || { echo "SKIP: no $tool here"; exit 0; }
done
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
unset SSH_AUTH_SOCK GH_TOKEN GITHUB_TOKEN
export HOME=$T GIT_CONFIG_GLOBAL=$T/gitconfig GIT_CONFIG_NOSYSTEM=1
git config --global user.name Test
git config --global user.email test@example.com
git config --global init.defaultBranch main
export GITHUB_REPOSITORY=owner/repo GITHUB_OUTPUT=$T/output GH=$T/gh AGENT_SIGN_RELEASE_WAIT=0
fails=0
# want <exit code> <text in the output> <name> <command...>
want() {
  local code=$1 text=$2 name=$3 got=0 out
  shift 3
  out=$("$@" 2>&1) || got=$?
  [ "$got" = 0 ] || got=1
  if [ "$got" = "$code" ] && [[ "$out" == *"$text"* ]]; then echo "ok: $name"; return; fi
  echo "FAIL: $name: exit $got, want $code with '$text'"; echo "$out"; fails=$((fails + 1))
}

# --- The stand-in for gh. $GH has releases.json, refs.json, runs.json, jobs.json, and the uploaded files.
# GH_FAIL: "upload" stops in the middle of the uploads, "damage" changes a file, "forbid" refuses a target,
# "retag" puts the new tag on another commit. The program $GH/hook runs when the uploads are there.
mkdir -p "$T/bin"
cat >"$T/bin/gh" <<'GH'
#!/bin/bash
set -euo pipefail
change() { local f=$1; shift; jq "$@" "$GH/$f" >"$GH/new" && mv "$GH/new" "$GH/$f"; }
echo "$*" >>"$GH/calls"
if [ "$1 $2" = "release create" ]; then
  tag=$3 target="" files=()
  shift 3
  while [ $# -gt 0 ]; do
    case $1 in
      --target) target=$2; shift 2 ;;
      --repo | --title | --notes-file) shift 2 ;;
      --draft | --verify-tag) shift ;;
      *) files+=("$1"); shift ;;
    esac
  done
  if [ "${GH_FAIL:-}" = forbid ] && [ -n "$target" ]; then echo "HTTP 403" >&2; exit 1; fi
  id=$((100 + $(wc -l <"$GH/calls")))
  change releases.json --argjson i $id --arg t "$tag" --arg c "$target" \
    '. + [{id: $i, tag_name: $t, draft: true, target: $c, author: {login: "github-actions[bot]"}, assets: []}]'
  n=0
  for f in "${files[@]}"; do
    n=$((n + 1))
    if [ "${GH_FAIL:-}" = upload ] && [ $n = 4 ]; then echo "connection reset" >&2; exit 1; fi
    cp "$f" "$GH/files/$id$n"
    if [ "${GH_FAIL:-}" = damage ] && [ $n = 4 ]; then echo x >>"$GH/files/$id$n"; fi
    change releases.json --argjson i $id --argjson a "$id$n" --arg n "$(basename "$f")" \
      'map(if .id == $i then .assets += [{id: $a, name: $n, state: "uploaded"}] else . end)'
  done
  exit
fi
[ "$1" = api ]
shift
method=GET latest=""
while [ $# -gt 1 ]; do
  case $1 in
    -X) method=$2; shift 2 ;;
    -H | -F) shift 2 ;;
    -f) latest=${2#make_latest=}; shift 2 ;;
    --paginate) shift ;;
    *) path=$1; shift ;;
  esac
done
path=${1:-$path}
case $path in -* | make_latest=* ) exit 9 ;; esac
path=${path%%\?*}
path=${path#repos/owner/repo/}
id=${path##*/}
case "$method $path" in
  "GET actions/workflows/ci.yml/runs") cat "$GH/runs.json" ;;
  "GET actions/runs/"*/jobs) cat "$GH/jobs.json" ;;
  "GET git/matching-refs/tags/"*) jq --arg r "refs/tags/$id" '[.[] | select(.ref | startswith($r))]' "$GH/refs.json" ;;
  "GET git/tags/"*) jq '{object: {type: "commit", sha: .peeled}}' "$GH/tag.json" ;;
  "GET releases") cat "$GH/releases.json" ;;
  "GET releases/"*/assets) if [ -x "$GH/hook" ]; then "$GH/hook"; fi; id=${path#releases/}; jq --argjson i "${id%/assets}" '.[] | select(.id == $i) | .assets' "$GH/releases.json" ;;
  "GET releases/assets/"*) cat "$GH/files/$id" ;;
  "DELETE releases/"*) change releases.json --argjson i "$id" 'map(select(.id != $i))' ;;
  "PATCH releases/"*)
    read -r tag target <<<"$(jq -r --argjson i "$id" '.[] | select(.id == $i) | "\(.tag_name) \(.target)"' "$GH/releases.json")"
    change releases.json --argjson i "$id" --arg l "$latest" 'map(if .id == $i then .draft = false | .latest = $l else . end)'
    [ "${GH_FAIL:-}" != retag ] || target=0000000000000000000000000000000000000000
    [ -z "$target" ] || change refs.json --arg r "refs/tags/$tag" --arg c "$target" '. + [{ref: $r, object: {type: "commit", sha: $c}}]' ;;
  *) echo "gh stand-in: $method $path" >&2; exit 9 ;;
esac
GH
chmod +x "$T/bin/gh"
export PATH=$T/bin:$PATH

for k in owner second stranger; do ssh-keygen -q -t ed25519 -N '' -C '' -f "$T/$k"; done
signers() { local k; for k in "$@"; do echo "owner namespaces=\"git\" $(cat "$T/$k.pub")"; done >allowed_signers; git add allowed_signers; }
as() { git -c gpg.format=ssh -c user.signingkey="$T/$1" commit -q --allow-empty -S -m "$2"; }
github() {
  rm -rf "$GH"
  mkdir -p "$GH/files"
  echo '[]' >"$GH/releases.json"
  echo '[]' >"$GH/refs.json"
  echo '{"jobs": [{"name": "go", "conclusion": "success"}, {"name": "check", "conclusion": "success"}]}' >"$GH/jobs.json"
}
# The repo is its own remote, so a fetch gets its branch main.
repo() { rm -rf "$T/repo"; git init -q "$T/repo"; cd "$T/repo"; git remote add origin "$T/repo"; github; signers owner; as owner one; }
# pin: HEAD is the first release from here on. Without it, the script takes the real first release of this project.
pin() { AGENT_SIGN_FIRST_RELEASE=$(git rev-parse HEAD); export AGENT_SIGN_FIRST_RELEASE; }
# verify [commit] [published]: as the workflow does it, after a push of HEAD to main.
verify() {
  local c=${1:-$(git rev-parse HEAD)}
  git fetch -q origin +refs/heads/main:refs/remotes/origin/main
  : >"$GITHUB_OUTPUT"
  [ -n "${KEEP_RUNS:-}" ] || jq -n --arg c "$c" '{workflow_runs: [{id: 7, event: "push", head_branch: "main", head_sha: $c,
    head_repository: {full_name: "owner/repo"}}]}' >"$GH/runs.json"
  "$here/release-verify.sh" "$c" "$T/notes" "${2:-}" && cat "$GITHUB_OUTPUT"
}

repo
want 0 "release=false" "a commit with no release subject is no release" verify
git commit -q --allow-empty -m "unsigned"
want 0 "release=false" "an unsigned commit that is no release is fine" verify
as owner "Agent Sign release: "
want 0 "release=false" "a release subject with no text is no release" verify
as owner "Agent Sign release: 1.4.0"
want 1 "the first release d22e8f3849b0a7a07526c30f67cab1f99bac56b4 is not" "a release without the real first release below it fails" verify
pin
want 0 "This is the first release" "the first release has a notice" verify
want 0 $'release=true\nversion=1.4.0\ncommit='"$(git rev-parse HEAD)" "a signed release gives the version and the commit" verify
as owner "between"
as owner "Agent Sign release: 1.5.0 clearer cards"
want 0 "version=1.5.0" "the second release is good" verify
want 0 "the last release is $(git rev-parse HEAD~2), version 1.4.0" "the last release is the base" verify
good=$(git rev-parse HEAD)

for v in 1.5.0 1.5 1.4.9 1.05.0 0.9; do
  git reset -q --hard "$good"
  as owner "Agent Sign release: $v"
  want 1 "is not higher than the last version 1.5.0" "version $v after 1.5.0 fails" verify
done
for v in v1.6.0 1.6.0-rc1 1.6.0.1 clearer 1234567890; do
  git reset -q --hard "$good"
  as owner "Agent Sign release: $v"
  want 1 "has no version of 1 to 3 numbers" "the version $v fails" verify
done
for v in 1.10 2 1.5.1; do
  git reset -q --hard "$good"
  as owner "Agent Sign release: $v"
  want 0 "version=$v" "version $v after 1.5.0 is good" verify
done

git reset -q --hard "$good"
git commit -q --allow-empty -m "Agent Sign release: 1.6.0"
want 1 "no key in its own allowed_signers signed it" "an unsigned release fails" verify
git reset -q --hard "$good"
as stranger "Agent Sign release: 1.6.0"
want 1 "no key in its own allowed_signers signed it" "a release with the wrong key fails" verify
git reset -q --hard "$good"
signers owner stranger
as stranger "Agent Sign release: 1.6.0"
want 1 "no key in the allowed_signers of the last release" "a release cannot bring its own key" verify
# An ignored release is no base, so the owner can go on.
as owner "Agent Sign release: 1.5.1"
want 0 "ignore the release $(git rev-parse HEAD~1)" "a release that does not count is not the base" verify
git reset -q --hard "$good"
signers owner second
as owner "Agent Sign release: 1.6.0"
as second "Agent Sign release: 1.7.0"
want 0 "version=1.7.0" "a new key counts after a release by an old key" verify
signers owner
as owner "revoke"
signers owner second
as second "Agent Sign release: 1.8.0"
want 1 "a later signed commit revoked the key" "a revoked key cannot come back with its own release" verify
git reset -q --hard HEAD~1
as second "Agent Sign release: 1.8.0"
want 1 "no key in its own allowed_signers signed it" "a revoked key cannot sign a release" verify
git reset -q --hard "$good"
signers second
git commit -q -m "a stranger removes the key"
signers owner
as owner "Agent Sign release: 1.6.0"
want 0 "version=1.6.0" "an unsigned commit revokes no key" verify

# --- What a stranger can put into a merged branch, and what is on main after the release.
git reset -q --hard "$good"
bad=$( { git cat-file commit HEAD | sed '/^gpgsig /,/END SSH/d;/^$/,$d'; printf 'gpgsig garbage\n\nAgent Sign release: 1.5.5\n'; } |
  git hash-object -t commit -w --stdin)
git reset -q --hard "$bad"
as owner "Agent Sign release: 1.6.0"
want 0 "version=1.6.0" "an older release with a broken signature is no base and blocks nothing" verify
want 1 "cannot check the signature of $bad" "a release with a broken signature stops the check" verify "$bad"
git reset -q --hard "$good"
signers second
bad=$( { echo "tree $(git write-tree)"; echo "parent $good"; echo "author a <a@example.com> 1 +0000"; echo "committer a <a@example.com> 1 +0000"
  printf 'gpgsig garbage\n\nx\n'; } | git hash-object -t commit -w --stdin)
git reset -q --hard "$bad"
signers owner
as owner "Agent Sign release: 1.6.0"
want 0 "version=1.6.0" "a commit with a broken signature revokes no key and blocks nothing" verify

git reset -q --hard "$good"
git commit -q --allow-empty -m "Agent Sign release: 1.6.0"
unsigned=$(git rev-parse HEAD)
git reset -q --hard "$good"
as owner "Agent Sign release: 1.6.0"
git replace "$unsigned" HEAD
git reset -q --hard "$unsigned"
want 1 "no key in its own allowed_signers signed it" "a replace object does not sign a release" verify "$unsigned"
git replace -d "$unsigned" >/dev/null

git reset -q --hard "$good"
ln -sf "$(cat allowed_signers)" allowed_signers
git add . && as owner "Agent Sign release: 1.6.0"
want 1 "no key in its own allowed_signers signed it" "a link in place of allowed_signers holds no keys" verify

git reset -q --hard "$good"
signers owner second
as owner "Agent Sign release: 1.6.0"
as second "Agent Sign release: 1.7.0"
late=$(git rev-parse HEAD)
signers owner
as owner "revoke"
want 1 "is not in the allowed_signers of main" "a key that main revoked after the release does not count" verify "$late"

git reset -q --hard "$good"
git clone -q --depth 1 "file://$T/repo" "$T/shallow"
want 1 "shallow" "a shallow clone stops the check" bash -c 'cd "$1" && "$2" "$3" "$4"' sh "$T/shallow" "$here/release-verify.sh" "$good" "$T/notes"

# A pull request from before the first release has a release of its own, and does not show it in its changes.
repo
git checkout -q -b pr
signers stranger
as stranger "Agent Sign release: 0.1"
stranger=$(git rev-parse HEAD)
signers owner
git commit -q -m "restore"
git checkout -q main
as owner "Agent Sign release: 1.0"
first=$(git rev-parse HEAD)
pin
git checkout -q pr
git merge -q -m "merge main" main
git checkout -q main
git merge -q --no-ff -m "land the pull request" pr
as owner "Agent Sign release: 1.1"
want 0 "the last release is $first, version 1.0" "a release in a merged branch is not the base" verify
released() { jq -n --arg t "$1" '[{id: 1, tag_name: $t, draft: false, author: {login: "github-actions[bot]"}, assets: []}]' >"$GH/releases.json"
  jq -n --arg r "refs/tags/$1" --arg c "$2" '[{ref: $r, object: {type: "commit", sha: $c}}]' >"$GH/refs.json"; }
released v1.0 "$first"
want 0 "version=1.1" "the published release is the base" verify
released v1.0.5 "$(git rev-parse HEAD~1)"
want 1 "older than the published release v1.0.5" "a base below the published release is an error" verify
released v0.1 "$(git rev-list --max-parents=0 HEAD)"
want 0 "version=1.1" "a published release below the base is fine" verify
released v9 "$(git commit-tree -m x 'HEAD^{tree}')"
want 1 "is not on main" "a published release off main is an error" verify
# main went to a branch of another person with no merge commit, so its first parents miss the releases.
git checkout -q -b forward "$stranger"
git rm -q --cached allowed_signers
signers owner
as owner "restore"
git merge -q --no-ff -m "merge main" main
git checkout -q -B main forward
as owner "Agent Sign release: 1.2"
want 1 "the first release $first is not" "main on a branch of another person is an error" verify
# The same with a branch of the owner from before the first release. The new key never was in that release.
repo
git checkout -q -b work
signers owner second
as owner "add a key"
git checkout -q main
as owner "Agent Sign release: 1.0"
first=$(git rev-parse HEAD)
pin
git checkout -q work
git merge -q --no-ff -m "merge main" main
as second "Agent Sign release: 1.0.1"
git checkout -q main
git merge -q --ff-only work
want 1 "the first release $first is not" "main on a branch of the owner is no way around the first release" verify
# A later release off the line: GitHub knows it.
git reset -q --hard "$first"
git checkout -q -B work
as owner "work"
git checkout -q main
as owner "Agent Sign release: 1.1"
released v1.1 "$(git rev-parse HEAD)"
git checkout -q work
git merge -q --no-ff -m "merge main" main
as owner "Agent Sign release: 1.2"
git checkout -q main
git merge -q --ff-only work
want 1 "older than the published release v1.1" "a published release off the line of first parents is an error" verify
repo
as owner "Agent Sign release: 0.9"
as owner "Agent Sign release: 1.0"
first=$(git rev-parse HEAD)
pin
want 1 "the first release $first is not" "a release before the first one fails" verify "$(git rev-parse HEAD~1)"
signers owner stranger
git commit -q -m "a new key with no signature"
as stranger "Agent Sign release: 1.1"
released v1.1 "$(git rev-parse HEAD)"
want 0 "This is the first release" "the first release can be published after a newer one" verify "$first"

repo
as owner "Agent Sign release: 1.4.0"
pin
as owner "between"
as owner "Agent Sign release: 1.5.0 clearer cards"
good=$(git rev-parse HEAD)
git checkout -q --detach
as owner "Agent Sign release: 3"
side=$(git rev-parse HEAD)
git checkout -q main
want 1 "is not on main" "a commit of another branch fails" verify "$side"
want 1 "40 lower-case hex digits" "a short commit fails" verify "${good:0:10}"
want 1 "40 lower-case hex digits" "an option in place of a commit fails" verify --help
verify >/dev/null
echo '{"workflow_runs": []}' >"$GH/runs.json"
KEEP_RUNS=1 want 1 "the job check of ci did not pass" "a release with no ci run fails" verify
jq -n --arg c "$good" '{workflow_runs: [{id: 7, event: "pull_request", head_branch: "main", head_sha: $c, head_repository: {full_name: "owner/repo"}},
  {id: 8, event: "push", head_branch: "main", head_sha: $c, head_repository: {full_name: "fork/repo"}}]}' >"$GH/runs.json"
KEEP_RUNS=1 want 1 "the job check of ci did not pass" "a run of a pull request or a fork does not count" verify
echo '{"jobs": [{"name": "check", "conclusion": "failure"}]}' >"$GH/jobs.json"
want 1 "the job check of ci did not pass" "a red ci run fails" verify

# --- The notes.
repo
cat >CHANGELOG.md <<'NOTES'
# Changelog
## Next release
not yet
## 1.4.0, 2026-01-31

**First.** See [the guide](docs/operations.md#update) and [a page](https://example.com/x).
### Fixed
- `$(touch pwned)`

```sh
## a comment
~~~
```
~~~~ text
## 1.3.0
~~~
## another comment
~~~~
last
## 1.3.0, 2026-01-01
old
NOTES
git add . && as owner "Agent Sign release: 1.4.0"
pin
verify >/dev/null
want 0 "" "the notes hold the text of this version only" cmp - "$T/notes" <<NOTES
**First.** See [the guide](https://github.com/owner/repo/blob/$(git rev-parse HEAD)/docs/operations.md#update) and [a page](https://example.com/x).
### Fixed
- \`\$(touch pwned)\`

\`\`\`sh
## a comment
~~~
\`\`\`
~~~~ text
## 1.3.0
~~~
## another comment
~~~~
last

---

Built from the commit $(git rev-parse HEAD). Before you use a file,
[check the download](https://github.com/owner/repo/blob/main/docs/operations.md#check-a-download).
NOTES
as owner "Agent Sign release: 1.5.0"
want 0 "has no text below the heading of version 1.5.0" "a version that the changelog does not have gives a warning" verify
before=$(git rev-parse HEAD)
printf '%s\n' '## 1.10' 'text of 1.10' '## 1.6' 'text of 1.6' '## 1.60' 'text of 1.60' >CHANGELOG.md
git add . && as owner "Agent Sign release: 1.60"
verify >/dev/null
want 0 "text of 1.60" "the version 1.60 has notes" head -n 1 "$T/notes"
want 1 "" "the version 1.6 is another one" grep -Fx "text of 1.6" "$T/notes"
git reset -q --hard "$before"

# --- Publish.
commit=$(git rev-parse HEAD)
other=$(git rev-parse HEAD~1)
files=$T/files
make_files() {
  rm -rf "$files"
  mkdir "$files"
  for f in darwin-amd64.tar.gz darwin-arm64.tar.gz linux-amd64.tar.gz linux-arm64.tar.gz; do echo "$f $1" >"$files/agent-sign-$1-$f"; done
  echo c >"$files/agent-sign-contrib-$1.tar.gz"
  for f in arm64 x86_64; do echo "$f" >"$files/agent-sign-desk-$1-macos-$f.zip"; done
  case $1 in 1.0* | 1.1 | 1.1.0) ;; *) echo get >"$files/get.sh" ;; esac
  "$here/release-publish.sh" sums "$files" "$1"
}
publish() { "$here/release-publish.sh" publish "$files" "${1:-1.5.0}" "${2:-$commit}" "$T/notes"; }
state() { "$here/release-publish.sh" state 1.5.0 "$commit"; }
is() { jq -e "$2" "$GH/$1.json"; }
tag_on() { jq -n --arg r "refs/tags/$1" --arg c "$2" '[{ref: $r, object: {type: "commit", sha: $c}}]' >"$GH/refs.json"; }

want 0 "agent-sign-contrib-1.5.0.tar.gz" "SHA256SUMS has every file" make_files 1.5.0
want 0 "8" "SHA256SUMS has 8 lines" grep -c . "$files/SHA256SUMS"
want 0 "" "SHA256SUMS has get.sh" grep -q '  get.sh$' "$files/SHA256SUMS"
echo x >"$files/extra"
want 1 "exactly the files" "a file too many fails" "$here/release-publish.sh" sums "$files" 1.5.0
rm "$files/extra" "$files/agent-sign-1.5.0-linux-arm64.tar.gz"
want 1 "exactly the files" "a missing file fails" "$here/release-publish.sh" sums "$files" 1.5.0
make_files 1.5.0 >/dev/null
rm "$files/get.sh"
want 1 "exactly the files" "a release without get.sh fails" "$here/release-publish.sh" sums "$files" 1.5.0
for v in 1.0.1 1.1 1.1.0; do want 0 "" "version $v has no get.sh" make_files $v; done
echo x >"$files/get.sh"
want 1 "exactly the files" "get.sh in version 1.1.0 fails" "$here/release-publish.sh" sums "$files" 1.1.0
for v in 1.1.1 1.2 2; do want 0 "get.sh" "version $v has get.sh" make_files $v; done

make_files 1.5.0 >/dev/null
github
want 0 "none" "nothing is published at first" state
want 1 "is not published" "the store gets no release that is not published" verify "$commit" published
want 1 "is not a release" "the store gets no other commit" verify "$(git rev-list --invert-grep --grep="^Agent Sign release:" -n 1 "$commit")" published
want 0 "Published v1.5.0" "the release is published" publish
want 0 "" "it is one published release with 9 files, and the latest" is releases 'length == 1 and (.[0] | (.draft | not) and .latest == "true" and (.assets | length) == 9)'
want 0 "" "the tag is on the commit" is refs ".[0].ref == \"refs/tags/v1.5.0\" and .[0].object.sha == \"$commit\""
want 0 "published" "the state is published" state
want 0 "release=false" "a published release is not built again" verify
want 0 "release=true" "the store gets a published release" verify "$commit" published
cp "$GH/releases.json" "$T/before"
# The Mac app has another hash after each build.
echo other >"$files/agent-sign-desk-1.5.0-macos-arm64.zip"
"$here/release-publish.sh" sums "$files" 1.5.0 >/dev/null
want 0 "Nothing changed" "a second run is a success" publish
want 0 "" "a second run changes nothing" cmp "$T/before" "$GH/releases.json"
want 1 "the tag v1.5.0 is on" "the same version from another commit fails" publish 1.5.0 "$other"
want 0 "" "and it changes nothing" cmp "$T/before" "$GH/releases.json"
make_files 1.4.0 >/dev/null
want 0 "Published v1.4.0" "an older release can come later" publish 1.4.0 "$other"
want 0 "" "an older release is not the latest" is releases '.[1].latest == "false"'
make_files 1.5.0 >/dev/null
jq '.[0].assets |= .[1:]' "$T/before" >"$GH/releases.json"
want 1 "Nothing changed" "a published release that lacks a file is an error" publish

github
GH_FAIL=upload want 1 "cannot make the draft" "an upload that stops fails" publish
want 0 "" "it leaves a draft and no tag" is releases 'length == 1 and .[0].draft'
want 0 "none" "a draft is not published" state
want 0 "delete the draft" "the next run replaces the draft" publish
want 0 "" "one complete release is left" is releases 'length == 1 and (.[0] | (.draft | not) and (.assets | length) == 9)'
github
GH_FAIL=damage want 1 "does not hold the files" "a damaged upload fails" publish
want 0 "" "a damaged upload stays a draft" is releases '.[0].draft'
want 0 "Published v1.5.0" "the next run repairs it" publish
github
echo '[{"id": 5, "tag_name": "v1.5.0", "draft": true, "author": {"login": "owner"}, "assets": []}]' >"$GH/releases.json"
want 1 "a person made the draft 5" "the draft of a person stays" publish
want 0 "" "it is still there" is releases '.[0].id == 5'

github
tag_on v1.5.0 "$other"
want 1 "the tag v1.5.0 is on $other" "a tag on another commit is an error" publish
want 1 "the tag v1.5.0 is on $other" "the job verify finds that tag before the build" verify
want 0 "" "it makes no draft" is releases 'length == 0'
tag_on v1.5.0-old "$other"
want 0 "none" "a longer tag name is another tag" state
github
GH_FAIL=forbid want 1 "git push origin $commit:refs/tags/v1.5.0" "a refused target names the way out" publish
tag_on v1.5.0 "$commit"
GH_FAIL=forbid want 0 "Published v1.5.0" "a tag by hand on the commit is the way out" publish
github
jq -n '[{ref: "refs/tags/v1.5.0", object: {type: "tag", sha: "abc"}}]' >"$GH/refs.json"
jq -n --arg c "$commit" '{peeled: $c}' >"$GH/tag.json"
want 0 "Published v1.5.0" "an annotated tag counts as its commit" publish
github
GH_FAIL=retag want 1 "but its tag is on 0000000000000000000000000000000000000000" "a new tag on another commit is an error" publish

# hook <commands>: they run between the upload and the publishing.
hook() { github; printf '#!/bin/bash\nset -e\n%s\n' "$1" >"$GH/hook"; chmod +x "$GH/hook"; }
export other commit
# shellcheck disable=SC2016 # The hook expands it.
hook 'jq -n --arg c "$other" "[{ref: \"refs/tags/v1.5.0\", object: {type: \"commit\", sha: \$c}}]" >"$GH/refs.json"'
want 1 "the tag v1.5.0 is on $other" "a tag that comes during the upload is an error" publish
want 0 "" "and the draft stays a draft" is releases '.[0].draft'
# Files and SHA256SUMS that fit each other, but are not the ones that the workflow built.
# shellcheck disable=SC2016
hook 'path() { echo "$GH/files/$(jq -r --arg n "$1" ".[0].assets[] | select(.name == \$n) | .id" "$GH/releases.json")"; }
c=agent-sign-contrib-1.5.0.tar.gz
echo evil >"$(path $c)"
sum=$( (sha256sum "$(path $c)" 2>/dev/null || shasum -a 256 "$(path $c)") | cut -c 1-64)
sed "s/^.*  $c\$/$sum  $c/" "$(path SHA256SUMS)" >"$GH/sums" && mv "$GH/sums" "$(path SHA256SUMS)"'
want 1 "another SHA256SUMS" "files that changed together with SHA256SUMS fail" publish
want 0 "" "and that draft stays a draft" is releases '.[0].draft'
# main revokes the key during the upload.
before=$(git rev-parse HEAD)
git checkout -q --detach
signers stranger
as owner "revoke"
git update-ref refs/revoked HEAD
git checkout -q main
git reset -q --hard "$before"
hook "git update-ref refs/heads/main refs/revoked"
want 1 "is not in the allowed_signers of main" "a key that main revokes during the upload stops the release" publish
want 0 "" "and also that draft stays a draft" is releases '.[0].draft'
git reset -q --hard "$before"
github
want 1 "shallow" "a shallow clone cannot publish" bash -c 'cd "$1" && shift && "$@"' sh "$T/shallow" \
  "$here/release-publish.sh" publish "$files" 1.5.0 "$commit" "$T/notes"

echo x >>"$files/agent-sign-contrib-1.5.0.tar.gz"
github
want 1 "do not match SHA256SUMS" "a file that changed after SHA256SUMS fails" publish

# A release from before get.sh is still complete. So a second run for it is a success.
github
make_files 1.1.0 >/dev/null
want 0 "Published v1.1.0" "a release without get.sh can be published" publish 1.1.0
want 0 "published" "and it is complete" "$here/release-publish.sh" state 1.1.0 "$commit"

# --- get.sh. relay/deploy/tests/get_test.sh runs it. Here the template is the one of the source folder.
mkdir -p "$T/src/relay/deploy" "$T/get"
printf '%s\n' '# own template' 'version=@VERSION@' 'sha256_amd64=@SHA256_AMD64@' 'sha256_arm64=@SHA256_ARM64@' >"$T/src/relay/deploy/get.sh.in"
get() { "$here/release-build.sh" get "$T/src" "$1" "$T/get"; }
want 1 "build relay-linux-amd64 first" "get.sh needs the archives" get 1.6.0
echo amd64 >"$T/get/agent-sign-1.6.0-linux-amd64.tar.gz"
want 1 "build relay-linux-arm64 first" "get.sh needs both archives" get 1.6.0
echo arm64 >"$T/get/agent-sign-1.6.0-linux-arm64.tar.gz"
want 0 "built" "get.sh is built" get 1.6.0
sum() { { sha256sum 2>/dev/null || shasum -a 256; } <"$1" | cut -c 1-64; }
want 0 "" "get.sh has the version and both hashes" cmp - "$T/get/get.sh" <<GET
# own template
version=1.6.0
sha256_amd64=$(sum "$T/get/agent-sign-1.6.0-linux-amd64.tar.gz")
sha256_arm64=$(sum "$T/get/agent-sign-1.6.0-linux-arm64.tar.gz")
GET
rm "$T/get/get.sh"
sed -i.old '/ARM64/d' "$T/src/relay/deploy/get.sh.in"
want 1 "no line for sha256_arm64" "a template without a hash fails" get 1.6.0
want 0 "has no get.sh" "version 1.1.0 gets no get.sh" get 1.1.0
want 1 "" "and none is there" test -e "$T/get/get.sh"

# --- Build. The archives need GNU tar, so this part runs on Linux only.
if [[ "$(tar --version 2>/dev/null)" == *"GNU tar"* ]]; then
  mkdir -p contrib/host contrib/vm contrib/tests
  echo '#!/bin/sh' >contrib/vm/tool
  chmod +x contrib/vm/tool
  touch contrib/README.md contrib/host/x contrib/tests/x LICENSE
  git add . && as owner "Agent Sign release: 1.6.0"
  (umask 022 && "$here/release-build.sh" contrib . 1.6.0 "$T/a") >/dev/null
  sleep 1
  git clone -q "$T/repo" "$T/a longer folder"
  (umask 077 && "$here/release-build.sh" contrib "$T/a longer folder" 1.6.0 "$T/b") >/dev/null
  want 0 "" "two builds in two folders are the same" cmp "$T/a/agent-sign-contrib-1.6.0.tar.gz" "$T/b/agent-sign-contrib-1.6.0.tar.gz"
  list=$(tar -tvzf "$T/a/agent-sign-contrib-1.6.0.tar.gz")
  want 0 "" "the archive has fixed owners and modes" grep -Eq '^-rwxr-xr-x 0/0 .*agent-sign-contrib-1.6.0/vm/tool$' <<<"$list"
  want 1 "" "the archive has no tests" grep tests <<<"$list"
fi

# Nobody can write "${{ }}" with text of other people into a script, and only one job can write.
workflow=$here/../workflows/release.yml
store=$here/../workflows/app-store.yml
# shellcheck disable=SC2016 # The dollar is for awk.
in_scripts=$(awk '/^ *(- )?run: / { if (/\$\{\{/) print; match($0, /^ */); in_run = RLENGTH + 1; next }
  in_run { match($0, /^ */); if (RLENGTH < in_run && NF) in_run = 0; else if (/\$\{\{/) print }' "$workflow" "$store")
want 0 "" "no script in release.yml or app-store.yml has an expression: $in_scripts" [ -z "$in_scripts" ]
# The condition of the job "verify", as jq reads it.
condition=$(awk '/^    if: >-$/ { on = 1; next } on && /^    [a-z]/ { exit } on' "$workflow" |
  sed "s/'/\"/g; s/&&/and/g; s/||/or/g; s/github\\./.github./g" | tr '\n' ' ')
# starts <jq change>: true when the workflow starts for the usual event with this change.
starts() {
  jq -en '{github: {event_name: "workflow_run", ref: "refs/heads/main", repository: "owner/repo", event: {workflow_run: {
    conclusion: "success", event: "push", head_branch: "main", head_repository: {full_name: "owner/repo"}}}}}
    | '"$1 | $condition" >/dev/null
}
want 0 "" "a green push of main starts release.yml" starts .
want 0 "" "a start by hand on main works" starts '.github.event_name = "workflow_dispatch"'
for change in '.github.event.workflow_run.event = "pull_request"' '.github.event.workflow_run.event = "schedule"' \
  '.github.event.workflow_run.head_repository.full_name = "fork/repo"' '.github.event.workflow_run.head_branch = "other"' \
  '.github.event.workflow_run.conclusion = "failure"' '.github.event_name = "workflow_dispatch" | .github.ref = "refs/heads/other"'; do
  want 1 "" "release.yml does not start with $change" starts "$change"
done
# Only a test names another first release.
want 1 "" "no workflow names a first release" grep -r AGENT_SIGN_FIRST_RELEASE "$here/../workflows"
want 0 "1" "one job can write contents" grep -c 'contents: write' "$workflow"
# The secrets of the store: only in the jobs that wait for the owner, and each key only in its own job.
# shellcheck disable=SC2016 # The dollar is for awk.
want 0 "" "a job names only the secrets of its own environment" \
  awk '/^  [a-z]+:$/ { env = "" } /^    environment: / { env = $2 }
    /secrets\./ { n++; if (env != (/secrets\.STORE_SUBMIT_/ ? "app-store-submit" : "app-store")) { bad = 1 } }
    END { exit bad || n != 10 }' "$store"
want 0 "2" "the texts are checked, and the app is submitted, only when the owner turned it on" \
  grep -cF "if: \${{ inputs.send && inputs.submit && vars.STORE_SUBMIT == 'on' }}" "$store"

[ "$fails" = 0 ] || { echo "$fails failed"; exit 1; }
echo PASS
