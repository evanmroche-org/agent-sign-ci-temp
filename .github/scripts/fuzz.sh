#!/bin/bash
# Runs every Fuzz* test of every Go module in the repo, one after the other.
#   .github/scripts/fuzz.sh [time for each test]     (default: 30s)
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
time=${1:-30s}
list=$(mktemp)
trap 'rm -f "$list" "$list.files"' EXIT
while IFS= read -r mod; do
  # `go test -list` builds the tests, so a build error stops this script. With -fuzz it makes the same build as the
  # run below. So look only at the packages that have a Fuzz test in a file.
  (
    cd "$(dirname "$mod")"
    go list -f '{{range .TestGoFiles}}{{$.ImportPath}} {{$.Dir}}/{{.}}{{"\n"}}{{end}}{{range .XTestGoFiles}}{{$.ImportPath}} {{$.Dir}}/{{.}}{{"\n"}}{{end}}' ./... >"$list.files"
    pkgs=$(while read -r pkg file; do [ -z "$pkg" ] || ! grep -q '^func Fuzz' "$file" || echo "$pkg"; done <"$list.files" | uniq)
    for pkg in $pkgs; do
      names=$(go test -list '^Fuzz' -fuzz '^Fuzz' "$pkg")
      for name in $names; do
        case "$name" in Fuzz*) echo "$(dirname "$mod") $pkg $name" ;; esac
      done
    done
  ) >>"$list"
done < <(git ls-files --cached --others --exclude-standard -- 'go.mod' '*/go.mod')
[ -s "$list" ] || { echo "fuzz.sh: found no Fuzz tests" >&2; exit 1; }
failed=
while read -r dir pkg name <&3; do
  echo "=== $pkg $name ($time)"
  (cd "$dir" && go test -run '^$' -fuzz "^$name\$" -fuzztime "$time" "$pkg") || failed="$failed $name"
done 3<"$list"
[ -z "$failed" ] || { echo "FAIL:$failed. Put the printed input into testdata/fuzz as a regression test." >&2; exit 1; }
