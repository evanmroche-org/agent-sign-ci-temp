#!/bin/sh
# Tests how ./install.sh --mac pins the keys that sign updates: an update, a way back, a key that the owner deleted, and
# --repin. With stand-ins for the build and launchctl, throwaway keys, and a temporary HOME. SH names the shell (default sh).
set -u
root=$(cd "$(dirname "$0")/../../.." && pwd)
command -v python3 >/dev/null 2>&1 || { echo "SKIP: no python3 here"; exit 0; }
[ "$(id -u)" != 0 ] || { echo "SKIP: the installer refuses to run as root"; exit 0; }
[ -x /usr/bin/ssh-keygen ] || { echo "SKIP: no /usr/bin/ssh-keygen here"; exit 0; }
unset SSH_AUTH_SOCK
T=$(mktemp -d "${TMPDIR:-/tmp}/agent-sign.XXXXXX")
trap 'rm -rf "$T"' EXIT
export HOME="$T/my home" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 PATH="$T/stub:$PATH"
D=$HOME/.config/agent-sign/desk
mkdir -p "$T/stub" "$HOME" "$T/r/app/desk"
printf '#!/bin/sh\necho Darwin\n' >"$T/stub/uname"
for f in xcode-select swift launchctl; do printf '#!/bin/sh\nexit 0\n' >"$T/stub/$f"; done
chmod 0755 "$T"/stub/*
for k in k1 k2 k3; do ssh-keygen -q -t ed25519 -N '' -C "$k" -f "$T/$k"; done

fails=0
eq() { if [ "$2" = "$3" ]; then echo "ok: $1"; else echo "FAIL: $1: got '$2', want '$3'"; fails=$((fails + 1)); fi; }
has() { case $(cat "$T/out") in *"$2"*) echo "ok: $1" ;; *) echo "FAIL: $1: no '$2' in: $(cat "$T/out")"; fails=$((fails + 1)) ;; esac; }
cd "$T/r" || exit 1
git init -q; git symbolic-ref HEAD refs/heads/main
git config user.name T; git config user.email t@example.com; git config gpg.format ssh; git config commit.gpgsign false
printf '#!/bin/sh\nexit 0\n' >app/desk/install.sh
cp "$root/install.sh" .; chmod +x install.sh app/desk/install.sh
# release <key> <signers...>: a commit that the key signed. Prints its ID.
release() {
  k=$1; shift
  { echo "# The keys"; for s in "$@"; do echo "o namespaces=\"git\" $(cat "$T/$s.pub")"; done; } >allowed_signers
  git add -A; git -c user.signingkey="$T/$k" commit -q -S --allow-empty -m "Agent Sign release: 1"
  git rev-parse HEAD
}
# mac <commit> [options]: installs this commit.
mac() { git checkout -q "$1"; shift; "${SH:-sh}" ./install.sh --mac "$@" >"$T/out" 2>&1 || echo "FAIL: exit status $?: $(cat "$T/out")"; }
keys() { sed -n 's/.* //p' "$1" | grep '^k[0-9]' | tr '\n' ' '; }
pinned() { keys "$D/allowed_signers"; }
source_commit() { sed -n 's/.*"commit": "\(.*\)".*/\1/p' "$D/source.json"; }
fresh() { rm -rf "$D"; }

one=$(release k1 k1 k2)
two=$(release k1 k1)
three=$(release k1 k1 k3)
mac "$one"; eq "the first install pins the keys of HEAD" "$(pinned)" "k1 k2 "
eq "and keeps a copy" "$(cat "$D/allowed_signers.release")" "$(cat "$D/allowed_signers")"
eq "all are private" "$(find "$D" -name 'allowed_signers*' -perm 600 | wc -l | tr -d ' ')" 4
mac "$one"; eq "the same again" "$(pinned)" "k1 k2 "
mac "$two"; eq "a release removes a key" "$(pinned)" "k1 "
mac "$three"; eq "a release adds a key" "$(pinned)" "k1 k3 "
eq "source.json has the commit" "$(source_commit)" "$three"
eq "no other file stays" "$(find "$D" -type f | wc -l | tr -d ' ')" 5

mac "$one"; eq "going back brings no removed key back" "$(pinned)" "k1 k3 "
has "and says so" "a key that a release removed stays removed"
eq "it is installed" "$(source_commit)" "$one"
mac "$one"; eq "the same way back twice" "$(pinned)" "k1 k3 "
mac "$three"; eq "forward again" "$(pinned)" "k1 k3 "
mac "$one" --repin; eq "--repin pins the keys of HEAD" "$(pinned)" "k1 k2 "
has "and says so" "replaces the pinned file"

# The owner deletes k2 by hand. The next release still names it, and adds a key.
git checkout -q -B main "$one"
four=$(release k1 k1 k2)
five=$(release k1 k1 k2 k3)
fresh; mac "$one"
drop() { grep -v ' k2$' "$D/allowed_signers" >"$T/less"; cat "$T/less" >"$D/allowed_signers"; }
drop
mac "$four"; eq "a key that the owner deleted stays deleted" "$(pinned)" "k1 "
has "and the output names it" "so it stays deleted (--repin takes it back): o namespaces=\"git\" ssh-ed25519"
mac "$five"; eq "a new key comes in as before" "$(pinned)" "k1 k3 "
mac "$five" --repin; eq "--repin takes the key back" "$(pinned)" "k1 k2 k3 "
# After a way back to a release from before the key, the pinned file looks like the file of that release.
git checkout -q -B early "$one"; before=$(release k1 k1); with=$(release k1 k1 k2); later=$(release k1 k1 k2)
fresh; mac "$with"; mac "$before"; drop
mac "$later"; eq "deleted after a way back" "$(pinned)" "k1 "
fresh; mac "$with"; drop; mac "$before"
mac "$later"; eq "deleted before a way back" "$(pinned)" "k1 "
# An older version kept no copy.
fresh; mac "$one"; rm "$D/allowed_signers.release"; drop
mac "$four"; eq "the same after an older version" "$(pinned)" "k1 "

# HEAD names only a key that the owner deleted.
git checkout -q -B only "$one"; none=$(release k1 k2)
fresh; mac "$one"; drop
mac "$none"; eq "a file with no key is never pinned" "$(pinned)" "k1 "
has "and says so" "HEAD names only keys that you deleted"
git checkout -q "$five"

# An older script goes back. It writes only the pinned file and source.json. k3 is still a good key after that.
fresh; mac "$three"
git show "$one:allowed_signers" >"$D/allowed_signers"
sed "s/$three/$one/" "$D/source.json" >"$T/s"; cat "$T/s" >"$D/source.json"
mac "$three"; eq "forward after an older script" "$(pinned)" "k1 k3 "

# A pinned file that does not verify HEAD stays, with no copy of a release that it does not come from.
git checkout -q "$five"; other=$(release k3 k3)
fresh; mac "$five"; rm "$D/allowed_signers.release"; grep ' k1$' "$D/allowed_signers" >"$T/less"; cat "$T/less" >"$D/allowed_signers"
mac "$other"; eq "a HEAD that no pinned key signed" "$(pinned)" "k1 "
has "and says so" "does not verify the signature of HEAD"
mac "$other" --repin; eq "--repin" "$(pinned)" "k3 "

# --repin forgets what the updater saw, and nothing else does.
git update-ref "refs/agent-sign/seen/$two" "$two"; git update-ref "refs/agent-sign/key-changes/$three" "$three"
git update-ref refs/remotes/origin/main "$three"
mac "$other"; eq "an install keeps the saved commits" "$(git for-each-ref refs/agent-sign/seen/ refs/agent-sign/key-changes/ | wc -l | tr -d ' ')" 2
mac "$other" --repin --dry-run; eq "--dry-run too" "$(git for-each-ref refs/agent-sign/seen/ refs/agent-sign/key-changes/ | wc -l | tr -d ' ')" 2
mac "$other" --repin; eq "--repin deletes them" "$(git for-each-ref refs/agent-sign/seen/ refs/agent-sign/key-changes/)" ""
eq "and notes origin/main" "$(git rev-parse refs/agent-sign/repinned)" "$three"

# A clone that does not have the installed commit.
sed "s/\"commit\": \".*\"/\"commit\": \"$(printf '%040d' 7)\"/" "$D/source.json" >"$T/s"; cat "$T/s" >"$D/source.json"
six=$(release k3 k3 k1)
mac "$six"; eq "an unknown installed commit keeps the pinned file" "$(pinned)" "k3 "
has "and names the way out" "./install.sh --mac --repin"

[ "$fails" = 0 ] || { echo "$fails failed"; exit 1; }
echo "all passed"
