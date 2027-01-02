#!/bin/bash
# Makes a new simulator for the UI tests, and boots it without the services in simulator-services-off.txt.
#   app/ui/simulator.sh <name> [device type]      (default type: iPhone 17)
# Then run the tests on it with AGENT_SIGN_SIMULATOR=<name>. `xcrun simctl delete <name>` removes it.
# The launchd of a simulator reads its list of disabled services from a file of the Mac when it boots. Apple does not
# describe that file, and not the note about the data migration below. When one of them has no effect any more, this script
# warns, and the tests are only slower.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
[ $# -ge 1 ] && [ $# -le 2 ] || { echo "usage: $0 <name> [device type]" >&2; exit 2; }
name=$1 type=${2:-iPhone 17}
root=${AGENT_SIGN_SIMULATOR_STATE:-/private/var/tmp} # another folder for the test of this script
wait=${AGENT_SIGN_SIMULATOR_WAIT:-15}

# xcodebuild finds the simulator by its name, so there must be only one.
devices=$(xcrun simctl list devices || true)
if grep -qF " $name (" <<<"$devices"; then
  echo "simulator.sh: there is a simulator $name. Remove it: xcrun simctl delete '$name'" >&2
  exit 1
fi
# A new machine can need some minutes before it knows its simulators.
for try in $(seq 20); do
  if id=$(xcrun simctl create "$name" "$type"); then break; fi
  [ "$try" != 20 ] || { echo "simulator.sh: cannot make a simulator of the type $type" >&2; exit 1; }
  sleep "$wait"
done
[[ "$id" =~ ^[0-9A-F-]{36}$ ]] || { echo "simulator.sh: simctl gave no ID, but: $id" >&2; exit 1; }

services=$(grep -vE '^(#|$)' "$here/simulator-services-off.txt")
dir=$root/com.apple.CoreSimulator.SimDevice.$id
mkdir -p "$dir"
{
  echo '<?xml version="1.0" encoding="UTF-8"?>'
  echo '<plist version="1.0"><dict>'
  while read -r service; do echo "<key>$service</key><true/>"; done <<<"$services"
  echo '</dict></plist>'
} >"$dir/disabled.plist"

# On its first boot, iOS moves the data of an older version, for about 45 seconds. A new simulator has none. iOS leaves
# this out when its settings say that the same build did it before. Without that note, the boot only takes longer.
xcrun simctl list -j | python3 -I -c '
import json, os, plistlib, sys
everything, udid = json.load(sys.stdin), sys.argv[1]
runtime, device = next((r, d) for r, all in everything["devices"].items() for d in all if d["udid"] == udid)
build = next(r["buildversion"] for r in everything["runtimes"] if r["identifier"] == runtime)
if not os.path.isdir(device["dataPath"]):
    sys.exit("simctl made no folder " + device["dataPath"])
folder = os.path.join(device["dataPath"], "Library/Preferences")
os.makedirs(folder, exist_ok=True)
with open(os.path.join(folder, "com.apple.migration.plist"), "xb") as f:
    plistlib.dump({"LastSystemVersion": build, "DMLastMigrationResults": {"buildVersion": build, "success": True}}, f)
' "$id" || echo "::warning file=app/ui/simulator.sh::No note about the data migration, so the first boot takes longer."

for try in 1 2 3 4 5; do
  if xcrun simctl boot "$id"; then break; fi
  # An error can come after the boot began.
  devices=$(xcrun simctl list devices booted || true)
  if grep -qF "$id" <<<"$devices"; then break; fi
  [ "$try" != 5 ] || { echo "simulator.sh: $name does not boot" >&2; exit 1; }
  sleep "$wait"
done
boot=$(mktemp "${TMPDIR:-/tmp}/agent-sign-boot.XXXXXX")
trap 'rm -f "$boot"' EXIT
xcrun simctl bootstatus "$id" | tee "$boot"
if grep -q 'Running plugin' "$boot"; then
  echo "::warning file=app/ui/simulator.sh::iOS moved data at the first boot, so the start took longer. Did a new Xcode change com.apple.migration.plist?"
fi
want=$(wc -l <<<"$services" | tr -d ' ')
off=$(xcrun simctl spawn "$id" launchctl print-disabled system | grep -cE '=> (disabled|true)' || true)
echo "simulator.sh: $name ($id) has $off names of services that stay off. The list has $want"
if [ "$off" -lt "$want" ]; then
  # GitHub shows a line that starts so on the page of the run.
  echo "::warning file=app/ui/simulator.sh::Only $off of the $want names on the list stay off, so the UI tests can take longer. Did a new Xcode change the file?"
fi
