#!/bin/bash
# Takes the raw pictures for the App Store from the simulator build (app/build.sh sim), with agent-device.
#   app/ui/store-pictures.sh <folder> [light|dark]
# $AGENT_DEVICE is the agent-device command of a simulator that has the app. The pictures have the size of its
# screen, 9:41, and a full battery. The store pages use the dark look. All data is invented.
set -euo pipefail

out=${1:?store-pictures.sh needs a folder} look=${2:-dark}
device=${AGENT_DEVICE:-agent-device}
app=${AGENT_SIGN_BUNDLE_ID:-com.example.agentsign}
mkdir -p "$out"
"$device" settings appearance "$look" >/dev/null

# take <name> <sample> [request of StoreSamples.swift]
take() {
  local args=() a
  for a in -gallery "$2" -gallery-look "$look" ${3:+-gallery-request "$3"} -AppleLanguages "(en)" -AppleLocale en_US; do args+=(--launch-args "$a"); done
  "$device" open "$app" --relaunch --no-snapshot "${args[@]}" >/dev/null
  # The gallery waits until the picture stays the same, and the buttons work after one second.
  sleep 5
  "$device" screenshot "$out/$1.png" --pixel-density 3 --normalize-status-bar >/dev/null
  echo "$out/$1.png"
}

take 01-login card.sheet login
take 02-commit card.sheet commit
take 03-unknown-host card.sheet unknownHost
take 04-access card.sheet access
take 05-refused card.sheet changedText
take 06-home home.waiting3
take 07-history detail.history
