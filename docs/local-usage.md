# 本机用量

读哪些日志、怎么存、怎么去重、怎么算进订阅，以及已知局限。Mac 和 Windows 都按这份实现。第一到第十三节以 Claude Code、Codex、agy 为例，Copilot CLI、Kimi Code、OpenCode 的不同之处在第十六、十七节。

## 一、核心思路

**每份日志各存各的结果，查询时再按请求 ID 去重。**

- 重读一份日志，就是替换这份日志的结果，不影响别的日志。
- 日志被清理后，它的结果原样保留。
- 去重只看库里的内容，与读取顺序无关。

## 二、表结构

`~/Library/Application Support/PulseBar/usage.sqlite`，与额度历史库分开。

```sql
CREATE TABLE usage_events (
  source         TEXT NOT NULL,     -- claude | codex | agy | copilot | kimi | opencode，或自定义来源的 UUID
  log_id         TEXT NOT NULL,     -- 哪份日志，见下
  event_id       TEXT NOT NULL,     -- 厂商的请求 ID
  ts             INTEGER NOT NULL,  -- UTC 毫秒
  session_id     TEXT NOT NULL,
  project        TEXT,
  model          TEXT,              -- 无法确定时为空，界面显示“未知模型”
  service_tier   TEXT,              -- Codex 计费档位，先存不用
  input          INTEGER NOT NULL,  -- 不含缓存
  output         INTEGER NOT NULL,  -- 含推理
  reasoning      INTEGER,           -- output 的一部分，只展示，不相加
  cache_read     INTEGER NOT NULL,
  cache_write_5m INTEGER NOT NULL,
  cache_write_1h INTEGER NOT NULL,
  channel        TEXT,              -- 经谁付的钱：厂商代号或 other；日志没写、认不出时为空，见第十八节
  generation_ms  INTEGER,           -- 生成 output 用的毫秒数；日志没写时为空，见第十九节
  PRIMARY KEY (source, log_id, event_id)
) WITHOUT ROWID;
CREATE INDEX usage_events_ts ON usage_events(ts);

CREATE TABLE scan_logs (
  source TEXT NOT NULL, log_id TEXT NOT NULL,
  path TEXT NOT NULL,
  signature TEXT,                   -- 上次成功时的大小 + 修改时间 + inode；从未成功为空
  offset INTEGER NOT NULL,          -- agy 和 .zst 不用
  tail_hash TEXT,                   -- offset 前 1 KB 的哈希
  resume_state TEXT,                -- Codex 续读：当前模型、目录、计费档位
  bad_lines INTEGER NOT NULL,       -- 完整但无法识别的行，设置页显示
  parser_version INTEGER NOT NULL,
  last_error TEXT,
  PRIMARY KEY (source, log_id)
);
```

- `log_id`：Codex 用去掉 `.jsonl`、`.jsonl.zst` 的文件名，压缩和归档后不变；Claude 用相对 `projects` 的路径；agy 用数据库文件名；OpenCode 只有一个库，固定是 `opencode.db`。
- **跨日志去重**：同一 `(source, event_id)` 选 token 总数最大的一行，相同则按 `log_id` 排序取第一行。
- **同一日志内**同一 ID 有多行：用量取最后一行，时间取第一行。
- 最后两列是 2026-12-30 加的。旧库打开时用 `ALTER TABLE … ADD COLUMN` 补上，已有的行为空；OpenCode、Kimi Code、Copilot CLI 的 `parser_version` 改成 2，下次扫描从头读一遍补齐。OpenCode 只追加，已经删掉的会话留着，但渠道补不回来。补过列的库，旧版应用打开后写不进新用量（它按 14 列写），要退回旧版先删掉 `usage.sqlite`。
- 分天和费用不写进这两张表。为了快，另有一份可以随时重建的中间合计，见第十一节。

## 三、三家怎么读

| | Claude Code | Codex | agy |
|---|---|---|---|
| 位置 | `~/.claude/projects/**/*.jsonl`，含子代理 | `~/.codex`（设置了 `CODEX_HOME` 就用它）下的 `sessions`、`archived_sessions`，含 `.jsonl.zst` | `~/.gemini/antigravity-cli/conversations/*.db` |
| 一条请求 | 带 `usage` 的 assistant 行 | `token_usage_record` | `gen_metadata` 主用量；`steps` 的 #9 和 #28 |
| 请求 ID | `message.id` | `response_id` | 用量字段 11；没有的不计 |
| 时间 | 行的 `timestamp` | 行的 `timestamp` | 生成记录用 `last_step_index` 指向的步骤时间；步骤用自己的时间 |
| 模型 | `message.model` | 记录自带，否则按 `turn_id` 找 `turn_context` | 模型名（字段 19），没有就用展示名（字段 21）；步骤沿用前一条生成记录的模型 |
| 换算 | 缓存写入分两档，总数与明细不重复加 | `input` 减去缓存读和缓存写 | `output` 已含思考 |

- 换算后所有用量为零的记录不计（例如 Claude 的 `<synthetic>`）。
- **Codex 的 `turn_context` 晚到**：少数用量写在它前面，直接归类会归错项目和模型。先暂记为上一轮的目录和模型，`offset` 停在这条之前；`turn_context` 到了再按 `turn_id` 改过来，不管是同一次读到还是下一轮。记录自带模型的只改目录。
- **Codex 的几轮可能交错着写**：每条用量按自己的 `turn_id` 找目录和模型，不看最近写的是哪一轮。续读状态里留着这份日志见过的每一轮；一份日志通常只有几轮，多的有几千轮，约几百 KB。
- Codex 不用 `token_count` 兜底：没见过只含它的日志。
- agy 生成记录里的重试（#17）没有独有 ID，不读。另有少量重试没有 ID，无法判断是否重复，不计。
- 只读元数据和用量，不读 agy 对话正文，不联网，不碰登录令牌。

### agy 打开方式

OpenCode 也这样打开。有没有变化看签名：有 `-wal` 时取 `-wal` 的，没有时取主文件的，因为开着时新内容先写进 `-wal`，主文件不变。只看主文件的话，关着时读过的库再打开，新用量要等合并回主文件才读到。

| 附属文件 | 处理 |
|---|---|
| `-wal`、`-shm` 都没有 | `immutable=1`；读完复核签名，变了就丢弃，下轮重读 |
| 两者都有 | 普通只读，一个读事务内读完；`-wal` 没变就跳过 |
| 只有 `-wal` | 本轮跳过（普通只读会在 agy 目录新建 `-shm`） |

## 四、更新机制

- **触发**：启动、打开弹窗、现有定时刷新、手动“重新扫描”（整份重读全部日志）。不做文件监听。同一时间只跑一轮。
- **首次启动回溯本机现存的全部日志**，后台进行，从最近修改的日志开始，界面注明“正在统计历史”。之后只读变化部分。
- **跳过条件**：上次成功、`parser_version` 相同、签名相同，三者都满足。
- **续读**：文件变大、inode 没变、`tail_hash` 吻合。其他变化一律整份重读并替换该日志的旧结果。`.zst` 和 agy 总是整份读。
- **读取边界**：打开文件时取大小和签名，只读到这个大小以内的最后一个换行，保存的也是这个签名。之后追加的内容会让下轮签名不同。
- **提交**：一份日志一个事务，用量和进度一起提交。任何 SQLite 写入失败都抛错并回滚，不照搬 `QuotaHistoryStore` 只记日志的写法。`.zst` 必须完整解压才提交。
- **失败**：只写 `last_error`，不动签名和旧结果；不影响其他日志；设置页显示，下轮重试。
- **日志消失**：用量和进度都保留。

## 五、代码位置

都在 `Sources/PulseBar/Usage/`：

- `UsageSources`：内置和自定义来源、添加时的检查、配置存取。
- `UsageScanner`：找出变化的日志并调度读取；`ClaudeLogReader`、`CodexLogReader`、`AgyLogReader`、`CopilotLogReader`、`KimiLogReader`、`OpenCodeLogReader` 各读一家；`SQLiteConnection.readForeign` 是 agy 和 OpenCode 共用的只读打开方式。
- `UsageStore`：建表、写入；`UsageRollup`：按刻钟的中间合计；`UsageReader`（在 `Sync/UsageFleet.swift`）：更新合计、去重、按范围和时间查询；`UsageSummary`：按日期汇总，供用量页、TODAY 和热力图使用。
- `UsageRates`：近 24 小时的 RPM、TPM，读这段时间的明细。
- `UsagePricing`：内置的标准 API 价格表。按系列维护（Claude、GPT、Gemini、GLM、Kimi、MiniMax、DeepSeek、Grok），官方在售的通用型号都列上，不只列用过的。没有价格的模型显示“未定价”，总额注明只含已定价部分。各家都用官方国际站的美元价，不按汇率折算人民币价；历史用量按现在的价格表算，促销到期这类写明了日期的除外。DeepSeek 高峰时段翻倍，按每次请求的时间算。
- 外部依赖只有 `facebook/zstd`，用来解压 Codex 的 `.jsonl.zst`。

## 六、怎么核对

改了读取、去重或存储以后，照这些核对。先复制一份日志作固定样本，agy 只复制没有 `-wal` 的库。

1. 与独立脚本逐条比对：`(source, event_id)` 集合及每个字段完全一致。
2. Claude、Codex 与固定版本的 ccusage 比对，输入、输出、缓存读、缓存写分别误差不超过 1%，差异解释到具体请求。
3. 首次全扫、打乱顺序、分段续读、中途杀进程再恢复，四种方式的查询结果逐条一致。
4. 每个场景一个测试，先确认去掉对应处理后会失败：续聊、分叉副本残缺且原件已删、压缩后继续、截断重写、扫描时追加、半行、模型信息晚到、解析升级后撤销旧记录、`.zst` 不完整后恢复、agy 三种附属文件状态、跨本地午夜。
5. 首次建库 60 秒内，无变化的一轮 200 毫秒内。
6. 扫描前后三家目录没有因 PulseBar 新增文件。

## 七、自定义来源

用户在“配置 → 本机用量”里添加另一个 Claude Code 数据目录（例如用 `CLAUDE_CONFIG_DIR` 另设的 `~/.glm-claude`），它就是一个独立来源，与内置三个并列。不自动发现，也不并入 Claude Code。

- **存储**：配置在 `usage-sources.json`，只记关掉的来源和自定义来源；用量仍在原来的两张表里，`source` 存来源的 UUID。
- **添加**：目录里要有 `projects`；按 `projects` 的设备号和 inode 判断重复，符号链接或大小写不同的写法也认得出。只读 `projects`，不读含密钥的设置文件。
- **关闭**：不读、不显示，数据保留；内置的也能关。**编辑**只改名称和图标，换目录要另外添加。**移除**连同统计一起删，不动原日志。
- **与扫描的先后**：扫描途中改了来源，这轮结束后紧接着再跑一轮；删除排在两轮之间，免得正在跑的一轮把数据写回来。
- **目录列不出来**：只影响那一个来源，在配置页标出；自定义目录不见了则保留统计并标“目录不存在”。
- **展示**：用量页先分来源再分模型，列出全部模型；同名模型在不同来源下分开列。
- **局限**：不同来源之间不去重，把会话日志从一个目录复制到另一个会各算一次；只支持 Claude Code 格式。

## 八、速率（RPM、TPM）

10 分钟内的请求数、token 数除以 10，不另外入库。

- **历史和峰值**：近 24 小时按整 10 分钟切成 144 个固定窗口。**当前值**：截至时间之前的 10 分钟，避免每到整 10 分钟归零。
- **截至时间**是上一轮成功扫描开始的时刻：之后的请求可能还没读到，算进来会偏低。
- TPM 含缓存读，与总数一致；另列不含缓存读的值。
- **不能当作离限流还有多远**：日志里没有被限流或失败的请求，各家算法不同，也不含其他设备。时间是回复时间，抽查 Claude 日志比发出时间通常晚 5.5 秒。

## 九、已知局限

- 日志前半段被改写、末尾 1 KB 不变且又继续追加时发现不了；手动重新扫描可更正。
- 日志已删除的旧结果无法随解析升级更正。
- 厂商改格式时数字会变少：字段改了会计入“无法识别”的行数；记录类型整个改名则只能从设置页的“最新用量时间”停住看出来。
- 第三方网关若给不同回复用同一个 `message.id` 会少算。
- 费用不是账单，不反映 Codex priority、ultrafast 档位的差价（档位已入库）。

## 十、不统计的

Claude advisor 子调用、Claude 桌面版日志、agy 的 IDE 和第三方宿主目录。

## 十一、按刻钟的中间合计

2026-12-24 加入。之前每次打开面板都把 18 周的明细全部读一遍再去重，百万条时一次要 2.3 秒，打开了同步还会占 650 MB 内存。

**每个来源、每一刻钟（UTC）、每种模型、每个项目、每个渠道存一行合计**，放在 `usage_quarters` 里，和明细同一个库；别的机器的放在 `devices.sqlite` 的同名表里。读的时候只读合计。

- **为什么是一刻钟**：现行时区和夏令时的偏移都是 15 分钟的整数倍（+5:30、+5:45、+12:45，豪勋爵岛的夏令时只差 30 分钟），任何时区的零点都落在刻钟边上。按本地日存，换时区就全部作废；按 UTC 整点存，在 +5:30、+5:45 会算错日界。测试对系统认识的全部时区核对了 2024–2028 年的每个零点。
- **怎么保证和明细一致**：`usage_events` 的增、改、删由触发器把所在的刻钟登记到 `usage_dirty`，和明细在同一个事务里；同一请求在别的日志里的那一份所在的刻钟也一起登记，因为可能改由它计入。每次读之前，把登记过的刻钟从明细**整个重算**，不做加减，所以不会越差越多。
- **费用**逐条请求算好再合计：长上下文加价看单次请求，不能从合计的 token 反推。库里记着按哪份价格表算的（`usage_rollup.version`，含价格表的指纹），价格一变就全部重算。改计价公式、模型名归一、项目归法或表结构时，把 `UsageRollup.version` 加一。
- **有别的连接也在重算**：每重算一批，两个库的 `usage_rollup.generation` 一起改成同一个新数。每次读都在一个读事务里：先核对两个库是同一版、没有等着重算的刻钟，再读合计、更正和明细；对不上就先重算一批，再重新开始。所以读到一半别人改了什么都看不到，更正和合计总是同一版的，不会扣出负数。看到的版本不是自己改的，就把留着的更正全部重来。两个库各有各的日志，一次提交是先后写进去的，所以两边都要核对。
- **几台机器都有的请求**：每台各自的合计里都算了一次。它们的 ID 记在 `devices.sqlite` 的 `usage_overlaps`（宁多勿少），读的时候按当时的范围用原来的去重规则（协议第七节）选出留下的一份，从合计里扣掉其余的；结果留在内存里，这些请求没变就一直用。别的机器那份留下时，项目仍按本机那份写的算。
- **不在整刻钟上的边界**（“1%”和 5 小时一轮的起止）：那一刻钟单独读明细，其余用合计。当前速率要看到毫秒，近 24 小时直接读明细。
- 不能同步的请求（协议第六节）在合计里单独成行（`syncable = 0`），打开同步时不计入。
- 中间合计随时可以删掉重建，不同步、不备份。

实测（Release，合成数据，`Tests/PulseBarTests/UsageBenchmark.swift`；Apple 芯片）：

| | 19 万条 | 100 万条 | 100 万条，其中三分之一来自另一台 |
|---|---|---|---|
| 重新合计一次（之前 → 现在） | 404 → 8 ms | 2350 → 44 ms | 2350 → 43 ms |
| 新增一条请求后再合计 | 407 → 9 ms | 2444 → 45 ms | 2574 → 45 ms |
| 各来源状态 | 15 → 1 ms | 98 → 7 ms | 56 → 5 ms |
| 30 天里 144 轮的合计 | 89 → 6 ms | 599 → 35 ms | 530 → 32 ms |
| 合计后占用的内存 | 19 → 20 MB | 20 → 22 MB | 645 → 23 MB |
| 升级后第一次（只有一次） | 1.0 秒 | 6.3 秒 | 5.1 秒 |
| `usage.sqlite` | 76 → 101 MB | 401 → 541 MB | 267 → 360 MB |

库变大主要是按请求 ID 的索引，去重要靠它。写入慢约三成（真实库里写 10 万条 0.72 → 0.93 秒）。

## 十二、统计时区

配置 → 通用 → 统计时区，默认跟随系统，也可以指定一个 IANA 时区；存在偏好设置的 `pb.timeZone`，没有这一项就是跟随系统，系统不认识的名称也按跟随系统处理。

- 今日、每日趋势、热力图、各期历史的日期、图上的钟点，都用 `AppState.calendar` 这一个日历；界面里从 `@Environment(\.calendar)` 取，不要用 `Calendar.current`。
- 换了时区，或者跟随系统时系统换了时区，马上从中间合计重新分天，不用重新扫描。
- 一天从当地零点到下一个零点，夏令时切换日是 23、25 小时（豪勋爵岛是 24.5 小时）。
- 额度的重置时间是绝对时刻，倒计时不受影响。别的机器的用量按正在看的这台的时区分天。

## 十三、按项目看

用量页最下面的 BY PROJECT：所选时间范围内每个项目的 token 和费用，token 多的在前，先列 6 个。点一行，整页（合计、趋势、速率、热力图、模型）只看这个项目，再点一次回到全部；状态栏、面板顶部的今天和额度详情不受影响。

- **项目**就是日志里记的工作目录（Claude 每行的 `cwd`，Codex 的 `cwd`）。Claude Code 建在 `<项目>/.claude/worktrees/` 下的工作树算在原项目里，其他目录照原样，不往上归到仓库。
- **名字**写路径的最后一段；重名时往上多带几段，直到分得清（`shop/web`、`blog/web`），主目录写 `~`。悬停显示完整路径。
- 没有写目录、或者写着空目录的（agy 全部，个别 Codex）归到“未知项目”。
- **别的电脑**同步来的是一条条去过重的请求，没有项目（协议第四节“不许传”），合成一行“其他电脑”，下面写明原因。同一条请求本机也有时，按本机日志写的项目算，即使去重后留下的是对方那份。
- 各项目加起来总是等于总计，测试逐次核对。

## 十四、“1% ≈ Token”和它的变化

2026-12-24 加入，只用于 Claude 的长周期窗口（`weekly`、`model:*`）。其他厂商不变：当前周期内的 token 和费用 ÷ 同期额度涨幅，涨满 5 个百分点才显示。代码在 `PointEstimate.swift` 和 `QuotaTrend.gainedPoints`。

比较用标准 API 价的折算费用，不直接比 token：缓存读的占比一变，同样的额度能用的 token 数就变，那不是额度变了。

### 取点

输入是这个窗口的变化点（`quota_samples`；几台机器合并的卡用协议第七节接力后的曲线），从旧到新。只在本机的卡读近 70 天（一行的 `最后` 不早于 70 天前）；几台机器合并的卡，以及只在别的机器上的卡，读全部历史。用得很少、40 个点要攒 70 天以上时，两边的点数可能不同，本机会少一些。百分比去掉小数。时间一律用“第一次看到这个值”的时刻 `首次`。

1. `起点` 开始时为空。逐条看，`首次` 晚于用量统计截止时间的不看。截止时间和原来一样：没有同步时是上一轮扫描开始的时刻，同步时是关联的各来源里最早的 `asOf`，有一个是空就不算。
2. 换了周期、用了重置卡（按现有的周期规则判断），或者值比上一条小：`起点` 清空，这一条到此为止，不再看第 3 步。新周期的第一条即使比上一周期最后的值大，也不产生点。例如上一周期停在 4，新周期依次看到 6、7、19：6 只清空，7 是起点，得到 7 → 19 的 12 个点。
3. 否则，值比上一条大 n：`起点` 不为空时得到 n 个点，它们共用 `[起点, 这条的首次)` 这段时间，每个点算这段用量的 1/n；然后把 `起点` 设为这条的 `首次`。所以每次回落之后，第一次涨只当起点，不成为点。
4. 值不变：什么都不做。

不同周期的点接着排，取最新的 40 个。点的用量按现有规则合计：关联的来源、去重、`claude-` 开头的模型（`model:*` 窗口只算那个模型）、逐条请求按价格表算费用。

**取整**：分给 n 个点、折合 token 这两步，都是输入、输出、缓存读、缓存写四项各自四舍五入成整数（正好一半时进位），再相加得到 token 数，不能用总数直接除。费用不取整。所以和直接用总数算的结果会差几个 token。

### 计算

设共有 N 个点。

- N < 5：没有数字，显示“—”。
- `之前` 的点数 E = (N − 10) ÷ 5 取整 × 5，也就是 20、25 或 30；E < 20 就是数据不足。最近 10 个点叫 `最近`，紧挨着它的 E 个点叫 `之前`，更旧的不用。这样 `之前` 正好是图上整数个点。
- `整段` = 之前 + 最近；数据不足时是全部的点，这时 `最近` 是最新的 10 个，不到 10 个就是全部。
- 一段的每 1% 费用 = 这段的费用 ÷ 点数。折合 token = 每 1% 费用 × 整段 token ÷ 整段费用。

| 显示 | 怎么算 |
|---|---|
| 大数字 | `最近` 的折合 token。卡片底部的说明写 `最近` 实际有几个点（5～10） |
| 下面的费用 | `最近` 的每 1% 费用 |
| 变化 | `最近` 的每 1% 费用 ÷ `之前` 的每 1% 费用 − 1。绝对值达到 0.15 写涨跌的百分比（取整），否则写“持平” |
| 图上的点 | 整段从旧到新每 5 个点一组，各自的折合 token；最后两个属于 `最近` |
| 两条平均线 | `之前`、`最近` 的折合 token；灰带是 `之前` 的 0.85～1.15 倍 |

三种例外：

- 整段里有查不到价格的模型：没有变化可比。大数字改为 `最近` 的 token ÷ 点数，费用照旧带“+”或写“未定价”。
- `之前` 的费用是 0（当时全在别处用）：没有变化可比，大数字照常。
- `最近` 的 token 是 0：显示“—”。

没有变化可比（包括数据不足）时，这一格没有标记、没有下三角，点击没有反应。

例：之前 30 个点每个 $2、400 万 token，最近 10 个点每个 $1.5、200 万 token。整段 $75、1.4 亿 token。大数字 1.5 × 1.4 亿 ÷ 75 = 280 万，之前 373 万，变化 −25%。

### 局限

本机看不到的用量（网页版、没同步的电脑）会涨额度但没有 token，1% 会显得变少。所以界面只说观察到的变化，不说是厂商改了额度。

## 十五、导出 CSV

2026-12-25 加入，Mac 和 Windows 都已实现，写出的内容相同。用量页时间范围旁边的按钮，导出**页面上正在看的内容**：同样的时间范围、电脑和项目。代码在 `UsageExport.swift` 和 `UsageReader.export`；两端共用的样例在 `Tests/Fixtures/export/usage.json`。

每天、每台电脑、每个来源、每种模型、每个项目一行，分天和去重与界面相同，所以加起来等于界面上的合计。按日期、电脑、来源、模型、项目排。

| 列 | 内容 |
| --- | --- |
| 日期 | `2026-12-25`，按统计时区 |
| 电脑 | 设备页里的名字；有重名的，后面加设备 ID 的前 4 位 |
| 来源 | 和界面上一样 |
| 模型 | 日志里的原文，没有就留空 |
| 项目 | 短名，不是路径。没有写目录的、别的电脑的留空（同步不传项目） |
| 输入、输出、缓存读、缓存写 | 整数，不加千位分隔 |
| 折算费用、币种 | 美元，6 位小数，`USD`。没有价格的两列都留空，不写 0；免费的模型写 `0.000000` |

- **格式**：UTF-8 带 BOM（Excel 直接打开中文不乱码），逗号分隔，CRLF 换行；含逗号、引号、换行的字段加引号。表头按界面语言写。
- **公式**：电脑、来源、模型、项目以 `=`、`+`、`-`、`@` 开头时，前面加一个 `'`，免得被表格软件当成公式执行。
- **不写进文件的**：完整路径、账号、邮箱。界面上要写出整条路径才分得清的两个项目（例如 `/tmp/x` 和 `/private/tmp/x`），导出时写成 `x (1)`、`x (2)`，按路径排序编号。
- 在用逗号当小数点的系统语言里（德语、法语等），Excel 直接双击打开会把一行当成一格，要用“数据 → 从文本/CSV”导入。

## 十六、Copilot CLI、Kimi Code

2026-12-26 加入，两端都已实现。两家的规则和前三家相同：增量续读、按请求 ID 去重、原日志删掉后统计保留。格式的依据分别写在下面。

| | Copilot CLI | Kimi Code |
|---|---|---|
| 位置 | `~/.copilot`（设置了 `COPILOT_HOME` 就用它）下的 `session-state/<会话>/events.jsonl`，只看这一层 | `~/.kimi-code`（或 `KIMI_CODE_HOME`）下的 `sessions/<工作区>/<会话>/agents/<代理>/wire.jsonl`，含子代理 |
| 日志标识 | 会话目录名 | 相对 `sessions` 的路径，去掉文件名 |
| 一条请求 | `session.usage_record`，每次模型调用一条 | `usage.record`，每次模型调用一条，三种 `usageScope` 都算 |
| 请求 ID | `accounting` 的 `sourceSessionId` 和 `sequence` 合起来取哈希，算法见协议第一节；没有 `accounting` 的用这一行的 `id` | 日志里没有编号，用毫秒时间加四项用量，见协议第一节 |
| 时间 | 行的 `timestamp` | 行的 `time` |
| 模型 | `usage.model` | 用量记录里是用户配置的名字，换成真正的型号，见下；认不出就去掉 `kimi-code/` 前缀，保留原名 |
| 项目 | 最近一条 `session.start`、`session.resume` 的 `context.cwd`，或 `session.context_changed` 的 `cwd`；续读时记在 `resume_state` 里 | 会话 `state.json` 的 `cwd`，旧版是 `workDir` |
| 输入 | `inputTokens` 减去缓存读和缓存写 | `inputOther`，本来就不含缓存 |
| 输出 | `outputTokens`，已含 `reasoningTokens` | `output` |
| 缓存读、写 | `cacheReadTokens`、`cacheWriteTokens` | `inputCacheRead`、`inputCacheCreation` |

缓存写都归 5 分钟档，日志不分档。

### Copilot CLI

- **依据**：Copilot CLI 不开源。用量字段和 `accounting` 取自官方 `@github/copilot-sdk` 1.0.34 的 `AssistantUsageData`、`UsageAccountingIdentity`；`session.usage_record` 这个事件名没有写在 SDK 的公开类型里，取自 ccusage（它读的是 CLI 内嵌的 schema）和 Tokscale，两者一致。
- **输入包含缓存**：官方 SDK 文档（`docs/features/usage-and-billing.md`）写明 `inputTokens` 已含 `cacheReadTokens` 和 `cacheWriteTokens`，没走缓存的部分要减出来。
- **旧会话不统计**：`session.shutdown`、`session.usage_checkpoint` 是累计值，分不出每次请求，也包含已经逐条记过的，一律不读。
- **不会和 Claude Code 重复**：Copilot CLI 自己调用模型，不启动 Claude Code，也不写 `~/.claude/projects`。
- **价格**用同一份标准 API 价格表。Copilot 把 Claude 的版本写成小数、长上下文版加 `-1m`（`claude-opus-4.6-1m`），查价时归一。GitHub 公布的单价和它基本相同，个别型号有出入（例如 GPT-5.6 Sol 更便宜），所以仍然只是折算，不是 AI Credits 账单。MAI Code 显示“未定价”。

### Kimi Code

- **依据**：官方仓库 `MoonshotAI/kimi-code` 的源码，2026-12-26 的 `ad2b0fa`，并对照了 2026-07-08 的 `b89fc1a`；2.4.1 到 2.10.2 各版本写出的日志样本在官方仓库的 `packages/testkit/corpus`。旧的 Python 版 `kimi-cli`（`~/.kimi`）已归档，不读。
- **`usageScope` 不是“每轮”和“会话累计”之分**：`turn` 是一轮对话里的请求，`session` 是压缩上下文、自动审查这类单独的请求，`prediction` 是预测下一句。每条都只记这一次的用量，官方自己也是把三种直接相加（`usageAgentModel.ts`）。ccusage、Tokscale 只算 `turn`，它们的数字会比这里少压缩上下文的那部分。
- **去重**：`messageId` 只在旧的 `kimi-cli` 格式里有，新格式的 `usage.record` 没有任何编号。分叉会话时，记录连同毫秒时间原样抄到新会话，所以时间加四项用量相同就是同一次。两次请求在同一毫秒结束、四项用量又完全相同才会少算一次。
- **别名换成型号**：用户可以给型号另起名字（官方文档的例子是 `k3-max`），`usage.record` 记的是这个名字。型号从两处认：旧版写在请求之前的 `llm.request`（`modelAlias` 对应 `model`）；2.10 起写在用量之后的 `context.append_loop_event` 里 `step.end` 的 `model`，它的用量和刚才那条 `usage.record` 完全相同才算同一次。两条可能不在同一轮读到，所以最近一条对话用量记在续读状态里，认出后按同一个请求 ID 改型号。压缩上下文、预测下一句没有 `step.end`，沿用这份日志里已经认出的。别名中途改指别的型号，以前的用量不变。2.6 到 2.9 两处都没有，保留原名。不读 `config.toml`，里面有 key。
- **不重复计**：`step.end` 里的用量只用来对上请求，不另算一次。
- **不会和 Claude Code 重复**：Kimi Code 自己调用模型，不启动 Claude Code，也不写它的日志；从 Claude Code 导入时明确不导会话。反过来，在 Claude Code 里接 Kimi 的模型只记在 Claude Code 的日志里。
- **价格**：型号 ID 按[官方型号表](https://www.kimi.com/help/kimi-code/models)对应到公开 API 的价格：`k3.1-pro`、`k3.1-pro-highspeed`、`k3`、`k3-256k`（公开价不分上下文长短）、`kimi-for-coding-highspeed`（K2.7 Code Highspeed）。`kimi-for-coding` 是 K2.8 Preview，没有公开价，显示“未定价”。
- **关联额度**：默认关联到 Kimi 套餐，规则见第十八节。

### Windows 版

- 位置是 `%USERPROFILE%\.copilot`、`%USERPROFILE%\.kimi-code`，同样支持 `COPILOT_HOME`、`KIMI_CODE_HOME`。WSL 里的是另外的来源（`copilot@发行版/用户`、`kimi@发行版/用户`），只看默认目录。
- 日志标识里的 `\` 换成 `/`，和 Claude 的一样。
- Kimi Code 随时会改写 `state.json`。读的时候允许它写和改名；正好读到写了一半的，这份日志记为失败，下轮重读。

## 十七、OpenCode

2026-12-26 加入，Mac 和 Windows 都已实现。依据是官方仓库 `sst/opencode` 2026-12-26 的 `7494995`（v2.6 之后），1.x 对照了 v1.0.100 到 v1.17.0。

| | OpenCode |
|---|---|
| 位置 | `~/.local/share/opencode/opencode.db`（设置了 `XDG_DATA_HOME` 就在它下面），所有会话在一个库里 |
| 日志标识 | 整个库算一份日志，`opencode.db` |
| 一条请求 | 2.x：`session_message` 里写完的 `assistant`，和压缩上下文的 `compaction`；1.x：`message` 里 `role` 是 `assistant` 的 |
| 请求 ID | 创建时间加四项用量，见协议第一节 |
| 时间 | 行的 `time_created`，毫秒 |
| 模型 | `model.id`；1.x 是 `modelID` |
| 项目 | 会话的 `directory`；在 OpenCode 数据目录的 `worktree/` 下的是它自己建的工作树，算进所属项目 |
| 输入 | `tokens.input`，不含缓存 |
| 输出 | `tokens.output` 加 `tokens.reasoning`；1.x 有例外，见下 |
| 缓存读、写 | `tokens.cache.read`、`tokens.cache.write`，写都归 5 分钟档 |

- **只读用量**：用 SQLite 的 JSON 函数在库里取出用量、模型、供应商和时间，对话内容不读进来。不碰存登录信息的表。
- **只读改过的行**：每行有 `time_updated`，续读状态里记着读到过的最大值，下次从它开始（含等于它的）。关着的库看主文件有没有变；开着时新内容先写进 `-wal`，看 `-wal` 有没有变，都没变就不打开。电脑时间往回调过的话，那段时间改的行可能漏掉，手动重新扫描会从头读。
- **只增不减**：用户删掉会话、回退几轮，OpenCode 会真的删掉那些行，但用量已经花掉了，所以读取结果只追加，重新扫描也不删旧的。
- **分叉**：2.x 和 1.x 分叉都把历史抄到新会话，消息换新编号，创建时间和用量不变，所以用这两样当请求 ID，不靠分叉标记：1.x 没有标记，原会话删掉后标记也对不上。两次请求在同一毫秒开始、四项用量又完全相同才会少算一次。
- **和 Claude Code 不重复**：供应商是 `claude-agent` 的对话，由 OpenCode 启动 Claude Code 完成，官方代码固定让它保存会话记录，所以已经在 Claude Code 的日志里，这里跳过；那边的数字也更准，OpenCode 只记最后一次调用的输入。它的压缩上下文不保存那边的记录，在这里算。OpenCode 里给 Claude 另设了目录的，要把那个目录加成用量来源才看得到。其他供应商都是 OpenCode 自己发请求，不写别家的日志。
- **推理 token**：2.x 和 1.3.16 起的 1.x，`output` 不含推理；1.3.15 及以前含（官方提交 `280eb16e77`）。1.x 的 `tokens.total` 是厂商给的总数：比各项加上推理少，就是含的。没有总数的按 1.3.16 的发布时间（2026-04-06T03:45:09Z）分界，发布后仍在用旧版的会多算一次推理。升级到 2.x 时编号不变、旧表还在，但 `total` 丢了，所以两张表都有的以旧表为准。
- **读不到的**：有些用量只加进会话总数，消息里没有明细，也就没有型号和时间，不统计：生成标题、代码里调用模型，以及后台提前做的压缩已经收费、结果却没被采用的。所以会话总数会比各条消息的合计多，多出的部分分不清是哪一种。流中断后在同一条消息上重试的，只留最后一次。1.2 以前存成 JSON 文件的，升级时 OpenCode 自己会搬进库里，这里不读。只读 `opencode.db`，`OPENCODE_DB` 指定的位置和开发版的 `opencode-*.db` 不读。
- **已知限制**：
  - 有推理、有总数的 1.x 记录升级到 2.x 后再分叉，副本丢了 `total`，旧表里也没有它，只能按时间判断。和原件按总数判断的结果不同时，两者的请求 ID 对不上，会重复算一次：发布前的记录里，厂商给的输出本来就不含推理的；发布后仍用旧版写的。没有可靠办法认出来。
  - 压缩的结果格式不符时会重试，库里只有几次的合计。按一次请求计价，合计跨过长上下文的分档（例如 20 万）时会误按高档算。
  - 库被换成另一个（从备份恢复、改了 `XDG_DATA_HOME`）时，仍从上次读到的时间往后读，新库里更早的记录要手动重新扫描才会补上。
- **关联到订阅**：一个库里有多家的模型，关联后只算属于那家的，规则见第十八节。Codex 订阅只算 `gpt-`、`codex` 开头和 `o3` 这类型号；在 Codex 里用别家或自己起名的型号，只计入用量页，不计入 Codex 订阅。
- **价格**：不用 OpenCode 记的 `cost`。它按 models.dev 目录算，或者照抄供应商报的数，套餐里常是 0。这里仍按型号查标准 API 价，去掉 `anthropic/`、`ccs-claude-zhipu--` 这类前缀，和认归属用同一个办法（第十八节）；末尾的渠道名 `-aliyun`（阿里云）、`-hs`（火山引擎）也去掉，按原型号的标准价算。2026-12-26 补了 xAI 官方价的 Grok。查不到的显示“未定价”：用户自己起名的型号、带短日期后缀的（`deepseek-v4.1-flash-1017-aliyun`，官方没有列这一版的价格）、带 `-free` 后缀的、Bedrock 的长型号名，以及 Qwen（官方价按地域和时段不同，日志里分不出来）、Mistral 等没有录入的厂商。

### Windows 版

- 位置是 `%USERPROFILE%\.local\share\opencode\opencode.db`，设置了 `XDG_DATA_HOME` 就在它下面，可以用 `opencode debug paths` 查看。WSL 里的是另外的来源（`opencode@发行版/用户`），只看默认目录。
- 库里的目录写成正斜杠（`C:/Users/…`），WSL 里的是 Linux 路径；判断是不是 OpenCode 自己建的工作树时按这两种写法比较。
- 2.x 的命令跑完后，后台进程还会开着库几分钟，所以经常读到正在使用的库。`-wal` 的修改时间在 NTFS 上可靠：每隔 20 毫秒以上写一次，200 次里大小没变的有 152 次，修改时间每次都变，所以和 Mac 一样比签名。
- 只读连接不影响 OpenCode：读的时候它照常写入，合并 `-wal` 只会晚一点；它退出或被强行结束后，读完也不动它的数据。
- WSL 里的库只在关着时读。开着时隔着网络共享打不开（`database is locked`），本轮跳过并提示，关掉后再读。

## 十八、哪些用量算进哪个订阅

2026-12-28 改。同一家的模型可以接进不同的工具里用，所以按“用了谁的模型”归属，不按“用了哪个工具”。代码在 `UsageLink.swift`（Windows 版在 `QuotaTrend.cs` 的 `UsageLink`，规则相同），详情页的用量卡片、每日变化、“1% ≈ Token”和各台电脑的占比都用它。

一条用量算进某个订阅，要同时满足：它所在的用量来源关联到了这个订阅，它的模型属于这家，而且渠道对得上（目前只有 OpenCode 的日志写了渠道）。

### 没选过关联时的默认值

Antigravity CLI、Copilot CLI 花的是自己的额度，它们的日志只能关联给 Antigravity、GitHub Copilot 订阅；这两种订阅也只能关联自己的日志。编辑框只列能选的来源，配置里不能选的不生效。

| 订阅 | 默认关联 |
| --- | --- |
| Claude、Codex | 自己登录目录里的日志 |
| Antigravity、GitHub Copilot | Antigravity CLI、Copilot CLI 的日志（Windows 版包括 WSL 里的），里面哪家的模型都算，因为花的都是它自己的额度 |
| 填 key 的：GLM、Kimi、MiniMax、DeepSeek、xAI、Mistral、阶跃、小米 MiMo、Sakana | 除 Antigravity CLI、Copilot CLI 以外的全部来源，再按模型挑 |
| Kimi 开放平台 | 同上，另外不含 Kimi Code：它登录的是套餐 |

在编辑框里勾选过的，以勾选的为准；没动过就不保存，以后新加的用量来源会自动关联。

### 不重复计算

同一系列的两个订阅（两个 GLM，或者 Kimi 套餐和 Kimi 开放平台）不能关联同一个来源：用户选过的优先，其次按添加顺序给默认值。例外是 OpenCode：都没选过时，Kimi 套餐和开放平台可以都默认关联它，渠道分得开。不同系列之间互不影响。默认关联的可以被用户改选给另一个订阅，选过的要先在原来那边取消。

### 怎么认模型

先转成小写，去掉最后一个 `/` 或 `--` 以前的部分：转发工具会写成 `z-ai/glm-5.4`、`ccs-claude-zhipu--glm-5.3[1M]`。然后只看开头，所以 `[1M]`、`-aliyun` 这类后缀不影响。

| 厂商 | 开头 | 依据 |
| --- | --- | --- |
| Claude | `claude-` | 官方价格页 |
| Codex | `gpt-`、`codex`、`o` 加数字 | 官方价格页；`codex-auto-review` 见 Codex 日志 |
| GLM | `glm-` | docs.z.ai 价格页 |
| Kimi、Kimi 开放平台 | `kimi`、`k` 加数字、`moonshot-` | 官方型号表；`k3.1-pro` 是 Kimi Code 里的写法 |
| MiniMax | `minimax-` | 官方价格页 |
| DeepSeek | `deepseek-` | 官方价格页 |
| xAI | `grok-` | docs.x.ai 型号页 |
| Mistral | `mistral-`、`mixtral-`、`ministral-`、`magistral-`、`codestral-`、`devstral-`、`pixtral-`、`voxtral-`，前面可以有 `open-`、`labs-` | docs.mistral.ai/models |
| 阶跃 | `step-` 加数字 | 第三方配置指南里的 `step-3.5-flash`，没找到官方型号表 |
| 小米 MiMo | `mimo-` | mimo.mi.com 更新记录 |
| Sakana | `fugu`、`sakana-` | 第三方指南，没找到官方型号表 |

Copilot 的用量只对应高级请求（AI Credits）那份额度，不对应聊天和代码补全。Mistral 的 Vibe Code 和 API 各有一份额度，从日志分不出花的是哪份，所以只算整个订阅的用量，不估算“1%”。

### 不自动归属的

- **转接别家模型的**：OpenRouter、阿里云百炼、火山方舟、Qwen Cloud、Ollama Cloud、OpenCode Go。从模型名看不出是谁付的钱；在 OpenCode 里用的能从渠道看出来，不算进别家的订阅。
- **Anthropic API、OpenAI API 的花费**：和 Claude、Codex 订阅用的是同一批模型，从日志分不出用的是登录还是 key。
- **Grok CLI、Grok Build**：读的是工具登录的额度，而它们的日志这里不读。
- **Qwen 的模型**：百炼和 Qwen Cloud 都卖，只看名字分不出是哪个。

### 渠道（只有 OpenCode）

OpenCode 的每条消息都写了供应商（`model.providerID`，1.x 是 `providerID`）。同一个 `glm-5.4` 可以直连智谱，也可以经 OpenRouter，花的是两家的钱，所以渠道优先于模型名。

| 日志里的供应商 | 存成 | 算不算进模型所属的订阅 |
| --- | --- | --- |
| 厂商自己的，例如 `zai`、`zai-coding-plan`、`zhipuai` | 厂商代号 `glm` | 只算进这家的订阅 |
| 转接平台，例如 `openrouter`、`opencode-go`、`vercel` | `other` | 不算 |
| 不认识的（用户自己起的名字），或者没有 | 空 | 不算，写明有多少看不出渠道。用户在这个订阅里**明确选了** OpenCode 时算进来，同样写明有多少 |

- 完整的对应表在 `Tests/Fixtures/usage/channels.json` 的 `codes`，两端共用；编号来自 models.dev，它是 OpenCode 内置的供应商表。
- **只存代号**：用户自己起的供应商名里可能有公司名、代理地址，原文不存、不同步、不写日志。
- 明确选过 = 在编辑框里动过关联（`usageSourceIDs` 不为空）。默认关联的不算。明确选了也不会把转接的算进来。
- 用量页的总量、按模型、按项目和导出都不看渠道，不变。
- 认不出的情况：用户给内置的供应商换了请求地址（`options.baseURL`），日志里仍是原来的编号，会当成直连；按量付费的 key 和套餐是同一家，日志里 `zai` 和 `zai-coding-plan` 都算 `glm`。
- 其他工具不写渠道，照旧只看模型。

### 多台电脑

每台电脑先定好自己的关联，编号随 `links` 同步；是不是用户明确选的，另有可选的 `linksChosen`。渠道和用量一起同步（协议第四节的 `usageDetails`）。对方是还没有渠道的版本时，它的 OpenCode 用量都是“看不出渠道”，等它升级重读后自动补上；同一请求几台都有时，哪份写了渠道就按哪份的。对方是旧版时，它的 GLM、DeepSeek 等订阅没有默认关联，那台电脑上的这部分要等它升级后才算进来，不会重复计算。

## 十九、缓存命中率和输出速度

2026-12-30 加入，显示在用量页的 Token 构成下面和订阅详情的用量卡片里；悬停在一个模型上看它自己的。代码在 `UsageEfficiency.swift`、`UsageTotals`。

| | 怎么算 | 什么时候写“—” |
| --- | --- | --- |
| 缓存命中率 | 缓存读 ÷（输入 + 缓存读 + 缓存写）。输出不在分母里 | 缓存读、写都是 0：日志分不出是没命中，还是不支持、没上报缓存。写了却没读到是真的 0% |
| 输出速度 | 有生成耗时的请求，输出 token 合计 ÷ 生成耗时合计 | 一条有耗时的都没有 |

- **先合计再相除**，不是各次速度的平均：短回答不能把长回答的速度拉高。跨天、跨工具、跨电脑也这样合计。
- **生成耗时** = 从收到第一个输出 token 到收完，不含等第一个 token、执行工具的时间，存在 `generation_ms`，按刻钟的合计里存 `timed_output`、`generation_ms`。
- **覆盖率**：下面写明有耗时的输出占全部输出多少，没有耗时的不进分子，也不进分母。
- 命中率写一位小数，不进位，没有全部命中不写 100%。
- 不用 TPM、两次请求的间隔、一轮对话或会话的时长代替。导出的 CSV 不加这两项。

各工具的日志能给什么（2026-12-30 查官方源码）：

| 工具 | 生成耗时 | 依据 |
| --- | --- | --- |
| OpenCode 2.x | `time.streamed` − `time.firstToken` | `sst/opencode` `736689f2` 的 `session-message.ts`、`message-updater.ts`；1.x 的 `message` 表没有 |
| Kimi Code | `step.end` 的 `llmStreamDurationMs`；压缩上下文、预测下一句没有 | `MoonshotAI/kimi-code` `b1ca242` 的 `llm/generate.ts`。不用 `llmServerDecodeMs`：它扣掉了本机处理的时间，会偏快 |
| Copilot CLI | `duration` − `outputTtftMs`，两项都有才算 | SDK 1.0.34 的类型定义。CLI 1.0.129 有没有把它们写进日志没有证实，没写就是没有耗时 |
| Codex | 没有。只有整轮的 `duration_ms`、`time_to_first_token_ms`，中间含多次请求和执行工具 | Codex 源码 |
| Claude Code、Antigravity CLI | 没有找到 | 日志里没有写明是生成耗时的字段 |

下面这些有耗时也不算：

- **推理没有发回来，或者只发了摘要**：推理 token 是在第一个输出之前生成的，却计在输出里，除下来会虚高。OpenCode 按它自己的办法判断：发回来的推理文字，每个推理 token 不到一个字符；长度在库里算，内容不读出来。Copilot 看不出发没发回来，有推理就不算。Kimi Code 不写推理 token 数，分不出来，它接别家隐藏推理的模型时会偏快。
- **每秒超过 3000 token**：攒好了一次发过来的，不是边生成边传。上限和 OpenCode 自己用的一样。
- 耗时不到 1 毫秒，或者是负数。
