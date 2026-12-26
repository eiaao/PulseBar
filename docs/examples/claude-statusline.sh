#!/bin/sh
# Claude Code 状态栏示例：显示 PulseBar 写出的剩余额度和今日 token。用法见 docs/status-file.md。
# 只读 status.json 这一个文件，不联网；只用 macOS 15 自带的 jq。
# 要读别的位置，把路径作为第一个参数传进来。

providers=""   # 只看哪几家，用空格隔开，例如 "claude codex"；空着就是全部
stale=20       # 超过几分钟没更新就算旧。自动刷新的间隔最长 15 分钟

file=${1:-"$HOME/Library/Application Support/PulseBar/status.json"}
if [ ! -r "$file" ]; then
  echo "PulseBar: no status.json"
  exit 0
fi

/usr/bin/jq -r --arg providers "$providers" --argjson stale "$stale" '
  def span: if . >= 86400 then "\(. / 86400 | floor)d\(. % 86400 / 3600 | floor)h" elif . >= 3600 then "\(. / 3600 | floor)h\(. % 3600 / 60 | floor)m" else "\(. / 60 | floor)m" end;
  def tokens: if . >= 1e9 then "\(. / 1e7 | round / 100)B" elif . >= 1e6 then "\(. / 1e5 | round / 10)M" elif . >= 1e3 then "\(. / 100 | round / 10)K" else tostring end;
  (now | floor) as $now
  # 旧数据要写明是多久以前的
  | def age: ($now - .) | if . > $stale * 60 then " (\(span) old)" else "" end;
  # 过了重置时间，剩余是上一轮的，不能再当成现在的
  def window: if .resetsAt == null then "\(.name) \(.remaining)%" elif .resetsAt <= $now then "\(.name) ?" else "\(.name) \(.remaining)% ↻\(.resetsAt - $now | span)" end;
  if .version != 1 then "PulseBar: unsupported status.json version \(.version)"
  else
    ($providers | split(" ")) as $only
    | [ (.sources[]
          | select($only == [] or (.provider | IN($only[])))
          | select(.error or .windows != [])
          | .name + (if .windows == [] then "" else " " + ([.windows[] | window] | join(", ")) end)
            + (if .readAt then .readAt | age else "" end) + (if .error then " ⚠ \(.error)" else "" end)),
        (.today | select(.) | "Today \(.tokens | tokens)" + (.readAt | age)) ]
    | if . == [] then "PulseBar: nothing to show" else join(" · ") end
  end
' "$file"
