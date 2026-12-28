#!/bin/bash
# Builds one file of a release from a clean checkout of the release commit.
#   .github/scripts/release-build.sh <part> <source folder> <version> <out folder>
#   relay-linux-amd64, relay-linux-arm64, relay-darwin-amd64, relay-darwin-arm64   needs Go and GNU tar
#   contrib    the unlock helper and the session cap. Needs GNU tar
#   desk       the Mac app for the processor of this Mac
# The same commit gives the same tar.gz on each Linux machine. The zip of the Mac app differs each time.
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
  desk)
    name=agent-sign-desk-$version-macos-$(uname -m).zip
    (cd "$src" && ./install.sh --mac --stage "$T/stage" --commit "$(git rev-parse HEAD)")
    ditto -c -k --keepParent "$T/stage/Agent Sign Desk.app" "$out/$name"
    echo "built $out/$name" ;;
  *) die "unknown part" ;;
esac
