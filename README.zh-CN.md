# PulseBar

[English](README.md) | **简体中文** · [官网](https://pulsebar.top/zh/)

查看各家 AI 编程工具还剩多少额度，用掉了多少 token。macOS 上常驻菜单栏，Windows 上贴在屏幕边缘，还能把几台电脑合在一起看。

<p align="center">
  <img src="docs/screenshots/zh-CN/promo.gif" width="800" alt="30 秒看懂 PulseBar：菜单栏和面板里的剩余额度、预计何时用完、token 用量，以及两台电脑在局域网里同步">
</p>

<p align="center">
  <img src="docs/screenshots/zh-CN/menubar.png" width="314" alt="PulseBar 状态条：额度环、今日 token、TPM 和 RPM">
</p>

<p align="center">
  <img src="docs/screenshots/zh-CN/quotas.png" width="408" alt="额度总览：各家磁贴和重置卡标签">
</p>

<sub>截图来自 macOS 版，全部使用合成的演示数据；总览保持实际弹窗高度，详情、用量与设置页展开完整内容。</sub>

## 功能

- **菜单栏常驻**：显示 1–5 个来源的剩余额度（来源更多时可自动轮换），以及今日 token、TPM、RPM。每项可单独开关、拖动排序。
- **额度总览**：一页看完各家额度，默认剩余最少的排在最前；也可以在“配置 → 订阅”里拖动，改成自己的顺序。
- **额度详情**：今天、7 天、30 天和全部的 token 与折算费用，按模型列出，这家的模型不管用在哪个工具里都算；时间进度刻度、预计用完时间、各周期的消耗记录，以及重置卡和到期时间。
- **每日变化**：每个订阅的额度曲线和每日柱图，还能看本机日志里的每日 token 和折算费用；按量付费的账户看余额和每日花费。额度从装上这个版本开始记录。
- **本机用量**：今天、7 天、30 天的 token 和折算费用，按来源、模型和项目细分，另有速率曲线和近 18 周热力图；点一个项目就只看它的用量。
- **多台电脑一起看**：同一局域网里的电脑输入同一个同步码，每台都能看到全部订阅和合并后的用量；同一个账号只显示一张卡片。macOS 和 Windows 之间也能同步。默认关闭。
- **额度提醒**：周额度用得太快或只剩 10%、5 小时额度只剩 10% 且离重置至少还有 1 小时，发系统通知。两个开关，默认都关闭。
- **统计时区**：跟随系统，或者自己选按哪个时区分天。
- **登录时打开、检查更新**：有新版本时提示。点“更新并重启”才下载、校验并安装。
- **11 种语言**：随时切换，不用重启。
- **全局快捷键**：默认 ⌃⌥P，在任何应用里打开或关闭弹窗，可修改或清除。
- **外观**：弹窗和配置窗口可选跟随系统、浅色、深色。

<p align="center">
  <strong>额度详情与每日变化</strong><br><br>
  <img src="docs/screenshots/zh-CN/quota-detail.png" width="408" alt="Claude 额度详情：时间进度、每日变化、5 小时每轮 token 和重置卡">
</p>

<p align="center">
  <strong>本机用量</strong><br><br>
  <img src="docs/screenshots/zh-CN/usage.png" width="408" alt="本机用量：每日折算费用、速率曲线、18 周热力图，按模型和项目的明细">
</p>

<p align="center">
  <strong>订阅</strong><br><br>
  <img src="docs/screenshots/zh-CN/settings-subscriptions.png" width="740" alt="配置窗口的订阅页：八个已添加的订阅，各自显示最紧的一项剩余额度或余额">
</p>

<p align="center">
  <strong>添加订阅</strong><br><br>
  <img src="docs/screenshots/zh-CN/settings-add-subscription.png" width="740" alt="添加订阅页：搜索框、在这台电脑上找到的工具，以及按编程工具、国内套餐、模型 API 分类的 28 家厂商">
</p>

## 订阅

在“配置 → 订阅 → 添加订阅”里选。添加了哪家，才读取和请求哪家。

| 厂商 | 显示内容 | 接入方式 |
| --- | --- | --- |
| Claude | 5 小时、每周、模型周额度，Extra usage，重置卡 | 本机登录 |
| Codex | 短时段、每周、额外额度，Credits，重置卡 | 本机登录 |
| Antigravity | Gemini 池与 Claude 池的 5 小时、每周额度 | 本机 `agy` CLI |
| Grok Build（原 Cursor）/ Grok Bot | 每周与本月额度；The X Subscription 是共用的每周额度 | 本机桌面版登录 |
| Kimi | Kimi Code 的 5 小时与套餐额度 | API key |
| Kimi 开放平台\* | 按量付费余额，不含 Kimi Code 套餐 | API key |
| GLM | 5 小时、每周、每月、MCP 额度；国际站含重置卡 | API key |
| MiniMax | 每个模型的短时段与每周额度 | API key |
| DeepSeek | 账户余额 | API key |
| OpenCode Go\* | 5 小时、每周、每月额度 | API key |
| OpenRouter\* | 管理 key 显示账户余额；普通 key 只能显示这个 key 的限额 | API key |
| 小米 MiMo\* | Token Plan 套餐额度；按量付费的 key 显示账户余额 | API key |
| Ollama Cloud\* | 每月套餐额度，旧套餐是 5 小时与每周额度；另购的额度 | API key |
| 火山方舟\* | 个人版 Agent Plan、Coding Plan 的 5 小时、每周、每月额度 | 本机 `arkcli` CLI |
| Factory Droid\* | 标准模型和 Droid Core 的 5 小时、每周、每月额度；额外用量余额 | API key |
| 阶跃 Step Plan\* | 套餐额度和加油包的剩余、到期时间（中国站） | API key |
| GitHub Copilot\* | AI Credits 或高级请求、聊天、代码补全额度；要 Copilot CLI 1.0.130 或更新，用的是实验性接口 | 本机 `copilot` CLI |
| Mistral\* | Vibe Code 和 API 的套餐额度；5 小时、每周、每月窗口，看套餐 | API key |
| xAI API\* | 预付余额，已扣掉本月花费 | 管理 key |
| Sakana AI\* † | 5 小时与每周额度；按量付费余额 | API key |
| Command Code\* † | 5 小时、每周、每月额度；另购 Credits | API key |
| 阿里云百炼\* | Coding Plan 与 Token Plan 个人版的 5 小时、每周、每月额度 | 本机 `bl` CLI |
| Qwen Cloud\* | Token Plan 个人版的每周或每月额度 | 本机 `qwencloud` CLI |
| Grok CLI\* † | SuperGrok 等订阅的每周或每月额度；预付余额 | 本机 `grok` CLI |
| Qoder\* | 套餐、加量包和团队的 Credits 额度 | 本机 `qodercli` CLI |
| Muse Code\* | 5 小时与每周额度；要 Muse Code 1.4.13 或更新，JSON 输出格式没写进官方文档 | 本机 `muse` CLI |
| OpenAI API\* | 整个组织本月的花费（按 UTC 月份，没有余额和上限） | 组织的管理员 key |
| Claude API\* | 整个组织本月的花费（按 UTC 月份，没有余额和上限），最多延迟 24 小时；官方接口还在测试期 | 组织的管理员 key |

\* 按厂商的官方文档和样例实现，还没有用真实账号验证过。

† 接口没写进厂商的公开文档，格式取自它的官方客户端。

同一家可以添加多次，每个来源可单独设置刷新间隔。Claude、Codex 有多个账号时，可以为每个来源选择登录所在目录，例如用 `CLAUDE_CONFIG_DIR` 另设的目录。

### 隐私与凭据

- **已有的登录凭据只读。** 读取前先征得同意，不刷新、不写回：刷新一次就可能让官方客户端掉登录。过期后请回官方客户端重新登录。
- **你填写的 API key** 存在 macOS 钥匙串里。
- **额度请求只发给对应厂商。** 本机日志和用量统计不会上传到任何服务器。
- **检查更新**每天向 pulsebar.top 查一次最新版本号（会跳转到 GitHub），请求里不带你和电脑的信息，可在“配置 → 关于与更新”里关掉。
- **多机同步默认关闭。** 在“配置 → 设备”里打开后，额度、用量统计和来源名称直接加密传给同一局域网里输入了同一个同步码的电脑，不经过服务器。API key、登录凭据、账号邮箱、对话内容和项目路径不会传。知道同步码的人能看到这些数据，不要公开它。传输格式见 [docs/sync-protocol.md](docs/sync-protocol.md)。
- **接口可能变化。** DeepSeek 和带 \* 而不带 † 的来源用的是有文档的公开接口或命令，Antigravity 用 `agy usage`，其余是官方客户端自用的接口。整个来源刷新失败时，保留上一次快照并显示原因；组合来源（如 Grok Build / Grok Bot）仅一项失败时，以成功的部分更新，并加上备注。

## 本机用量

读取 **Claude Code**、**Codex**、**Antigravity CLI（`agy`）**、**Copilot CLI**、**Kimi Code**、**OpenCode** 的本机记录，读取和统计都不联网。Copilot CLI 和 Kimi Code 按官方公开的资料实现，还没有用真实会话核对过；Copilot CLI 只有累计值的旧会话不统计。OpenCode 里用 Claude Agent 的对话由 Claude Code 完成，算在 Claude Code 里。

- **增量读取**：首次启动在后台读完现存的全部日志，后续尽量跳过未变的日志，对可续读的 JSONL 增量读取。结果存在 `~/Library/Application Support/PulseBar/usage.sqlite`，原日志被清理后统计仍然保留。
- **不重复计算**：同一来源内按厂商的请求 ID 去重，继续、分叉、压缩或归档的会话只算一次。
- **热力图**：近 18 周的活跃情况，按选定的时区分天，默认跟随系统。
- **项目**：按请求所在的目录归类，`.claude/worktrees` 里的 Claude Code 工作树算进所属的仓库。Antigravity 的日志不写目录，别的电脑同步来的用量也不带项目，这两部分单独列出。
- **速率**：按 10 分钟窗口统计 RPM 和 TPM，显示当前值、近 24 小时走势和峰值。只统计本机日志中有可识别用量的请求，不代表限流余量。
- **导出**：把正在看的范围存成 CSV，每天、每个来源、模型、项目一行，Excel 可以直接打开；不含完整路径和账号。
- **状态栏脚本**：在“配置 → 关于与更新”里打开“写出 status.json”后，每次刷新把剩余额度、重置时间和今日 token 写进一个文件，不含账号、路径和项目名。默认关。字段说明和 Claude Code 状态栏示例见 [docs/status-file.md](docs/status-file.md)。
- **折算费用**：按标准 API 价计算，不是账单；没有价格的模型显示“未定价”。
- **另设的目录**：设置了 `CODEX_HOME` 时，Codex 的额度和日志都从那里读；Copilot CLI、Kimi Code 对应的是 `COPILOT_HOME`、`KIMI_CODE_HOME`；OpenCode 看 `XDG_DATA_HOME`。从访达打开的应用读不到终端里设置的环境变量。
- **自定义目录**：用 `CLAUDE_CONFIG_DIR` 另设的目录，可在“配置 → 本机用量 → 添加目录”里加上，作为独立来源统计。每个来源都能单独关闭。

设计取舍和已知局限见 [docs/local-usage.md](docs/local-usage.md)。

## Windows 版

Windows 版还是试用版。同样支持上面的 28 家厂商、额度历史、本机用量、导出和多机同步，配色和统计口径与 macOS 版一致，也有 11 种语言。不同的地方：

- 屏幕左、右或上边缘贴着一条信息条，鼠标停上去展开面板，移开收回，也可以拖出来悬浮。有全屏程序时自动让开。
- WSL 里的 Claude Code、Codex、Antigravity CLI、Copilot CLI、Kimi Code、OpenCode 的记录作为独立来源，在 WSL 运行时读取；其中 Antigravity CLI 和 OpenCode 的库要等它们关掉才能读；只看默认目录，WSL 里用环境变量另设的不认。
- `status.json` 写在 `%LOCALAPPDATA%\PulseBar\status.json`，Windows 和 WSL 里的 Claude Code 各有状态栏示例。
- API key 存在 Windows 凭据管理器里。全局快捷键是 Ctrl+Alt+P。
- Windows 防火墙没放行时，别的电脑看不到这台的数据。“配置 → 设备”里会提示，点“允许局域网连接”放行，需要管理员权限。
- 配置窗口的分页和 macOS 版一样，只是“状态栏”那一页叫“贴边”。Antigravity 和 Grok Build 还没有在 Windows 上用真实账号核对过；命令行工具要装在 Windows 上，不支持 WSL 里的；`arkcli`、`bl`、`qodercli`、`grok` 用 npm 或官方脚本安装都能找到。

构建需要 .NET 10 SDK，使用的电脑不用装 .NET：

```
dotnet publish windows/PulseBar.App -c Release -r win-x64 --self-contained -p:DebugType=none -o windows/dist/PulseBar
```

详见 [windows/README.md](windows/README.md)。

## 界面语言

简体中文 · 繁體中文 · English · 日本語 · 한국어 · Español · Français · Deutsch · Português (Brasil) · Русский · Italiano

默认跟随系统，可在“配置 → 通用”里切换，弹窗、配置窗口和状态栏立即更新。增加语言或修改翻译见 [docs/i18n.md](docs/i18n.md)。

## 系统要求

- macOS 15 或更高版本，Apple 芯片和 Intel 都支持；或 64 位（x64）Windows
- 从源码构建 macOS 版需要 Swift 6.0 或更高版本的工具链

## 安装

每个版本的安装文件都放在 [Releases](https://github.com/eiaao/PulseBar/releases) 页面：macOS 用 `.dmg`，Windows 用名字里带 `setup` 的 `.exe`。macOS 版已经签名并公证。Windows 安装程序还没有签名，所以文件名带 `unsigned`，运行时 Windows 会提醒。

应用里的检查更新只看正式版；有没有新的预发布版，要自己到 Releases 页面看。

### macOS

下面两种方式选一种：

- **Homebrew**：

  ```bash
  brew install --cask eiaao/tap/pulsebar
  ```

- **手动安装**：打开 `.dmg`，把 PulseBar 拖进“应用程序”。不要直接在磁盘映像里打开。

然后从“应用程序”里打开 PulseBar。系统会问一次要不要打开从互联网下载的应用，点“打开”。

以前用 0.2.0 的，系统会再问一次能不能读以前存的 API key 和同步码，选“始终允许”。

### Windows

1. 运行安装程序。不要管理员权限，也不用另装 .NET。
2. Windows 提示已保护你的电脑时，点“更多信息”，再点“仍要运行”。

Windows 11 开着“智能应用控制”时，可能直接不让装，而且不能单独放行某一个应用。

在 Windows 设置里卸载。设置、历史记录和存过的 key 会保留。

## 构建

```bash
# 用 SwiftPM 构建可执行文件
swift build -c release --product PulseBar

# 或者构建、打包并签名，产物是 dist/PulseBar.app
./Scripts/build_app.sh
open dist/PulseBar.app
```

日常使用请用 `.app`，里面带有厂商 logo 和界面词条。`build_app.sh` 优先用本机的 Apple Development 证书签名，没有证书时改用 ad-hoc 签名；也可以用 `SIGN_ID` 指定证书。

## 开发

```bash
PULSEBAR_SUPPORT_DIR="$(mktemp -d)" swift test
python3 Scripts/i18n_lint.py
node Tests/Fixtures/sync/reference.mjs --check
dotnet test windows/PulseBar.Tests   # 在 Windows 上跑
```

用真实日志的副本核对解析结果时，让 `PB_SAMPLE_HOME` 指向一个含有 `.claude`、`.codex`、`.gemini` 副本的目录：

```bash
PB_SAMPLE_HOME="/path/to/sample-home" PB_SAMPLE_DB="/path/to/output.sqlite" swift test --filter SampleScan
```

### 截图模式

`--snapshot` 把各界面渲染成 PNG，用来检查界面改动。它不请求额度，但会读取本机日志，运行时请与真实数据隔离。每次都用新的临时目录，免得带入上次留下的配置：

```bash
root="$(mktemp -d)"
mkdir -p "$root/home" "$root/support"

HOME="$root/home" \
CFFIXED_USER_HOME="$root/home" \
PULSEBAR_SUPPORT_DIR="$root/support" \
dist/PulseBar.app/Contents/MacOS/PulseBar --snapshot "$root/out" --lang zh-CN

open "$root/out"
```

- `PULSEBAR_SUPPORT_DIR` 隔离来源配置、额度缓存和数据库。
- `CFFIXED_USER_HOME` 改变读取本机日志的位置。终端里设置了 `CODEX_HOME` 时要先取消，否则仍会读那里的 Codex 日志。
- **偏好设置不受这些变量隔离。** 打包的应用和已安装的版本共用 `top.pulsebar.app`；需要隔离时，换一个 bundle identifier 打测试包。
- 一定要带 `--snapshot`。不带就是正常启动，可能读取钥匙串并请求额度。
- 加 `--light` 渲染浅色。`--lang` 可选任一正式语种，或检查布局用的伪语言 `qps-ploc`。

详见 [docs/i18n.md](docs/i18n.md#隔离真实数据)。

## 目录结构

```
PulseBar/
├── Package.swift          # SwiftPM 清单
├── Sources/PulseBar/
│   ├── PulseBarApp.swift  # 入口、--snapshot 模式
│   ├── AppState.swift     # 全局状态与刷新
│   ├── *.swift            # 状态栏、弹窗、额度页、用量页、主题
│   ├── Quota/             # 额度来源、调度与历史
│   ├── Usage/             # 日志读取、存储、价格与速率
│   ├── Settings/          # 配置窗口
│   └── I18n/              # 词条加载与热切换
├── Resources/
│   ├── i18n/              # 界面词条，每种语言一份 JSON
│   └── logos/             # 厂商 logo
├── windows/               # Windows 版（.NET、WPF）
├── Scripts/               # 打包与词条检查
├── Tests/                 # macOS 版的测试，以及两个平台共用的同步样本
└── docs/                  # 设计文档与截图
```

设计文档：

- [本机用量](docs/local-usage.md)：日志格式、存储、去重、速率、时区与项目
- [额度提醒](docs/weekly-alerts.md)：什么时候提醒
- [同步协议](docs/sync-protocol.md)：电脑之间传什么、怎么加密
- [发布](docs/release.md)：版本号、签名与检查更新
- [国际化](docs/i18n.md)：语种选择、词条写法与布局检查

## 致谢

各家额度接口的格式和处理规则参考了这些开源项目：

- [ClaudeBar](https://github.com/tddworks/ClaudeBar)（Apache-2.0）
- [CodexBar](https://github.com/steipete/CodexBar)（MIT）
- [openusage](https://github.com/robinebers/openusage)（MIT）
- [codeburn](https://github.com/getagentseal/codeburn)（MIT）

模型价格以各家官方国际站的美元价格页为准，官方已不列的旧型号取自 [LiteLLM](https://github.com/BerriAI/litellm)。解压 Codex 日志使用 [zstd](https://github.com/facebook/zstd)。

各家的名称和 logo 归其所有者所有，这里只用来标识对应的服务。PulseBar 与这些公司没有关联。

## 许可

[MIT](LICENSE)。第三方声明见 [THIRD-PARTY-NOTICES.txt](THIRD-PARTY-NOTICES.txt)。各家的名称和 logo 不在 MIT 许可范围内。
