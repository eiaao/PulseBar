# 状态文件 status.json

2026-12-26 加入，两端都已实现。给状态栏之类的脚本读的一份快照：剩余额度、重置时间、今日 token。两端共用 v1 基础字段。下列可选扩展先由 Mac 写出，Windows 命令尚未交付。见[只读额度 CLI](quota-cli.zh-CN.md)。

## 打开和位置

配置 → 关于与更新→ “写出 status.json”，默认关。打开时马上写一份。Mac 关闭时只尝试删除有本机记录且仍与最后写出时一致的普通文件。删除失败时文件仍可读，恢复目录写权限后会在下次启动或数据变化时重试。未认领的旧文件或被换过的文件不会自动删除。出现提示时请核对文件，确认不再需要后手动删除。

| 系统 | 位置 |
|---|---|
| macOS | `~/Library/Application Support/PulseBar/status.json` |
| Windows | `%LOCALAPPDATA%\PulseBar\status.json` |

- **什么时候写**：每个额度来源刷新完、用量统计更新后、收到别的电脑的数据后。内容取自内存里已有的结果，写文件不联网，也不读钥匙串。
- **怎么写**：先写临时文件再改名，读的一方不会看到写了一半的。
- Windows 上用 `--data` 换了数据目录时，写在那个目录里。
- Windows 上有程序正开着它时换不掉，留着上一份，下次写的时候再换。所以脚本要读完就关，不要一直占着。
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
| `resultScoped` | 否 | Mac 写 true 表示每份读数都使用自己来源的时间和失败状态。旧 v1 可能混入另一成员的状态，CLI 不把无法确认的数值当作当前值 |
| `writtenAt` | 是 | 这份文件写出的时刻 |
| `sources` | 是 | 面板上的每张额度卡一项，打开同步时含别的电脑的。固定按添加顺序，别的电脑独有的排在后面，和面板上的排列、拖动都无关。没有额度窗口的（例如余额类）`windows` 是空的 |
| `sources[].id` | 是 | 这个来源的编号，不变；同一家有几个来源时用它区分。只当作文字比较：Mac 是 UUID，Windows 是同步协议里的来源编号，因为原来的编号里可能有 WSL 用户名 |
| `sources[].provider`、`name` | 是 | 厂商代号和产品名。用户自己起的名字不写，里面可能有邮箱 |
| `sources[].machine` | 否 | Mac 新增。这一项的读数和错误来自哪台电脑，含 `id` 和 `local`。`local` 为 true 表示写这份文件的这台。`id` 是匿名标识，算法见[同步协议](sync-protocol.md)，同一台电脑在各处的快照里都一样。旧快照没有，不能当成本机。用户在“配置 → 设备”里给那台设了脚本别名时另有 `alias`：去掉首尾空白，控制字符、格式字符和换行换成空格，最多 32 个 Unicode 标量。没设就不写，不用电脑名代替 |
| `sources[].readAt` | 否 | 这些额度是什么时候读到的。从没读到过就没有 |
| `sources[].error` | 否 | 最近一次刷新失败的种类，见下。刷新成功就没有 |
| `windows[].id` | 是 | 窗口代号，例如 `5h`、`weekly`、`model:opus` |
| `windows[].name` | 是 | 窗口的短名称，用 PulseBar 的界面语言写 |
| `windows[].remaining` | 是 | 剩余百分比，0 到 100 的整数。导出选用完整本机读数时，时间和百分比可能与面板的较新远端读数不同 |
| `windows[].resetsAt` | 否 | 重置时间，厂商没给就没有 |
| `sources[].lastKnown` | 否 | Mac 仅在结果来自已离线的设备时写 true。即使时间戳看起来很新也属于旧值 |
| `sources[].partial` | 否 | 获选结果有未能提供的额度信息或需提示的备注时为 true。旧快照缺失此字段时不能确认完整性 |
| `sources[].partialReason` | 否 | 仅给出一个可核实的原因码。可选值为 `reset_credits`、`reset_expiry`、`amount_scope`、`remote_amounts`、`included`、`amount`、`display`、`note`。不写备注原文。见 [CLI 判定规则](quota-cli.zh-CN.md#判定顺序) |
| `sources[].windows[].period` | 否 | Mac 新增。已识别的周期，如 `5h`、`week`，不依赖界面语言 |
| `sources[].windows[].expiresAt` | 否 | Mac 新增。额度到期的 UTC 秒，与重置不同 |
| `sources[].windows[].measured` | 否 | Mac 新增。MiMo 有有效分母时为 true。false 时不能采用占位百分比 |
| `sources[].balances` | 否 | Mac 新增。数组元素含 `kind`、`unit`、`value`，可选 `resetsAt`、`expiresAt` 均为 UTC 秒。金额和积分按十进制计算，只写确认的剩余数值，详见 [CLI 契约](quota-cli.zh-CN.md) |
| `sources[].localCredits` | 否 | 仅当本机无法覆盖所有有效的 Codex 远端窗口时，单独写入同账号已授权且成功读取的本机积分。含 `value` 十进制数、必填的 `readAt` UTC 秒和自己的 `machine`（格式同上，与窗口的来源不同），此时省略 `balances`。旧 CLI 忽略此项，不会把远端时间当成积分时间 |
| `today` | 否 | 今日用量，和状态栏上的“今日”一致：按配置里的时区分天，默认合计各台电脑。每次启动后第一轮统计完才有 |
| `today.date` | 是 | 算的是哪一天 |
| `today.tokens` | 是 | 输入、输出、缓存读写的合计 |
| `today.readAt` | 是 | 本机日志统计到什么时候 |

错误种类：`auth` 要重新登录，`setup` 没装或没配置，`limited` 被限流，`network` 网络不通，`changed` 对方格式变了，`other` 其他。

**不写进文件的**：邮箱、账号、用户起的订阅名和设备名（专门给脚本设的别名除外）、设备 ID、路径、项目名、模型名明细、错误原文。旧版本已开启的开关继续排除余额和积分。Mac 上关闭后重新开启才会包含这些数值，新写的文件权限为 `0600`。`quota-cache.json` 是内部格式，里面有这些内容，不要去读它。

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

### Windows

[docs/examples/claude-statusline.ps1](examples/claude-statusline.ps1)，输出和上面一样，只用系统自带的 Windows PowerShell 5.1。把它放到例如 `C:\Users\<用户名>\.claude\pulsebar-statusline.ps1`，再在同一目录的 `settings.json` 里加上：

```json
{ "statusLine": { "type": "command", "command": "powershell -NoProfile -ExecutionPolicy Bypass -File C:/Users/<用户名>/.claude/pulsebar-statusline.ps1" } }
```

- 路径用正斜杠：装了 Git Bash 时 Claude Code 用它执行命令，反斜杠会被吃掉。
- `-ExecutionPolicy Bypass` 只对这一次有效，不改系统设置。没有它，Windows 默认不让运行脚本。
- 数据目录不在默认位置时，在命令最后加上 `status.json` 的路径。

### WSL 里的 Claude Code

WSL 里读得到 Windows 上的文件，用前面那份 `claude-statusline.sh`，把路径传给它：

```json
{ "statusLine": { "type": "command", "command": "~/.claude/pulsebar-statusline.sh /mnt/c/Users/<Windows 用户名>/AppData/Local/PulseBar/status.json" } }
```

要先装 jq，Ubuntu、Debian 是 `sudo apt install jq`。脚本要从 GitHub 下载，或者在 WSL 里取出：Windows 上的 git 可能把换行改成 CRLF，那样的脚本在 WSL 里运行不了。
