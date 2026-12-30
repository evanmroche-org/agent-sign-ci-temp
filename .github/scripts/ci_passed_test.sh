#!/bin/bash
# Tests ci-passed.sh with a stand-in for gh.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
command -v jq >/dev/null || { echo "SKIP: no jq here"; exit 0; }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin"
cat >"$tmp/bin/gh" <<'GH'
#!/bin/bash
[ -f "$ANSWER" ] || exit 1
cat "$ANSWER"
GH
chmod +x "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH" ANSWER="$tmp/answer" GITHUB_REPOSITORY=owner/repo
c=0123456789abcdef0123456789abcdef01234567
# is <want> <what> [jq change of a good run]
is() {
  jq -n --arg c "$c" '{workflow_runs: [{event: "push", head_sha: $c, head_branch: "release-next", status: "completed",
    conclusion: "success", head_repository: {full_name: "owner/repo"}} | '"${3:-.}"']}' >"$ANSWER"
  got=$("$here/ci-passed.sh" "$c" 2>/dev/null)
  [ "$got" = "$1" ] || { echo "FAIL: $2: got '$got', want '$1'" >&2; exit 1; }
}
is true "a release branch"
is true "a landing branch" '.head_branch = "land-pr-12"'
is false "main itself" '.head_branch = "main"'
is false "a branch with a name that only starts so" '.head_branch = "land-pr-12-x"'
is false "a branch with a longer name" '.head_branch = "my-release-next"'
is false "no branch" '.head_branch = null'
is false "a pull request" '.event = "pull_request"'
is false "a fork" '.head_repository.full_name = "other/repo"'
is false "another commit" '.head_sha = "f" * 40'
is false "a failure" '.conclusion = "failure"'
is false "a cancelled run" '.conclusion = "cancelled"'
is false "a run that goes on" '.status = "in_progress" | .conclusion = null'
answer() { [ "$("$here/ci-passed.sh" "$c" 2>/dev/null)" = false ] || { echo "FAIL: $1" >&2; exit 1; }; }
echo '{"workflow_runs": []}' >"$ANSWER"; answer "no runs"
echo 'not JSON' >"$ANSWER"; answer "no JSON"
rm "$ANSWER"; answer "no answer from GitHub"
! "$here/ci-passed.sh" main 2>/dev/null || { echo "FAIL: it took a branch name" >&2; exit 1; }

# --pull-request, in a throwaway repo: a landing merges a pull request.
command -v git >/dev/null || { echo "SKIP: no git here"; exit 0; }
export HOME=$tmp GIT_CONFIG_GLOBAL=$tmp/gitconfig GIT_CONFIG_NOSYSTEM=1 KEPT="$tmp/kept"
git config --global user.name Test
git config --global user.email test@example.com
git init -q "$tmp/repo"
cd "$tmp/repo"
git commit -q --allow-empty -m base
base=$(git rev-parse HEAD)
git switch -q -c work
echo work >file
git add file
git commit -qm work
head=$(git rev-parse HEAD)
git switch -q --detach "$base"
git merge -q --no-ff -m "Merge the work" work
merge=$(git rev-parse HEAD) tree=$(git rev-parse 'HEAD^{tree}')
# This stand-in answers only the two questions that the script may ask.
cat >"$tmp/bin/gh" <<'GH'
#!/bin/bash
case "$2" in
  "repos/owner/repo/actions/workflows/ci.yml/runs?event=pull_request&head_sha=$HEAD_SHA&per_page=100") cat "$ANSWER" ;;
  "repos/owner/repo/actions/runs/7/artifacts?name=tree-"*"&per_page=100") cat "$KEPT" ;;
  *) exit 1 ;;
esac
GH
export HEAD_SHA=$head
# merged <want> <what> [jq change of a good run] [jq change of a good artifact] [commit]
merged() {
  jq -n --arg c "$head" '{workflow_runs: [{id: 7, event: "pull_request", head_sha: $c, head_branch: "work", status: "completed",
    conclusion: "success", actor: {login: "owner"}, triggering_actor: {login: "owner"}, head_repository: {full_name: "owner/repo"}}
    | '"${3:-.}"']}' >"$ANSWER"
  jq -n --arg n "tree-$tree" '{artifacts: [{name: $n, expired: false} | '"${4:-.}"']}' >"$KEPT"
  got=$("$here/ci-passed.sh" --pull-request "${5:-$merge}" 2>/dev/null)
  [ "$got" = "$1" ] || { echo "FAIL: --pull-request, $2: got '$got', want '$1'" >&2; exit 1; }
}
merged true "the same files"
merged false "a push" '.event = "push"'
merged false "a fork" '.head_repository.full_name = "other/repo"'
merged false "a fork that is gone" '.head_repository = null'
merged false "a bot" '.actor.login = "dependabot[bot]"'
merged false "a run that another person started again" '.triggering_actor.login = "other"'
merged false "another commit" '.head_sha = "f" * 40'
merged false "a failure" '.conclusion = "failure"'
merged false "a cancelled run" '.conclusion = "cancelled"'
merged false "a run that goes on" '.status = "in_progress" | .conclusion = null'
merged false "other files" . '.name = "tree-" + "f" * 40'
merged false "an expired artifact" . '.expired = true'
merged false "no artifact" . empty
merged false "a commit with one parent" . . "$head"
merged false "a commit that git does not know" . . "$c"
git commit -q --amend -m "Agent Sign release: 1.4.0"
merged false "a release" . . "$(git rev-parse HEAD)"
# main has a newer commit than the pull request saw, so the merge has other files.
git switch -q --detach "$base"
echo main >other
git add other
git commit -qm main
git merge -q --no-ff -m "Merge the work" work
merged false "a newer main" . . "$(git rev-parse HEAD)"
merged true "the first merge again"
echo 'not JSON' >"$KEPT"
[ "$("$here/ci-passed.sh" --pull-request "$merge" 2>/dev/null)" = false ] || { echo "FAIL: an artifact list that is not JSON" >&2; exit 1; }
rm "$ANSWER"
[ "$("$here/ci-passed.sh" --pull-request "$merge" 2>/dev/null)" = false ] || { echo "FAIL: no answer from GitHub about the pull request" >&2; exit 1; }
echo "PASS"
