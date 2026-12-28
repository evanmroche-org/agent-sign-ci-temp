#!/bin/bash
# Unpacks the files of a release that are for this machine, and starts them.
#   .github/scripts/release-smoke.sh <folder with the files> <version> <commit>
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck disable=SC1091
. "$here/release-lib.sh"
dir=$(cd "$1" && pwd) version=$2 commit=$3
is_version "$version" || die "bad version"
is_commit "$commit" || die "bad commit"
machine=$(uname -m)
case "$(uname -s)-$machine" in
  Linux-x86_64) os=linux arch=amd64 cpu="x86-64" ;;
  Linux-aarch64) os=linux arch=arm64 cpu="ARM aarch64" ;;
  Darwin-x86_64) os=darwin arch=amd64 cpu="x86_64" ;;
  Darwin-arm64) os=darwin arch=arm64 cpu="arm64" ;;
  *) die "no release for this machine" ;;
esac
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
same() { [ "$2" = "$3" ] || die "$1 is $2, not $3"; echo "ok: $1 is $2"; }

name=agent-sign-$version-$os-$arch
tar -xzf "$dir/$name.tar.gz" -C "$T"
cd "$T/$name"
sha256 -c SHA256SUMS
for f in agent-sign agent-sign-git; do
  [[ "$(file "$f")" == *"$cpu"* ]] || die "$f is not for $cpu"
done
same "the version of the relay" "$(./agent-sign version)" "agent-sign $version+$commit"
same VERSION "$(cat VERSION)" "$version+$commit"
for f in LICENSE THIRD_PARTY_LICENSES; do [ -s "$f" ] || die "$name has no $f"; done

[ "$os" = darwin ] || exit 0
# Go signs only for Apple silicon, where macOS starts nothing without a signature.
if [ "$arch" = arm64 ]; then
  codesign --verify --strict agent-sign
  codesign --verify --strict agent-sign-git
fi
ditto -x -k "$dir/agent-sign-desk-$version-macos-$machine.zip" "$T/desk"
app="$T/desk/Agent Sign Desk.app"
bin="$app/Contents/MacOS/agent-sign-desk"
codesign --verify --strict "$app"
same "the processor of the app" "$(lipo -archs "$bin")" "$machine"
plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$app/Contents/Info.plist"; }
same "the release of the app" "$(plist AgentSignRelease)" "$version"
same "the commit of the app" "$(plist AgentSignCommit)" "$commit"
mkdir "$T/home"
AGENT_SIGN_DESK_HOME="$T/home" "$bin" list
echo "ok: the app starts"
