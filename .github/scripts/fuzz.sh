#!/bin/bash
# Runs every Fuzz* test of every Go module in the repo, one after the other.
#   .github/scripts/fuzz.sh [time for each test] [part/parts]     (default: 30s 1/1)
# CI runs the parts on machines of their own, for example 1/10 to 10/10. Each test is in one part, for its whole time.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
time=${1:-30s}
[[ "${2-1/1}" =~ ^([1-9][0-9]?)/([1-9][0-9]?)$ ]] && [ "${BASH_REMATCH[1]}" -le "${BASH_REMATCH[2]}" ] ||
  { echo "fuzz.sh: '$2' is not a part, for example 1/5" >&2; exit 2; }
part=${BASH_REMATCH[1]} parts=${BASH_REMATCH[2]}
list=$(mktemp)
trap 'rm -f "$list" "$list.files"' EXIT
while IFS= read -r mod; do
  # The names come from the files, so a part compiles only its own packages.
  (
    cd "$(dirname "$mod")"
    go list -f '{{range .TestGoFiles}}{{$.ImportPath}} {{$.Dir}}/{{.}}{{"\n"}}{{end}}{{range .XTestGoFiles}}{{$.ImportPath}} {{$.Dir}}/{{.}}{{"\n"}}{{end}}' ./... >"$list.files"
    while read -r pkg file; do
      [ -n "$pkg" ] || continue
      sed -n 's/^func \(Fuzz[A-Za-z0-9_]*\)(.*/\1/p' "$file" | while read -r name; do echo "$(dirname "$mod") $pkg $name"; done
    done <"$list.files"
  ) >>"$list"
done < <(git ls-files --cached --others --exclude-standard -- 'go.mod' '*/go.mod')
[ -s "$list" ] || { echo "fuzz.sh: found no Fuzz tests" >&2; exit 1; }
total=$(($(wc -l <"$list"))) # a Mac puts spaces before the number
[ "$parts" -le "$total" ] || { echo "fuzz.sh: $parts parts, but only $total Fuzz tests" >&2; exit 1; }
failed='' n=0
while read -r dir pkg name <&3; do
  n=$((n + 1))
  # Tests of one package are neighbours, so a part has few packages.
  [ $(((n - 1) * parts / total + 1)) = "$part" ] || continue
  echo "=== $pkg $name ($time)"
  (cd "$dir" && go test -run '^$' -fuzz "^$name\$" -fuzztime "$time" "$pkg") || failed="$failed $name"
done 3<"$list"
[ -z "$failed" ] || { echo "FAIL:$failed. Put the printed input into testdata/fuzz as a regression test." >&2; exit 1; }
