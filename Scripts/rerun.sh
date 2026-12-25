#!/usr/bin/env bash
# rerun.sh <运行编号> [--check]：有任务没分到机器就重跑，直到分到为止；有任务真的失败就停。
# --check：只判断，不重跑。ATTEMPT=<n> 看第 n 次运行。
set -euo pipefail
repo=${GH_REPO:-eiaao/PulseBar} run=$1

for round in $(seq 18); do
  # 没分到机器的任务：cancelled，没有机器名，一个步骤都没有。
  state=$(gh api "repos/$repo/actions/runs/$run/${ATTEMPT:+attempts/$ATTEMPT/}jobs?per_page=100" --jq '
    [.jobs[] | select(.conclusion == "failure" or .conclusion == "cancelled")] |
    if length == 0 then "ok"
    elif all(.conclusion == "cancelled" and (.runner_name // "") == "" and (.steps | length) == 0) then "no-runner"
    else "failed" end')
  echo "round $round: $state"
  [ "$state" = no-runner ] || exit 0
  [ "${2:-}" != --check ] || exit 0
  gh run rerun "$run" --repo "$repo" --failed
  sleep 20
  until [ "$(gh run view "$run" --repo "$repo" --json status --jq .status)" = completed ]; do sleep 60; done
done
echo "::error::Still no runner after $round reruns."
exit 1
