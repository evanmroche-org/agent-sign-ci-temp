#!/bin/bash
# Checks the guides: the files *.md. No other test reads them, so a change of a guide alone runs only this one in CI.
#   app/AgentSignCore/Tests/GuideLines.txt has each command that the app shows. PhonePageTests
#   compares that file with the app, and this test compares it with the guides.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
command -v git >/dev/null || { echo "SKIP: no git here"; exit 0; }
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
fails=0
fail() { echo "FAIL: $1" >&2; fails=$((fails + 1)); }

# zsh, the shell of a Mac, gives a comment behind a command to the command.
# shellcheck disable=SC2016  # The backticks are the fence of a block, for awk.
comments() {
  awk 'FNR == 1 { block = code = 0 }
    /^ *```/ { if (block) block = code = 0; else { block = 1; code = /```(sh|bash|zsh|console)?$/ } next }
    code && /(^|[[:space:]])#([[:space:]]|$)/ { print FILENAME ":" FNR }' "$@"
}
printf '%s\n' '```json' '{}' '```' '# Heading' '```sh' 'ls  # files' '```' 'a # b' > "$T/guide.md"
[ "$(comments "$T/guide.md")" = "$T/guide.md:6" ] || fail "only a comment behind a command is found, also after a json block"
guides=()
while IFS= read -r f; do guides+=("$root/$f"); done < <(git -C "$root" ls-files '*.md')
[ "${#guides[@]}" -gt 5 ] || fail "found no guides"
found=$(comments "${guides[@]}")
[ -z "$found" ] || fail "a command in a guide has a comment: $found"

# The attestation counts only from this workflow on main.
grep -qF -- '--source-ref refs/heads/main' "$root/docs/operations.md" || fail "the guide does not name the branch of the attestation"
grep -qF -- '--signer-workflow evanmroche/agent-sign/.github/workflows/release.yml' "$root/docs/operations.md" ||
  fail "the guide does not name the workflow of the attestation"

# Every command of the app stands in a guide, so a change there breaks this test and not the owner's server.
# The guide looks at one relay with the last one. The app does not know its address.
all=$(cd "$root" && cat README.md relay/README.md contrib/README.md docs/operations.md)
n=0
while IFS= read -r line || [ -n "$line" ]; do
  n=$((n + 1))
  want=$line
  [ "$line" != "sudo ss -tnp state established '( sport = :22 )'" ] || want="${line% )\'} and dst 10.0.0.30 )'"
  [[ "$all" == *"$want"* ]] || fail "no guide has this line of the app: $line"
done <"$root/app/AgentSignCore/Tests/GuideLines.txt"
[ "$n" -gt 10 ] || fail "GuideLines.txt has only $n lines"

[ "$fails" = 0 ] || exit 1
echo PASS
