#!/bin/bash
# Tests ui-changed.sh in a throwaway repo, and compares its list with what the iPhone app reads.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
command -v git >/dev/null || { echo "SKIP: no git here"; exit 0; }
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
export HOME=$T GIT_CONFIG_GLOBAL=$T/gitconfig GIT_CONFIG_NOSYSTEM=1
git config --global user.name Test
git config --global user.email test@example.com
git init -q "$T/repo"
cd "$T/repo"
fail() { echo "FAIL: $1" >&2; exit 1; }
put() { mkdir -p "$(dirname "$1")"; echo "${2:-new}" >"$1"; }
put app/App/App.swift old
put docs/design.md old
git add -A
git commit -qm base
base=$(git rev-parse HEAD)
# is <want> <what>: commits all files, compares with the base, and goes back to it.
is() {
  local got
  git add -A
  git commit -qm change --allow-empty
  got=$("$here/ui-changed.sh" "$base" 2>/dev/null)
  git reset -q --hard "$base"
  [ "$got" = "$1" ] || fail "$2: got '$got', want '$1'"
}
is same "no change"
git commit -q --allow-empty -m "Agent Sign release: 1.4.0"
[ "$("$here/ui-changed.sh" "$base" 2>/dev/null)" = changed ] || fail "a release"
git reset -q --hard "$base"
for f in relay/internal/server/server.go contrib/host/cap.sh e2e/run.sh docs/design.md CHANGELOG.md allowed_signers install.sh \
  app/README.md app/desk/check.sh app/tests/build_test.sh app/AgentSignCore/Tests/run.sh \
  app/AgentSignCore/Sources/AgentSignDeskUI/Window.swift app/AgentSignCore/Sources/agent-sign-desk/main.swift; do
  put "$f"
  is same "$f"
done
for f in app/App/App.swift app/Service/S.swift app/Content/C.swift app/UITests/T.swift app/ui/simulator.sh app/build.sh app/project.yml \
  app/build.env.example app/AgentSignCore/Package.swift app/AgentSignCore/Sources/AgentSignCore/Card.swift relay/deploy/version.sh \
  .github/workflows/ci.yml .github/scripts/ui-changed.sh .gitattributes new-folder/file docs.md 'app/App/ä "b.swift'; do
  put "$f"
  is changed "$f"
done
put docs/design.md; put app/App/App.swift
is changed "a guide and the app"
git rm -q app/App/App.swift
is changed "a deleted file of the app"
mkdir -p docs
git mv app/App/App.swift docs/App.swift
is changed "a file of the app that moved to the guides"
chmod +x app/App/App.swift
is changed "another mode"
# A branch that is behind: the base has a newer app, so the tests on the base say nothing about HEAD.
git switch -q -c newer
put app/App/App.swift newer
git commit -qam newer
newer=$(git rev-parse HEAD)
git switch -q --detach "$base"
[ "$("$here/ui-changed.sh" "$newer" 2>/dev/null)" = changed ] || fail "a base with a newer app"
[ "$("$here/ui-changed.sh" refs/remotes/origin/none 2>/dev/null)" = changed ] || fail "a base that is not there"

# What the build of the iPhone app reads outside of its own folder must count as a change.
n=0
# shellcheck disable=SC2016
while IFS= read -r f; do
  n=$((n + 1))
  put "$f"
  is changed "app/build.sh reads $f"
done < <(sed -nE 's|.*"\$here/\.\./([^"]+)".*|\1|p' "$root/app/build.sh" | sort -u)
[ "$n" -gt 0 ] || fail "app/build.sh reads nothing of other folders. Change this test"
# The app may not begin to use a target of the Mac app.
grep -qxF '        .target(name: "AgentSignCore"),' "$root/app/AgentSignCore/Package.swift" || fail "the target AgentSignCore has a dependency. Look at the list in ui-changed.sh"
! grep -nE 'AgentSignDeskUI|agent-sign-desk|AgentSignCore/Tests|\.\./[a-z]' <(grep -v '^ *#' "$root/app/project.yml") || fail "app/project.yml uses a file on the list in ui-changed.sh"
echo PASS
