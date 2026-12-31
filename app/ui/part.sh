#!/bin/bash
# Runs one part of the iPhone UI tests from a finished build. The parts are the lines of `screens:` in ci.yml.
#   app/ui/part.sh <products folder> <part>
# A part has words with commas between them:
#   card.                                      the samples whose ID starts so. Each part needs one of these.
#   GalleryUITests/testTheButtonsStayInTheRoom  one test
#   rest                                       every test that no part names. So a new test runs without a place in ci.yml.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
die() { echo "part.sh: $*" >&2; exit 2; }
[ $# = 2 ] || die "usage: app/ui/part.sh <products folder> <part>"
products=$1 part=$2 bundle=AgentSignUITests every=GalleryUITests/testEverySample

parts=$(sed -n '/^        screens:/,/^    env:/s/^ *- "\(.*\)"$/\1/p' "$here/../../.github/workflows/ci.yml")
grep -qxF -- "$part" <<<"$parts" || die "ci.yml has no part \"$part\""
named=$(tr ',' '\n' <<<"$parts" | grep / || true)
again=$(sort <<<"$named" | uniq -d)
[ -z "$again" ] || die "two parts name $again"
for t in $named; do
  [[ "$t" =~ ^[A-Za-z0-9_]+/test[A-Za-z0-9_]+$ ]] && [ "$t" != "$every" ] || die "ci.yml names a wrong test: $t"
  # A test with a new name must not leave its part without a word.
  grep -qE "func ${t#*/}\(" "$here/../UITests/${t%/*}.swift" || die "ci.yml names the test $t, and it is not there"
done

ids="" rest="" tests=()
for word in ${part//,/ }; do
  case "$word" in
    rest) rest=1 ;;
    */*) tests+=("-only-testing:$bundle/$word") ;;
    *.) ids=$ids,$word ;;
    *) die "ci.yml has a wrong word: $word" ;;
  esac
done
[ -n "$ids" ] || die "the part \"$part\" has no samples"
if [ -n "$rest" ]; then
  # With -only-testing, a new test would not run. So this part names only what it leaves out.
  [ "${#tests[@]}" = 0 ] || die "\"rest\" has the tests that no part names, so it cannot name one"
  for t in $named; do tests+=("-skip-testing:$bundle/$t"); done
else
  tests+=("-only-testing:$bundle/$every")
fi
export GALLERY_ONLY=${ids#,}
exec "$here/../build.sh" ui-test "$products" ${tests[@]+"${tests[@]}"}
