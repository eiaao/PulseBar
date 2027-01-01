# 用命令行读取额度快照

[English](quota-cli.md) · 本阶段提供 macOS 版。Windows 命令尚未交付。两端共用[验收样例](../Tests/Fixtures/quota-cli)。

## 接入

1. 把 PulseBar.app 放到长期使用的位置。进入“配置 → 关于与更新 → 给脚本用的数据”，打开**写出 status.json**。默认关闭。关闭时只尝试删除能确认归属的快照。旧版已经开启的用户保留原有导出范围，关闭再开启才会加入余额和积分。
2. 点击**注册命令**。应用在 `~/.local/bin/pulsebar` 创建用户级符号链接。如果 PATH 中没有 `~/.local/bin`，直接运行 `~/.local/bin/pulsebar quota`。应用不会修改 PATH、shell 配置或覆盖已有命令。遇到同名文件会提示冲突。
3. **撤销注册**只删除指向当前应用的链接。原地升级整个应用后，链接指向新版。移动或删除应用前先撤销注册。导出开关与命令注册相互独立。

```sh
pulsebar --version
pulsebar --help
pulsebar quota --help
pulsebar quota
pulsebar quota codex
pulsebar quota codex --text
pulsebar quota claude --text
pulsebar quota deepseek
pulsebar quota --json
pulsebar quota codex --json
```

**Agent 优先使用 `--text` 节省 token**，程序按字段解析请用 `--json`。默认视图按服务和匿名编号分组，文件年龄和每条读数的年龄分别显示。窄屏优先按完整字段换行。管道、`NO_COLOR` 和 `TERM=dumb` 使用纯文本。

```text
PulseBar quota  ok  snapshot 5s ago

Codex #1  10.25 credits  read 38s ago  on this machine
  5h    86% left  reset in 4h32m
  week  55% left  reset in 5d12h

Claude #1  read 38s ago  on windows-7c2e1f
  5h    91% left  reset in 2h10m
  week  62% left  reset in 4d2h

DeepSeek #1  read 38s ago  on this machine
  Total      63.42 CNY
  Topped Up  60 CNY
  Granted    3.42 CNY
  Total      0.125 USD
  Granted    0.07 USD
```

同一份读数加上 `--text` 后，每条订阅占一行短英文。

```text
codex-1 left 5h=86% reset=4h32m week=55% reset=5d12h credits=10.25 age=38s machine=local
claude-1 left 5h=91% reset=2h10m week=62% reset=4d2h age=38s machine=windows-7c2e1f
deepseek-1 total=63.42 CNY topped_up=60 CNY granted=3.42 CNY total=0.125 USD granted=0.07 USD age=38s machine=local
```

`left` 统一指这一行各窗口的剩余百分比。`reset` 和 `expires` 分别是前一项的重置和到期倒计时，已过时间分别写为 `reset=passed` 和 `expired`。`age` 是距上次读到数据的时长。只有非 ok 状态才标注，例如 `codex-1 error=network 5h=error reset=2m0s credits=error age=38s machine=local` 隐藏了两个失效数值。

**读数来自哪台电脑**写在 `machine`。`local` 是写出快照的这台，`windows-7c2e1f` 这样的是配对的另一台，在“配置 → 设备”的列表里能对上名字。它管这一行的全部数值和错误，与订阅编号、卡片顺序无关。只有积分另读自别处时，积分后面单独写来源。

```text
Codex #1  45.75 credits  (3m0s ago on this machine)  windows read 30s ago
  on windows-7c2e1f
  week  53% left  reset in 3d4h

codex-1 left week=53% reset=3d4h credits=45.75 credits_age=3m0s credits_machine=local age=30s machine=windows-7c2e1f
```

**别名**可选，在“配置 → 设备”里给本机和每台配对设备分别设置。只存在这台电脑，不同步，也不会用电脑名代填。有别名时默认视图写 `on mf (this machine)`、`on mac-mini (mac-9abb8e)`，`--text` 在 `machine=` 和 `credits_machine=` 后另加 `machine_alias=` 和 `credits_machine_alias=`，原字段不变。只含文字、数字和 `-_.` 的别名直接写，其余放进双引号，其中的 `"` 和 `\` 前加 `\`。别名随时可改，程序请按 `id` 匹配。

```text
Codex #1  45.75 credits  (3m0s ago on mf)  windows read 30s ago
  on Mac mini (mac-9abb8e)
  week  53% left  reset in 3d4h

codex-1 left week=53% reset=3d4h credits=45.75 credits_age=3m0s credits_machine=local credits_machine_alias=mf age=30s machine=mac-9abb8e machine_alias="Mac mini"
```

**没看到积分或余额时**，`amount_scope` 表示当前导出范围排除了金额。确实想加入金额时，在设置里关闭再开启“写出 status.json”。`remote_amounts` 表示远端快照没有可导出的数值，本机也没有能采用的同账号金额。仅有展示文字或历史不能还原余额。Codex 还有窗口时显示 `partial=remote_amounts`，DeepSeek 没有其他数值时显示 `unknown=remote_amounts`，均退出 1。没有数值与 `credits=0` 含义不同。

命令只从已开启的 [status.json](status-file.md) 读取额度，不启动 GUI，不请求供应商，不联络应用，不读凭据、日志、数据库，不触发刷新，不提供 `--refresh`。Mac 默认文件为 `~/Library/Application Support/PulseBar/status.json`，演练包使用独立数据目录。隔离测试可用 `PULSEBAR_SUPPORT_DIR` 指定目录。应用以 `0600` 权限原子写入。应用退出后快照会变旧。若关闭时删除失败，文件仍可读。请恢复目录写权限，Mac 应用会在下次启动或数据变化时重试。应用只在本机偏好中记住上一次成功写出的文件标识和修改信息，跳过被替换、编辑的文件、符号链接和没有记录的旧版导出。如果无法确认清理，设置页会持续提示。点击**在访达中显示**核对文件，确认归属且不再需要后再手动删除。命令无法查开关，也无法撤回已复制的数据。

## 双端命令契约 v1

语法为 `pulsebar quota [provider] [--text | --json]`。帮助和版本无需快照。查询额度时按以下顺序检查。

1. 先校验完整参数。提供商只接受 ASCII `[a-z0-9]+`，和模式各最多一个，顺序可换。重复模式、`CODEX`、`new-service`、`--refresh` 均返回 2。
2. 打开普通快照文件，失败返回 3。筛选前校验所有来源，未匹配的来源有错也返回 4。根必须含版本 1、`writtenAt` 和 `sources` 数组。来源的 `id`、`provider` 是非空字符串，`name` 是字符串，`windows` 是数组。窗口的 `id`、`name` 是字符串，`remaining` 为 0–100 的整数。所读时间均为 0–253402300799 的整数 Unix 秒。可选字段可省略或为 null。有值时各标记是布尔值，`period`、`error` 和 `partialReason` 是字符串，`balances` 数组使用下表中的金额数值、种类和单位枚举。忽略 `today` 和多余字段。
3. 不在[提供商清单](../Tests/Fixtures/quota-cli/providers.json)中的代号先映射为 `other`，再精确匹配。`other` 会选中所有未知服务。`123` 和 `newservice` 语法合法，无匹配时返回 5。按导出顺序保留所有匹配卡片，包括失败项。按映射后的提供商各自从 1 编号，`codex-2` 在本次快照内有效，不能跨快照识别账号。

| 退出码 | 含义 | 输出 |
| --- | --- | --- |
| 0 | 全部有效、帮助或版本 | stdout |
| 1 | 结果有降级，检查各项状态 | stdout，结构与 0 相同 |
| 2 | 参数无效或格式冲突 | stderr 一行 |
| 3 | 文件缺失、关闭或不可读 | stderr 一行 |
| 4 | 内容损坏、字段非法或版本不支持 | stderr 一行 |
| 5 | 找不到匹配订阅，包括空列表 | stderr 一行 |

stdout 使用 UTF-8，末尾换行。[JSON 样例](../Tests/Fixtures/quota-cli/current.json)为阅读加了缩进，实际输出为单行紧凑对象。忽略新增字段。输出时间均为 UTC ISO 8601，精确到秒。未知标量显式写 `null`，没有条目时写空数组。

| 层级 | 字段 |
| --- | --- |
| 根对象 | `version` 固定 1，`asOf` 统一判定时钟，`writtenAt` 文件写入时间，`ageSeconds` 文件年龄，`status`、`subscriptions` |
| 订阅 | `id`、`provider`、`machine` 读数来源、`readAt`、`ageSeconds` 读取年龄、`status`、`error`、`windows`、`balances`，空项有明确原因时另有 `unknownReason` |
| 窗口 | `name`、`remainingPercent` 剩余整数百分比 0–100、`status`、`resetsAt`、`expiresAt` |
| 余额 | `kind` 为 `total`、`included`、`topped_up` 或 `granted`，`value` 为数值，`unit` 为 `USD`、`CNY`、`EUR` 或 `credits`，另有 `status`、`resetsAt`、`expiresAt`。与订阅不是同一次读数时另有 `readAt`，不是同一台电脑时另有 `machine` |
| `machine` | `id` 匿名标识，`local` 是否为写出快照的这台，设了别名时另有 `alias`，没设就省略。旧快照没有记录时订阅的 `machine` 为 `null`，文本写 `machine=unknown` |

### 判定顺序

- `machine` 跟着实际采用的读数走，不跟卡片归属走。远端胜出写远端。整条改用本机读数时写本机，哪怕远端更新。窗口用远端、积分用本机时，订阅写远端，积分项另写本机。谁都没读到时写所示错误的来源。同步协议不传数值金额，所以不会有“窗口用本机、金额用远端”。CLI 不猜缺失的来源。快照里的 `id` 不符合 `[a-z]+-[0-9a-f]{6}` 时返回 4，以免把设备名当标识输出。`alias` 须为 1–32 个 Unicode 标量，不含控制或格式字符（Cc、Cf）和换行（含 U+2028、U+2029），否则同样返回 4。
- 每份读数只使用自己来源的时间和失败状态。仅当满足此条件时才写根字段 `resultScoped: true`。保留原始百分比和重置时间。面板选卡和同步协议不变。
- Codex 和 DeepSeek 的获选远端快照不含结构化金额。仅当它未报错且并非明确不限额、导出已授权时，可用同卡同厂商、非空账号摘要相同的本机成功读数。选最近的成功读数，要求年龄在 0–1200 秒且有可导出金额，所有币种取自同一份快照。手动合卡不能替代账号匹配。默认整条采用本机的窗口、时间和备注。
- 若本机缺少远端仍有效的 Codex 窗口（按 ID 和周期核对），保留远端窗口及时间，积分单独使用 `localCredits.readAt` 判断时效。此时 JSON v1 的积分项另有 `readAt`，`--text` 用 `credits_age` 表示积分年龄，`age` 只指窗口。旧 Mac 无需升级。纯远端没有结构化金额可导出。
- 只取单项状态为 `ok` 的数值。最近刷新失败时为 `error`，屏蔽沿用的旧值。错误码只有 `auth`、`setup`、`limited`、`network`、`changed`、`other`。输出不复制错误原文、自由文本、来源 ID、密钥、路径、项目或账号信息。
- 缺少读取时间或时钟矛盾（`readAt > writtenAt` 或 `writtenAt > asOf`）时为 `unknown`。否则，`lastKnown: true`（离线结果）、读取超过 1200 秒，或已到重置、到期时间的单项为 `stale`。恰好 1200 秒仍在时限内。这些值都不显示。到期不意味着补满。文本的 `age` 是读取年龄，省略重置表示时间未知。倒计时从天、小时、分、秒中取最大的适用单位及其下一单位，舍去更小单位。
- 通过上述检查后，若 `resultScoped` 缺失或为假，即使旧 v1 写有 `partial: false` 也按 `unknown` 处理，等待新版应用再次导出。未知服务、`measured: false`、没有 `measured: true` 的 MiMo 0% 也按未知处理。阶跃积分桶、Qoder 窗口 ID 为 `plan` 或余额种类为 `included` 时，缺到期时间同样为未知。其余单项为 `ok`。非 ok 单项的数值写 null。
- 有可用值时，任一单项非 ok 或 `partial` 不为 false，订阅即为 `partial`。单项失效直接标在该项，如 `5h=stale`。来源级原因见下表。明确的来源错误始终使该订阅为 `error`，没有单项也一样。无可用值时按 `error`、`stale`、`unknown` 的顺序归纳，空项为 unknown。根对象按同一规则汇总，有 partial 订阅则为 partial。
- 窗口优先用 `period`，即使其值不识别。没有才用 `id`。只有显式周期能直接用无前导零的 `1h` 到 `23h`。两字段都接受以下映射。`5h/five_hour` 归为 `5h`，`weekly/week` 归为 `week`，`monthly/month` 归为 `month`，`daily/day` 归为 `day`，`plan/subscription` 归为 `plan`，`primary` 和 `secondary` 保留。其余归为 `window`。同一订阅内输出名重复时从 `-2` 起区分。
- 各额度池按顺序分别列出。仅导出已授权的剩余金额和积分，不从消费额、重置卡、显示文本或取整百分比推算。来源解析、扣减、单位换算、缓存、导出和命令全程用十进制。JSON 使用数值，文本使用不受地区影响的短十进制形式，保留 `86.21 CNY`、`0.125 USD` 等精度。旧缓存按实际存下来的数字读取，等正常刷新再更新，不推测原始精度。Agent 文本默认把 `total` 写为 `balance`，其余保留种类名，Codex 积分与 DeepSeek 见下文。用同一份 [Ollama 月套餐响应](../Tests/Fixtures/quota-cli/ollama.json) 验证升级。旧缓存仅有另购金额时保留 `topped_up=3.25 USD` 并标为 partial。同一响应若同时存有 `included=12.5 USD` 和另购金额则完整。旧开关未重新授权前两者均不导出。
- Codex 从用量响应读取 `credits.balance`，要求 `has_credits` 为真、`unlimited` 不为真且有明确数值。仅对有效的 Codex 积分总额（`kind=total`、`unit=credits`）做十进制四舍五入，最多两位小数，正数舍入到零时写 `<0.01`，真实零写 `0`。例如 JSON 仍为 `12345.2229399995`，默认 `12,345.22 credits`，Agent 文本 `credits=12345.22`。只有一笔有效且不带时间的积分总额时，默认放在订阅名旁。重置卡、显示文本和百分比都不能用来还原积分。
- DeepSeek 在提供者端按币种代码排序。每种币单列，先取原始 `total_balance`，再依次列出已知的 `topped_up_balance` 和 `granted_balance`，分别写为 `total`、`topped_up` 和 `granted`。总额已含充值和赠送，不再相加。保留真实 0，缺哪项就省略哪项。旧 v1 只有总额或只有分项时照实展示，不反推。花费统计继续按币种只计两项明细或只计总额。
- 每条已授权、已屏蔽失效值的订阅就是可编码的 v1 JSON 行。它的 `text(asOf:)` 和默认视图使用同一份读数及判定时刻。服务特有解析由各提供者负责，显示名称由 CLI 的 [Service](../Sources/PulseBarCLI/Service.swift) 提供。报告只负责筛选、编号与汇总，不调用提供者取数。

### 额度池和 partial 对照

默认和 `--text` 从同一份已脱敏读数生成标签。窗口顺序、JSON v1 的 `5h`、`week`、`week-2` 等键保持原样。不得按位置、重置时间或自由文本配对。

- Antigravity 只认 `gemini-5h` 与 `gemini-weekly`、`3p-5h` 与 `3p-weekly` 和 `gemini-argon-wtu-weekly` 对应的 Gemini、Claude pool、Argon。比如 `claude-pool-week=44%` 属于该 Antigravity 订阅。没有重置时间也可用。
- MiniMax 只用 ID 末尾的 `-5h` 或 `-weekly` 之前的部分认池。实际周期取 `period`，`-5h` 也可能是日额度。`MiniMax-M2.5`、`MiniMax-M3`、`MiniMax-M4`、`general` 用内置短名，其余非空且非占位的池按订阅内首次出现编号，如 `pool2-day`、`pool2-week`。这两家遇到无法认池的窗口时逐窗口编号，如 `w1-week`、`w2-week`。同名仍从 `-2` 起区分。

Claude、Antigravity、MiniMax 只导出窗口，远端胜出本身不降级。Codex 明确返回不限额时也没有应导出的积分数值。Claude 的 Extra usage 是消费记录，明确无重置卡资格也无需补数据。查询重置卡时缺少资格字段、未返回、被拒或待补查都保留降级。下列可选字符串 `partialReason` 只解释来源的 `partial=true`，不改变有效性或授权。Codex、DeepSeek 缺少全部单项时仍为 `unknown`，已识别的原因同时显示在 `unknown=` 和 JSON 的 `unknownReason`。多个原因给出一项，按表中顺序选择。

| `--text` 中 `partial=` 或 `unknown=` 后的标识 | 依据 |
| --- | --- |
| `remote_amounts` | 远端快照没有结构化金额，也没有可用的同账号本机读数，无法从此断言账号有余额 |
| `amount_scope` | 本机有金额，开关范围排除了金额 |
| `included`、`amount` | Ollama 月套餐金额缺失，或有金额未能导出 |
| `reset_credits`、`reset_expiry`、`note` | 重置卡读数缺失、重置卡到期时间读取失败、其他未导出的备注。仅按备注键判定 |
| `display` | 只有展示信息，没有对应数值 |
| `unspecified`、`unverified` | CLI 自行标注。前者表示原因缺失或不识别，后者表示快照没有完整性标志 |

## 双端验收

用 [merged-amounts.json](../Tests/Fixtures/quota-cli/merged-amounts.json) 验证同账号合卡。本机在 180 秒前读取并重载缓存，对端在 30 秒前读取并按原协议传输。金额已授权时，默认、`--text`、`--json` 均退出 0，时间取本机，Codex 周剩余 75%，两家金额按 `text` 和 `values` 顺序比较。旧授权排除金额，保留远端周剩余 53%，提示 `amount_scope`。仅远端提示 `remote_amounts`。两者均退出 1。另将本机 Codex 改成只有零积分的免费账户，保留远端周剩余 53%，积分与周窗口分别按 180、30 秒判定。

两端的 `pulsebar --help` 和 `pulsebar quota --help` 共用以下说明，均保留 Agent 优先用 `--text` 的建议。订阅上次成功读取和整份快照写入是两个时刻，窗口重置和套餐到期也要分开。

```text
Time fields
  age=38s          This subscription was last read successfully 38 seconds ago.
  reset=4h32m      This quota window resets in 4 hours 32 minutes.
  expires=2d0h     This plan or balance expires in 2 days.
  snapshot 5s ago  The status file was written 5 seconds ago.

Machine fields
  machine=local           This reading came from the machine that wrote the file.
  machine=windows-7c2e1f  It came from that paired machine. IDs are anonymous
                          and stable. Match them to names in Settings > Devices.
  machine_alias=mac-mini  Optional alias set there. Quoted if it has spaces.
```

输入沿用 v1，时间为 Unix 秒，无值省略。[快照扩展字段](status-file.md)均可选。Windows 后续使用独立目录内的控制台程序，避免与不区分大小写的 GUI `PulseBar.exe` 冲突。保留同一命令、用户级注册方式、快照语义和输出，读取 Windows 应用的状态目录，避免把 GUI 目录加入 PATH。

每个 `*.status.json` 统一在 Unix 秒 **1800000000** 时判定。JSON 解析后与同名 `*.json` 比较，Agent 文本与 `*.txt` 逐行比较。[machines](../Tests/Fixtures/quota-cli/machines.status.json) 覆盖本机、远端、合卡跨机和远端失败，[aliases](../Tests/Fixtures/quota-cli/aliases.status.json) 是同一份读数加上别名，其余样例没有 `machine`，用来验证旧快照。`current` 应返回 0，`machines`、`aliases`、`mixed`、`legacy`、`edges` 和 [clarity](../Tests/Fixtures/quota-cli/clarity.status.json) 应返回 1。核对 [clarity.txt](../Tests/Fixtures/quota-cli/clarity.txt) 的交错池顺序、单行原因和 32 列默认视图。[金额样例](../Tests/Fixtures/quota-cli/amounts.json) 中的 `humanCredits` 指默认积分显示，`expected` 仍比 JSON 原值。生产命令没有修改时钟的参数。

[merge.json](../Tests/Fixtures/quota-cli/merge.json) 用于导出前的合卡验收。打开同步，同一 Codex 账号的 A 在 150 秒前读到剩余 30%，B 在 75 秒前读到剩余 3%，均在 6000 秒后重置。同机时 A 的成员编号排第一。`a`、`b` 指定设备，`errorA/B` 指定之后的失败。每组都应选中 B。若 B 失败则屏蔽百分比并给出其错误，若 B 正常则保留 3%，来自远端时标为 partial。逐行核对 `status` 和 `exit`。

[amounts.json](../Tests/Fixtures/quota-cli/amounts.json) 用于金额和积分验收。`response` 及可选 `subscription` 是服务的原始 JSON 文本，直接解码，避免中间转为二进制浮点。重载缓存、授权导出余额后，按顺序将 JSON 数值以十进制与 `expected` 字符串比较，同时检查两种文本和退出码。若给出 `amountText`，逐字比较 Agent 文本中的金额字段序列。Ollama 另购与 OpenRouter 赠送必须各自满足 `value >= 0.07`。MiMo 有冻结金额备注，所以为 partial。隔离环境中构建后在仓库根目录执行以下检查。

```sh
swift test --filter 'QuotaCLITests|QuotaExportTests|QuotaResultTests|CLIRegistrationTests|StatusFileTests|QuotaExpiryTests|CodexParsing|DeepSeekParsing|deepSeekGivesEveryCurrencyAndPart'
python3 Scripts/test_quota_cli.py "$(swift build --show-bin-path)/PulseBarCLI"
```

给 Python 脚本追加 `--tokens` 可用本地 tiktoken 比较。tiktoken 0.14.0、`o200k_base` 实测，取 `current` 第一条订阅时文本 35、紧凑 JSON 178 tokens，减少 80.3%。取全部四条时分别为 117 和 509，减少 77.0%。两边都计末尾换行，JSON 键排序且保留外层对象。数字仅代表该样例与分词器。
