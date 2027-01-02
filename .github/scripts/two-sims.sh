#!/bin/bash
# One Mac: two parts of the UI tests, one after the other on one simulator, and at the same time on two.
set -uo pipefail
out=$RUNNER_TEMP/out; mkdir -p "$out"
IFS='|' read -r one two <<<"$PAIR"
( while sleep 15; do echo "$(date +%T) $(sysctl -n vm.loadavg) $(sysctl -n vm.swapusage) $(memory_pressure -Q | tail -1)"; done ) >"$out/machine.txt" &
watch=$!
mark() { echo "$(date +%T) $*" | tee -a "$out/machine.txt"; }
boot() { local s=$SECONDS; app/ui/simulator.sh "$1" >"$out/boot-$1.log" 2>&1; echo "RESULT boot $1 rc=$? $((SECONDS - s)) s"; }
part() { # <form> <simulator> <screens>
  local s=$SECONDS rc=0 log="$out/$1-$2.log" tests=()
  [ "${3#rest,}" != "$3" ] || tests=(-only-testing:AgentSignUITests/GalleryUITests/testEverySample)
  AGENT_SIGN_SIMULATOR=$2 AGENT_SIGN_UI_RESULT=$RUNNER_TEMP/$1-$2.xcresult GALLERY_ONLY=${3#rest,} \
    app/build.sh ui-test "$RUNNER_TEMP/products" ${tests[@]+"${tests[@]}"} >"$log" 2>&1 || rc=$?
  echo "RESULT $ORDER $1 $3 rc=$rc $((SECONDS - s)) s, retries $(grep -c 'One more try' "$log"), once $(grep -c 'found only once' "$log"), no picture $(grep -c 'no picture' "$log"), no end $(grep -c 'did not end' "$log"), reported $(grep -c 'only reported' "$log")"
  grep -E "^Test Case .*(passed|failed)|gallery found:|: error: " "$log" | cut -c1-260
  rm -rf "$RUNNER_TEMP/$1-$2.xcresult"
}
serial() { mark serial; part serial sim-a "$one"; part serial sim-a "$two"; }
both() { local s=$SECONDS; mark both; part both sim-a "$one" & local a=$!; part both sim-b "$two" & wait $a $!; echo "RESULT $ORDER both together $((SECONDS - s)) s"; }
if [ "$ORDER" = one ]; then
  boot sim-a; serial; boot sim-b; both
else
  s=$SECONDS; boot sim-a & a=$!; boot sim-b & wait $a $!; echo "RESULT two boots together $((SECONDS - s)) s"
  both; xcrun simctl shutdown sim-b; sleep 5; serial
fi
kill $watch; cat "$out/machine.txt"
