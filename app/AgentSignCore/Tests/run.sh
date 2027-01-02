#!/bin/bash
# Builds the tests of this package, then runs all of them in several processes at the same time.
#   Tests/run.sh [arguments of swift build]
# `swift test` runs one test after the other, and most of them wait more than they compute. `swift test --parallel`
# starts one process for each test, and hides their output. Here a process gets one class, or one test of a long class.
# It fails when a test fails, and when a test of `swift test list` has no result.
set -euo pipefail
cd "$(dirname "$0")/.."

# Each test of these classes gets a process of its own.
split='FleetStateTests|UpdateWorkerTests|CheckHardeningTests|RelayIntegrationTests'
# These classes only compute. They run first, one process for each core. The others wait for clocks and other processes, and
# many have a time limit, so they need free cores. They run after that, $waiting processes at the same time.
busy='FleetStateTests|CheckHardeningTests'
waiting=6
# The longest ones start first in their part, so that none of them runs alone at the end. This changes only the time.
first='testNobodyCanAskApple|testRandomWireData|testRandomCallerText|testTestFlightWith|testAppleDoesNotFinish|testLargeInputs'
first="$first|CardViewTests|RequestControllerTests|DeskMotionTests|testChangedFilesAndIDs|DemoTests|testInstallsTheMacRelay"

# These classes write the same setting of this user, so one process runs them, one after the other.
together=AgentSignDeskTests.DeskPagesTests,AgentSignDeskTests.DeskSettingsTests

swift build --build-tests "$@"
bundle=$(swift build --show-bin-path "$@")/AgentSignCorePackageTests.xctest
xctest=$(xcrun --find xctest)
out=$(mktemp -d "${TMPDIR:-/tmp}/agent-sign-tests.XXXXXX")
trap 'rm -rf "$out"' EXIT
swift test list --skip-build "$@" | sort >"$out/list"
[ -s "$out/list" ] || { echo "run.sh: no tests" >&2; exit 1; }
if grep -vE '^[[:alnum:]_]+\.[[:alnum:]_]+/[[:alnum:]_]+$' "$out/list"; then echo "run.sh: these lines are not the names of tests" >&2; exit 1; fi
{
  grep -E "\.($split)/" "$out/list" || true
  grep -vE "\.($split)/" "$out/list" | cut -d / -f 1 | uniq | grep -vxF "$(tr , '\n' <<<"$together")"
  echo "$together"
} >"$out/all"
{ grep -E "[./]($first)" "$out/all" || true; cat "$out/all"; } | awk '!seen[$0]++' >"$out/units"

export bundle xctest out
# A test that waits for ever ends after 10 minutes, and its output is there.
# shellcheck disable=SC2016  # the inner shell expands it
unit='log=$out/${1//\//.}.log
start=$SECONDS
if perl -e "alarm 600; exec @ARGV" "$xctest" -XCTest "$1" "$bundle" >"$log" 2>&1 </dev/null; then result=ok; else result="FAILED ($?)"; fi
echo "$result: $1, $((SECONDS - start)) s"
[ "$result" = ok ]'
status=0
# run_all <processes>: runs each unit of stdin.
run_all() { tr '\n' '\0' | xargs -0 -n 1 -P "$1" bash -c "$unit" run || status=1; }
run_all "$(sysctl -n hw.ncpu)" < <(grep -E "\.($busy)(/|$)" "$out/units")
run_all "$waiting" < <(grep -vE "\.($busy)(/|$)" "$out/units")
cat "$out"/*.log

# Each test has one result: "Test Case '-[Module.Class test]' passed (0.1 seconds)."
sed -nE "s/^.*Test Case '-\[([^ ]+) ([^]]+)\]' (passed|failed|skipped) \(.*/\1\/\2 \3/p" "$out"/*.log | sort >"$out/results"
if ! diff <(cut -d ' ' -f 1 "$out/results") "$out/list" >"$out/diff"; then
  echo "run.sh: these tests have no result (>), or more than one (<):" >&2
  cat "$out/diff" >&2
  status=1
fi
if grep -q ' failed$' "$out/results"; then
  echo "run.sh: failed tests:" >&2
  grep ' failed$' "$out/results" >&2
  status=1
fi
echo "run.sh: $(wc -l <"$out/list" | tr -d ' ') tests, $(grep -c ' passed$' "$out/results") passed, $(grep -c ' skipped$' "$out/results") skipped, in $SECONDS s"
exit "$status"
