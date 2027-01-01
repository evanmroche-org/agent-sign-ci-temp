#!/bin/bash
# Waits until another job of this workflow run is done. It fails when that job failed, or when it takes too long.
#   .github/scripts/store-wait.sh <job>
# The workflow app-store uses it instead of "needs", so that GitHub asks the owner about both jobs at once.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck disable=SC1091
. "$here/release-lib.sh"
job=$1 pause=${AGENT_SIGN_STORE_WAIT:-30} tries=${AGENT_SIGN_STORE_TRIES:-160}
for ((i = 0; i < tries; i++)); do
  # The newest attempt also lists the jobs that passed in an earlier one. GitHub can fail once, so try again then.
  state=$(gh api "repos/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID/jobs?per_page=100" |
    jq -r --arg j "$job" '.jobs[] | select(.name == $j) | .conclusion // .status') || state=unknown
  case "$state" in
    success) echo "the job $job passed"; exit 0 ;;
    failure | cancelled | skipped | timed_out) die "the job $job ended with $state" ;;
  esac
  echo "wait for the job $job: ${state:-not there yet}"
  sleep "$pause"
done
die "the job $job is not done. Approve it, then run this job again"
