#!/bin/bash
# Runs every test of this folder against the sshd of Debian 13 (OpenSSH 10), Ubuntu 24.04
# (OpenSSH 9.6), and Ubuntu 22.04 (OpenSSH 8.9), as root in a throwaway container without a network. It needs Docker.
#   contrib/tests/containers.sh           DOCKER="sudo docker" and SLOW=1 are optional
# All tests run at the same time, each in a container of its own. The log of a test comes in one piece at its end.
set -euo pipefail
contrib=$(cd "$(dirname "$0")/.." && pwd)
read -ra docker <<<"${DOCKER:-docker}"
run=agentsign-shell-test-$$
logs=$(mktemp -d)
pids=() names=()
cleanup() {
  trap - EXIT
  # A stopped run still shows the logs of the tests that did not end.
  for n in ${names[@]+"${names[@]}"}; do echo "=== $n: stopped"; cat "$logs/$n"; done
  kill ${pids[@]+"${pids[@]}"} 2>/dev/null || true
  left=$("${docker[@]}" ps -aq --filter "label=$run")
  # shellcheck disable=SC2086 # a list of IDs
  [ -z "$left" ] || "${docker[@]}" rm -f $left >/dev/null 2>&1 || true # some are gone already
  rm -rf "$logs"
}
trap cleanup EXIT
trap 'exit 1' INT TERM

# image <base>: builds the image $tag.
image() {
  "${docker[@]}" build -q -t "$tag" - >/dev/null <<DOCKERFILE
FROM $1
RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends \
  openssh-server openssh-client iproute2 procps systemd util-linux >/dev/null 2>&1
DOCKERFILE
}
for base in debian:trixie-slim ubuntu:24.04 ubuntu:22.04; do
  tag=agentsign-shell-test:${base/:/-}
  # Docker makes the same image only once, so each test can ask for it.
  for t in "$contrib"/tests/*_test.sh; do
    t=$(basename "$t")
    n=${base/:/-}-$t
    (
      image "$base"
      exec "${docker[@]}" run --rm --network none --label "$run" -e SLOW="${SLOW:-0}" \
        -v "$contrib:/contrib:ro" "$tag" bash "/contrib/tests/$t"
    ) >"$logs/$n" 2>&1 &
    pids+=($!) names+=("$n")
  done
done
failed=
for pid in "${pids[@]}"; do
  n=${names[0]}
  rc=0
  wait "$pid" || rc=$?
  echo "=== $n"
  cat "$logs/$n"
  names=("${names[@]:1}")
  [ "$rc" = 0 ] || { echo "=== $n: FAILED, exit status $rc"; failed="$failed $n"; }
done
pids=()
[ -z "$failed" ] || { echo "FAIL:$failed" >&2; exit 1; }
