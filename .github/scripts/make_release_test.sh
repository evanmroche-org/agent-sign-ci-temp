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

# --- The stand-in for gh. A run is green when its commit was pushed to its branch, unless $TOP/red names the branch.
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
  /pulls/*) jq -n --arg h "$(git -C "$TOP/github" rev-parse "refs/pull/${path##*/}/head")" --argjson d "$(cat "$TOP/draft" 2>/dev/null || echo false)" \
    '{state: "open", draft: $d, base: {ref: "main"}, head: {sha: $h}}' ;;
  /actions/workflows/*)
    query=${path#*\?} workflow=${path%%/runs*}
    IFS='&=' read -r _ event _ branch _ commit _ <<<"$query"
    echo "${workflow##*/} $branch $commit" >>"$TOP/asked"
    result=success
    [ "$(cat "$TOP/red" 2>/dev/null || true)" != "$branch" ] || result=failure
    grep -qx "$branch $commit" "$TOP/pushes" || { echo '{"workflow_runs": []}'; exit; }
    jq -n --arg e "$event" --arg b "$branch" --arg c "$commit" --arg s "$result" '{workflow_runs: [
      {id: 9, event: $e, head_branch: $b, head_sha: $c, status: "completed", conclusion: "skipped"},
      {id: 8, event: $e, head_branch: $b, head_sha: $c, status: "completed", conclusion: $s, html_url: "https://run"},
      {id: 7, event: $e, head_branch: $b, head_sha: $c, status: "completed", conclusion: "failure", html_url: "https://old"}]
      | map(.head_repository = {full_name: "evanmroche/agent-sign"})}' ;;
  /actions/runs/8/jobs*) echo '{"jobs": [{"name": "check", "conclusion": "success"}]}' ;;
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
  if [ "$got" = "$code" ] && [[ "$out" == *"$text"* ]]; then ok "$name"; else bad "$name: exit $got, want $code with '$text'" "$out"; fi
}
is() { if [ "$1" = "$2" ]; then ok "$3"; else bad "$3: got '$1', want '$2'"; fi; }
hub() { git -C "$TOP/github" rev-parse -q --verify "refs/heads/$1" || echo none; }
refs() { git -C "$TOP/github" for-each-ref; git for-each-ref refs/release-sh; }
signatures() { cat "$TOP/signed" 2>/dev/null || true; }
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
  rm -rf github repo signed red deny damage draft asked refuse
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
  git add .
  git -c user.signingkey="$TOP/old.pub" commit -q -S -m "Trust the phone"
  git push -q origin main
  git switch -q -c work
  echo work >.github/work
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
echo land-pr-1 >"$TOP/red"
answer=no want 1 "ended with failure: https://run" "a red ci stops it, and the kept merge needs no new answer" --land 1
is "$(hub main)" "$start" "main does not move with a red ci"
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
echo release-next >"$TOP/red"
want 1 "ended with failure" "a red ci of the changelog stops the release before the signature" 1.0.1
is "$(signatures)" "$none" "it asked for no signature"
rm "$TOP/red"
before=$(hub release-next)
git switch -q --detach "$before"
git commit -q -S --allow-empty -m "Agent Sign release: 1.0.1"
git push -q origin HEAD:refs/heads/release-next
git switch -q main
want 1 "that release 1.0.0 does not trust signed" "a release by the new key stops" 1.0.1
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

[ "$fails" = 0 ] || { echo "$fails failed"; exit 1; }
echo PASS
