#!/bin/bash
# Tests preflight.sh and ci-job.py in a throwaway repo with a small ci.yml. Go, Docker, and the Mac are stand-ins.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
if [ "$(uname)" != Linux ]; then echo "SKIP: preflight.sh needs Linux"; exit 0; fi
for tool in git flock python3 timeout; do command -v $tool >/dev/null || { echo "SKIP: no $tool here"; exit 0; }; done
if ! python3 -c 'import yaml' 2>/dev/null; then
  # On GitHub, a skip would hide that nothing tests this.
  [ -z "${CI:-}" ] || { echo "FAIL: Python has no PyYAML"; exit 1; }
  echo "SKIP: Python has no PyYAML"
  exit 0
fi
TOP=$(cd "$(mktemp -d)" && pwd -P)
trap 'rm -rf "$TOP"' EXIT
export HOME=$TOP GIT_CONFIG_GLOBAL=$TOP/gitconfig GIT_CONFIG_NOSYSTEM=1 TOP
export AGENT_SIGN_PREFLIGHT_LOCK=$TOP/lock # preflight.sh runs this test too, and then it holds the real one
git config --global user.name Test
git config --global user.email test@example.com
git config --global init.defaultBranch main
git config --global commit.gpgsign true # no commit of preflight.sh may ask for a signature
git config --global gpg.program false
fails=0
ok() { echo "ok: $1"; }
bad() { echo "FAIL: $1"; [ -z "${2:-}" ] || echo "$2"; fails=$((fails + 1)); }

# --- ci-job.py with the real ci.yml: each job that preflight.sh runs.
read -ra jobs < <(sed -n 's/^jobs="\(.*\)"$/\1/p' "$here/jobs-to-run.sh")
[ "${#jobs[@]}" -gt 5 ] || bad "jobs-to-run.sh has no list of jobs"
for job in changes "${jobs[@]}"; do
  [ "$job" != ui ] || continue
  if "$here/ci-job.py" "$job" >"$TOP/job.sh" && bash -n "$TOP/job.sh" && grep -q '^if ' "$TOP/job.sh"; then ok "ci-job.py reads the job $job"; else bad "ci-job.py cannot read the job $job"; fi
done

mkdir "$TOP/bin"
cat >"$TOP/bin/go" <<'GO'
#!/bin/bash
case "$*" in
  "env GOROOT") echo "$TOP/goroot" ;;
  "env "*) echo "$TOP/gopath" ;;
  "mod download"*) printf '{\n\t"Dir": "%s"\n}\n' "$TOP/goroot" ;;
esac
GO
printf '#!/bin/sh\nexit 0\n' >"$TOP/bin/docker"
# ssh [-n] <host> <command>: the Mac is this machine.
cat >"$TOP/bin/ssh" <<'SSH'
#!/bin/bash
[ "$1" != -n ] || { shift; exec </dev/null; }
[ "$1" = the-mac ] || exit 255
shift
# The programs on a real Mac do not end with the ssh here, so they get a session of their own.
exec setsid -w bash -c "$*"
SSH
chmod +x "$TOP"/bin/*
# The path is only of this test, so that it never finds a program of somebody else.
cp "$(command -v sleep)" "$TOP/sleeper"
mkdir -p "$TOP/goroot/bin" "$TOP/goroot/pkg/tool"
export PATH=$TOP/bin:$PATH

git init -q --bare "$TOP/github"
git clone -q "$TOP/github" "$TOP/repo" 2>/dev/null
cd "$TOP/repo"
mkdir -p .github/workflows .github/scripts relay app/AgentSignCore/Tests
cp "$here"/{preflight.sh,ci-job.py,jobs-to-run.sh} .github/scripts/
printf 'module m\n\ngo 1.26.12\n' >relay/go.mod
# The parts of ci.yml that ci-job.py reads.
cat >.github/workflows/ci.yml <<'YML'
env:
  WORKFLOW: from the workflow
defaults:
  run:
    shell: bash
jobs:
  changes:
    steps:
      - uses: actions/checkout@v1
      - name: Files
        id: files
        run: echo not this one; exit 1
      - uses: actions/upload-artifact@v1
      - name: Guides
        run: test ! -e docs/bad.md
  go:
    runs-on: ubuntu-24.04
    env:
      JOB: it's from the job
    steps:
      - uses: actions/checkout@v1
      - name: One
        run: |
          echo "$WORKFLOW, $JOB, secret ${GH_TOKEN:-none} ${SSH_AUTH_SOCK:-none}, home $HOME"
          echo ran >>"$LOGFILE"
          test ! -e relay/broken
        env:
          LOGFILE: LOG
      - name: Two
        run: echo two
      - name: Three
        if: ${{ !cancelled() }}
        working-directory: relay
        env:
          WHERE: ${{ runner.temp }}/x
        run: |
          echo "three in ${PWD##*/}, $WHERE"
          false | true
  fuzz: &same
    runs-on: ubuntu-24.04
    steps:
      - run: "true"
  shell: *same
  e2e: *same
  containers: *same
  macos:
    runs-on: macos-26
    steps:
      - name: Test the core package against this relay
        run: app/test.sh
  apps: *same
YML
sed -i "s|LOG\$|$TOP/ran|" .github/workflows/ci.yml
# jobs-to-run.sh is the real one. Each job that it names and that is not here does the same as "fuzz".
for job in "${jobs[@]}"; do
  [ "$job" = ui ] || grep -q "^  $job:" .github/workflows/ci.yml || echo "  $job: *same" >>.github/workflows/ci.yml
done
# shellcheck disable=SC2016 # the script expands it
printf '#!/bin/bash\necho "on the mac: $PWD, home $HOME, mail $(git config user.email || echo none)"\n' >app/test.sh
chmod +x app/test.sh
git add . && git commit -q --no-gpg-sign -m start && git push -q origin main
git switch -q -c work

# want <exit code> <text in the output> <name> <arguments of preflight.sh...>
want() {
  local code=$1 text=$2 name=$3 got=0
  shift 3
  LAST=$(GH_TOKEN=secret SSH_AUTH_SOCK=/secret .github/scripts/preflight.sh "$@" 2>&1) || got=$?
  if [ "$got" = "$code" ] && [[ "$LAST" == *"$text"* ]]; then ok "$name"; else bad "$name: exit $got, want $code with '$text'" "$LAST"; fi
}
has() { if [[ "$LAST" == *"$1"* ]]; then ok "$2"; else bad "$2: no '$1'" "$LAST"; fi; }
log() { cat "$(sed -n 's/^tree //p' <<<"$LAST" | sed "s|.*|$(git rev-parse --absolute-git-dir)/preflight/&/$1.log|")"; }

want 0 "affected jobs: changes" "no change needs only the checks of the guides"
mkdir docs && echo x >docs/bad.md
want 1 "- changes: FAILED" "a fault in a guide alone is found"
rm -r docs
echo x >relay/broken # not in git yet
before=$(git status --porcelain)
want 1 "- go: FAILED" "a new file that is not in git fails the job" go
has "FAILED: One" "it names the step"
has "- fuzz: NOT RUN" "a job that did not run is in the report"
if [ "$(git status --porcelain)" = "$before" ]; then ok "the files and the index are as before"; else bad "git status changed" "$(git status --porcelain)"; fi
if [ -z "$(git for-each-ref refs/preflight)" ]; then ok "no ref stays"; else bad "a ref stays"; fi
out=$(log go)
case $out in *"from the workflow, it's from the job, secret none none, home "*) ok "a job gets the settings of ci.yml, and no secret" ;; *) bad "the settings" "$out" ;; esac
case $out in *"== Two"*) bad "a step runs after a failure" "$out" ;; *) ok "a failure stops the next step" ;; esac
case $out in *"three in relay, "*"/x"*) ok "a step with !cancelled() runs after a failure" ;; *) bad "step three" "$out" ;; esac
if grep -q "^FAILED: Three" <<<"$out"; then ok "a fault in a pipe counts, as on GitHub"; else bad "no pipefail" "$out"; fi

mv relay/broken relay/good
sed -i 's/false | true/true/' .github/workflows/ci.yml
git add . # in the index, and not committed
want 1 "- macos: NOT RUN, no Mac here" "without a Mac, the report says so"
has "- go: passed" "the good files pass"
git config agent-sign.mac the-mac
: >"$TOP/ran"
want 0 "- macos: passed" "with a Mac, everything passes"
has "to run now: macos apps" "what passed with these files does not run again"
has "- ui: only on GitHub" "the report names the job that runs only on GitHub"
if [ -s "$TOP/ran" ]; then bad "the job go ran again"; else ok "the job go did not run again"; fi
tree=$(sed -n 's/^Preflight: //p' <<<"$LAST")
git commit -q --no-gpg-sign -m change
if [ "$tree" = "$(git rev-parse 'HEAD^{tree}')" ]; then ok "the commit has the tree of the report"; else bad "the tree is $tree"; fi
want 0 "to run now: none" "after the commit, the result still counts"
echo y >relay/more
want 1 "to run now: go" "other files need a new run" go
want 1 "is not in the list of this change" "an unknown job is refused" nothing
rm relay/more

far=$(sed -n 's|^on the mac: \(/tmp/agent-sign-preflight[^/]*\)/.*|\1|p' "$(git rev-parse --absolute-git-dir)/preflight/$tree/macos.log")
if [ -n "$far" ] && [ ! -e "$far" ]; then ok "no folder stays on the Mac"; else bad "the folder '$far' stays on the Mac"; fi

case $(cat "$(git rev-parse --absolute-git-dir)/preflight/$tree/macos.log") in
  *"home $far/macos/home, mail none"*) ok "a job on the Mac gets no settings of the user" ;;
  *) bad "a job on the Mac sees the user" "$(cat "$(git rev-parse --absolute-git-dir)/preflight/$tree/macos.log")" ;;
esac

# A Mac in a virtual machine has no Secure Enclave.
# mac_test <lines>: what the Swift tests print before they fail.
mac_test() { { echo '#!/bin/bash'; printf 'echo "%s"\n' "$@"; echo 'exit 1'; } >app/test.sh; }
known=A.KeyTests/testKey
why="x.swift:83: error: -[A.KeyTests testKey] : failed: caught error: \\\"this Mac has no Secure Enclave\\\""
fails_known=("FAILED (1): ${known%/*}, 3 s" "$why" "Test Case '-[A.RelayIntegrationTests testGitSignatureEndToEnd]' passed (1 seconds)."
  "run.sh: failed tests:" "$known failed")
end="run.sh: 9 tests, 8 passed, 0 skipped, in 3 s"
mac_test "${fails_known[@]}" "$end"
want 1 "macos: passed, " "a known test that needs a Secure Enclave is no fault" macos
has "without the tests that need a Secure Enclave" "the report says that it did not count"
# not_passed <name> <lines>
not_passed() { local name=$1; shift; mac_test "$@"; want 1 "macos: FAILED" "$name" macos; }
other="x.swift:9: error: -[Other.Tests testOne] : XCTAssertTrue failed"
not_passed "another failed test counts" "$other" "${fails_known[@]}" "Other.Tests/testOne failed" "$end"
not_passed "a failed test with no error counts" "${fails_known[@]}" "Other.Tests/testOne failed" "$end"
not_passed "a second error in the same test counts" "${other/Other.Tests testOne/A.KeyTests testKey}" "${fails_known[@]}" "$end"
not_passed "a failed build counts" "the build failed"
not_passed "a crashed process counts" "FAILED (139): Other.CrashTests, 3 s" "${fails_known[@]}" "$end"
not_passed "a crash in the class of a known test counts" "FAILED (139): ${known%/*}, 3 s" "${fails_known[@]}" "$end"
not_passed "a process that failed with no failed test counts" "FAILED (1): Other.Tests, 3 s" "${fails_known[@]}" "$end"
not_passed "a missing relay counts" "AGENT_SIGN_RELAY_BIN is not set" "${fails_known[@]}" "$end"
not_passed "a git test that did not run counts" "${fails_known[@]:0:2}" "${fails_known[@]:3}" "$end"
not_passed "a log with no end counts" "${fails_known[@]}"
sed -i 's|^        run: app/test.sh|&\n      - run: app/more.sh|' .github/workflows/ci.yml
not_passed "a step after these tests did not run, so it counts" "${fails_known[@]}" "$end"

# A job whose script does not arrive on the Mac did not pass. Neither did one that ends early with 0.
git checkout -q . && printf '#!/bin/bash\nexit 1\n' >app/test.sh
sed "s|^shift\$|shift; case \"\$*\" in *job.sh) [[ \"\$*\" != cat* ]] \|\| exit 0 ;; esac|" "$TOP/bin/ssh" >"$TOP/lossy"
chmod +x "$TOP/lossy" && mv "$TOP/bin/ssh" "$TOP/good" && mv "$TOP/lossy" "$TOP/bin/ssh"
want 1 "macos: FAILED" "a script that got lost on the way is no success" macos
mv "$TOP/good" "$TOP/bin/ssh"
# shellcheck disable=SC2016
sed -i 's|^    return out + f.*|    return "exit 0\\n"|' .github/scripts/ci-job.py
want 1 "- go: FAILED" "a job that ends early with 0 is no success" go
git checkout -q .

# The number of a process group can belong to another program later, so no file with it may stay.
"$TOP/sleeper" 46 &
bystander=$!
want 0 "- macos: passed" "everything passes again"
if kill "$bystander" 2>/dev/null; then ok "a program of somebody else goes on"; else bad "preflight.sh ended another program"; fi

# A job leaves a program behind. It must not keep the lock.
git checkout -q . && git config --unset agent-sign.mac
sed -i "s|echo two|setsid $TOP/sleeper 47 >/dev/null 2>\&1 \&|" .github/workflows/ci.yml
want 1 "- go: passed" "a job with a program in the background passes" go
if flock -n "$AGENT_SIGN_PREFLIGHT_LOCK" true; then ok "the lock is free after that"; else bad "the lock is still held"; fi
pkill -f "$TOP/sleeper" || true

# A stop in the middle ends both lanes, and leaves nothing on the Mac.
git checkout -q . && git config agent-sign.mac the-mac
# shellcheck disable=SC2016
printf '#!/bin/bash\necho "$PWD" >"%s"\n%s 48\n' "$TOP/where" "$TOP/sleeper" >app/test.sh
sed -i 's|run: "true"|run: '"$TOP"'/sleeper 48|' .github/workflows/ci.yml
rm -f "$TOP/where"
.github/scripts/preflight.sh >"$TOP/stopped" 2>&1 &
pid=$!
for _ in {1..100}; do [ ! -s "$TOP/where" ] || break; sleep 0.1; done
start=$SECONDS
kill "$pid"
wait "$pid" || true
far=$(sed 's|/macos/.*||' "$TOP/where")
if [ -n "$far" ] && [ ! -e "$far" ]; then ok "a stop leaves no folder on the Mac"; else bad "'$far' stays after a stop" "$(cat "$TOP/stopped")"; fi
if [ $((SECONDS - start)) -lt 10 ]; then ok "a stop is fast"; else bad "a stop took $((SECONDS - start)) s"; fi
if pgrep -f "$TOP/sleeper" >/dev/null; then bad "a job still runs after a stop" "$(pgrep -af "$TOP/sleeper")"; pkill -f "$TOP/sleeper"; else ok "no job runs after a stop"; fi
if [ -z "$(git for-each-ref refs/preflight)" ]; then ok "no ref stays after a stop"; else bad "a ref stays after a stop"; fi

# A job that runs out of time on the Mac does not go on beside the next one.
sed -i 's|^limit=.*|limit=0.03|' .github/scripts/preflight.sh
want 1 "macos ran out of time" "a job has a time limit" macos
if pgrep -f "$TOP/sleeper" >/dev/null; then bad "it still runs after the time limit"; pkill -f "$TOP/sleeper"; else ok "the time limit ends it on the Mac too"; fi
git checkout -q .

# A job in parts: each part runs, and a fault in any of them counts.
python3 - .github/workflows/ci.yml <<'PY'
import sys
text = open(sys.argv[1]).read()
new = """  shell:
    runs-on: ubuntu-24.04
    strategy:
      fail-fast: false
      matrix:
        part: [1, 2, 3]
    steps:
      - name: Part
        env:
          PART: ${{ matrix.part }}/${{ strategy.job-total }}
        run: |
          test ! -e rubbish
          test ! -e ~/rubbish
          touch rubbish ~/rubbish "$RUNNER_TEMP/rubbish"
          echo "this is part $PART"
      - name: Only two
        if: ${{ !cancelled() && matrix.part == 2 }}
        run: echo "only in 2, $(ls "$RUNNER_TEMP" | grep -c rubbish)"
      - name: Only three
        if: ${{ !cancelled() && matrix.part == 3 }}
        run: test ! -e relay/broken
"""
assert text.count("  shell: *same\n") == 1
open(sys.argv[1], "w").write(text.replace("  shell: *same\n", new))
PY
want 1 "- shell: passed" "a job in parts passes" shell
out=$(log shell)
if [ "$(grep -c '^this is part' <<<"$out")" = 3 ] && grep -q "part 1/3" <<<"$out" && grep -q "part 3/3" <<<"$out"; then ok "each part ran one time, with its own number"; else bad "the parts" "$out"; fi
if [ "$(grep -c '^only in 2, 1$' <<<"$out")" = 1 ] && [ "$(grep -c '== Only three' <<<"$out")" = 1 ]; then ok "a step of one part runs only there"; else bad "the steps of one part" "$out"; fi
echo mine >not-in-git
.github/scripts/ci-job.py shell >"$TOP/shell.sh"
mkdir "$TOP/person" && cp -R . "$TOP/person/source" && mkdir "$TOP/person/temp"
if (cd "$TOP/person/source" && RUNNER_TEMP=$TOP/person/temp bash "$TOP/shell.sh") >/dev/null 2>&1 || [ ! -e "$TOP/person/source/not-in-git" ]; then bad "the script of a job in parts works in a folder of a person"; else ok "the script of a job in parts deletes no files of a person"; fi
rm not-in-git
echo x >relay/broken
want 1 "- shell: FAILED" "a fault in the last part only fails the job" shell
rm relay/broken
# shellcheck disable=SC2016
sed -i 's|test ! -e rubbish|[ "$PART" != 1/3 ]|' .github/workflows/ci.yml
want 1 "- shell: FAILED" "a fault in the first part only fails the job" shell
if [ "$(grep -c '^== Only' <<<"$(log shell)")" = 2 ]; then ok "the other parts still run"; else bad "the other parts" "$(log shell)"; fi
git checkout -q .

# ci-job.py stops at what it does not know.
# refuses <sed command for ci.yml> <text> <name>
refuses() {
  local out
  git checkout -q .github/workflows/ci.yml
  sed -i "$1" .github/workflows/ci.yml
  if out=$(.github/scripts/ci-job.py go 2>&1); then bad "$3: it passed"; elif [[ "$out" == *"$2"* ]]; then ok "$3"; else bad "$3" "$out"; fi
}
refuses 's|runner.temp|github.actor|' "unknown expression" "ci-job.py refuses an unknown expression"
refuses 's|actions/checkout|other/action|' "unknown action" "ci-job.py refuses an unknown action"
refuses 's|!cancelled()|always()|' "unknown condition" "ci-job.py refuses an unknown condition"
# shellcheck disable=SC2016 # an expression of GitHub
refuses 's|run: echo two|run: echo ${{ github.sha }}|' "a command of go has an expression" "ci-job.py refuses an expression in a command"
refuses 's|^    env:$|    container: x\n    env:|' "has container" "ci-job.py refuses an unknown key of a job"

refuses 's|^    runs-on: ubuntu-24.04$|&\n    strategy: {matrix: {a: [1], b: [2]}}|' "unknown strategy" "ci-job.py refuses a matrix with two lists"
refuses 's|^    runs-on: ubuntu-24.04$|&\n    strategy: {matrix: {include: [1]}}|' "unknown matrix" "ci-job.py refuses include in a matrix"
refuses 's|^    runs-on: ubuntu-24.04$|&\n    strategy: {max-parallel: 1, matrix: {a: [1]}}|' "unknown strategy" "ci-job.py refuses an unknown setting of a matrix"
for value in '"01"' 1.0 true '"2"'; do
  refuses "s|^    runs-on: ubuntu-24.04\$|&\n    strategy: {matrix: {part: [$value]}}|" "unknown value" "ci-job.py refuses the value $value in a matrix"
done
refuses 's|!cancelled()|!cancelled() \&\& matrix.part == 1|' "unknown condition" "ci-job.py refuses a part that the job does not have"

[ "$fails" = 0 ] || { echo "$fails failed"; exit 1; }
echo PASS
