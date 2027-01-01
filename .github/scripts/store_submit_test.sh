#!/bin/bash
# Tests store-submit.py and store-wait.sh. Apple and GitHub are stand-ins, and nothing leaves this machine.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
for tool in openssl python3 jq; do command -v $tool >/dev/null || { echo "SKIP: no $tool here"; exit 0; }; done
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
openssl ecparam -name prime256v1 -genkey -noout -out "$T/key.p8"
python3 -I -B "$here/store_submit_test.py" "$here/store-submit.py" "$T"

mkdir "$T/bin"
cat >"$T/bin/gh" <<'GH'
#!/bin/bash
# Each call takes the next line of the file.
[ "$*" = "api repos/owner/repo/actions/runs/7/jobs?per_page=100" ] || exit 1
line=$(head -n 1 "$STATES"); sed 1d "$STATES" >"$STATES.new"; mv "$STATES.new" "$STATES"
[ "$line" != down ] || exit 1
echo "{\"jobs\": [{\"name\": \"verify\", \"conclusion\": \"failure\"}, {\"name\": \"upload\", $line}]}"
GH
chmod +x "$T/bin/gh"
export STATES="$T/states" GITHUB_REPOSITORY=owner/repo GITHUB_RUN_ID=7 AGENT_SIGN_STORE_WAIT=0
# waits <exit code> <states...>
waits() {
  local want=$1 got=0
  shift
  printf '%s\n' "$@" >"$STATES"
  PATH="$T/bin:$PATH" "$here/store-wait.sh" upload >"$T/out" 2>&1 || got=$?
  [ "$got" = "$want" ] || { echo "FAIL: store-wait.sh with $*: exit $got"; cat "$T/out"; exit 1; }
}
waits 0 '"conclusion": null, "status": "waiting"' down '"conclusion": null, "status": "in_progress"' '"conclusion": "success"'
waits 1 '"conclusion": null, "status": "waiting"' '"conclusion": "failure"'
waits 1 '"conclusion": "skipped"'
waits 1 '"conclusion": "cancelled"'
AGENT_SIGN_STORE_TRIES=2 waits 1 '"conclusion": null, "status": "waiting"' '"conclusion": null, "status": "waiting"' '"conclusion": "success"'
grep -q "Approve it" "$T/out" || { echo "FAIL: the time limit gives no help"; exit 1; }
echo PASS
