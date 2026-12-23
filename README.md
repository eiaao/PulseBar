# PulseBar

macOS 菜单栏应用，用于实时查看各家 AI 编程工具（Codex、Claude、Antigravity 等）的配额与用量。

## 功能

- **菜单栏常驻**：显示各工具的剩余配额（1–5 个，来源更多时可自动轮换）、今日 token、TPM、RPM；每项可单独开关、拖动排序。点击展开 Popover。
- **额度页**：一屏看各家剩余额度，点开看详情、消耗记录和重置卡。
- **用量页**：今天、7 天、30 天的 token 和折算费用，以及速率和近 18 周热力图。
- **本机用量**：读取 Claude Code、Codex、Antigravity CLI（agy）的本机日志，按天、按来源和模型统计 token 和折算费用，不联网。
- **外观**：弹窗和配置窗口可选跟随系统、浅色、深色，默认跟随系统；状态栏的深浅由 macOS 按壁纸决定。
- **语言**：简体中文、繁體中文、English、日本語、한국어、Español、Français、Deutsch、Português (Brasil)、Русский、Italiano，默认跟随系统；在“配置 → 通用”里切换，立即生效。
- **快捷键**：默认 ⌃⌥P，在任何应用里打开或关闭弹窗；可在“配置 → 通用”里修改或清除。
- **配置窗口**：点弹窗右上角的齿轮或按 ⌘, 打开，分通用、额度来源、用量来源三页。

### 额度说明

- 支持 Claude、Codex、Antigravity、Grok Bot / Cursor、Kimi、GLM、MiniMax、DeepSeek；添加了哪家才读取和请求哪家。
- 登录凭据只读，不刷新、不写回：刷新一次就可能让官方客户端掉登录。过期时提示回官方客户端重新登录。
- 除 DeepSeek 余额接口和 `agy usage` 外，都是官方客户端自用的接口，随时可能变。获取失败时保留上次的数据并显示原因。
- 每家的接口和字段见 `Sources/PulseBar/Quota/Providers/` 里对应的文件。

### 本机用量说明

- 首次启动会在后台读完现存的全部日志，之后只读变化的部分；结果存在 `~/Library/Application Support/PulseBar/usage.sqlite`。
- 按厂商的请求 ID 去重，继续、分叉、压缩或归档历史会话都不会重复计算；日志被清理后，已统计的用量保留。
- 按本机时区分天。费用按标准 API 价折算，不是账单；没有价格的模型显示“未定价”。
- “配置 → 用量来源”显示每家的日志数、读取失败和无法识别的行数，可手动重新扫描。
- 用 `CLAUDE_CONFIG_DIR` 另设的 Claude Code 目录，可在“配置 → 用量来源 → 添加来源”里加上，作为独立来源统计；每个来源都能单独开关。
- 用量页的“速率”按 10 分钟窗口统计 RPM 和 TPM，显示当前值、近 24 小时走势和峰值；只含成功的请求，不能用来判断离限流还有多远。
- 设计与取舍见 [docs/local-usage.md](docs/local-usage.md)。

用本机真实日志核对（样本目录需含 `.claude`、`.codex`、`.gemini` 的副本）：

```bash
PB_SAMPLE_HOME=<样本目录> PB_SAMPLE_DB=<输出库> swift test --filter SampleScan
```

## 环境要求

- macOS 15+
- Swift 6.0 工具链（SwiftPM）

## 构建

```bash
# 命令行构建
swift build -c release --product PulseBar

# 打包成 .app（含签名与资源捆绑）
./Scripts/build_app.sh
```

`build_app.sh` 会产出 `dist/PulseBar.app`：捆绑 provider logo 和界面词条，并自动用 Apple Development 证书签名（无证书时退化为 ad-hoc 签名）。

## 截图模式

```bash
PulseBar --snapshot <输出目录>            # 深色
PulseBar --snapshot <输出目录> --light    # 浅色
PulseBar --snapshot <输出目录> --lang en-US   # 指定语言，或检查布局用的伪语言 qps-ploc
```

把各界面渲染成 PNG，用来检查界面改动。会读取本机日志统计用量，但不发额度请求。设置环境变量 `PULSEBAR_SUPPORT_DIR` 指向一个空目录，就不会用到正式的配置和数据库；偏好设置和本机日志不受它影响，隔离方法见 [docs/i18n.md](docs/i18n.md#隔离真实数据)。

## 目录结构

```
PulseBar/
├── Package.swift          # SwiftPM 清单（macOS 15+，executable）
├── Sources/PulseBar/      # 源码
│   ├── PulseBarApp.swift      # 入口、--snapshot 模式
│   ├── AppState.swift         # 全局状态与数据刷新
│   ├── MenuBarController.swift# 菜单栏图标与状态条
│   ├── HotKey.swift           # 全局快捷键
│   ├── Appearance.swift       # 浅色、深色、跟随系统
│   ├── StatusStrip.swift      # 状态栏显示哪些项、怎么画
│   ├── PopoverRootView.swift  # 弹窗根视图
│   ├── QuotasTabView.swift    # 配额页
│   ├── UsageTabView.swift     # 用量页
│   ├── I18n/                  # 界面语言：词条、切换、可重译的消息
│   ├── Settings/              # 配置窗口：通用、额度来源、用量来源
│   ├── Quota/                 # 额度来源
│   ├── Usage/                 # 本机用量：读取、存储、价格、汇总
│   ├── Models.swift           # 数据模型
│   └── Theme.swift            # 主题样式
├── Resources/logos/       # 官方 provider logo
├── Resources/i18n/        # 界面文字，规范见 docs/i18n.md
├── Scripts/build_app.sh   # 打包脚本，产物在 dist/
├── Scripts/i18n_lint.py   # 检查硬编码的中文和词条（自测：i18n_lint_test.py）
├── Tests/                 # 测试
└── docs/                  # 设计说明
```

## 致谢

各家额度接口的格式和处理规则参考了这些开源项目：

- [ClaudeBar](https://github.com/tddworks/ClaudeBar)（Apache-2.0）
- [CodexBar](https://github.com/steipete/CodexBar)（MIT）
- [openusage](https://github.com/robinebers/openusage)（MIT）
- [codeburn](https://github.com/getagentseal/codeburn)（MIT）

模型价格以各家官方价格页为准，官方已不列的旧型号取自 [LiteLLM](https://github.com/BerriAI/litellm) 的公开价格表。解压 Codex 日志使用 [zstd](https://github.com/facebook/zstd)。

各家的名称和 logo 归其所有者所有，这里只用来标识对应的服务。PulseBar 与这些公司没有关联。
