#!/bin/bash
# Tests release.sh with a bare repo in place of GitHub, throwaway keys, and a stand-in for gh.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
for tool in git ssh-keygen ssh-agent jq; do
  command -v $tool >/dev/null || { echo "SKIP: no $tool here"; exit 0; }
done
TOP=$(cd "$(mktemp -d)" && pwd -P)
sock=$(mktemp -d /tmp/agent-sign.XXXXXX) # macOS limits the path of a socket to 104 bytes
unset SSH_AUTH_SOCK AGENT_SIGN_PREFER
trap 'ssh-agent -k >/dev/null 2>&1 || true; rm -rf "$TOP" "$sock"' EXIT
export HOME=$TOP GIT_CONFIG_GLOBAL=$TOP/gitconfig GIT_CONFIG_NOSYSTEM=1 AGENT_SIGN_RELEASE_WAIT=0 TOP HERE=$here
mkdir "$TOP/bin"
export PATH=$TOP/bin:$PATH

# --- The stand-in for gh. A run is green when its commit was pushed to its branch, unless $TOP/red has the branch and the
# subject of the commit. The other runs in the list must not count.
cat >"$TOP/bin/gh" <<'GH'
#!/bin/bash
set -euo pipefail
. "$HERE/release-lib.sh"
at() { git -C "$TOP/github" rev-parse -q --verify "refs/heads/main" || true; }
[ "$1" = api ]
shift
for a; do case $a in repos/*) path=$a ;; esac; done
v=1.0.1
case ${path#repos/evanmroche/agent-sign} in
  repos/old/name | "") echo evanmroche/agent-sign ;;
  repos/*) echo other/repo ;;
  /pulls/*)
    echo pull >>"$TOP/pulls"
    # "moves" is the number of the question that gets a newer commit as its answer.
    [ "$(wc -l <"$TOP/pulls" | tr -d ' ')" != "$(cat "$TOP/moves" 2>/dev/null || true)" ] || git -C "$TOP/github" update-ref "refs/pull/${path##*/}/head" "$(cat "$TOP/newer")"
    jq -n --arg h "$(git -C "$TOP/github" rev-parse "refs/pull/${path##*/}/head")" --argjson d "$(cat "$TOP/draft" 2>/dev/null || echo false)" \
    '{state: "open", draft: $d, base: {ref: "main"}, head: {sha: $h}}' ;;
  /actions/workflows/*)
    query=${path#*\?} workflow=${path%%/runs*}
    IFS='&=' read -r _ event _ branch _ commit _ <<<"$query"
    echo "${workflow##*/} $branch $commit" >>"$TOP/asked"
    result=success
    # main moves while the script waits for this branch and subject.
    subject=$(git -C "$TOP/github" log -1 --format=%s "$commit")
    if [ "$(cat "$TOP/race" 2>/dev/null || true)" = "$branch $subject" ]; then git -C "$TOP/github" update-ref refs/heads/main "$(cat "$TOP/newer")"; fi
    [ "$(cat "$TOP/red" 2>/dev/null || true)" != "$branch $subject" ] || result=failure
    [ "$(cat "$TOP/red" 2>/dev/null || true)" != "$branch" ] || result=failure
    [ "$(cat "$TOP/red" 2>/dev/null || true)" != "${workflow##*/} $branch" ] || result=failure
    grep -qx "$branch $commit" "$TOP/pushes" || { echo '{"workflow_runs": []}'; exit; }
    jq -n --arg e "$event" --arg b "$branch" --arg c "$commit" --arg s "$result" '{workflow_runs: [
      {id: 30, conclusion: "failure", event: "schedule"}, {id: 31, conclusion: "failure", head_branch: "other"},
      {id: 32, conclusion: "failure", head_sha: "other"}, {id: 33, conclusion: "failure", head_repository: {full_name: "other/fork"}},
      {id: 9, conclusion: "skipped"}, {id: 8, conclusion: $s}, {id: 7, conclusion: "failure"}]
      | map({event: $e, head_branch: $b, head_sha: $c, head_repository: {full_name: "evanmroche/agent-sign"}, status: "completed",
        html_url: "https://run"} + .)}' ;;
  /actions/runs/8/jobs*)
    [ ! -e "$TOP/nojobs" ] || exit 1
    jq -n --arg c "$(cat "$TOP/check" 2>/dev/null || echo success)" '{jobs: [{name: "go", conclusion: "success"}, {name: "check", conclusion: $c}]}' ;;
  /git/matching-refs/*) jq -n --arg c "$(at)" --arg r "refs/tags/v$v" '[{ref: $r, object: {type: "commit", sha: $c}}]' ;;
  "/releases?"*) jq -n --arg t "v$v" '[{id: 1, tag_name: $t, draft: false}]' ;;
  /releases/1/assets*) { assets $v; echo SHA256SUMS; } | jq -R '{id: ., name: ., state: "uploaded"}' | jq -s . ;;
  /releases/assets/SHA256SUMS)
    mkdir -p "$TOP/files"
    cd "$TOP/files"
    for f in $(assets $v); do echo "$f" >"$f"; done
    sha256 $(assets $v) ;;
  /releases/assets/*) echo "${path##*/}"; [ ! -e "$TOP/damage" ] || echo x ;;
  *) echo "gh stand-in: $path" >&2; exit 9 ;;
esac
GH
# --- The stand-in for the signing program. It writes down each signature. The file "deny" is a denied card.
cat >"$TOP/bin/signer" <<'SIGNER'
#!/bin/bash
for a; do file=$a; done
if [ "$2" = sign ]; then
  [ ! -e "$TOP/deny" ] || exit 1
  sed '1,/^$/d;/^$/q' "$file" >>"$TOP/signed"
  # agent-sign-git asks for one of the keys in this list, and not for the key of git.
  git config agent-sign.prefer >"$TOP/prefer" || true
fi
exec ssh-keygen "$@"
SIGNER
chmod +x "$TOP/bin/gh" "$TOP/bin/signer"

fails=0
ok() { echo "ok: $1"; }
bad() { echo "FAIL: $1"; [ -z "${2:-}" ] || echo "$2"; fails=$((fails + 1)); }
# want <exit code> <text in the output> <name> <arguments of release.sh...>. $answer goes to each question.
answer=yes
want() {
  local code=$1 text=$2 name=$3 got=0 out
  shift 3
  out=$(printf '%s\n' "$answer" "$answer" "$answer" | "$here/release.sh" "$@" 2>&1) || got=1
  LAST=$out
  if [ "$got" = "$code" ] && [[ "$out" == *"$text"* ]]; then ok "$name"; else bad "$name: exit $got, want $code with '$text'" "$out"; fi
}
has() { if [[ "$LAST" == *"$1"* ]]; then ok "$2"; else bad "$2: no '$1'" "$LAST"; fi; }
hasnt() { if [[ "$LAST" != *"$1"* ]]; then ok "$2"; else bad "$2: there is '$1'" "$LAST"; fi; }
is() { if [ "$1" = "$2" ]; then ok "$3"; else bad "$3: got '$1', want '$2'"; fi; }
hub() { git -C "$TOP/github" rev-parse -q --verify "refs/heads/$1" || echo none; }
refs() { git -C "$TOP/github" for-each-ref; git for-each-ref refs/release-sh; }
signatures() { cat "$TOP/signed" 2>/dev/null || true; }
long=docs/a-long-name-for-a-folder/a-long-name-for-a-folder/a-long-name-for-a-folder/a-long-name-for-a-folder
none="" # an empty text

git config --global user.name Test
git config --global user.email test@example.com
git config --global init.defaultBranch main
git config --global gpg.format ssh
git config --global agent-sign.prefer phone,old
git config --global gpg.ssh.program "$TOP/bin/signer"
git config --global "url.$TOP/github.insteadOf" https://github.com/evanmroche/agent-sign
for k in old phone stranger; do ssh-keygen -q -t ed25519 -N '' -C "$k-key" -f "$TOP/$k"; done
eval "$(ssh-agent -a "$sock/s" -s)" >/dev/null
ssh-add -q "$TOP/old" "$TOP/phone"
git config --global user.signingkey "$TOP/phone.pub"
trust() { local k; for k in "$@"; do echo "owner namespaces=\"git\" $(cat "$TOP/$k.pub")"; done >allowed_signers; }

# new: a repo with release 1.0.0 by the old key. Since then, allowed_signers has the key "phone" too. Pull request 1 is open.
new() {
  cd "$TOP"
  rm -rf github repo signed red deny damage draft asked refuse pulls moves newer race check nojobs
  git init -q --bare github
  git -C github config receive.denyNonFastForwards true
  # As the ruleset: main takes only a commit that another branch has. "refuse" is a lost connection.
  cat >github/hooks/pre-receive <<'HOOK'
#!/bin/bash
while read -r _ new ref; do
  if [ -e "$TOP/refuse" ]; then exit 1; fi
  if [ "$ref" = refs/heads/main ] && [ -e "$TOP/rules" ]; then grep -q " $new\$" "$TOP/pushes" || exit 1; fi
  echo "${ref#refs/heads/} $new" >>"$TOP/pushes"
done
HOOK
  chmod +x github/hooks/pre-receive
  rm -f rules
  : >pushes
  git init -q repo
  cd repo
  git remote add origin https://github.com/evanmroche/agent-sign
  mkdir -p .github/scripts
  cp "$here/allowed-signers.sh" .github/scripts/
  trust old
  printf '# Changelog\n\n## Next release\n\n- A fix.\n\n## 1.0.0, 2026-01-01\n\n- First.\n' >CHANGELOG.md
  git add .
  git commit -q -m start
  git -c user.signingkey="$TOP/old.pub" commit -q -S --allow-empty -m "Agent Sign release: 1.0.0"
  trust old phone
  # A commit after the release changes the script that lists the changes.
  awk '{ print } /^since_release\(\) \{$/ { print "  echo LIE; return" }' "$here/allowed-signers.sh" >.github/scripts/allowed-signers.sh
  git add .
  git -c user.signingkey="$TOP/old.pub" commit -q -S -m "Trust the phone"
  git push -q origin main
  git switch -q -c work
  printf 'work \033[31m\n' >.github/work
  mkdir -p "$long"
  echo work >"$long/file"
  git add .
  git commit -q -m work
  git push -q origin work:refs/pull/1/head
  git switch -q main
  rm -f "$TOP/signed"
  touch "$TOP/rules"
  start=$(hub main)
}

new
before=$(refs)
want 0 "GitHub is as before" "a dry run ends" --dry-run --land 1 1.0.1
is "$(refs)" "$before" "a dry run changes no branch, no tag, and no kept commit"
is "$(signatures)" "$none" "a dry run asks for no signature"
is "$(git worktree list | wc -l | tr -d ' ')" 1 "the temporary worktree is gone"
answer=no want 1 "did not type yes" "no answer, no signature" --land 1 1.0.1
is "$(refs)$(signatures)" "$before" "nothing changed after it"
touch "$TOP/deny"
want 1 "there is no signature" "a denied card stops it" --land 1
rm "$TOP/deny"
touch "$TOP/refuse"
want 1 "did not take the push to land-pr-1" "a lost connection stops it" --land 1
rm "$TOP/refuse"
is "$(signatures)" "Merge pull request 1" "the card shows the subject of the landing"
is "$(cat "$TOP/prefer")" phone,old "a landing takes each key that git prefers"
echo "land-pr-1 Merge pull request 1" >"$TOP/red"
answer=no want 1 "ended with failure: https://run" "a red ci stops it, and the kept merge needs no new answer" --land 1
is "$(hub main)" "$start" "main does not move with a red ci"
rm "$TOP/red"
echo "signed.yml land-pr-1" >"$TOP/red"
answer=no want 1 "signed.yml ended with failure: https://run" "a red check of the signature stops it" --land 1
is "$(hub main)" "$start" "main does not move then"
rm "$TOP/red"
answer=no want 0 "green: https://run" "a green ci lands it" --land 1
is "$(signatures)" "Merge pull request 1" "all of these starts took one signature"
is "$(hub main)" "$(hub land-pr-1)" "main is the tested merge"
is "$(git -C "$TOP/github" log -1 --format=%P main)" "$start $(git rev-parse work)" "the merge has main as its first parent"

want 1 "is not higher than the last version 1.0.0" "an old version stops it" 1.0
answer=no want 1 "did not type yes" "the release needs an answer" --land 1 1.0.1
is "$(git -C "$TOP/github" show release-next:CHANGELOG.md | sed -n 3,7p)" "## Next release

## 1.0.1, $(date +%F)

- A fix." "the changelog has the version and the day"
want 0 "So use this key: old-key" "the release goes through, with a key that the last release trusts" 1.0.1
is "$(cat "$TOP/prefer")" "$none" "the release asks for that key only"
is "$(grep '^signed.yml release-next' "$TOP/asked" | sort -u)" "signed.yml release-next $(hub main)" "the check of the signature counts for the release commit only"
is "$(hub main)" "$(hub release-next)" "main is the tested release"
is "$(git log -1 --format=%s "$(hub main)")" "Agent Sign release: 1.0.1" "main is the release"
is "$(signatures | tail -n 1)" "Agent Sign release: 1.0.1" "the card shows the subject of the release"
is "$(git -c gpg.ssh.allowedSignersFile="$PWD/allowed_signers" log -1 --format=%GK "$(hub main)")" "$(ssh-keygen -lf "$TOP/old.pub" | cut -d ' ' -f 2)" "a key of the last release signed it"
want 0 "is already on main" "a start after the end only looks" --land 1 1.0.1
touch "$TOP/damage"
want 1 "is not complete" "a damaged file on GitHub is an error" 1.0.1
rm "$TOP/damage"
is "$(signatures | wc -l | tr -d ' ')" 2 "all of it took two signatures"

# --- A stop after the signature of the release, and a release by a key that the last release does not trust.
new
echo "release-next Name version 1.0.1 in the changelog" >"$TOP/red"
want 1 "ended with failure" "a red ci of the changelog stops the release before the signature" 1.0.1
is "$(signatures)" "$none" "it asked for no signature"
rm "$TOP/red"
before=$(hub release-next)
git switch -q --detach "$before"
git commit -q -S --allow-empty -m "Agent Sign release: 1.0.1"
git push -q origin HEAD:refs/heads/release-next
git switch -q main
want 1 "git push origin --delete release-next" "a release by the new key does not count" 1.0.1
is "$(hub main)" "$start" "main does not move to it"

new
git switch -q --detach main
git -c user.signingkey="$TOP/old.pub" commit -q -S --allow-empty -m "Agent Sign release: 1.0.1"
git update-ref refs/release-sh/release-1.0.1 HEAD
git switch -q main
answer=no want 0 "Its signed commit is there" "a kept release needs no new answer and no new signature" 1.0.1
is "$(signatures)" "Agent Sign release: 1.0.1" "there is only the signature of the kept release"

# --- Things that are not as expected. Each one stops before a signature.
new
echo x >untracked
want 1 "this folder has changes" "a folder with changes stops it" 1.0.1
rm untracked
git config remote.origin.url https://github.com/other/fork
want 1 "is not evanmroche/agent-sign" "another remote stops it" 1.0.1
git config remote.origin.url https://github.com/evanmroche/agent-sign
git config remote.origin.pushurl https://github.com/other/fork.git
want 1 "is not evanmroche/agent-sign" "another remote for the push stops it" 1.0.1
git config --unset remote.origin.pushurl
echo true >"$TOP/draft"
want 1 "is a draft" "a draft stops it" --land 1
rm "$TOP/draft"
git push -q origin work:land-pr-1 work:release-next
want 1 "git push origin --delete land-pr-1" "another landing branch stops it" --land 1
want 1 "git push origin --delete release-next" "another release branch stops it" 1.0.1
want 1 "usage" "no pull request and no version" --dry-run
want 1 "usage" "a bad version" 1.x
want 1 "usage" "a pull request that is no number" --land work
is "$(hub main)$(signatures)" "$start" "main is as before, with no signature"

# With only trusted keys in allowed_signers, the settings of git choose the key.
new
trust old
git add .
git -c user.signingkey="$TOP/old.pub" commit -q -S -m "Trust only the old key"
git push -q origin HEAD:refs/heads/other
git push -q origin HEAD:main
git config --global user.signingkey "$TOP/old.pub"
want 0 "Release 1.0.1 is out" "a release with the settings of git" 1.0.1

# --- A branch that another person pushed. Nothing of it counts without the right signature.
# plant <branch> <parent> <second parent or ""> <subject> <key or ""> [tree]: makes a commit and pushes it.
plant() {
  local c files=${6:-} with=()
  [ -n "$files" ] || files="$2^{tree}"
  [ -z "$3" ] || with=(-p "$3")
  [ -z "$5" ] || with+=("-S$TOP/$5.pub")
  c=$(git commit-tree "$files" -p "$2" ${with[@]+"${with[@]}"} -m "$4" </dev/null)
  git push -q origin "$c:refs/heads/$1"
}
ssh-add -q "$TOP/stranger"
landing="Merge pull request 1"
new
tree=$(git merge-tree --write-tree main work)
# The files of an attacker: the merge, with one more key in allowed_signers.
git switch -q --detach main
trust old phone stranger
git add .
evil=$(git write-tree)
git reset -q --hard
git switch -q main
for case in "no signature:$tree:" "a signature by a stranger:$tree:stranger" "a stranger in allowed_signers:$evil:stranger" "other files than the merge:$evil:phone"; do
  IFS=: read -r name files key <<<"$case"
  git -C "$TOP/github" update-ref -d refs/heads/land-pr-1
  plant land-pr-1 main work "$landing" "$key" "$files"
  want 1 "git push origin --delete land-pr-1" "a planted landing does not count: $name" --land 1
  is "$(hub main)" "$start" "main does not move to it: $name"
done
git -C "$TOP/github" update-ref -d refs/heads/land-pr-1
plant land-pr-1 main work "$landing" phone "$tree"
answer=no want 0 "green" "a landing by a key of main goes on" --land 1

new
for key in "" stranger; do
  git -C "$TOP/github" update-ref -d refs/heads/release-next
  plant release-next main "" "Agent Sign release: 1.0.1" "$key"
  want 1 "git push origin --delete release-next" "a planted release does not count: ${key:-no signature}" 1.0.1
done
git -C "$TOP/github" update-ref -d refs/heads/release-next
printf '# Changelog\n\n## 1.0.1, 2026-01-01\n\n- Planted.\n' >CHANGELOG.md
git add .
planted=$(git write-tree)
git reset -q --hard
plant release-next main "" "Agent Sign release: 1.0.0" old
want 1 "git push origin --delete release-next" "another release on the branch does not count" 1.0.1
git -C "$TOP/github" update-ref -d refs/heads/release-next
plant release-next main "" "Change the changelog" "" "$planted"
answer=no want 1 "did not type yes" "a planted changelog still needs the reading" 1.0.1
has "What the release installs" "the reading comes after it"
git -C "$TOP/github" update-ref -d refs/heads/release-next
# The change below .github is gone in the newest commit, but it is in the history.
touch .github/x
git add .
hidden=$(git write-tree)
git reset -q --hard
git push -q origin "$(git commit-tree 'main^{tree}' -p "$(git commit-tree "$hidden" -p main -m a)" -m b):refs/heads/release-next"
want 1 "git push origin --delete release-next" "a change in the history of the branch does not count" 1.0.1
git -C "$TOP/github" update-ref -d refs/heads/release-next
git push -q origin "$(git commit-tree "$planted" -p "$(git commit-tree "$planted" -p main -m "Agent Sign release: 1.0.2")" -m b):refs/heads/release-next"
want 1 "git push origin --delete release-next" "a release below the newest commit does not count" 1.0.1
git -C "$TOP/github" update-ref -d refs/heads/release-next
rm CHANGELOG.md
ln -s "$TOP/victim" CHANGELOG.md
printf '## Next release\n\n- A.\n' >"$TOP/victim"
git add .
link=$(git write-tree)
git reset -q --hard
plant release-next main "" "Change the changelog" "" "$link"
want 1 "git push origin --delete release-next" "a changelog that is a link does not count" 1.0.1
is "$(sed -n 3p "$TOP/victim")" "- A." "nothing writes through the link"
is "$(hub main)" "$start" "main does not move to any of these"

# --- A wrong key makes a commit that nobody may keep.
new
git switch -q work
trust old phone stranger
git add .
git commit -q -m "Add a key"
git push -q origin work:refs/pull/1/head
git switch -q main
git config --global user.signingkey "$TOP/stranger.pub"
want 1 "no key in the allowed_signers of main signed" "a key that only the pull request adds cannot land it" --land 1
is "$(hub land-pr-1)$(git for-each-ref refs/release-sh)" none "that merge is not pushed and not kept"
git config --global user.signingkey "$TOP/phone.pub"
want 0 "green" "the next start with a good key lands it" --land 1

new
trust old
git add .
git -c user.signingkey="$TOP/old.pub" commit -q -S -m "Trust only the old key"
git push -q origin HEAD:refs/heads/other
git push -q origin HEAD:main
start=$(hub main)
want 1 "that release 1.0.0 does not trust signed" "the settings of git name a wrong key for the release" 1.0.1
is "$(hub main)$(git for-each-ref refs/release-sh)" "$start" "that release is not kept"
is "$(git -C "$TOP/github" log -1 --format=%s release-next)" "Name version 1.0.1 in the changelog" "that release is not pushed"
git config --global user.signingkey "$TOP/old.pub"
want 0 "Release 1.0.1 is out" "the next start with a good key makes the release" 1.0.1
has "The last release:" "the list of changes is there"
git config --global user.signingkey "$TOP/phone.pub"

# --- What the owner reads is what lands.
new
want 0 "up to the commit $(git rev-parse work)" "the question names the commit" --land 1
has "/pull/1/files/$(git rev-parse work)" "the link goes to that commit"
has "$long/file" "the list has the whole long path"
hasnt $'\033' "no escape code gets to the terminal"
hasnt "merge base" "one merge base needs no warning"
new
git -C "$TOP/github" fetch -q "$TOP/repo" main
git rev-parse main >"$TOP/newer"
echo 1 >"$TOP/moves"
want 1 "just got a new commit" "GitHub names another newest commit" --land 1
new
git rev-parse main >"$TOP/newer"
echo 2 >"$TOP/moves"
want 1 "changed while you read it" "a new commit during the reading stops it" --land 1
is "$(signatures)" "$none" "it asked for no signature"

# Two merge bases: "main...work" compares with the one that has no guard, so it does not show that the guard goes.
new
rm "$TOP/rules"
git switch -q -C side main
GIT_COMMITTER_DATE="2099-01-01T00:00:00Z" git commit -q --allow-empty -m side
git switch -q main
echo guard >.github/guard
git add .
git commit -q -m guard
guarded=$(git rev-parse HEAD)
git merge -q --no-ff -m "Merge side" side
git -c user.signingkey="$TOP/phone.pub" commit -q -S --allow-empty -m "Sign main"
git switch -q side
git merge -q --no-ff -m "Merge main" "$guarded"
git rm -q .github/guard
echo x >new-file
git add .
git commit -q -m "Remove the guard"
git switch -q main
git push -q origin main
git push -q origin +side:refs/pull/1/head
is "$(git diff --name-only main...side 2>/dev/null)" new-file "main...side hides the change"
answer=no want 1 "-guard" "the reading shows a file that goes away below .github" --land 1
has "WARNING: main and pull request 1 have more than one merge base" "it warns about the merge bases"
has "$(git merge-base main side)" "it names the merge base that git takes"
has "$guarded" "it names the other one"
has "+x" "the reading has the text of all changes, because the page on GitHub can leave some out"
hasnt "Read the changes: https" "it does not send the owner to that page"
want 0 "WARNING: main and pull request 1 have more" "a dry run warns too" --dry-run --land 1
# The steps by hand in CONTRIBUTING.md show the same.
# steps <text>: the commands of the block in "Land a pull request" that has this text, for pull request 1.
steps() {
  awk '/^### Land a pull request/ { on = 1; next } /^##/ { on = 0 } on' "$here/../../CONTRIBUTING.md" |
    awk -v t="$1" '/^```/ { if (code && index(b, t)) printf "%s", b; code = !code; b = ""; next } code { b = b $0 "\n" }' |
    sed 's/<number>/1/g'
}
reading=$(steps "git diff")
if [[ "$reading" == *...* ]]; then bad "the steps by hand compare with a merge base"; else ok "the steps by hand compare with the merge"; fi
LAST=$(bash -e -c "$reading" 2>&1) || true
has "-guard" "the reading by hand shows the change below .github"
has "+x" "the reading by hand shows the whole change"
has "$guarded" "the reading by hand lists the merge bases"

# --- Each check before main moves.
new
echo failure >"$TOP/check"
want 1 "the job check did not pass" "a run without a green check stops it" --land 1
is "$(hub main)" "$start" "main does not move without the check"
rm "$TOP/check"
touch "$TOP/nojobs"
want 1 "does not show the jobs" "a wait with no answer about the jobs ends" --land 1
rm "$TOP/nojobs"
# main gets another commit during each of the three waits.
newer() { git push -q origin "$(git commit-tree 'main^{tree}' -p main -S -m newer):refs/heads/newer"; hub newer >"$TOP/newer"; }
newer
echo "land-pr-1 $landing" >"$TOP/race"
want 1 "while this script worked" "main moves during a landing" --land 1
new
newer
echo "release-next Name version 1.0.1 in the changelog" >"$TOP/race"
want 1 "while this script worked" "main moves before the signature of the release" 1.0.1
is "$(signatures)" newer "it asked for no signature of the release"
new
newer
echo "release-next Agent Sign release: 1.0.1" >"$TOP/race"
want 1 "while this script worked" "main moves after the signature of the release" 1.0.1
new
echo "release-next Agent Sign release: 1.0.1" >"$TOP/red"
want 1 "ended with failure" "a red ci of the signed release stops it" 1.0.1
is "$(hub main)" "$start" "main does not move to a red release"
rm "$TOP/red"
answer=no want 0 "Release 1.0.1 is out" "after a green ci, it goes on with the kept release" 1.0.1

new
git switch -q work
chmod +x allowed_signers
git add .
git commit -q -m "Change a mode"
git push -q origin work:refs/pull/1/head
git switch -q main
want 1 "--tip refuses" "the checks of --tip count" --land 1
is "$(hub land-pr-1)$(git for-each-ref refs/release-sh)" none "a commit that --tip refuses is not pushed and not kept"

# A hook of git that adds a file to each merge or commit.
new
cat >.git/hooks/pre-commit <<'HOOK'
#!/bin/bash
echo $RANDOM$RANDOM >hooked
git add hooked
HOOK
cat >.git/hooks/post-merge <<'HOOK'
#!/bin/bash
"$(git rev-parse --git-common-dir)/hooks/pre-commit"
git update-ref HEAD "$(git commit-tree -S "$(git write-tree)" -p HEAD^1 -p HEAD^2 -m "$(git log -1 --format=%s)")"
HOOK
chmod +x .git/hooks/*
want 1 "the new merge is not the one that you read" "a merge with one more file stops it" --land 1
is "$(hub land-pr-1)$(git for-each-ref refs/release-sh)" none "that merge is not pushed and not kept"
want 1 "the release has other files than you read" "a release with one more file stops it" 1.0.1
is "$(hub main)$(git for-each-ref refs/release-sh)" "$start" "that release is not pushed to main and not kept"

# --- A stand-in for git. "push" gives another commit to the branch first, as another person can. "version" is old.
real=$(command -v git)
export real
cat >"$TOP/bin/git" <<'GIT'
#!/bin/bash
if [ "$1" = version ] && [ -e "$TOP/oldgit" ]; then echo "git version 2.37.1"; exit; fi
if [ "$1" = push ] && [ -e "$TOP/steal" ]; then "$real" -C "$TOP/github" update-ref refs/heads/land-pr-1 "$(cat "$TOP/newer")"; fi
exec "$real" "$@"
GIT
chmod +x "$TOP/bin/git"
hash -r
new
newer
"$real" -C "$TOP/github" config receive.denyNonFastForwards false
touch "$TOP/steal"
want 1 "did not take the push" "a branch that changed just now stops the push" --land 1
is "$(hub land-pr-1)" "$(cat "$TOP/newer")" "no push replaces a commit of another person"
rm "$TOP/steal"
touch "$TOP/oldgit"
want 1 "Install git 2.38" "an old git stops it" --land 1

[ "$fails" = 0 ] || { echo "$fails failed"; exit 1; }
echo PASS
