#!/bin/bash
# One Mac, some rounds. Each round: two new simulators, two parts of the UI tests at the same time.
set -uo pipefail
out=$RUNNER_TEMP/out; mkdir -p "$out"
IFS='|' read -r one two <<<"detail.,stress.|card.,demo.,install.,selftest."
( while :; do echo "=== $(date +%s) $(sysctl -n vm.loadavg) $(sysctl -n vm.swapusage) $(cat "$out/now" 2>/dev/null)"; ps -Axo pid=,time=,comm=; sleep 20; done ) >"$out/ps.txt" 2>/dev/null &
watch=$!
git show "HEAD:app/ui/simulator.sh" >"$RUNNER_TEMP/sim-base"; cp .github/scripts/simulator-mig.sh "$RUNNER_TEMP/sim-mig"
boot() { local s=$SECONDS; app/ui/simulator.sh "$1" >"$out/boot-$1.log" 2>&1; echo "RESULT boot $1 rc=$? $((SECONDS - s)) s"; }
part() {
  local s=$SECONDS rc=0 log="$out/$1.log"
  AGENT_SIGN_SIMULATOR=$1 AGENT_SIGN_UI_RESULT=$RUNNER_TEMP/$1.xcresult GALLERY_ONLY=$2 \
    app/build.sh ui-test "$RUNNER_TEMP/products" -only-testing:AgentSignUITests/GalleryUITests/testEverySample >"$log" 2>&1 || rc=$?
  echo "RESULT $1 $2 rc=$rc $((SECONDS - s)) s, retries $(grep -c 'One more try' "$log"), once $(grep -c 'found only once' "$log"), no end $(grep -c 'did not end' "$log"), reported $(grep -c 'only reported' "$log")"
  grep -E "gallery found:" "$log" | cut -c1-260
  rm -rf "$RUNNER_TEMP/$1.xcresult"
}
n=0
for form in $FORMS; do
  n=$((n + 1)); echo "$n-$form" >"$out/now"
  case $form in *spot*) sudo mdutil -a -i off; sudo launchctl bootout system/com.apple.metadata.mds ;; esac 2>&1 | tail -3
  case $form in *mig*) cp "$RUNNER_TEMP/sim-mig" app/ui/simulator.sh ;; *) cp "$RUNNER_TEMP/sim-base" app/ui/simulator.sh ;; esac
  chmod +x app/ui/simulator.sh
  s=$SECONDS; boot "a$n-$form" & a=$!; boot "b$n-$form" & wait $a $!; b=$((SECONDS - s))
  part "a$n-$form" "$one" & a=$!; part "b$n-$form" "$two" & wait $a $!
  echo "RESULT FORM $n $form boots $b s, all $((SECONDS - s)) s"
  xcrun simctl shutdown all; xcrun simctl delete "a$n-$form" "b$n-$form"
done
kill $watch
