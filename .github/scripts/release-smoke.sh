#!/bin/bash
# Unpacks the files of a release that are for this machine, and starts them. On Linux it also runs get.sh, as root and
# with --help, so it installs nothing.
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

if [ "$os" = linux ]; then
  has_get "$version" || exit 0
  # get <folder with the archive>: runs get.sh as people do, but with the archive of this folder.
  # shellcheck disable=SC2024 # Everybody can read get.sh.
  get() { sudo env AGENT_SIGN_GET_BASE="file://$1" TMPDIR="$T/tmp" sh -s -- --help <"$dir/get.sh" 2>&1; }
  mkdir "$T/tmp" "$T/changed"
  out=$(get "$dir") || die "get.sh ended with $?: $out"
  [[ "$out" == *-no-pair* ]] || die "get.sh did not show the help of agent-sign setup: $out"
  echo "ok: get.sh starts agent-sign setup"
  cp "$dir/$name.tar.gz" "$T/changed/"
  echo x >>"$T/changed/$name.tar.gz"
  if out=$(get "$T/changed"); then die "get.sh took a changed archive: $out"; fi
  [[ "$out" == *"wrong SHA-256"* && "$out" != *-no-pair* ]] || die "get.sh did not refuse a changed archive: $out"
  echo "ok: get.sh refuses a changed archive"
  [ -z "$(ls -A "$T/tmp")" ] || die "get.sh left files in its temporary folder"
  exit 0
fi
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
