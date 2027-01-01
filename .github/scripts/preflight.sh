#!/bin/bash
# Runs the CI jobs that your change can break, on your own machines, before GitHub does. Run it before you commit.
#   .github/scripts/preflight.sh [<job>...]
# It takes the files as they are now, also when they are not committed. So you sign only what already passed.
# jobs-to-run.sh finds the jobs, and ci-job.py takes their commands from ci.yml. Each job gets a clean checkout, and no
# key, token, or git setting of yours. With names, it runs only these jobs of the list.
# The macOS jobs need a Mac that ssh reaches: git config agent-sign.mac <host>. The job "ui" runs only on GitHub.
# A job that passed with exactly these files does not run again. Only one preflight runs at a time on a machine.
# The report at the end goes into the pull request. It says what ran, and it proves nothing: GitHub runs each job again.
# It needs Linux, git, Go, Docker, flock, and Python with PyYAML.
set -euo pipefail
die() { echo "preflight.sh stops: $*" >&2; exit 1; }
limit=${AGENT_SIGN_PREFLIGHT_MINUTES:-45} # for one job
cd "$(git rev-parse --show-toplevel)"
top=$PWD
mac=$(git config agent-sign.mac || true)
for tool in git go docker flock perl python3 timeout; do command -v $tool >/dev/null || die "there is no $tool here"; done
python3 -c 'import yaml' 2>/dev/null || die "Python has no PyYAML"
# Another worktree of this clone can fetch at the same moment.
for try in 1 2 3 4; do
  ! git fetch -q --no-tags origin +refs/heads/main:refs/remotes/origin/main || break
  [ "$try" -lt 4 ] || die "cannot fetch main"
  sleep "$try"
done

T=$(mktemp -d)
ref=refs/preflight/$$
far="" # the folder on the Mac
lanes="" # the two processes that run the jobs
# stop_group: ends the process group in the file $1, waits until it cleaned up, and removes the file: another program can
# get the same number later. The Mac runs this text too.
# shellcheck disable=SC2016
stop_group='[ -s "$1" ] || exit 0
g=$(tr -cd 0-9 <"$1")
kill -TERM -- "-$g" 2>/dev/null
n=0; while kill -0 -- "-$g" 2>/dev/null && [ $n -lt 60 ]; do sleep 1; n=$((n + 1)); done
kill -KILL -- "-$g" 2>/dev/null
rm -f "$1"'
# new_group: starts a command in a process group of its own, and writes the number into a file. macOS has no setsid.
# shellcheck disable=SC2016
new_group='setpgrp(0, 0); open(F, ">", shift) or die; print F $$; close F or die; exec @ARGV or die'
# grouped <file> <command...>: runs it here with the time limit.
# shellcheck disable=SC2329 # the lanes call it
grouped() { timeout --foreground --kill-after=60 "${limit}m" perl -e "$new_group" "$@"; }
# stop_far <job>: ends its programs on the Mac. They do not end with the ssh here.
# shellcheck disable=SC2029,SC2329 # finish and mac_job call it
stop_far() { ssh "$mac" "bash -s $far/$1/group" <<<"$stop_group" || true; }
# shellcheck disable=SC2329 # the trap calls it
finish() {
  trap '' HUP INT TERM # a second signal must not stop the cleanup
  # First the lanes, so that they start no other job. Then their jobs, which clean up after themselves.
  # shellcheck disable=SC2086 # numbers
  [ -z "$lanes" ] || kill $lanes 2>/dev/null || true
  sleep 0.5 # a job that just started writes its file
  local file
  for file in "$T"/*.group; do [ ! -e "$file" ] || bash -c "$stop_group" _ "$file"; done
  if [ -n "$far" ]; then
    stop_far macos
    stop_far apps
    ssh -n "$mac" "chmod -R u+w $far; rm -rf $far" || true
  fi
  git -C "$top" update-ref -d "$ref" || true
  chmod -R u+w "$T" 2>/dev/null || true
  rm -rf "$T"
}
trap finish EXIT
trap 'exit 1' HUP INT TERM

# The files as they are now, in a commit that no branch has.
cp "$(git rev-parse --git-path index)" "$T/index"
GIT_INDEX_FILE=$T/index git add -A
tree=$(GIT_INDEX_FILE=$T/index git write-tree)
commit=$(git -c user.name=preflight -c user.email=preflight@localhost commit-tree --no-gpg-sign -p HEAD -m "Not committed" "$tree")
git update-ref "$ref" "$commit"
base=$(git merge-base origin/main HEAD) || die "this branch has no commit in common with main"

# checkout <folder>: as the CI gets it, with the history and origin/main.
checkout() {
  git init -q "$1"
  git -C "$1" remote add origin "$(git config remote.origin.url)"
  git -C "$1" fetch -q --no-tags "$top" "+$ref:refs/heads/preflight" +refs/remotes/origin/main:refs/remotes/origin/main
  git -C "$1" switch -q --detach preflight
}
checkout "$T/source"
# Without a repo in its settings, jobs-to-run.sh looks at the files only, and not at earlier runs on GitHub.
(cd "$T/source" && env -u GITHUB_REPOSITORY .github/scripts/jobs-to-run.sh "$base" 2>/dev/null) >"$T/jobs"

keep=$(git rev-parse --absolute-git-dir)/preflight/$tree
mkdir -p "$keep"
result() { cat "$keep/$1.result" 2>/dev/null || true; }
# CI checks the guides and the keys for each change, in its job "changes".
affected=$(echo changes; sed -n 's/=changed$//p' "$T/jobs")
for job; do grep -qx "$job" <<<"$affected" || die "the job $job is not in the list of this change: ${affected//$'\n'/ }"; done
todo=""
for job in $affected; do
  [ $# = 0 ] || [[ " $* " == *" $job "* ]] || continue
  case $(result "$job") in passed*) continue ;; esac
  case $job in
    ui) ;;
    macos | apps) [ -z "$mac" ] || todo="$todo $job" ;;
    *) todo="$todo $job" ;;
  esac
done
echo "tree $tree"
echo "affected jobs: ${affected//$'\n'/ }"
echo "to run now:${todo:- none}"

# shellcheck disable=SC2329 # lane calls these
goroot() { GOTOOLCHAIN=$version go env GOROOT; }
version=go$(awk '$1 == "go" { print $2 }' "$T/source/relay/go.mod")
# here_job <job>: runs it on this machine.
# shellcheck disable=SC2329
here_job() {
  local dir=$T/$1 got=0
  mkdir -p "$dir/temp" "$dir/home" "$dir/gopath"
  checkout "$dir/source"
  : >"$dir/made-by-preflight"
  (cd "$dir/source" && grouped "$T/$1.group" env -i PATH="$T/bin:$(goroot)/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
    HOME="$dir/home" LANG=C.UTF-8 RUNNER_TEMP="$dir/temp" GITHUB_SHA="$commit" \
    GOPATH="$dir/gopath" GOMODCACHE="$(go env GOMODCACHE)" GOCACHE="$(go env GOCACHE)" GOFLAGS=-modcacherw bash --noprofile --norc "$T/$1.sh") || got=$?
  bash -c "$stop_group" _ "$T/$1.group"
  return "$got"
}
# mac_job <job>: runs it on the Mac.
# shellcheck disable=SC2029,SC2329 # the paths are the ones of here
mac_job() {
  local dir=$far/$1 got=0
  ssh -n "$mac" "mkdir -p $dir/temp $dir/home && touch $dir/made-by-preflight && git init -q $dir/source"
  git push -q "$mac:$dir/source" "+$ref:refs/heads/preflight" +refs/remotes/origin/main:refs/remotes/origin/main
  {
    printf 'export RUNNER_TEMP=%q GITHUB_SHA=%q PATH=%q:/usr/bin:/bin:/usr/sbin:/sbin\n' "$dir/temp" "$commit" "$far/go/bin"
    printf 'export GOPATH=%q GOCACHE=%q GOFLAGS=-modcacherw\nunset SSH_AUTH_SOCK\n' "$far/gopath" "$far/gocache"
    printf 'export HOME=%q GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1\n' "$dir/home"
    printf 'cd %q && git switch -q --detach preflight && git remote add origin %q || exit 1\n' "$dir/source" "$(git config remote.origin.url)"
    # GitHub has more than one Xcode, and a path for each.
    # shellcheck disable=SC2016 # the Mac expands it
    sed 's|^export DEVELOPER_DIR=\(.*\)$|export DEVELOPER_DIR=\1; [ -d "$DEVELOPER_DIR" ] \|\| unset DEVELOPER_DIR|' "$T/$1.sh"
  } >"$T/$1.mac.sh"
  ssh "$mac" "cat >$dir/job.sh" <"$T/$1.mac.sh" || return 1
  printf '%s\n' "$new_group" | ssh "$mac" "cat >$dir/group.pl" || return 1
  grouped "$T/$1.group" ssh -n "$mac" "perl $dir/group.pl $dir/group bash --noprofile --norc $dir/job.sh" || got=$?
  # After the time limit, the job still runs on the Mac.
  stop_far "$1"
  bash -c "$stop_group" _ "$T/$1.group"
  return "$got"
}
# no_enclave <log>: true when the only fault of the job is that a Mac in a virtual machine has no Secure Enclave.
# The step stops at the failed tests, so this looks at the rest of it too.
# shellcheck disable=SC2329 # lane calls it
no_enclave() {
  local log=$1 tests test errors code unit part
  [ "$(grep -c '^FAILED: ' "$log")" = 1 ] && grep -q '^FAILED: Test the core package' "$log" || return 1
  # The steps after it did not run, so there must be none.
  [[ "$(grep '^  echo "== "' "$T/macos.sh" | tail -n 1)" == *"Test the core package"* ]] || return 1
  grep -qE '^run\.sh: [0-9]+ tests, ' "$log" && ! grep -q '^run\.sh: these ' "$log" || return 1
  ! grep -qE 'AGENT_SIGN_(RELAY|GIT)_BIN.* not set' "$log" || return 1
  grep -qE 'RelayIntegrationTests testGitSignatureEndToEnd.* passed' "$log" || return 1
  tests=$(sed -n '/^run.sh: failed tests:$/,/^run.sh: [0-9]/p' "$log" | sed -n 's/ failed$//p' | sort)
  [ -n "$tests" ] || return 1
  while read -r test; do
    errors=$(grep -F "error: -[${test/\// }] :" "$log") || return 1
    ! grep -vqF 'caught error: "this Mac has no Secure Enclave"' <<<"$errors" || return 1
  done <<<"$tests"
  # "FAILED (1): Module.Class/test, 3 s" is a process with a failed test. A process that crashed has another number, and
  # one with no failed test failed for another reason.
  while read -r code unit; do
    [ "$code" = 1 ] || return 1
    part=$(tr , '\n' <<<"$unit")
    grep -qF "$part" <<<"$tests" || return 1
  done < <(sed -nE 's/^FAILED \(([0-9]+)\): ([^ ]+), [0-9]+ s$/\1 \2/p' "$log")
}

if [ -n "$todo" ]; then
  exec 9>"${AGENT_SIGN_PREFLIGHT_LOCK:-/tmp/agent-sign-preflight.lock}" # its own test has another one
  flock -n 9 || { echo "another preflight runs on this machine, so this one waits"; flock 9; }
  mkdir "$T/bin"
  # When this user cannot reach Docker, sudo can.
  docker info >/dev/null 2>&1 || { printf '#!/bin/sh\nexec sudo -n %s "$@"\n' "$(command -v docker)" >"$T/bin/docker"; chmod +x "$T/bin/docker"; }
  if [[ "$todo" == *" macos"* || "$todo" == *" apps"* ]]; then
    far=$(ssh -n "$mac" 'mktemp -d /tmp/agent-sign-preflight.XXXXXX') || die "cannot reach the Mac $mac"
    # Go checks this download with its public list of checksums. The programs in it have no x mode.
    arch=$(ssh -n "$mac" uname -m | sed 's/x86_64/amd64/')
    dir=$(go mod download -json "golang.org/toolchain@v0.0.1-$version.darwin-$arch" | sed -n 's/^\t"Dir": "\(.*\)",\{0,1\}$/\1/p')
    [ -n "$dir" ] || die "cannot get Go for the Mac"
    # shellcheck disable=SC2029
    tar -C "$dir" -cf - . | gzip -1 | ssh "$mac" "mkdir $far/go && tar -C $far/go -xzf - && chmod -R +x $far/go/bin $far/go/pkg/tool"
  fi
fi
for job in $todo; do
  {
    printf "[ \"\$(git rev-parse 'HEAD^{tree}')\" = %s ] || { echo 'these are other files'; exit 1; }\n" "$tree"
    "$T/source/.github/scripts/ci-job.py" "$job"
  } >"$T/$job.sh" || die "ci-job.py cannot read the job $job"
done
# lane <command> <jobs...>: runs them one after the other.
lane() {
  local run=$1 job start got took
  shift
  for job; do
    start=$SECONDS got=0
    "$run" "$job" >"$keep/$job.log" 2>&1 || got=$?
    took=$((SECONDS - start))
    # The last line is the proof that the job came to its end. An exit status of 0 can have other reasons.
    if [ "$got" = 0 ] && [ "$(tail -n 1 "$keep/$job.log")" = "ci-job.py: each step of $job passed" ]; then
      echo "passed, $took s" >"$keep/$job.result"
    elif [ "$job" = macos ] && no_enclave "$keep/$job.log"; then
      echo "passed, $took s, without the tests that need a Secure Enclave" >"$keep/$job.result"
    else
      echo "FAILED, $took s" >"$keep/$job.result"
      grep '^FAILED: ' "$keep/$job.log" || tail -n 20 "$keep/$job.log"
      case $got in 124 | 137) echo "$job ran out of time" ;; esac
      echo "the log: $keep/$job.log"
    fi
    echo "$job: $(cat "$keep/$job.result")"
  done
}
linux="" darwin=""
for job in $todo; do case $job in macos | apps) darwin="$darwin $job" ;; *) linux="$linux $job" ;; esac; done
# The two machines work at the same time. On each one, a job has the machine for itself: some tests have time limits.
# shellcheck disable=SC2086 # names of jobs
lane mac_job $darwin 9>&- &
lanes=$!
# shellcheck disable=SC2086
lane here_job $linux 9>&- &
lanes="$lanes $!"
# A signal ends this wait, and then the trap stops both.
wait
lanes=""

bad=0
{
  echo "Preflight: $tree"
  echo
  for job in $affected; do
    r=$(result "$job")
    case "$job $r" in
      "ui "*) r="only on GitHub" ;;
      *" ") r="NOT RUN"; case $job in macos | apps) [ -n "$mac" ] || r="NOT RUN, no Mac here" ;; esac ;;
    esac
    echo "- $job: $r"
  done
  same=$(sed -n 's/=same$//p' "$T/jobs")
  [ -z "$same" ] || echo "- not affected: ${same//$'\n'/, }"
} >"$keep/report.md"
echo
cat "$keep/report.md"
! grep -qE ': (FAILED|NOT RUN)' "$keep/report.md" || bad=1
exit $bad
