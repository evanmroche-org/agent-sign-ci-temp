#!/bin/bash
# Runs every *_test.sh in the repo, some at the same time. A test passes with exit 0. A test that cannot run here
# exits 0 and prints a line that starts with "SKIP:". It works with bash 3.2 (macOS) too.
#   .github/scripts/shell-tests.sh [part/parts]     (default: 1/1, all of them. CI runs the parts on machines of their own)
#   SHELL_TEST_JOBS=1 .github/scripts/shell-tests.sh     one after the other (default: one for each processor)
# So a test must use only its own temporary folder, and a free port.
set -euo pipefail
# --one <folder for the output> <test>: only for this script. It runs one test, and then prints its exit code, its
# seconds, and its name in one line. A shell cannot trap a signal that its caller ignores, as nohup and a background
# job do. Some tests send signals to scripts, so each test starts with the default signals.
if [ "${1:-}" = --one ]; then
  echo "start $3" >&2 # so the log of a run that hangs names the test
  code=0
  perl -e '$SIG{$_} = "DEFAULT" for qw(HUP INT QUIT TERM); exec {$ARGV[0]} @ARGV or die "$ARGV[0]: $!\n"' \
    "./$3" >"$2/${3//\//_}" 2>&1 </dev/null || code=$?
  echo "$code $SECONDS $3"
  exit
fi
[[ "${1-1/1}" =~ ^([1-9])/([1-9])$ ]] && [ "${BASH_REMATCH[1]}" -le "${BASH_REMATCH[2]}" ] ||
  { echo "shell-tests.sh: '$1' is not a part, for example 1/2" >&2; exit 2; }
part=${BASH_REMATCH[1]} parts=${BASH_REMATCH[2]}
self=$(cd "$(dirname "$0")" && pwd)/${0##*/}
cd "$(git rev-parse --show-toplevel)"
# No test may reach a real agent.
unset SSH_AUTH_SOCK
jobs=${SHELL_TEST_JOBS:-$(getconf _NPROCESSORS_ONLN)}
logs=$(mktemp -d)
trap 'rm -rf "$logs"' EXIT
# The tests that take the longest come first, so that none of them starts last, and so that each part gets some of them.
# All others need no line here.
first=(contrib/tests/session_cap_test.sh relay/deploy/tests/update_test.sh relay/deploy/tests/bundle_test.sh app/tests .github/scripts)
files() { git ls-files -z --cached --others --exclude-standard -- "$@"; }
tests=() n=0
while IFS= read -r -d '' t; do
  [[ "$t" == *_test.sh && -f "$t" ]] || continue
  n=$((n + 1))
  [ $(((n - 1) % parts + 1)) != "$part" ] || tests+=("$t")
done < <(for f in "${first[@]}"; do files "$f"; done; files '*_test.sh' "${first[@]/#/:(exclude)}")
[ "${#tests[@]}" -gt 0 ] || { echo "shell-tests.sh: found no tests" >&2; exit 1; }

pass=0 skip=0 ended=0 failed=
while read -r code seconds t; do
  log=$logs/${t//\//_}
  echo "=== $t ($seconds s)"
  if [ ! -x "$t" ]; then
    echo "not executable"
    failed="$failed $t"
  elif [ "$code" != 0 ]; then
    cat "$log"
    failed="$failed $t"
  elif grep '^SKIP:' "$log"; then
    skip=$((skip + 1))
  else
    tail -n 1 "$log"
    pass=$((pass + 1))
  fi
  ended=$((ended + 1))
done < <(printf '%s\0' "${tests[@]}" | xargs -0 -n 1 -P "$jobs" "$BASH" "$self" --one "$logs")
echo "shell tests: $pass passed, $skip with skips"
[ -z "$failed" ] || { echo "FAIL:$failed" >&2; exit 1; }
[ "$ended" = "${#tests[@]}" ] || { echo "shell-tests.sh: only $ended of ${#tests[@]} tests ended" >&2; exit 1; }
