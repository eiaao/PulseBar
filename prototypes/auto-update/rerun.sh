#!/usr/bin/env bash
# rerun.sh <运行编号> [--dry-run]：Mac 机器没分到就重跑，直到分到为止；真的失败（有步骤跑过）就停。
# 正式用时放进一个 ubuntu 任务（permissions: actions: write），由 workflow_run 触发。
set -euo pipefail
repo=${GH_REPO:-eiaao/PulseBar} run=$1
for attempt in $(seq 20); do
  # 没分到机器的任务：cancelled，没有机器名，一个步骤都没有
  kind=$(gh api "repos/$repo/actions/runs/$run/${ATTEMPT:+attempts/$ATTEMPT/}jobs?per_page=100" --jq '
    [.jobs[] | select(.conclusion == "failure" or .conclusion == "cancelled")] |
    if length == 0 then "ok"
    elif all(.conclusion == "cancelled" and (.runner_name // "") == "" and (.steps | length) == 0) then "no-runner"
    else "failed" end')
  echo "attempt $attempt: $kind"
  [ "$kind" = no-runner ] || exit "$([ "$kind" = ok ] && echo 0 || echo 1)"
  [ "${2:-}" = --dry-run ] && exit 0
  gh run rerun "$run" --repo "$repo" --failed
  sleep 20
  gh run watch "$run" --repo "$repo" --interval 30 > /dev/null || true
done
exit 1
