# shellcheck shell=bash
# Shared parts of the release scripts. They work with bash 3.2 too, because the shell tests run on a Mac.
# No message has text from a commit: a log line that starts with "::" is a command to GitHub.
export LC_ALL=C
die() { echo "::error::$*"; exit 1; }
notice() { echo "::notice::$*"; }

is_commit() { [[ "$1" =~ ^[0-9a-f]{40}$ ]]; }
is_version() { [[ "$1" =~ ^[0-9]{1,9}(\.[0-9]{1,9}){0,2}$ ]]; }
# newer <version> <version>: true when the first one is higher. 1.4 and 1.4.0 are the same.
newer() {
  local a b i
  IFS=. read -r -a a <<<"$1"
  IFS=. read -r -a b <<<"$2"
  for i in 0 1 2; do
    if ((10#${a[i]:-0} != 10#${b[i]:-0})); then
      ((10#${a[i]:-0} > 10#${b[i]:-0}))
      return
    fi
  done
  return 1
}
# assets <version>: the files of a release, without SHA256SUMS, in the order of "sort".
assets() {
  printf '%s\n' \
    "agent-sign-$1-darwin-amd64.tar.gz" "agent-sign-$1-darwin-arm64.tar.gz" \
    "agent-sign-$1-linux-amd64.tar.gz" "agent-sign-$1-linux-arm64.tar.gz" \
    "agent-sign-contrib-$1.tar.gz" \
    "agent-sign-desk-$1-macos-arm64.zip" "agent-sign-desk-$1-macos-x86_64.zip" | sort
}
sha256() { if command -v sha256sum >/dev/null; then sha256sum "$@"; else shasum -a 256 "$@"; fi; }
