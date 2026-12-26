# 状态文件 status.json

2026-12-26 加入，Mac 已实现，Windows 待做。给状态栏之类的脚本读的一份快照：剩余额度、重置时间、今日 token。字段两端相同。

## 打开和位置

配置 → 通用 → “写出 status.json”，默认关。打开时马上写一份，关掉时删掉。

| 系统 | 位置 |
|---|---|
| macOS | `~/Library/Application Support/PulseBar/status.json` |
| Windows | `%LOCALAPPDATA%\PulseBar\status.json` |

- **什么时候写**：每个额度来源刷新完、用量统计更新后、收到别的电脑的数据后。内容取自内存里已有的结果，写文件不联网，也不读钥匙串。
- **怎么写**：先写临时文件再改名，读的一方不会看到写了一半的。
- PulseBar 退出后文件留着，里面的时间不再变。

## 格式

UTF-8 的 JSON。时间都是 UTC 秒。**没有值的字段不写**，不写 `null`。

```json
{
  "version": 1,
  "writtenAt": 1797830000,
  "sources": [
    {
      "id": "6F0C2E1A-0000-4000-8000-000000000001",
      "provider": "claude",
      "name": "Claude",
      "readAt": 1797829940,
      "windows": [
        { "id": "5h", "name": "5h", "remaining": 62, "resetsAt": 1797837200 },
        { "id": "weekly", "name": "Week", "remaining": 40, "resetsAt": 1798100000 }
      ]
    },
    { "id": "6F0C2E1A-0000-4000-8000-000000000002", "provider": "kimi", "name": "Kimi", "error": "auth", "windows": [] }
  ],
  "today": { "date": "2026-12-21", "tokens": 939612345, "readAt": 1797829990 }
}
```

| 字段 | 一定有 | 含义 |
|---|---|---|
| `version` | 是 | 格式版本，现在是 1。改名、改含义、删字段才加一；只加字段不变，所以读的时候要忽略不认识的 |
| `writtenAt` | 是 | 这份文件写出的时刻 |
| `sources` | 是 | 面板上的每张额度卡一项，打开同步时含别的电脑的。没有额度窗口的（例如余额类）`windows` 是空的 |
| `sources[].id` | 是 | 这个来源的编号，不变；同一家有几个来源时用它区分 |
| `sources[].provider`、`name` | 是 | 厂商代号和产品名。用户自己起的名字不写，里面可能有邮箱 |
| `sources[].readAt` | 否 | 这些额度是什么时候读到的。从没读到过就没有 |
| `sources[].error` | 否 | 最近一次刷新失败的种类，见下。刷新成功就没有 |
| `windows[].id` | 是 | 窗口代号，例如 `5h`、`weekly`、`model:opus` |
| `windows[].name` | 是 | 窗口的短名称，用 PulseBar 的界面语言写 |
| `windows[].remaining` | 是 | 剩余百分比，0 到 100 的整数，和面板上的数字一致 |
| `windows[].resetsAt` | 否 | 重置时间，厂商没给就没有 |
| `today` | 否 | 今日用量，和状态栏上的“今日”一致：按配置里的时区分天，默认合计各台电脑。每次启动后第一轮统计完才有 |
| `today.date` | 是 | 算的是哪一天 |
| `today.tokens` | 是 | 输入、输出、缓存读写的合计 |
| `today.readAt` | 是 | 本机日志统计到什么时候 |

错误种类：`auth` 要重新登录，`setup` 没装或没配置，`limited` 被限流，`network` 网络不通，`changed` 对方格式变了，`other` 其他。

**不写进文件的**：邮箱、账号、用户起的名字、路径、项目名、模型名明细、错误原文、余额。`quota-cache.json` 是内部格式，里面有这些内容，不要去读它。

### 读的时候要注意

- **数据可能是旧的**：刷新失败时额度保持上一次读到的值，PulseBar 退出后整个文件都不再更新。所以要看 `readAt`，不要只看有没有 `error`。自动刷新的间隔最长 15 分钟，超过 20 分钟没更新就可以当成旧的。
- **过了 `resetsAt`**，`remaining` 就是上一轮的了，不能当成现在的剩余。

## Claude Code 状态栏示例

[docs/examples/claude-statusline.sh](examples/claude-statusline.sh)，只读上面这个文件，不联网，只用 macOS 15 自带的 `/usr/bin/jq`。输出是这样一行：

```
Claude 5h 62% ↻2h0m, Week 40% ↻3d3h · Codex 5h 90% ↻4h1m (1h23m old) ⚠ network · Today 939.6M
```

- `(1h23m old)`：这份数据是 1 小时 23 分前读到的，超过 20 分钟才显示。
- `5h ?`：已经过了重置时间，还没读到新的。
- `⚠ network`：最近一次刷新失败的种类。
- 只想看其中几家，改脚本开头的 `providers`。

用法：把脚本放到固定的地方，例如 `~/.claude/pulsebar-statusline.sh`，运行 `chmod +x` 加上执行权限，再自己在 `~/.claude/settings.json` 里加上：

```json
{ "statusLine": { "type": "command", "command": "~/.claude/pulsebar-statusline.sh" } }
```

PulseBar 不会改这个文件。已经有别的状态栏的，可以在原来的脚本里调用它。
