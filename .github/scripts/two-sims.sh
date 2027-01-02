#!/bin/bash
# One Mac, some rounds. A round is <form>=<screens>[+<screens>]: one new simulator for each of its parts, all at the same time.
# A form has any of: noapsd, mig, spot.
set -uo pipefail
out=$RUNNER_TEMP/out; mkdir -p "$out"
( while :; do echo "=== $(date +%s) $(sysctl -n vm.loadavg) $(cat "$out/now" 2>/dev/null || echo none)"; ps -Axo pid=,time=,comm=; sleep 20; done ) >"$out/ps.txt" 2>/dev/null &
watch=$!
cp app/ui/simulator.sh "$RUNNER_TEMP/sim-base"; cp .github/scripts/simulator-mig.sh "$RUNNER_TEMP/sim-mig"; cp app/ui/simulator-services-off.txt "$RUNNER_TEMP/off"
boot() { local s=$SECONDS; app/ui/simulator.sh "$1" >"$out/boot-$1.log" 2>&1; echo "RESULT boot $1 rc=$? $((SECONDS - s)) s"; }
part() {
  local s=$SECONDS rc=0 log="$out/$1.log" tests=()
  [ "${2#rest,}" != "$2" ] || tests=(-only-testing:AgentSignUITests/GalleryUITests/testEverySample)
  AGENT_SIGN_SIMULATOR=$1 AGENT_SIGN_UI_RESULT=$RUNNER_TEMP/$1.xcresult GALLERY_ONLY=${2#rest,} \
    app/build.sh ui-test "$RUNNER_TEMP/products" ${tests[@]+"${tests[@]}"} >"$log" 2>&1 || rc=$?
  echo "RESULT $1 $2 rc=$rc $((SECONDS - s)) s, retries $(grep -c 'One more try' "$log"), once $(grep -c 'found only once' "$log"), no end $(grep -c 'did not end' "$log"), reported $(grep -c 'only reported' "$log")"
  grep -aE "gallery found:|after a scroll by|got lost|^Test Case .* (passed|failed)" "$log" | cut -c1-260 | sed 's/^/RESULT   /'
  rm -rf "$RUNNER_TEMP/$1.xcresult"
}
n=0
for round in $ROUNDS; do
  n=$((n + 1)) form=${round%%=*}; IFS=+ read -ra parts <<<"${round#*=}"; echo "$n-$form" >"$out/now"
  case $form in *spot*) sudo mdutil -a -i off 2>&1 | tail -1 ;; esac
  case $form in *mig*) cp "$RUNNER_TEMP/sim-mig" app/ui/simulator.sh ;; *) cp "$RUNNER_TEMP/sim-base" app/ui/simulator.sh ;; esac
  cp "$RUNNER_TEMP/off" app/ui/simulator-services-off.txt
  case $form in *noapsd*) echo com.apple.apsd >>app/ui/simulator-services-off.txt ;; esac
  chmod +x app/ui/simulator.sh; s=$SECONDS pids=()
  for i in "${!parts[@]}"; do boot "s$n$i-$form" & pids+=($!); done; wait "${pids[@]}"; b=$((SECONDS - s)) pids=()
  for i in "${!parts[@]}"; do part "s$n$i-$form" "${parts[i]}" & pids+=($!); done; wait "${pids[@]}"
  echo "RESULT FORM $n $form ${#parts[@]} at once: boots $b s, all $((SECONDS - s)) s"
  xcrun simctl shutdown all; for i in "${!parts[@]}"; do xcrun simctl delete "s$n$i-$form"; done
done
kill $watch
