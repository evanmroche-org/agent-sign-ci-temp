#!/bin/bash
# Tests app/ui/simulator.sh with a stand-in for xcrun.
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
id=0A1B2C3D-0000-1111-2222-333344445555
list=$here/ui/simulator-services-off.txt
names() { grep -vE '^(#|$)' "$list"; }
mkdir "$T/bin"
cat >"$T/bin/xcrun" <<'STUB'
#!/bin/bash
echo "$*" >>"$T/log"
case "$2" in
  create)
    [ ! -s "$T/busy" ] || { sed -i.bak 1d "$T/busy"; exit 1; }
    echo "${ID:-}" ;;
  boot) [ -f "$AGENT_SIGN_SIMULATOR_STATE/com.apple.CoreSimulator.SimDevice.$3/disabled.plist" ] || { echo "no list at the boot" >&2; exit 1; } ;;
  spawn) cat "$T/disabled" ;;
esac
STUB
chmod +x "$T/bin/xcrun"
export T ID=$id PATH="$T/bin:$PATH" AGENT_SIGN_SIMULATOR_STATE=$T/state AGENT_SIGN_SIMULATOR_WAIT=0
run() { : >"$T/log"; rc=0; "$here/ui/simulator.sh" "$@" >"$T/out" 2>&1 || rc=$?; }

names | sed 's/.*/  "&" => disabled/' >"$T/disabled"
echo '  "com.apple.other" => enabled' >>"$T/disabled"
printf 'x\nx\n' >"$T/busy"
run my-phone
[ "$rc" = 0 ] || fail "exit $rc: $(cat "$T/out")"
! grep -q '^::warning' "$T/out" || fail "a warning with all services off"
[ "$(grep -c '^simctl create my-phone iPhone 17$' "$T/log")" = 3 ] || fail "it does not try again: $(cat "$T/log")"
for step in "boot $id" "bootstatus $id"; do grep -qx "simctl $step" "$T/log" || fail "no $step"; done
python3 -I - "$T/state/com.apple.CoreSimulator.SimDevice.$id/disabled.plist" <(names) <<'PY' || fail "the list of the simulator"
import plistlib, sys
with open(sys.argv[1], "rb") as f:
    got = plistlib.load(f)
with open(sys.argv[2]) as f:
    want = f.read().split()
sys.exit(not (want and got == {n: True for n in want}))
PY

# The older form of launchctl, and too few services.
names | sed '1d;s/.*/  "&" => true/' >"$T/disabled"
run my-phone "iPhone 17 Pro"
if [ "$rc" != 0 ] || ! grep -q '^::warning' "$T/out"; then fail "no warning when a service is on: $(cat "$T/out")"; fi
grep -qx 'simctl create my-phone iPhone 17 Pro' "$T/log" || fail "the device type"
: >"$T/disabled"
run my-phone
if [ "$rc" != 0 ] || ! grep -q '^::warning.*Only 0 of' "$T/out"; then fail "no warning when the list has no effect"; fi

ID="no device" run my-phone
if [ "$rc" != 1 ] || grep -q "simctl boot" "$T/log"; then fail "it takes a wrong ID"; fi
seq 30 >"$T/busy"
run my-phone
[ "$rc" = 1 ] || fail "a machine with no simulators"
: >"$T/busy"
run
[ "$rc" = 2 ] || fail "no name"

# The names: each one time, in order, and none of those that the tests need.
names | LC_ALL=C sort -uc || fail "the list is not sorted, or has a name twice"
if names | grep -vE '^com\.apple\.[A-Za-z0-9._-]+$'; then fail "a wrong name"; fi
if names | grep -E '^com\.apple\.(apsd|gamed|assistantd|sharingd|donotdisturbd|sleepd|nano.*)$'; then fail "a service that must stay on"; fi
echo "PASS"
