#!/bin/bash
# Builds one file of a release from a clean checkout of the release commit.
#   .github/scripts/release-build.sh <part> <source folder> <version> <out folder>
#   relay-linux-amd64, relay-linux-arm64, relay-darwin-amd64, relay-darwin-arm64   needs Go and GNU tar
#   contrib    the unlock helper and the session cap. Needs GNU tar
#   get        get.sh, with the hashes of the two Linux relays. Build them into the same out folder first
#   desk       the Mac app for the processor of this Mac
# The same commit gives the same tar.gz, and so the same get.sh, on each Linux machine. The zip of the Mac app differs each time.
set -euo pipefail
# Go settings of this machine can change the binaries.
# Go writes its git details into a build from a clone, but not from a worktree. The version names the commit already.
export GOFLAGS=-buildvcs=false GOENV=off
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck disable=SC1091
. "$here/release-lib.sh"
part=$1 src=$(cd "$2" && pwd) version=$3
mkdir -p "$4"
out=$(cd "$4" && pwd)
is_version "$version" || die "bad version"
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

# pack <folder in $T>: makes <folder>.tar.gz with fixed times, owners, modes, and order.
pack() {
  local time
  time=$(git -C "$src" log -1 --no-show-signature --format=%ct)
  tar -C "$T" --format=ustar --sort=name --mtime="@$time" --owner=0 --group=0 --numeric-owner \
    --mode='u=rwX,go=rX' -cf "$T/tar" "$1"
  gzip -9n <"$T/tar" >"$out/$1.tar.gz"
  echo "built $out/$1.tar.gz"
}

# licenses: the licenses of Go and of each module in the binaries. They must go with a binary.
licenses() {
  local dir name
  cd "$src/relay"
  export GOTOOLCHAIN=${AGENT_SIGN_GO:-go1.26.12}
  echo "== Go"
  cat "$(go env GOROOT)/LICENSE"
  go list -deps -f '{{with .Module}}{{if not .Main}}{{.Path}} {{.Dir}}{{end}}{{end}}' ./cmd/... | sort -u >"$T/modules"
  while read -r name dir; do
    printf '\n== %s\n' "$name"
    cat "$dir/LICENSE"
  done <"$T/modules"
}

case "$part" in
  relay-linux-amd64 | relay-linux-arm64 | relay-darwin-amd64 | relay-darwin-arm64)
    os=${part#relay-} arch=${part##*-}
    os=${os%-*}
    name=agent-sign-$version-$os-$arch
    GOOS=$os GOARCH=$arch "$src/relay/deploy/build.sh" "$T/$name"
    cp "$src/LICENSE" "$T/$name/"
    (export GOOS="$os" GOARCH="$arch" CGO_ENABLED=0; licenses) >"$T/licenses"
    mv "$T/licenses" "$T/$name/THIRD_PARTY_LICENSES"
    pack "$name" ;;
  contrib)
    name=agent-sign-contrib-$version
    commit=$(git -C "$src" rev-parse HEAD)
    mkdir "$T/$name"
    git -C "$src" archive --format=tar HEAD contrib LICENSE | tar -x -C "$T"
    mv "$T/contrib/README.md" "$T/contrib/host" "$T/contrib/vm" "$T/LICENSE" "$T/$name/"
    echo "$version+$commit" >"$T/$name/VERSION"
    pack "$name" ;;
  get)
    has_get "$version" || { echo "version $version has no get.sh"; exit 0; }
    amd64=$(sha256 <"$out/agent-sign-$version-linux-amd64.tar.gz") || die "build relay-linux-amd64 first"
    arm64=$(sha256 <"$out/agent-sign-$version-linux-arm64.tar.gz") || die "build relay-linux-arm64 first"
    sed -e "s/@VERSION@/$version/g" -e "s/@SHA256_AMD64@/${amd64%% *}/g" -e "s/@SHA256_ARM64@/${arm64%% *}/g" \
      "$src/relay/deploy/get.sh.in" >"$T/get.sh"
    for line in "version=$version" "sha256_amd64=${amd64%% *}" "sha256_arm64=${arm64%% *}"; do
      grep -qxF "$line" "$T/get.sh" || die "get.sh.in has no line for ${line%%=*}"
    done
    mv "$T/get.sh" "$out/get.sh"
    echo "built $out/get.sh" ;;
  desk)
    name=agent-sign-desk-$version-macos-$(uname -m).zip
    (cd "$src" && ./install.sh --mac --stage "$T/stage" --commit "$(git rev-parse HEAD)")
    ditto -c -k --keepParent "$T/stage/Agent Sign Desk.app" "$out/$name"
    echo "built $out/$name" ;;
  *) die "unknown part" ;;
esac
