#!/bin/bash
# Says if HEAD can give the UI tests of the iPhone another result than the commit <base>.
#   .github/scripts/ui-changed.sh <base>      prints "same" or "changed"
# It compares all files of the two commits. "same" means that only files of the list below differ, and that no
# build or test of the job "ui" reads them. A new file or folder is not on the list, so it counts as a change.
# Without a clear answer it prints "changed", and the UI tests run.
set -euo pipefail
base=${1:?usage: ui-changed.sh <base>}
cd "$(git rev-parse --show-toplevel)"

# reads <path>: true when the UI tests can read this file.
reads() {
  case "$1" in
    # app/build.sh takes the version of the app from this script.
    relay/deploy/version.sh) return 0 ;;
    relay/*|contrib/*|e2e/*|docs/*) return 1 ;;
    CHANGELOG.md|CONTRIBUTING.md|README.md|SECURITY.md|LICENSE|allowed_signers|install.sh) return 1 ;;
    # The Mac app, and the tests of other jobs. The iPhone app links only the target AgentSignCore.
    app/README.md|app/desk/*|app/tests/*|app/AgentSignCore/Tests/*) return 1 ;;
    app/AgentSignCore/Sources/AgentSignDeskUI/*|app/AgentSignCore/Sources/agent-sign-desk/*) return 1 ;;
  esac
  return 0
}

# The subject of a release changes the version that the app shows.
subject=$(git log -1 --no-show-signature --format=%s HEAD)
if [[ "$subject" == "Agent Sign release: "* ]]; then
  echo "HEAD is a release" >&2
  echo changed
  exit 0
fi

list=$(mktemp)
trap 'rm -f "$list"' EXIT
if ! git diff --name-only -z --no-renames --no-ext-diff "$base^{commit}" HEAD -- >"$list"; then
  echo changed
  exit 0
fi
while IFS= read -r -d '' path; do
  if reads "$path"; then
    printf 'the UI tests can read %q\n' "$path" >&2
    echo changed
    exit 0
  fi
done <"$list"
echo same
