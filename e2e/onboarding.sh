#!/bin/bash
# Runs the one command of docs/operations.md, "Install with one command", as a newcomer does: get.sh and the two Linux
# archives as a release has them, on a real terminal, in clean containers with systemd, with a fake phone that pairs and
# approves. The network is only for the images and the Go modules.
#   e2e/onboarding.sh
#   AGENT_SIGN_TEST_DOCKER="sudo docker" e2e/onboarding.sh
# Settings from the environment:
#   AGENT_SIGN_TEST_DOCKER         the Docker command (default: docker)
#   AGENT_SIGN_ONBOARDING_IMAGES   the systems (default: ubuntu:24.04 debian:13)
#   AGENT_SIGN_ONBOARDING_SCENARIOS  the parts of e2e/onboarding/inside.py (default: first others). "real" downloads the
#                                  newest Claude Code and Codex, and lets them commit. It needs no sign-in. CI does not run it.
#   AGENT_SIGN_ONBOARDING_LOG      a folder for what the person saw in each terminal
# Each part has a container of its own for each system. All of them run at the same time.
# They are privileged, because systemd needs its own cgroups. They have throwaway keys only, and publish no port.
set -euo pipefail
unset SSH_AUTH_SOCK
umask 022
read -ra docker <<<"${AGENT_SIGN_TEST_DOCKER:-docker}"
read -ra images <<<"${AGENT_SIGN_ONBOARDING_IMAGES:-ubuntu:24.04 debian:13}"
read -ra scenarios <<<"${AGENT_SIGN_ONBOARDING_SCENARIOS:-first others}"
top=$(cd "$(dirname "$0")/.." && pwd)
run=agent-sign-onboarding-$$
version=99.0.0
logs=${AGENT_SIGN_ONBOARDING_LOG:-}
[ -z "$logs" ] || { mkdir -p "$logs" && logs=$(cd "$logs" && pwd); }
tmp=$(mktemp -d)
cleanup() {
  trap - EXIT
  # shellcheck disable=SC2046 # a list of process IDs
  kill $(jobs -p) 2>/dev/null || true
  wait
  left=$("${docker[@]}" ps -aq --filter "label=$run")
  # shellcheck disable=SC2086 # a list of container IDs
  [ -z "$left" ] || "${docker[@]}" rm -f $left >/dev/null 2>&1 || true
  for image in "${images[@]}"; do "${docker[@]}" rmi "$run:${image//[:\/]/-}" >/dev/null 2>&1 || true; done
  rm -rf "$tmp"
}
trap cleanup EXIT
trap 'exit 1' INT TERM
fail() { echo "FAIL: $*" >&2; exit 1; }

# release: the files of a release, from a copy of this tree. A build takes only a commit, and the copy can have one.
release() {
  mkdir "$tmp/src"
  (cd "$top" && git ls-files -z --cached --others --exclude-standard | while IFS= read -r -d '' f; do
    if [ -e "$f" ] || [ -L "$f" ]; then printf '%s\0' "$f"; fi
  done | tar --null -T - -cf -) | tar -x -C "$tmp/src"
  local g=(git -C "$tmp/src" -c user.name=Test -c user.email=test@example.com -c commit.gpgsign=false -c core.hooksPath=/dev/null)
  "${g[@]}" init -q
  "${g[@]}" add -A
  "${g[@]}" commit -q -m "The tree of the test"
  export AGENT_SIGN_RELEASE=$version
  for part in relay-linux-amd64 relay-linux-arm64 get; do
    "$tmp/src/.github/scripts/release-build.sh" "$part" "$tmp/src" "$version" "$tmp/t/release"
  done
}

# certificates: a new authority, and a certificate for the name of the stand-in for Tailscale.
certificates() {
  local dir=$tmp/t/tls name=build-vm.tail0000.ts.net
  mkdir "$dir"
  openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=Agent Sign test" -keyout "$tmp/ca.key" -out "$dir/ca.pem" \
    -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign"
  openssl req -newkey rsa:2048 -nodes -subj "/CN=$name" -keyout "$dir/key.pem" -out "$tmp/csr"
  printf 'subjectAltName=DNS:%s\nextendedKeyUsage=serverAuth\nbasicConstraints=CA:FALSE\n' "$name" >"$tmp/extensions"
  openssl x509 -req -days 2 -in "$tmp/csr" -CA "$dir/ca.pem" -CAkey "$tmp/ca.key" -CAcreateserial \
    -extfile "$tmp/extensions" -out "$dir/cert.pem"
}

phone() {
  local arch
  arch=$("${docker[@]}" info --format '{{.Architecture}}')
  case "$arch" in aarch64 | arm64) arch=arm64 ;; *) arch=amd64 ;; esac
  (cd "$top/e2e/phone" && GOOS=linux GOARCH=$arch CGO_ENABLED=0 go build -o "$tmp/t/onephone" ./onephone)
}

# scenario <image> <name>: one container.
scenario() {
  local tag=${1//[:\/]/-} up='' name rc=0
  name=$run-$tag-$2
  SECONDS=0
  "${docker[@]}" run -d --name "$name" --hostname build-vm --label "$run" --privileged --cgroupns=private \
    --tmpfs /run --tmpfs /tmp:exec -v "$tmp/t:/t:ro" "$run:$tag" >/dev/null
  for _ in $(seq 300); do
    case $("${docker[@]}" exec "$name" systemctl is-system-running 2>/dev/null || true) in running | degraded) up=1; break ;; esac
    sleep 0.2
  done
  [ -n "$up" ] || fail "systemd did not start. Is fs.inotify.max_user_instances of this machine too low?"
  # As on a real host. Without it the relay does not see its credentials in the container.
  "${docker[@]}" exec "$name" mount --make-rshared /
  "${docker[@]}" exec "$name" python3 /t/onboarding/inside.py "$2" || rc=$?
  if [ -n "$logs" ]; then
    mkdir -p "$logs/$tag"
    "${docker[@]}" exec "$name" tar -C /root/log -cf - . | tar -x -C "$logs/$tag" || true
  fi
  if [ "$rc" != 0 ]; then
    echo "--- the log of the relay"
    "${docker[@]}" exec "$name" journalctl --no-pager -o cat -n 30 -u agent-sign || true
    return 1
  fi
  "${docker[@]}" rm -f "$name" >/dev/null
  echo "PASS in $SECONDS s"
}

mkdir -p "$tmp/t/release" "$tmp/log"
chmod 755 "$tmp"
cp -R "$top/e2e/onboarding" "$tmp/t/"
pids=() names=()
# background <name> <command>: its output goes to a file, which collect shows after a failure.
background() {
  local name=$1
  shift
  ("$@") >"$tmp/log/$name" 2>&1 &
  pids+=($!) names+=("$name")
}
# collect [all]: waits for each of them, and shows the output of those that failed, or of all.
collect() {
  local i rc failed=
  for i in "${!pids[@]}"; do
    rc=0
    wait "${pids[i]}" || rc=$?
    if [ "$rc" != 0 ] || [ "${1:-}" = all ]; then echo "=== ${names[i]}"; cat "$tmp/log/${names[i]}"; fi
    [ "$rc" = 0 ] || failed="$failed ${names[i]}"
  done
  pids=() names=()
  [ -z "$failed" ] || fail "$failed"
}

for image in "${images[@]}"; do
  background "image-${image//[:\/]/-}" "${docker[@]}" build -q -t "$run:${image//[:\/]/-}" --build-arg "BASE=$image" "$top/e2e/onboarding"
done
background release release
background certificates certificates
background phone phone
collect
echo "ok: the release, the phone, and the images in $SECONDS s"
for image in "${images[@]}"; do
  for s in "${scenarios[@]}"; do background "${image//[:\/]/-}-$s" scenario "$image" "$s"; done
done
collect all
echo "PASS in $SECONDS s"
