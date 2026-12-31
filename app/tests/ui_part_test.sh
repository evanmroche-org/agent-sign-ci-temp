#!/bin/bash
# Tests app/ui/part.sh with a stand-in for build.sh: with parts of its own, and with the real parts of ci.yml.
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
mkdir -p "$T/.github/workflows" "$T/app/ui" "$T/app/UITests"
cp "$here/ui/part.sh" "$T/app/ui/"
cat >"$T/app/build.sh" <<'STUB'
#!/bin/bash
echo "$GALLERY_ONLY $*"
exit "${CODE:-0}"
STUB
chmod +x "$T/app/build.sh"
parts() {
  { echo '        screens:'; printf '          - "%s"\n' "$@"; printf '    env:\n      - "not a part"\n'; } >"$T/.github/workflows/ci.yml"
}
run() { rc=0; "$T/app/ui/part.sh" "$T/products" "$1" >"$T/out" 2>&1 || rc=$?; }
want() { # want <part> <what build.sh gets>
  run "$1"
  [ "$rc" = 0 ] || fail "$1: exit $rc: $(cat "$T/out")"
  [ "$(cat "$T/out")" = "$2" ] || fail "$1 gives: $(cat "$T/out")"
}
refuse() { # refuse <part> <text>
  run "$1"
  [ "$rc" = 2 ] || fail "$1: exit $rc, and it must be 2"
  grep -qF -- "$2" "$T/out" || fail "$1 says: $(cat "$T/out")"
}
printf 'func testA() {}\nfunc testLong() {}\n' >"$T/app/UITests/One.swift"
only=-only-testing:AgentSignUITests skip=-skip-testing:AgentSignUITests every=GalleryUITests/testEverySample

parts rest,icons. card.,home. pair.,One/testA
want card.,home. "card.,home. ui-test $T/products $only/$every"
want pair.,One/testA "pair. ui-test $T/products $only/One/testA $only/$every"
want rest,icons. "icons. ui-test $T/products $skip/One/testA"
CODE=20 run card.,home.
[ "$rc" = 20 ] || fail "it loses the exit code of build.sh"
refuse card. 'no part "card."'
refuse "not a part" "no part"
parts rest,icons.
want rest,icons. "icons. ui-test $T/products"
parts rest,icons. One/testA pair.,card
refuse One/testA "has no samples"
refuse pair.,card "a wrong word: card"
# A fault in one part stops each part.
parts rest,icons. card.,One/testLon
refuse rest,icons. "One/testLon, and it is not there"
parts rest,icons. card.,One/testA pair.,One/testA
refuse rest,icons. "two parts name One/testA"
parts rest,icons. "card.,$every"
refuse rest,icons. "a wrong test"
parts rest,icons.,One/testA
refuse rest,icons.,One/testA "cannot name one"

# The real parts: each screen and each test runs in exactly one of them.
cp "$here/../.github/workflows/ci.yml" "$T/.github/workflows/"
rm "$T/app/UITests/One.swift"
cp "$here"/UITests/*.swift "$T/app/UITests/"
# shellcheck disable=SC2016 # GitHub gives the value, not this shell.
grep -qF 'app/ui/part.sh "$RUNNER_TEMP/products" "$SCREENS"' "$T/.github/workflows/ci.yml" || fail "ci.yml does not use part.sh"
for f in "$T"/app/UITests/*.swift; do
  c=$(basename "$f" .swift)
  [ "$(grep -E '^(final )?class .*: XCTestCase' "$f")" = "final class $c: XCTestCase {" ] || fail "$c.swift must have one test class with its name"
  sed -nE "s|^ +func (test[A-Za-z0-9_]+)\(.*|$c/\1|p" "$f"
done >"$T/tests"
sed -nE 's/^ +([a-z]+\.[a-z0-9.]+) (iphone|both) .*/\1/p' "$here/AgentSignCore/Sources/AgentSignCore/Samples/SampleState.swift" >"$T/samples"
[ "$(wc -l <"$T/samples")" -gt 300 ] && [ "$(wc -l <"$T/tests")" -gt 10 ] || fail "the lists of the samples and the tests"
: >"$T/ran"
rests=0
while IFS= read -r part; do
  run "$part"
  [ "$rc" = 0 ] || fail "$part: $(cat "$T/out")"
  [[ ",$part," != *,rest,* ]] || rests=$((rests + 1))
  ids=$(cut -d' ' -f1 "$T/out") still=""
  while IFS= read -r s; do
    for id in ${ids//,/ }; do
      [[ "$s" != "$id"* ]] || { echo "$s" >>"$T/ran"; [[ "$s" == motion.* ]] || still=1; }
    done
  done <"$T/samples"
  [ -n "$still" ] || fail "$part has only recordings"
  while IFS= read -r t; do
    if grep -q -- "$only/" "$T/out"; then
      grep -qE -- "$only/$t( |\$)" "$T/out" || continue
    elif grep -qE -- "$skip/$t( |\$)" "$T/out"; then
      continue
    fi
    [ "$t" = "$every" ] || echo "$t" >>"$T/ran"
  done <"$T/tests"
done < <(sed -n '/^        screens:/,/^    env:/s/^ *- "\(.*\)"$/\1/p' "$T/.github/workflows/ci.yml")
[ "$rests" = 1 ] || fail "$rests parts have \"rest\""
grep -vxF "$every" "$T/tests" | sort - "$T/samples" >"$T/all"
sort "$T/ran" | diff - "$T/all" || fail "a screen or a test runs in no part, or in two"
echo "PASS"
