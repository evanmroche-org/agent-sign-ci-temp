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
# has_get <version>: true when the release has get.sh. 1.1.0 is the last one without it.
has_get() { newer "$1" 1.1.0; }
# assets <version>: the files of a release, without SHA256SUMS, in the order of "sort".
assets() {
  {
    if has_get "$1"; then echo get.sh; fi
    printf '%s\n' \
      "agent-sign-$1-darwin-amd64.tar.gz" "agent-sign-$1-darwin-arm64.tar.gz" \
      "agent-sign-$1-linux-amd64.tar.gz" "agent-sign-$1-linux-arm64.tar.gz" \
      "agent-sign-contrib-$1.tar.gz" \
      "agent-sign-desk-$1-macos-arm64.zip" "agent-sign-desk-$1-macos-x86_64.zip"
  } | sort
}

# --- git, in the clone in the current folder. These need the folder $T and the release in $commit.
g() { GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_NO_REPLACE_OBJECTS=1 GIT_TERMINAL_PROMPT=0 git "$@"; }
# signed <commit> <allowed_signers>: git ends with 0 or 1 when it could check the signature. For the release
# itself, another code stops the script. Another commit counts as not signed then, or everybody whose commit is
# merged could stop each release with a broken signature.
# shellcheck disable=SC2154 # The script that reads this file sets commit.
signed() {
  local rc=0
  g -c gpg.format=ssh -c "gpg.ssh.allowedSignersFile=$2" -c gpg.minTrustLevel=fully \
    -c gpg.ssh.program=/usr/bin/ssh-keygen -c gpg.program=/bin/false \
    -c gpg.openpgp.program=/bin/false -c gpg.x509.program=/bin/false verify-commit "$1" >/dev/null 2>&1 || rc=$?
  if [ "$rc" -gt 1 ]; then
    [ "$1" != "$commit" ] || die "cannot check the signature of $1: git ended with $rc"
    echo "skip the broken signature of $1: git ended with $rc"
  fi
  [ "$rc" = 0 ]
}
# signers <commit> <file>: writes its allowed_signers. Only a plain file counts, as in agent-sign-update.
signers() {
  local blob
  blob=$(g ls-tree --full-tree "$1" -- allowed_signers | sed -n 's/^100644 blob \([0-9a-f]*\).*/\1/p') || die "cannot read $1"
  : >"$2"
  [ -z "$blob" ] || g cat-file blob "$blob" >"$2" || die "cannot read the allowed_signers of $1"
}
# fetch_main: gets the newest main. The repo is public, so it needs no token.
fetch_main() {
  [ "$(g rev-parse --is-shallow-repository)" = false ] || die "the clone is shallow, or there is none. It must have the whole history"
  g fetch --quiet --no-tags origin +refs/heads/main:refs/remotes/origin/main || die "cannot fetch main"
  g merge-base --is-ancestor "$commit" refs/remotes/origin/main 2>/dev/null || die "$commit is not on main"
}
# main_has_key: the key that signed the release must still be on main. A commit after the release can revoke it.
main_has_key() {
  signers refs/remotes/origin/main "$T/main"
  signed "$commit" "$T/main" || die "refuse the release $commit: the key that signed it is not in the allowed_signers of main"
}
sha256() { if command -v sha256sum >/dev/null; then sha256sum "$@"; else shasum -a 256 "$@"; fi; }
