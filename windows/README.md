# PulseBar Windows 版（试用版）

WPF + .NET 10。界面、配色和统计口径照 macOS 版；macOS 版的代码不受影响。

| 目录 | 内容 |
|---|---|
| `PulseBar.Core` | 日志读取、去重入库、汇总、速率、价格、28 家额度接口（`Providers.cs`、`MoreProviders.cs`、`ApiProviders.cs`、`CliProviders.cs`）、额度历史和每日变化，用量归到哪个订阅（`QuotaTrend.cs` 的 `UsageLink`，规则见 [docs/local-usage.md](../docs/local-usage.md) 第十八节）和详情页四个范围的合计（`LinkedUsage.cs`），所选日期的用量（`UsagePeriod.cs`），OpenCode 的渠道和输出速度的耗时（`UsageChannel.cs`），额度读数的规则（`QuotaReadings.cs`）、常驻的格子和固定的额度（`QuotaSlots.cs`）、重名来源的编号（`QuotaNames.cs`），局域网同步（`Sync/`）、Windows 防火墙（`Firewall.cs`）、额度提醒、更新的状态和规则（`AppUpdater.cs`）、登录项、`status.json`（`StatusFile.cs`）。不依赖界面 |
| `PulseBar.App` | 贴边信息条和面板（`Dock.cs`）、配置窗口（`SettingsWindow.cs` 是外框、跳转和共用部件，各页在 `SubscriptionsPane.cs`、`UsagePane.cs`、`DevicesPane.cs`、`StatusBarPane.cs`、`GeneralPane.cs`）、来源编辑框（`SourceEditors.cs`）、详情页的用量卡片（`LinkedUsageCard.cs`）、选起止日的日历（`PeriodPicker.cs`）、全局快捷键、托盘（`Tray.cs`，悬停卡片在 `TrayCard.cs`）、图表、悬停提示（`HoverTips.cs`）、系统通知（`Toasts.cs`）、下载和安装更新（`VelopackEngine.cs`） |
| `PulseBar.Cli` | 独立的 x64 控制台命令，只读取公开的 `status.json`，不引用 App 或 Core |
| `PulseBar.Tests` | 自动测试：28 家返回内容、周期和每日变化、日志、凭据、报错文字；数据库表结构直接和 macOS 版源码里的建表语句对照，`usage_events` 和 [docs/local-usage.md](../docs/local-usage.md) 里的对照；同步、额度提醒、用量导出、固定的格子、OpenCode 渠道和日期范围用 `Tests/Fixtures/` 里两边共用的样本 |
| `tools/export_pricing.py` | 从 macOS 版的 `UsagePricing.swift` 导出 `pricing.json`，改了价格就重跑一次 |

词条和 logo 直接用仓库里的 `Resources/`。Windows 专有的词条，以及要换说法的共用词条（例如“钥匙串”“这台 Mac”），写在 `PulseBar.Core/strings.json`，每条按 `I18n.Languages` 的顺序给 11 种译文。

## 测试

要在 Windows 上跑：

```
dotnet test windows/PulseBar.Tests
```

测试不碰真实的数据目录、登录项和通知中心：通知和登录项都换成假的，注册表读写只用 `HKCU\Software\PulseBar.Tests`，用完删掉。只有 `SecretsAndSafeStorage` 会用到凭据管理器：存一条随机名字的 `PulseBar/check-…`，读完就删，不碰已有的凭据。

两个平时跳过的，用环境变量打开：`UsageBenchmark` 测大数据量下的耗时和内存；`QuotaAlertTests.ReplaysQuotaHistory` 拿 `quota-history.sqlite` 的副本回放提醒（`PB_REPLAY_DB`、`PB_REPLAY_OUT`）。

改解析、周期或预测的规则时，两个平台的代码和测试样例要一起改。

## 打包

需要 .NET 10 SDK 和 PowerShell 7.4 以上（Windows 自带的 5.1 不行）。使用的电脑不用装 .NET：

```
pwsh -File Scripts/build_windows.ps1
```

安装程序和更新包在 `windows/dist/release`，没打包的程序在 `windows/dist/PulseBar`，可以直接运行，但不能自己更新。安装程序还没有签名；签名和更新见 [docs/release.md](../docs/release.md)。

不要用单文件打包：实测多占约 6 MB 内存，启动也更慢。

## 参数

- `--demo`：演示数据，不读凭据和日志、不联网，也不能导出用量
- `--snapshot 目录 [--shared] [--light] [--dpi 1.5] [--size Small|Large] [--lang en-US]`：用演示数据把各界面存成 PNG，`--shared` 加上另外两台电脑
- `--data 目录`：换一个数据目录，默认 `%LOCALAPPDATA%\PulseBar`。这样启动的和 `--demo` 一样，不发系统通知，也不改登录项
- `--scan 文件`：只扫描日志，写出各来源合计
- `--bench 文件`：测内存和面板打开速度（会反复弹出窗口）

## 用量的中间合计

设计见 [docs/local-usage.md](../docs/local-usage.md)，表结构和 macOS 版相同，按刻钟存在 `usage.sqlite` 和 `devices.sqlite` 里，换时区、选项目都不用重新扫描。多出来的一处：Windows 上同一家可以有几个来源（例如本机和 WSL），同一条请求可能都有，所以 `usage.sqlite` 里也有一张 `usage_overlaps`，记本机几个来源之间的重复。

几个来源都有的请求要另外算一份更正。有重复请求的那一刻钟又有新请求时，更正整个重算：重复 20 万条时要 3–5 秒，在后台，不挡界面。没有做成逐条增减：那要在内存里常驻每条重复请求的编号和更正，而多数人的重复很少。

## 额度读数和固定的额度

规则见 [docs/status-bar-quota.md](../docs/status-bar-quota.md)。哪个值算现在的、上次的、待刷新的，都由 `QuotaReadings.cs` 决定，信息条、托盘、列表和详情不各自判断。它不依赖界面，也不读时钟，`now` 由调用方给。窗口自己的原因（已重置、已到期、该有到期时间却没有、百分比只是占位）在 `QuotaWindow.Limit` 里，界面据此写原因。到期时间和占位标记随同步传给别的电脑，见 [docs/sync-protocol.md](../docs/sync-protocol.md)。

固定的额度存在 `settings.json` 的 `StripPins`，重名来源的编号存在 `QuotaNumbers`，都只管本机，不同步。

## 提醒、登录项和检查更新

- 额度提醒的规则见 [docs/weekly-alerts.md](../docs/weekly-alerts.md)，周额度和 5 小时额度各一个开关，默认都关闭；第一次打开时在 `HKCU\Software\Classes\AppUserModelId\PulseBar` 登记名字和图标，系统才认得是谁发的。关掉提醒不删这一项，卸载时删掉。
- 开关和发过的记录都在 `settings.json` 的 `Alerts` 里。
- “登录时打开”写在 `HKCU\Software\Microsoft\Windows\CurrentVersion\Run`。登记的不是现在运行的这个 `PulseBar.exe` 时算没开，所以换了目录要重新打开一次。在 Windows 设置或任务管理器里关掉的，要到那里重新打开。
- 检查更新的规则见 [docs/release.md](../docs/release.md)。

## 用命令行查额度

[English](quota-cli.md) · [状态栏脚本和原有字段](../docs/status-file.md)

1. 在“配置 → 关于与更新 → 给脚本用的数据”打开“写出 status.json”。默认关闭。新版会公开剩余额度、重置与到期时间、可用余额、积分和今日 token。旧版已开启的设置继续排除余额和积分，关闭再开启才会加入。文件位于 `%LOCALAPPDATA%\PulseBar\status.json`，演练包使用自己的目录。
2. 点击“注册命令”，完全退出终端程序再重新打开。应用只把设置页显示的 `cli` 目录追加到当前用户的 PATH。用户原有的条目、变量引用和顺序保留不变。有同名命令或已登记目录时，直接用完整路径。PowerShell 中可用 `Get-Command pulsebar -All`，cmd 中可用 `where pulsebar` 核实实际命令。别在 GUI 程序目录里直接运行裸命令，cmd 会先查当前目录。
3. “撤销注册”只撤回应用自己加的那一项，不关导出。正常安装包里的命令跟随 `current` 原地升级，卸载时尝试撤销注册。手动移动解压目录前先撤销。关闭导出时，只删除能确认是本应用写出的文件。被占用或权限不足时会提示，恢复访问后在下次更新数据或启动时重试。旧版遗留、外部替换或改过的文件请自行检查，仍可能可读。已经复制出去的内容无法收回。

```powershell
pulsebar --version
pulsebar --help
pulsebar quota --help
pulsebar quota
pulsebar quota codex
pulsebar quota claude --text
pulsebar quota --json
# 无需注册也能直接调用。以下是默认安装位置，其他位置见设置页。
& "$env:LOCALAPPDATA\top.pulsebar.app\current\cli\pulsebar.exe" quota codex --json
```

```bat
"%LOCALAPPDATA%\top.pulsebar.app\current\cli\pulsebar.exe" quota codex --text
```

在启用了 Windows 互操作的 WSL 中，重新启动终端后可用 `pulsebar.exe quota --text`。如果不继承 Windows PATH，请用设置页路径对应的挂载位置。读的是 Windows 用户的快照。

```sh
"/mnt/c/Users/<Windows 用户名>/AppData/Local/top.pulsebar.app/current/cli/pulsebar.exe" quota --text
```

默认按匿名订阅分组。Codex 账号旁显示可用积分，DeepSeek 按币种列总额和已知分项。窄终端会将时间移到下一行，金额和单位保留在一起。只有交互终端使用颜色，可用 `NO_COLOR=1` 或 `TERM=dumb` 关闭。

**Agent 优先用 `--text` 节省 token**，每条匿名订阅一行，按导出顺序编号。同一家服务的账号全部保留，编号只在本次快照内有效。程序按字段解析请用 `--json`，英文键名、UTC 时间、缺值为 `null`。提供商代号只接受小写 ASCII 字母和数字，未知厂商归为 `other`。`--text` 和 `--json` 互斥。

```text
codex-1 left 5h=86% reset=4h32m credits=12345.22 age=38s
codex-2 partial=amount_scope left 5h=77% age=42s
minimax-1 left pool1-5h=83% pool2-day=61% pool2-week=19% pool1-week=37% age=38s
deepseek-1 total=12.5 USD topped_up=10 USD granted=2.5 USD age=38s
```

`left` 表示剩余额度。`age=38s` 表示这条订阅上次成功读取是 38 秒前，`reset=4h32m` 表示此窗口再过 4 小时 32 分钟重置，`expires` 表示距到期还有多久。默认视图的 `snapshot` 表示文件写于多久前。DeepSeek 的 `total` 已含同币种的充值和赠送。没有提供的分项或积分会省略，明确读到的零会保留。

只有 Codex 可用积分总额在两种文本中四舍五入到最多两位小数。默认显示 `12,345.22 credits`，极小正数若舍入到零则写 `<0.01`。用 `--json` 取得原值，例如 `12345.2229399995`。MiniMax 的匿名池编号只在本条订阅内有效。Antigravity 用 Gemini、Claude pool 和 Argon 区分额度池。JSON v1 仍按原顺序用 `week`、`week-2` 等短名。

合卡选中远端时，面板仍显示该结果。若本机和远端都读取成功、账号匹配，且本机有已授权、读取不超过 20 分钟的数值金额，Codex 和 DeepSeek 优先导出本机整条读数，包含窗口、金额和读取时间。若本机缺少同编号、同周期的有效 Codex 窗口，则保留远端窗口，分别用 `age` 和 `credits_age` 表示窗口与积分的读取时间距今多久。此时 JSON v1 的积分项另有 `readAt`，窗口和积分各自判断失效。

`amount_scope` 表示当前授权未包含金额。确实需要导出金额时才关闭再开启“写出 status.json”。`remote_amounts` 表示同步不带数值金额，本机也没有可用的对应读数。Codex 仍有有效窗口时显示 `partial=remote_amounts`，DeepSeek 无可用项时显示 `unknown=remote_amounts`，均退出 1。Codex 和 DeepSeek 没有窗口和金额时，若快照给出已知原因，CLI JSON v1 会提供 `unknownReason`。

`reset_credits` 表示缺少重置卡信息，不影响已读到的窗口重置时间。旧快照未说明原因时显示 `unspecified`，没有完整性标志时显示 `unverified`。

| 退出码 | 含义 | 输出 |
| --- | --- | --- |
| 0 | 完整结果、帮助或版本 | stdout |
| 1 | 部分可用、未知、过期或出错 | stdout，结构不变 |
| 2 | 参数错误 | stderr 一行 |
| 3 | 文件不存在或无法读取 | stderr 一行 |
| 4 | 文件无效或版本不支持 | stderr 一行 |
| 5 | 没有匹配的订阅 | stderr 一行 |

只取单项状态为 `ok` 的数值。失败沿用的旧读数为 `error`，超过 1200 秒、离线结果或已经重置、到期为 `stale`，缺少时间、时钟矛盾和未确认选源的旧 v1 为 `unknown`。有可用值但仍缺信息时为 `partial`。完整的远端窗口也可以是 `ok`。程序不启动应用、不联网、不读登录文件、设置或数据库，没有 `--refresh`。关闭应用后快照会变旧。`--data` 自定义数据目录可在调用命令的进程中设置 `PULSEBAR_SUPPORT_DIR` 为同一绝对目录。

### Windows 接入和自测

- `Scripts/build_windows.ps1` 在 GUI 目录下单独发布 `cli/pulsebar.exe`。只把 `cli` 加入 PATH，Windows 不区分 `PulseBar.exe` 与 `pulsebar.exe` 的大小写。`--demo` 和 `--data` 实例不写真实的用户 PATH。
- `StatusFile.Build` 按添加顺序导出，保留 v1 `today` 和原始百分比。新字段含根 `resultScoped`、来源 `partial`、`partialReason`、`lastKnown`、`balances` 和 `localCredits`、来源与 `localCredits` 的 `machine`、窗口 `period`、`expiresAt` 和 `measured`。`machine` 用 `SyncId.Machine` 的匿名机器号（系统前缀 + 设备 ID 哈希前 6 位），标记实际采用读数或所示错误的来源，`local` 指写出快照的本机；可选的 `alias` 是用户在设置 → 设备里起的脚本别名（`MachineAlias.Normalize` 规范化：Cc/Cf/换行换空格、去首尾空白、32 个标量），仅存本机、不同步，`MachineAliases` 映射随 `RemoveDevice`/`LeaveSync` 和设备列表变化清理。CLI 校验机器号 `^[a-z]+-[0-9a-f]{6}$` 与别名 1–32 标量，不合格式退出 4；设备列表在每台设备旁显示同一编号。可选的 `partialReason` 只在快照中提供原因码，不加入 CLI JSON v1。设置的 `StatusBalances` 单独控制余额授权。余额用原始十进制数，历史趋势数据和界面文字不用于推算可用数值。旧 Ollama 缓存只保留已知另购金额，漏月套餐时降级。
- `QuotaMerger.Entry` 按 `AccountMerge.Card.Result` 取同一成员的快照、读取时间和错误。卡片编号和排序保持不变。本机“去处理”打开 `MergedQuota.ErrorSource` 指向的来源，远端错误只提示 `ErrorDevice` 对应的设备。总览按本机可处理的来源计数。
- 常驻和详情使用 `QuotaEntry.Readings(now)`。导出时只从合卡中核对过的 `MergedQuota.LocalReading` 补充金额，单独计时的积分只写入 `localCredits`，不写入 `balances`。已经重置的窗口在界面显示为待刷新，到期的写“已到期”，MiMo 的占位百分比写“不可用”，快照保留原始顺序和时间，CLI 查询时再判断时效。远端读数由 `MergedQuota.ResultDevice` 标识，不从远端展示文字推算余额。
- 以下测试使用临时目录、替身 PATH 和合成响应。默认读取 `Tests/Fixtures/quota-cli` 中的双端样本。独立验收 Windows 补丁时，设置 `PB_QUOTA_FIXTURES` 指向同一份样本目录（含 `amounts.json` 和 `merged-amounts.json`）。缺少样本目录时，依赖这些文件的测试会跳过。可用 `PB_CLI_SCREENSHOTS` 指定离屏 WPF 截图输出目录。

```powershell
dotnet test windows/PulseBar.Tests -c Release --filter 'FullyQualifiedName~QuotaCommandTests|FullyQualifiedName~QuotaResultTests|FullyQualifiedName~MergedAmountTests|FullyQualifiedName~StatusExportTests|FullyQualifiedName~CliRegistrationTests|FullyQualifiedName~AppStateTests.StatusFile|FullyQualifiedName~MergedQuotaTests|FullyQualifiedName~MsgTests'
```

## 局域网同步

按 `docs/sync-protocol.md` 做，在“配置 → 设备”里打开。

面板上同一账号只有一张卡，用量去重后合计，历史接力合并；合并只在显示时算（`Sync/MergedQuota.cs`、`UsageFleet.cs`、`HistoryMerge.cs`），别的电脑的数据单独存在 `devices.sqlite`，不写进本机的两个库。手动合并、拆开的卡片只存在本机的 `settings.json`。

- 每台没移除的电脑有一个拉取循环，依次试刚发现的、上次连上的、手动输入的地址。断线后马上重试一次，再不行每 30 秒试一次；打开面板时立刻拉一次。
- 广播用系统自带的 `dnsapi.dll`，不用第三方库。端口第一次由系统分配，之后固定。
- 同步码在凭据管理器里，目标名是 `PulseBar/sync-code`；`--data` 启动的另存一份，不影响正式的。
- 防火墙没放行时，别的电脑连不进来，这台去拉别人的数据不受影响，所以只有别的电脑看得出问题。“设备”页会说明，局域网用到的几种网络里有一种没放行就提示。应用不会自己改防火墙（`Firewall.cs`）。
- 点“允许局域网连接”并同意管理员授权后，做两件事：删掉这个 exe 的全部入站阻止规则，不管是系统弹窗建的还是手工建的；加一条名为 `PulseBar` 的入站放行规则，只限这个 exe、TCP、本地子网，对域、专用、公用三种网络都有效。已有的放行规则和别的程序的规则不动。
- 防火墙开着、这个 exe 又没有任何启用的入站规则时，先不监听也不广播，等放行了再开始：Windows 是在程序监听时弹窗的，没点允许就会建阻止规则。已经有规则就照常监听，例如弹窗里只允许了专用网络，公用网络连不进来，专用网络照样能用。
- 规则按 exe 的完整路径生效。应用内更新不改路径，不用重新放行；换了目录要重新点一次。
- 卸载程序没有管理员权限，删不掉放行规则。它只对原来路径上的 exe 有效，要删就在“高级安全 Windows Defender 防火墙 → 入站规则”里删掉 `PulseBar`。
- 防火墙由公司策略控制、不认本地规则时，“设备”页会写明放行没有用。

## 和 macOS 版不同的地方

- API key 存在 Windows 凭据管理器里，目标名是 `PulseBar/<来源编号>`。
- Claude 另设了登录目录时，只读那个目录里的 `.credentials.json`；macOS 版还会查对应的钥匙串条目。
- WSL 里的 Claude Code、Codex、Antigravity CLI、Copilot CLI、Kimi Code、OpenCode 作为独立来源，经 `\\wsl.localhost` 只读访问，只在 WSL 已经运行时读。只看默认目录：WSL 里设的 `COPILOT_HOME`、`KIMI_CODE_HOME`、`XDG_DATA_HOME` 等读不到。正在使用的 agy、OpenCode 库隔着网络共享打不开，跳过并提示。
- 靠命令行工具查的额度（Antigravity、火山方舟、GitHub Copilot、百炼、Qwen Cloud、Grok CLI、Qoder、Muse Code）只支持装在 Windows 上的工具，不支持 WSL 里的。
- npm 装的命令是 `.cmd`，用 `cmd /d` 运行：用户给 cmd 设了 `chcp 65001` 这类自动运行命令时，输出不会混进结果。
- 全局快捷键默认是 Ctrl+Alt+P。`--data` 和 `--demo` 启动的不注册快捷键。
- 入口是贴在屏幕左、右或上边缘的信息条，鼠标停 0.15 秒展开，移开 0.4 秒收回；托盘只是备用入口，鼠标停在图标上时用小卡片列出各订阅的剩余额度和今日用量。面板可以拖成悬浮窗，拖回离边 24 像素内又会吸附。同一块屏幕上有全屏程序时自动让开。
- 贴边的条显示 macOS 状态栏的内容（额度、今日 token、TPM、RPM），内容、顺序、数量和轮换（默认关，和 macOS 版一样）都在“配置 → 贴边”里改；贴左右时竖排。也可以换成 8 像素的细条。这一页对应 macOS 版的“状态栏”。
- 大小照 macOS 版，“配置 → 通用”里可选小、标准、大。字号取整到像素，最小 11 个实际像素（套餐标签 10），否则小字会糊。
- 面板和配置窗口的外观默认跟随系统；贴边的信息条始终是深色。
- 固定用 CPU 渲染：实测用显卡渲染，私有内存从约 52 MB 涨到约 130 MB。
