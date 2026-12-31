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
pulsebar quota claude --text
pulsebar quota --json
pulsebar quota codex --json
```

**Agent 优先使用 `--text` 节省 token**，每条匿名订阅一行短英文。程序按字段解析请用 `--json`。默认人读模式额外显示文件年龄，仅在交互终端使用进度条和颜色，设置 `NO_COLOR` 可以关闭两者。以下是筛选 Codex 后的文本示例。

```text
codex-1 5h=86% left (reset in 4h32m) week=55% left (reset in 5d12h) age=38s
codex-2 week=70% left (reset in 3d4h) balance=127.5 credits age=38s
```

命令只从已开启的 [status.json](status-file.md) 读取额度，不启动 GUI，不请求供应商，不联络应用，不读凭据、日志、数据库，不触发刷新，不提供 `--refresh`。Mac 默认文件为 `~/Library/Application Support/PulseBar/status.json`，演练包使用独立数据目录。隔离测试可用 `PULSEBAR_SUPPORT_DIR` 指定目录。应用以 `0600` 权限原子写入。应用退出后快照会变旧。若关闭时删除失败，文件仍可读。请恢复目录写权限，Mac 应用会在下次启动或数据变化时重试。应用只在本机偏好中记住上一次成功写出的文件标识和修改信息，跳过被替换、编辑的文件、符号链接和没有记录的旧版导出。如果无法确认清理，设置页会持续提示。点击**在访达中显示**核对文件，确认归属且不再需要后再手动删除。命令无法查开关，也无法撤回已复制的数据。

## 双端命令契约 v1

语法为 `pulsebar quota [provider] [--text | --json]`。帮助和版本无需快照。查询额度时按以下顺序检查。

1. 先校验完整参数。提供商只接受 ASCII `[a-z0-9]+`，和模式各最多一个，顺序可换。重复模式、`CODEX`、`new-service`、`--refresh` 均返回 2。
2. 打开普通快照文件，失败返回 3。筛选前校验所有来源，未匹配的来源有错也返回 4。根必须含版本 1、`writtenAt` 和 `sources` 数组。来源的 `id`、`provider` 是非空字符串，`name` 是字符串，`windows` 是数组。窗口的 `id`、`name` 是字符串，`remaining` 为 0–100 的整数。所读时间均为 0–253402300799 的整数 Unix 秒。可选字段可省略或为 null。有值时各标记是布尔值，`period` 和 `error` 是字符串，`balances` 数组使用下表中的金额数值、种类和单位枚举。忽略 `today` 和多余字段。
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
| 订阅 | `id`、`provider`、`readAt`、`ageSeconds` 读取年龄、`status`、`error`、`windows`、`balances` |
| 窗口 | `name`、`remainingPercent` 剩余整数百分比 0–100、`status`、`resetsAt`、`expiresAt` |
| 余额 | `kind` 为 `total`、`included`、`topped_up` 或 `granted`，`value` 为数值，`unit` 为 `USD`、`CNY`、`EUR` 或 `credits`，另有 `status`、`resetsAt`、`expiresAt` |

### 判定顺序

- 导出沿用现有合卡结果。保留的读数、上次成功读取时间和最近失败种类必须来自同一获选成员。其他成员的错误不能遮蔽成功结果。仅当满足此条件时才写根字段 `resultScoped: true`。这是可选输入扩展，输出结构不变。为兼容旧脚本，v1 文件仍保留原始百分比，已过重置时间的窗口附原时间。
- 只取单项状态为 `ok` 的数值。最近刷新失败时为 `error`，屏蔽沿用的旧值。错误码只有 `auth`、`setup`、`limited`、`network`、`changed`、`other`。输出不复制错误原文、自由文本、来源 ID、密钥、路径、项目或账号信息。
- 缺少读取时间或时钟矛盾（`readAt > writtenAt` 或 `writtenAt > asOf`）时为 `unknown`。否则，`lastKnown: true`（离线结果）、读取超过 1200 秒，或已到重置、到期时间的单项为 `stale`。恰好 1200 秒仍在时限内。这些值都不显示。到期不意味着补满。文本的 `age` 是读取年龄，省略重置表示时间未知。倒计时从天、小时、分、秒中取最大的适用单位及其下一单位，舍去更小单位。
- 通过上述检查后，若 `resultScoped` 缺失或为假，即使旧 v1 写有 `partial: false` 也按 `unknown` 处理，等待新版应用再次导出。未知服务、`measured: false`、没有 `measured: true` 的 MiMo 0% 也按未知处理。阶跃积分桶、Qoder 窗口 ID 为 `plan` 或余额种类为 `included` 时，缺到期时间同样为未知。其余单项为 `ok`。非 ok 单项的数值写 null。
- 有可用值时，任一单项非 ok 或 `partial` 不为 false，订阅即为 `partial`，包括带备注、远端结果或余额省略。明确的来源错误始终使该订阅为 `error`，没有单项也一样。无可用值时按 `error`、`stale`、`unknown` 的顺序归纳，空项为 unknown。根对象按同一规则汇总，有 partial 订阅则为 partial。
- 窗口优先用 `period`，即使其值不识别。没有才用 `id`。只有显式周期能直接用无前导零的 `1h` 到 `23h`。两字段都接受以下映射。`5h/five_hour` 归为 `5h`，`weekly/week` 归为 `week`，`monthly/month` 归为 `month`，`daily/day` 归为 `day`，`plan/subscription` 归为 `plan`，`primary` 和 `secondary` 保留。其余归为 `window`。同一订阅内输出名重复时从 `-2` 起区分。
- 各额度池按顺序分别列出。仅导出已授权的剩余金额和积分，不从消费额、重置卡、显示文本或取整百分比推算。来源解析、扣减、单位换算、缓存、导出和命令全程用十进制。JSON 使用数值，文本使用不受地区影响的短十进制形式，保留 `86.21 CNY`、`0.125 USD` 等精度。旧缓存按实际存下来的数字读取，等正常刷新再更新，不推测原始精度。文本把 `total` 写为 `balance`，其余保留种类名。用同一份 [Ollama 月套餐响应](../Tests/Fixtures/quota-cli/ollama.json) 验证升级。旧缓存仅有另购金额时保留 `topped_up=3.25 USD` 并标为 partial。同一响应若同时存有 `included=12.5 USD` 和另购金额则完整。旧开关未重新授权前两者均不导出。

## 双端验收

输入沿用 v1，时间为 Unix 秒，无值省略。[快照扩展字段](status-file.md)均可选。Windows 后续使用独立目录内的控制台程序，避免与不区分大小写的 GUI `PulseBar.exe` 冲突。保留同一命令、用户级注册方式、快照语义和输出，读取 Windows 应用的状态目录，避免把 GUI 目录加入 PATH。

每个 `*.status.json` 统一在 Unix 秒 **1800000000** 时判定。JSON 解析后与同名 `*.json` 比较，Agent 文本与 `*.txt` 逐行比较。`current` 应返回 0，`mixed`、`legacy`、`edges` 应返回 1。生产命令没有修改时钟的参数。

[merge.json](../Tests/Fixtures/quota-cli/merge.json) 用于导出前的合卡验收。打开同步，同一 Codex 账号的 A 在 150 秒前读到剩余 30%，B 在 75 秒前读到剩余 3%，均在 6000 秒后重置。同机时 A 的成员编号排第一。`a`、`b` 指定设备，`errorA/B` 指定之后的失败。每组都应选中 B。若 B 失败则屏蔽百分比并给出其错误，若 B 正常则保留 3%，来自远端时标为 partial。逐行核对 `status` 和 `exit`。

[amounts.json](../Tests/Fixtures/quota-cli/amounts.json) 用于金额和积分验收。`response` 及可选 `subscription` 是服务的原始 JSON 文本，直接解码，避免中间转为二进制浮点。重载缓存、授权导出余额后，按顺序将 JSON 数值以十进制与 `expected` 字符串比较，同时检查两种文本和退出码。Ollama 另购与 OpenRouter 赠送必须各自满足 `value >= 0.07`。MiMo 有冻结金额备注，所以为 partial。隔离环境中构建后在仓库根目录执行以下检查。

```sh
swift test --filter 'QuotaCLITests|QuotaExportTests|QuotaResultTests|CLIRegistrationTests|StatusFileTests'
python3 Scripts/test_quota_cli.py "$(swift build --show-bin-path)/PulseBarCLI"
```

给 Python 脚本追加 `--tokens` 可用本地 tiktoken 比较。tiktoken 0.14.0、`o200k_base` 实测，取 `current` 第一条订阅时文本 39、紧凑 JSON 174 tokens，减少 77.6%。取全部四条时分别为 123 和 493，减少 75.1%。两边都计末尾换行，JSON 键排序且保留外层对象。数字仅代表该样例与分词器。
