# 本机用量：Claude Code、Codex、agy 接入 SQLite

日期：2026-12-21。状态：已实现。

## 一、核心思路

**每份日志各存各的结果，查询时再按请求 ID 去重。**

- 重读一份日志，就是替换这份日志的结果，不影响别的日志。
- 日志被清理后，它的结果原样保留。
- 去重只看库里的内容，与读取顺序无关。

## 二、表结构

`~/Library/Application Support/PulseBar/usage.sqlite`，与额度历史库分开。

```sql
CREATE TABLE usage_events (
  source         TEXT NOT NULL,     -- claude | codex | agy，或自定义来源的 UUID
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

- `log_id`：Codex 用去掉 `.jsonl`、`.jsonl.zst` 的文件名，压缩和归档后不变；Claude 用相对 `projects` 的路径；agy 用数据库文件名。
- **跨日志去重**：同一 `(source, event_id)` 选 token 总数最大的一行，相同则按 `log_id` 排序取第一行。
- **同一日志内**同一 ID 有多行：用量取最后一行，时间取第一行。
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
- **Codex 模型信息晚到**：少数用量写在 `turn_context` 之前，直接归类会归错模型。先暂记为上一个模型，`offset` 停在这条之前，下轮重读更正。
- Codex 不用 `token_count` 兜底：没见过只含它的日志。
- agy 生成记录里的重试（#17）没有独有 ID，不读。另有少量重试没有 ID，无法判断是否重复，不计。
- 只读元数据和用量，不读 agy 对话正文，不联网，不碰登录令牌。

### agy 打开方式

| 附属文件 | 处理 |
|---|---|
| `-wal`、`-shm` 都没有 | `immutable=1`；读完复核签名，变了就丢弃，下轮重读 |
| 两者都有 | 普通只读，一个读事务内读完；每轮都重读，不靠签名跳过 |
| 只有 `-wal` | 本轮跳过（普通只读会在 agy 目录新建 `-shm`，已复现） |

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
- `UsageScanner`：找出变化的日志并调度读取；`ClaudeLogReader`、`CodexLogReader`、`AgyLogReader` 各读一家。
- `UsageStore`：建表、写入；`UsageRollup`：按刻钟的中间合计；`UsageReader`（在 `Sync/UsageFleet.swift`）：更新合计、去重、按范围和时间查询；`UsageSummary`：按日期汇总，供用量页、TODAY 和热力图使用。
- `UsageRates`：近 24 小时的 RPM、TPM，读这段时间的明细。
- `UsagePricing`：内置的标准 API 价格表。按系列维护（Claude、GPT、Gemini、GLM），官方在售的通用型号都列上，不只列用过的。没有价格的模型显示“未定价”，总额注明只含已定价部分。
- 外部依赖只有 `facebook/zstd`，用来解压 Codex 的 `.jsonl.zst`。

## 六、验收

先复制一份日志作固定样本，agy 只复制没有 `-wal` 的库。

1. 与独立脚本逐条比对：`(source, event_id)` 集合及每个字段完全一致。
2. Claude、Codex 与固定版本的 ccusage 比对，输入、输出、缓存读、缓存写分别误差不超过 1%，差异解释到具体请求。
3. 首次全扫、打乱顺序、分段续读、中途杀进程再恢复，四种方式的查询结果逐条一致。
4. 每个场景一个测试，先确认去掉对应处理后会失败：续聊、分叉副本残缺且原件已删、压缩后继续、截断重写、扫描时追加、半行、模型信息晚到、解析升级后撤销旧记录、`.zst` 不完整后恢复、agy 三种附属文件状态、跨本地午夜。
5. 首次建库 60 秒内，无变化的一轮 200 毫秒内。
6. 扫描前后三家目录没有因 PulseBar 新增文件。

### 验收结果（2026-12-21，真实日志副本约 3 GB，release 构建）

| 项 | 结果 |
|---|---|
| 1. 与独立脚本逐条逐字段比对 | 三家共十万余次请求，零差异 |
| 2. 与 ccusage 20.1.4 比对 | Codex 四项 token 完全一致；Claude 只差 1 条只有缓存明细的请求（ccusage 漏计）。另有几条“模型信息晚到”的请求，ccusage 归错了模型 |
| 3. 分三段续读、扫描中途 `kill -9` 两次 | 与独立脚本结果零差异 |
| 4. 场景测试 | 19 个；逐个去掉 17 处关键处理，都有测试失败 |
| 5. 首次建库、无变化的一轮 | 2.3 秒、9 毫秒 |
| 6. 日志目录新增文件 | 0 个 |

## 七、自定义来源

用户在配置页添加另一个 Claude Code 数据目录（例如用 `CLAUDE_CONFIG_DIR` 另设的 `~/.glm-claude`），它就是一个独立来源，与内置三个并列。不自动发现，也不并入 Claude Code。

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

## 十、这期不做

Claude advisor 子调用、Claude 桌面版日志、agy 的 IDE 和第三方宿主目录、按项目查看的界面、其他厂商。

## 十一、按刻钟的中间合计

2026-12-24 加入。之前每次打开面板都把 18 周的明细全部读一遍再去重，百万条时一次要 2.3 秒，打开了同步还会占 650 MB 内存。

**每个来源、每一刻钟（UTC）、每种模型、每个项目存一行合计**，放在 `usage_quarters` 里，和明细同一个库；别的机器的放在 `devices.sqlite` 的同名表里。读的时候只读合计。

- **为什么是一刻钟**：现行时区和夏令时的偏移都是 15 分钟的整数倍（+5:30、+5:45、+12:45，豪勋爵岛的夏令时只差 30 分钟），任何时区的零点都落在刻钟边上。按本地日存，换时区就全部作废；按 UTC 整点存，在 +5:30、+5:45 会算错日界。测试对系统认识的全部时区核对了 2024–2028 年的每个零点。
- **怎么保证和明细一致**：`usage_events` 的增、改、删由触发器把所在的刻钟登记到 `usage_dirty`，和明细在同一个事务里；同一请求在别的日志里的那一份所在的刻钟也一起登记，因为可能改由它计入。每次读之前，把登记过的刻钟从明细**整个重算**，不做加减，所以不会越差越多。
- **费用**逐条请求算好再合计：长上下文加价看单次请求，不能从合计的 token 反推。库里记着按哪份价格表算的（`usage_rollup.version`，含价格表的指纹），价格一变就全部重算。改计价公式、模型名归一、项目归法或表结构时，把 `UsageRollup.version` 加一。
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

设置 → 通用 → 时区，默认跟随系统，也可以指定一个 IANA 时区；存在偏好设置的 `pb.timeZone`，没有这一项就是跟随系统，系统不认识的名称也按跟随系统处理。

- 今日、每日趋势、热力图、各期历史的日期、图上的钟点，都用 `AppState.calendar` 这一个日历；界面里从 `@Environment(\.calendar)` 取，不要用 `Calendar.current`。
- 换了时区，或者跟随系统时系统换了时区，马上从中间合计重新分天，不用重新扫描。
- 一天从当地零点到下一个零点，夏令时切换日是 23、25 小时（豪勋爵岛是 24.5 小时）。
- 额度的重置时间是绝对时刻，倒计时不受影响。别的机器的用量按正在看的这台的时区分天。
