#!/bin/bash
# Tests jobs-to-run.sh in a throwaway repo, with a stand-in for gh, and compares its list with what the jobs read.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
command -v git >/dev/null || { echo "SKIP: no git here"; exit 0; }
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
unset GITHUB_REPOSITORY GITHUB_RUN_ID
export HOME=$T GIT_CONFIG_GLOBAL=$T/gitconfig GIT_CONFIG_NOSYSTEM=1
git config --global user.name Test
git config --global user.email test@example.com
git init -q "$T/repo"
cd "$T/repo"
fail() { echo "FAIL: $1" >&2; exit 1; }
put() { mkdir -p "$(dirname "$1")"; echo "${2:-new}" >"$1"; }
put app/App/App.swift old
put docs/design.md old
git add -A
git commit -qm base
base=$(git rev-parse HEAD)
# ui <base>: the answer for the UI tests.
ui() { "$here/jobs-to-run.sh" "$1" 2>/dev/null | sed -n 's/^ui=//p'; }
# is <want> <what>: commits all files, compares with the base, and goes back to it.
is() {
  local got
  git add -A
  git commit -qm change --allow-empty
  got=$(ui "$base")
  git reset -q --hard "$base"
  [ "$got" = "$1" ] || fail "$2: got '$got', want '$1'"
}
is same "no change"
git commit -q --allow-empty -m "Agent Sign release: 1.4.0"
[ "$(ui "$base")" = changed ] || fail "a release"
git commit -q --allow-empty -m "Merge the release"
[ "$(ui "$base")" = changed ] || fail "a merge of a release"
git reset -q --hard "$base"
for f in relay/internal/server/server.go contrib/host/cap.sh e2e/run.sh docs/design.md CHANGELOG.md allowed_signers install.sh \
  app/README.md app/desk/check.sh app/tests/build_test.sh app/AgentSignCore/Tests/run.sh \
  app/AgentSignCore/Sources/AgentSignDeskUI/Window.swift app/AgentSignCore/Sources/agent-sign-desk/main.swift; do
  put "$f"
  is same "$f"
done
for f in app/App/App.swift app/Service/S.swift app/Content/C.swift app/UITests/T.swift app/ui/simulator.sh app/build.sh app/project.yml \
  app/build.env.example app/AgentSignCore/Package.swift app/AgentSignCore/Sources/AgentSignCore/Card.swift relay/deploy/version.sh \
  .github/workflows/ci.yml .github/scripts/jobs-to-run.sh .gitattributes new-folder/file docs.md 'app/App/ä "b.swift'; do
  put "$f"
  is changed "$f"
done
put docs/design.md; put app/App/App.swift
is changed "a guide and the app"
git rm -q app/App/App.swift
is changed "a deleted file of the app"
mkdir -p docs
git mv app/App/App.swift docs/App.swift
is changed "a file of the app that moved to the guides"
chmod +x app/App/App.swift
is changed "another mode"
# A branch that is behind: the base has a newer app, so the tests on the base say nothing about HEAD.
git switch -q -c newer
put app/App/App.swift newer
git commit -qam newer
newer=$(git rev-parse HEAD)
git switch -q --detach "$base"
[ "$(ui "$newer")" = changed ] || fail "a base with a newer app"
[ "$(ui refs/remotes/origin/none)" = changed ] || fail "a base that is not there"

# What the build of the iPhone app reads outside of its own folder must count as a change.
n=0
# shellcheck disable=SC2016
while IFS= read -r f; do
  n=$((n + 1))
  put "$f"
  is changed "app/build.sh reads $f"
done < <(sed -nE 's|.*"\$here/\.\./([^"]+)".*|\1|p' "$root/app/build.sh" | sort -u)
[ "$n" -gt 0 ] || fail "app/build.sh reads nothing of other folders. Change this test"
# The app may not begin to use a target of the Mac app.
grep -qxF '        .target(name: "AgentSignCore"),' "$root/app/AgentSignCore/Package.swift" || fail "the target AgentSignCore has a dependency. Look at the list in jobs-to-run.sh"
! grep -nE 'AgentSignDeskUI|agent-sign-desk|AgentSignCore/Tests|\.\./[a-z]' <(grep -v '^ *#' "$root/app/project.yml") || fail "app/project.yml uses a file on the list in jobs-to-run.sh"

# Every job. run <what> <the jobs that run> <file>...: changes the files.
jobs="go lint fuzz shell e2e updater containers macos apps ui"
list() { "$here/jobs-to-run.sh" "$base" 2>/dev/null | sed -n 's/=changed$//p' | tr '\n' ' ' | sed 's/ $//'; }
run() {
  local what=$1 want=$2 got f
  shift 2
  for f in "$@"; do put "$f"; done
  git add -A
  git commit -qm change
  got=$(list)
  [ "$("$here/jobs-to-run.sh" "$base" 2>/dev/null | wc -l | tr -d ' ')" = 10 ] || fail "$what: not one line for each job"
  git reset -q --hard "$base"
  [ "$got" = "$want" ] || fail "$what: these jobs run: '$got', want '$want'"
}
run "the guides and pictures" "" README.md CHANGELOG.md docs/operations.md docs/images/a.png docs/brand/logo.svg relay/README.md
run "the license" "shell containers" LICENSE
run "the steps of a landing" "shell apps" CONTRIBUTING.md
run "a guide in a new place" "go lint fuzz shell e2e updater containers macos apps" relay/internal/README.md
run "the guide of the gateway" updater relay/deploy/gateway/README.md
run "the relay" "go lint fuzz shell e2e updater containers macos apps" relay/internal/server/server.go
run "the updater of the relay" "lint shell updater containers macos apps" relay/deploy/agent-sign-update
run "a test of the updater" "lint shell updater containers apps" relay/deploy/tests/update_test.sh
run "the example settings" "go lint fuzz shell updater containers macos apps" relay/deploy/config.example.json
run "the version" "lint shell updater containers macos apps ui" relay/deploy/version.sh
run "the phone of the end-to-end test" "go lint fuzz shell e2e containers" e2e/phone/main.go
run "the test of the one command" "lint shell e2e containers" e2e/onboarding.sh e2e/onboarding/inside.py
run "the guide for the agents" "go macos" docs/agents.md
run "the git setup" "go lint shell updater containers apps" relay/deploy/agent-sign-git-setup
run "the unlock helper" "lint shell e2e containers apps" contrib/vm/agent-sign-unlock
run "a test of the unlock helper" "lint shell containers apps" contrib/tests/containers.sh
run "a screen of the iPhone" "macos apps ui" app/App/HomeView.swift
run "the list of the samples" "shell macos apps ui" app/AgentSignCore/Sources/AgentSignCore/Samples/SampleState.swift
run "a Swift test" macos app/AgentSignCore/Tests/AgentSignCoreTests/CardViewTests.swift
run "the lines of the guides" "lint shell macos" app/AgentSignCore/Tests/GuideLines.txt
run "the build of the app" "lint shell macos apps ui" app/build.sh
run "install.sh" "lint shell macos apps" install.sh
run "a new folder" "$jobs" new/file
run "a script beside the pictures" "$jobs" docs/images/make.sh
run "the workflow" "$jobs" .github/workflows/ci.yml
run "a script of the CI" "$jobs" .github/scripts/fuzz.sh

# Each job has its own line in ci.yml, with its own answer, and no job has the answer of another one. Only the macOS jobs
# stay away from a draft.
for job in go lint fuzz shell e2e updater containers macos apps ui-build; do
  end="!= 'same' }}"
  case $job in macos|apps|ui-build) end="!= 'same' && !github.event.pull_request.draft }}" ;; esac
  grep -qF "needs.changes.outputs.${job%-build} $end" < <(sed -n "/^  $job:\$/,/^    runs-on:/p" "$root/.github/workflows/ci.yml") ||
    fail "the job $job does not look at its own answer, or at the draft"
done

# "changes" hands on the answer of each job under its own name.
want=$(for job in $jobs; do echo "      $job: \${{ steps.files.outputs.$job }}"; done)
[ "$(sed -n '/^  changes:$/,/^    steps:$/p' "$root/.github/workflows/ci.yml" | sed '1,/^    outputs:$/d; /^    steps:$/d')" = "$want" ] ||
  fail "the outputs of the job changes are not the jobs of jobs-to-run.sh"

# The job "check", with its own text from ci.yml. A draft that left out a macOS job must be red: ci-passed.sh takes a green
# run as the proof for a landing.
if command -v jq >/dev/null; then
  sed -n '/^      - name: Every job passed$/,$p' "$root/.github/workflows/ci.yml" | sed '1,/^        run: |$/d; s/^          //' >"$T/check.sh"
  # check <want> <name> <draft> <jobs that did not run> <jobs with the answer "same">
  check() {
    local needs got=green
    needs=$(jq -n --arg skip " $4 " --arg same " $5 " '
      (["go", "lint", "fuzz", "shell", "e2e", "updater", "containers", "macos", "apps", "ui-build", "ui"]
        | map(. as $j | {key: $j, value: {result: (if $skip | contains(" \($j) ") then "skipped" else "success" end), outputs: {}}}) | from_entries)
      + {landed: {result: "skipped", outputs: {}}, changes: {result: "success", outputs:
        ($same | split(" ") | map(select(. != "") | {key: ., value: "same"}) | from_entries)}}')
    DRAFT=$3 LANDS=false NEEDS=$needs bash -eo pipefail "$T/check.sh" >/dev/null || got=red
    [ "$got" = "$1" ] || fail "check is $got for $2, want $1"
  }
  check green "a full run" false "" ""
  check red "a draft with no macOS job" true "macos apps ui-build ui" ""
  check red "a draft that left out one macOS job" true "macos apps ui-build ui" "apps ui"
  check green "a draft with no change for the macOS jobs" true "macos apps ui-build ui" "macos apps ui"
  check red "a job that did not run for another reason" false "go" ""
fi

# The parts of a job have the numbers from 1 on. With another list, a part of the work would not run, and nobody sees it.
n=0
while IFS= read -r list; do
  n=$((n + 1))
  [ "$list" = "$(seq $(($(wc -w <<<"$list"))) | tr '\n' ' ' | sed 's/ $//')" ] || fail "a job of ci.yml has the parts $list"
done < <(sed -n 's/^        part: \[\(.*\)\]$/\1/p' "$root/.github/workflows/ci.yml" | tr -d ',')
[ "$n" = 2 ] || fail "$n jobs of ci.yml have a list of parts in one line, want fuzz and shell"
# A step for one part names a part that is there. With another number, it would never run.
last=$(sed -n '/^  shell:$/,/^    steps:$/s/^        part: \[.*, \([0-9]*\)\]$/\1/p' "$root/.github/workflows/ci.yml")
steps=$(sed -n '/^  shell:$/,/^  e2e:$/s/.*matrix\.part == \([0-9]*\) .*/\1/p' "$root/.github/workflows/ci.yml")
[ "$(grep -c 'matrix\.part ==' "$root/.github/workflows/ci.yml")" = "$(wc -w <<<"$steps" | tr -d ' ')" ] || fail "a job other than shell has a step for one part"
for n in $steps; do [ "$n" -ge 1 ] && [ "$n" -le "${last:-0}" ] || fail "a step is for part $n of shell, and the last part is $last"; done
for f in fuzz.sh shell-tests.sh; do
  [ "$(grep -cE "^        run: .github/scripts/$f (\"\\\$FUZZ_TIME\" )?\"\\\$PART\"\$" "$root/.github/workflows/ci.yml")" = 1 ] || fail "ci.yml does not give $f its part"
done
# shellcheck disable=SC2016 # GitHub reads it
[ "$(grep -cxF '          PART: ${{ matrix.part }}/${{ strategy.job-total }}' "$root/.github/workflows/ci.yml")" = 2 ] || fail "ci.yml counts the parts in another way"

# What the tests of a job read outside of their own folder. A new line here needs a look at reads() in jobs-to-run.sh.
outside=$(cd "$root" && git grep -ohE '"(\.\./)+(e2e|relay|contrib|docs|app|deploy)/[^"]*"' -- 'relay/*.go' 'e2e/*.go' | sort -u)
known=$(printf '"%s"\n' ../../../docs/agents.md ../../../e2e/config.json ../../deploy/agent-sign-git-setup \
  ../../deploy/{,macos/}config.example.json ../../relay/internal/pushwire/testdata/{blob,ticket}.json | sort)
[ -z "$(comm -23 <(echo "$outside") <(echo "$known"))" ] || fail "Go files name new files outside of their module: $outside"

# Earlier runs.
command -v jq >/dev/null || { echo "SKIP: no jq here"; exit 0; }
mkdir -p "$T/bin" "$T/gh/7"
# This stand-in knows only the run 7 and the trees of this repo.
cat >"$T/bin/gh" <<'GH'
#!/bin/bash
[ "$1" = api ] || exit 1
case "$2" in
  "repos/owner/repo/actions/workflows/ci.yml/runs?event=pull_request&per_page=100") cat "$ANSWERS/runs" ;;
  "repos/owner/repo/actions/runs/7/artifacts?per_page=100") cat "$ANSWERS/kept" ;;
  "repos/owner/repo/actions/runs/7/jobs?filter=latest&per_page=100") cat "$ANSWERS/jobs" ;;
  repos/owner/repo/git/trees/*)
    tree=${2##*/} deep=
    case "$tree" in *"?recursive=1") tree=${tree%\?*} deep=-rt ;; esac
    # shellcheck disable=SC2086
    git ls-tree $deep "$tree" | jq -Rn --argjson cut "${CUT:-false}" '{truncated: $cut, tree: [inputs | split("\t") as [$a, $p]
      | ($a | split(" ")) as [$m, $t, $s] | {mode: $m, type: $t, sha: $s, path: $p}]}' ;;
  *) exit 1 ;;
esac
GH
chmod +x "$T/bin/gh"
export PATH="$T/bin:$PATH" ANSWERS="$T/gh" GITHUB_REPOSITORY=owner/repo
put .github/workflows/ci.yml $'  fuzz:\n        part: [1, 2, 3]\n    steps:\n      - "x"\n  go:\n    steps:\n  shell:\n        part: [1, 2]\n  ui:\n        screens:\n          # A note.\n          - "a"\n          - "b"\n    env:\n      - "x"'
git add -A
git commit -qm workflow
base=$(git rev-parse HEAD)
# The earlier run tested a new relay, a new cap, and a new screen. Then HEAD changes the screen again.
put relay/internal/server/server.go
put contrib/host/cap.sh
put app/App/App.swift first
git add -A
git commit -qm first
first=$(git rev-parse HEAD) tested=$(git rev-parse 'HEAD^{tree}')
put app/App/App.swift second
git commit -qam second
second=$(git rev-parse HEAD)
# before <the jobs that run> <what> [jq change of the run] [of its artifacts] [of its jobs]
before() {
  local got
  jq -n --arg t "$tested" '{workflow_runs: [{id: 7, created_at: (now + 60 | todate), event: "pull_request", status: "completed", conclusion: "failure", actor: {login: "owner"},
    triggering_actor: {login: "owner"}, head_repository: {full_name: "owner/repo"}, head_commit: {tree_id: $t}} | '"${3:-.}"']}' >"$T/gh/runs"
  jq -n --arg n "tree-$tested" '{artifacts: ([{name: $n, expired: false}, {name: "ui-products", expired: false}] | '"${4:-.}"')}' >"$T/gh/kept"
  # shellcheck disable=SC2086
  jq -n '{jobs: ([$ARGS.positional[] | {name: ., status: "completed", conclusion: "success"}] | '"${5:-.}"')}' \
    --args landed changes go lint "fuzz (1)" "fuzz (2)" "fuzz (3)" "shell (1)" "shell (2)" e2e updater containers macos apps ui-build "ui (a)" "ui (b)" >"$T/gh/jobs"
  got=$(list)
  [ "$got" = "$1" ] || fail "an earlier run, $2: these jobs run: '$got', want '$1'"
}
none=$jobs
before "macos apps ui" "with the same relay"
before "go macos apps ui" "where a job failed" . . 'map(if .name == "go" then .conclusion = "failure" else . end)'
before "fuzz macos apps ui" "where a part was cancelled" . . 'map(if .name == "fuzz (2)" then .conclusion = "cancelled" else . end)'
before "e2e macos apps ui" "where a job did not run" . . 'map(if .name == "e2e" then .conclusion = "skipped" else . end)'
before "fuzz macos apps ui" "where a part failed" . . 'map(if .name == "fuzz (3)" then .conclusion = "failure" else . end)'
before "fuzz macos apps ui" "where a part is not there" . . 'map(select(.name != "fuzz (3)"))'
before "fuzz macos apps ui" "where a part is there two times, and another one is not" . . 'map(if .name == "fuzz (3)" then .name = "fuzz (1)" else . end)'
before "fuzz macos apps ui" "where a part goes on" . . 'map(if .name == "fuzz (1)" then .conclusion = null else . end)'
before "shell macos apps ui" "where a job in parts did not run" . . 'map(select(.name | startswith("shell (") | not)) + [{name: "shell", conclusion: "skipped"}]'
before "shell macos apps ui" "with one job that has the name of the parts" . . 'map(select(.name | startswith("shell (") | not)) + [{name: "shell", conclusion: "success"}]'
before "fuzz shell macos apps ui" "with no parts" . . 'map(select(.name | test("^(fuzz|shell) ") | not))'
before "e2e macos apps ui" "where a job goes on" . . 'map(if .name == "e2e" then .conclusion = null else . end)'
before "updater macos apps ui" "without a job" . . 'map(select(.name != "updater"))'
before "$none" "of a fork" '.head_repository.full_name = "other/repo"'
before "$none" "of a fork that is gone" '.head_repository = null'
before "$none" "of a bot" '.actor.login = "dependabot[bot]"'
before "$none" "that another person started again" '.triggering_actor.login = "other"'
before "$none" "that is a push" '.event = "push"'
before "$none" "without its files" . 'map(select(.name == "ui-products"))'
before "$none" "with expired files" . 'map(.expired = true)'
before "$none" "with two trees" . '. + [{name: "tree-\("f" * 40)", expired: false}]'
before "$none" "with a tree that is gone" . 'map(if .name == "ui-products" then . else .name = "tree-\("f" * 40)" end)'
GITHUB_RUN_ID=7 before "$none" "that is this run"
CUT=true before "$none" "with a list that GitHub cut"
AGENT_SIGN_CI_RUNS=0 before "$none" "that is too old"
before "$none" "without its time" '.created_at = null'
# HEAD has the screen of the earlier run again, and another guide.
git checkout -q "$first" -- app
put README.md
git add -A
git commit -qm again
before "" "with the same files"
before "ui" "where one part of the UI tests failed" . . 'map(if .name == "ui (b)" then .conclusion = "failure" else . end)'
before "ui" "where the build for the UI tests failed" . . 'map(if .name == "ui-build" then .conclusion = "failure" else . end)'
before "ui" "where one part of the UI tests is not there" . . 'map(select(.name != "ui (b)"))'
before "ui" "with no part of the UI tests" . . 'map(select(.name | startswith("ui (") | not))'
# The head commit of the run had another workflow. It could print any ID.
other=$(put .github/workflows/ci.yml other; git add -A; git rev-parse "$(git write-tree)")
git reset -q --hard
before "$none" "with another workflow" ".head_commit.tree_id = \"$other\""
before "$none" "with no ID of its commit" '.head_commit = null'
for f in runs kept jobs; do
  before "" "with the same files"
  echo 'not JSON' >"$T/gh/$f"
  [ "$(list)" = "$none" ] || fail "an answer that is not JSON: $f"
  rm "$T/gh/$f"
  [ "$(list)" = "$none" ] || fail "no answer from GitHub: $f"
done
# main has a release now. A run from before it built another version of the same files.
git commit -q --allow-empty -m "Agent Sign release: 2.0.0"
old=$base base=$(git rev-parse HEAD)
put app/App/App.swift third
git add -A
git commit -qm third
tested=$(git rev-parse 'HEAD^{tree}')
before "" "after a release"
before "macos apps ui" "from before a release" '.created_at = (now - 3600 | todate)'
base=$old tested=$(git rev-parse "$first^{tree}")
git reset -q --hard "$first"
put README.md
git add -A
git commit -qm again
# A name with a line feed.
before "" "with the same files"
put $'new\nfolder'
git add -A
git commit -qm "an odd name"
before "$none" "without a file with an odd name"
git reset -q --hard "$second"
before "macos apps ui" "with the same relay again"
echo PASS
