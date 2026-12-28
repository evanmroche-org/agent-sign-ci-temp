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
echo "PASS"
