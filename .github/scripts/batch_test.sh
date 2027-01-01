#!/bin/bash
# Tests batch.sh with a bare repo in place of GitHub and a stand-in for gh.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
for tool in git jq; do
  command -v $tool >/dev/null || { echo "SKIP: no $tool here"; exit 0; }
done
TOP=$(cd "$(mktemp -d)" && pwd -P)
trap 'rm -rf "$TOP"' EXIT
export HOME=$TOP GIT_CONFIG_GLOBAL=$TOP/gitconfig GIT_CONFIG_NOSYSTEM=1 TOP
mkdir "$TOP/bin"
export PATH=$TOP/bin:$PATH
# $TOP/pull-<number> has changes to the answer for that pull request.
cat >"$TOP/bin/gh" <<'GH'
#!/bin/bash
set -euo pipefail
if [ "$1 $2" = "pr create" ]; then
  [ ! -e "$TOP/refuse" ] || exit 1
  printf '%s\n' "$@" >"$TOP/created"
  echo https://github.com/evanmroche/agent-sign/pull/90
  exit
fi
[ "$1" = api ]
n=${2##*/}
case $2 in */git/commits/*) git -C "$TOP/github" show -s --format='{"tree": {"sha": "%T"}}' "$n"; exit ;; esac
tree=$(git -C "$TOP/github" rev-parse "refs/pull/$n/head^{tree}")
jq -n --arg h "$(git -C "$TOP/github" rev-parse "refs/pull/$n/head")" '{state: "open", draft: true, base: {ref: "main"},
  user: {login: "evanmroche"}, head: {sha: $h, repo: {full_name: "evanmroche/agent-sign"}},
  body: "Text\r\n\r\nPreflight: '"$tree"'\r\n- go: passed, 9 s\r\n- ui: only on GitHub\r\n\r\nAudit: PASS '"$tree"'\r\n"}' |
  jq "$(cat "$TOP/pull-$n" 2>/dev/null || echo .)"
GH
chmod +x "$TOP/bin/gh"
git config --global user.name Test
git config --global user.email test@example.com
git config --global init.defaultBranch main
# A merge in the batch must not ask for a signature.
git config --global commit.gpgsign true
git config --global gpg.program false

fails=0
ok() { echo "ok: $1"; }
bad() { echo "FAIL: $1"; [ -z "${2:-}" ] || echo "$2"; fails=$((fails + 1)); }
# want <exit code> <text in the output> <name> <arguments of batch.sh...>
want() {
  local code=$1 text=$2 name=$3 got=0
  shift 3
  LAST=$("$here/batch.sh" "$@" 2>&1) || got=1
  if [ "$got" = "$code" ] && [[ "$LAST" == *"$text"* ]]; then ok "$name"; else bad "$name: exit $got, want $code with '$text'" "$LAST"; fi
}
is() { if [ "$1" = "$2" ]; then ok "$3"; else bad "$3: got '$1', want '$2'"; fi; }
hub() { git -C "$TOP/github" rev-parse -q --verify "$1" || echo none; }
commit() { git add . && git commit -q --no-gpg-sign -m "$1"; }
# pull <number> <file> <text>: a pull request from main with one changed file.
pull() {
  git switch -q --detach origin/main
  mkdir -p "$(dirname "$2")"
  echo "$3" >"$2"
  commit "change $2"
  git push -q origin "+HEAD:refs/pull/$1/head"
  git switch -q main
}
at() { echo "$1@$(hub "refs/pull/$1/head")"; }
new() {
  cd "$TOP"
  rm -rf github repo created refuse pull-*
  git init -q --bare github
  git clone -q github repo 2>/dev/null
  cd repo
  echo one >shared
  commit one
  git push -q origin main
  pull 1 a a
  pull 2 b b
  pull 3 c c
}

new
main=$(hub main)
want 1 "name 2 to 3" "one pull request needs no batch" "$(at 1)"
want 1 "name 2 to 3" "four are too many" "$(at 1)" "$(at 2)" "$(at 3)" "4@$main"
want 1 "is not <number>@<full commit>" "a number with no commit is refused" 1 2
want 1 "two times" "the same one twice is refused" "$(at 1)" "$(at 1)"
want 0 "dry run" "a dry run" --dry-run "$(at 1)" "$(at 2)"
is "$(hub queue)" none "a dry run pushes nothing"
want 0 "release.sh --land 90" "three pull requests make a batch" "$(at 1)" "$(at 2)" "$(at 3)"
is "$(git -C "$TOP/github" ls-tree --name-only queue | tr '\n' ' ')" "a b c shared " "it has the files of all three"
is "$(git -C "$TOP/github" log --first-parent --format=%s queue | tail -n 1)" one "main is the line of first parents"
is "$(hub main)" "$main" "main did not move"
for n in 1 2 3; do
  if git -C "$TOP/github" merge-base --is-ancestor "refs/pull/$n/head" queue; then ok "GitHub sees pull request $n as merged later"; else bad "the batch does not have the commit of pull request $n"; fi
done
if grep -qF -- "- #2 at $(hub refs/pull/2/head)" "$TOP/created"; then ok "the pull request names each commit"; else bad "the text has no commit" "$(cat "$TOP/created")"; fi
if grep -qx -- --draft "$TOP/created"; then bad "the batch is a draft"; else ok "the batch is no draft, so the Mac jobs run"; fi
is "$(git worktree list | wc -l | tr -d ' ')" 1 "no worktree stays"

batch=$(hub queue)
want 1 "a batch is open" "a second batch waits" "$(at 1)" "$(at 2)"
is "$(hub queue)" "$batch" "the open batch is as before"
git -C "$TOP/github" update-ref refs/heads/main "$batch"
pull 4 d d
pull 5 e e
want 0 "left out: pull request 1: it is already on main" "after the landing, the next batch takes the branch" "$(at 1)" "$(at 4)" "$(at 5)"
is "$(git -C "$TOP/github" ls-tree --name-only queue | tr '\n' ' ')" "a b c d e shared " "it has the new main"

for b in release-next land-pr-7; do
  new
  git push -q origin "$(hub refs/pull/3/head):refs/heads/$b"
  want 1 "$b is not on main yet" "$b in progress stops a batch" "$(at 1)" "$(at 2)"
  is "$(hub queue)" none "nothing is pushed"
done

# left <change to the answer> <text> <name>: pull request 3 does not get in, and the others do.
left() {
  new
  echo "$1" >"$TOP/pull-3"
  want 0 "left out: pull request 3: $2" "$3" "$(at 1)" "$(at 3)" "$(at 2)"
  is "$(git -C "$TOP/github" ls-tree --name-only queue | tr '\n' ' ')" "a b shared " "the others are in the batch"
}
left '.state = "closed"' "it is not open" "a closed one is left out"
left '.base.ref = "other"' "it is not for main" "one for another branch is left out"
left '.head.repo.full_name = "other/agent-sign"' "it is not from the owner" "a fork is left out"
left '.head.repo = null' "it is not from the owner" "a deleted fork is left out"
left '.user.login = "dependabot[bot]"' "it is not from the owner" "a bot is left out"
left '.head.sha = "0"' "it has another newest commit" "a push after the name is left out"

left '.body = null' "its text has no preflight" "one with no text is left out"
left '.body |= sub("Preflight: ...."; "Preflight: 0000")' "its text has no preflight" "a preflight of other files does not count"
left '.body |= sub("- go: passed, 9 s"; "")' "its preflight has no list of jobs" "a preflight with no jobs leaves it out"
left '.body |= sub("- go: passed"; "- e2e: passed, 1 s\n- go: FAILED")' "its preflight has a job that failed" "a failed job leaves it out"
left '.body |= sub("- go: passed, 9 s"; "- e2e: passed, 1 s\n- go: NOT RUN")' "its preflight has a job that failed or did not run" "a job that did not run leaves it out"
left '.body |= sub("PASS ...."; "PASS 0000")' "its text has no passed audit" "an audit of other files does not count"
left '.body |= sub("Audit: PASS"; "Audit: FAIL")' "its audit found a fault" "a failed audit leaves it out"
left '.body |= sub("- go: passed"; "* e2e: passed, 1 s\n* go: FAILED")' "its preflight has a job that failed" "a list with stars counts too"

for f in .github/workflows/new.yml allowed_signers; do
  new
  pull 3 "$f" x
  want 0 "it changes .github or allowed_signers" "a change of $f lands alone" "$(at 3)" "$(at 1)" "$(at 2)"
done
# Main changed a key. Pull request 1 made the same change, and pull request 2 made it and took it back. Each one alone
# changes nothing there, but the two together bring the old key back.
new
echo old >allowed_signers && commit "the old key" && git push -q origin main && old=$(hub main)
echo new >allowed_signers && commit "the new key" && git push -q origin main
git switch -q --detach "$old" && echo new >allowed_signers && commit "the same change" && same=$(git rev-parse HEAD)
echo a >a && commit a && git push -q origin +HEAD:refs/pull/1/head
git switch -q --detach "$same" && echo old >allowed_signers && commit "take it back" && echo b >b && commit b
git push -q origin +HEAD:refs/pull/2/head
git switch -q main
want 1 "together, these pull requests change" "two that bring back an old key are refused" "$(at 1)" "$(at 2)"
is "$(hub queue)" none "nothing is pushed for them"

new
pull 3 a other
want 0 "conflict with another one in this batch" "a conflict in the batch leaves out the later one" "$(at 1)" "$(at 3)" "$(at 2)"
is "$(git -C "$TOP/github" show queue:a)" a "the first one is as it was"
new
pull 3 shared three
pull 4 shared four
git push -q origin "$(hub refs/pull/4/head):main"
want 0 "it has a conflict with main" "a conflict with main leaves it out" "$(at 1)" "$(at 3)" "$(at 2)"
want 1 "a batch is open" "the lock holds after that too" "$(at 1)" "$(at 2)"
new
pull 3 a other
want 1 "gh pr ready 1" "one that is left needs no batch" "$(at 1)" "$(at 3)"
is "$(hub queue)" none "nothing is pushed for it"
new
touch "$TOP/refuse"
want 1 "did not open the pull request" "GitHub refuses the pull request" "$(at 1)" "$(at 2)"
is "$(hub queue)" none "the branch does not stay in the way"

[ "$fails" = 0 ] || { echo "$fails failed"; exit 1; }
echo PASS
