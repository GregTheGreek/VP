#!/usr/bin/env bash
set -uo pipefail
sha=${1:?usage: gate-passed.sh COMMIT}
[[ $sha =~ ^[0-9a-f]{40}$ ]] || { echo "gate-passed.sh takes a full commit id" >&2; exit 2; }
repo=${GITHUB_REPOSITORY:-GregTheGreek/VP}
wait_for_a_running_gate=${VP_GATE_WAIT:-2700}

release_gate_jobs() {
  local run
  for run in $(gh api "repos/$repo/actions/workflows/ci.yml/runs?head_sha=$sha&event=push&branch=main" \
    --jq ".workflow_runs[] | select(.head_sha == \"$sha\" and .event == \"push\" and .head_branch == \"main\") | .id" 2>/dev/null); do
    gh api "repos/$repo/actions/runs/$run/jobs" \
      --jq ".jobs[] | select(.name == \"release-gate\") | \"\(.status) \(.conclusion // \"-\") $run\"" 2>/dev/null
  done
}

deadline=$((SECONDS + wait_for_a_running_gate))
while :; do
  jobs=$(release_gate_jobs)
  passed=$(awk '$1 == "completed" && $2 == "success" {print $3; exit}' <<<"$jobs")
  [[ -z $passed ]] || { echo "$passed"; exit 0; }
  grep -q '^in_progress ' <<<"$jobs" || exit 1
  ((SECONDS < deadline)) || exit 1
  sleep 30
done
