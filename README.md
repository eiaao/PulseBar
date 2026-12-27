# PulseBar

**English** | [简体中文](README.zh-CN.md) · [Website](https://pulsebar.top)

Shows how much quota you have left across your AI coding tools, and how many tokens you have used. It lives in the menu bar on macOS and at the edge of the screen on Windows, and can combine several computers.

<p align="center">
  <img src="docs/screenshots/en/promo.gif" width="800" alt="30-second tour of PulseBar: quota left in the menu bar and panel, a run-out forecast, token usage, and two computers syncing over the local network">
</p>

<p align="center">
  <img src="docs/screenshots/en/menubar.png" width="314" alt="PulseBar menu bar strip with quota rings, tokens today, TPM and RPM">
</p>

<p align="center">
  <img src="docs/screenshots/en/quotas.png" width="408" alt="Quota overview with a tile for each provider and a reset credit badge">
</p>

<sub>All screenshots use synthetic demo data. This page shows the macOS app. The overview is shown at the popover's actual height; the details, usage and settings pages are expanded to show their full content.</sub>

## Features

- **Menu bar at a glance**: remaining quota for 1–5 sources, with optional rotation if you have more, plus today's tokens, TPM and RPM. Turn each item on or off and drag to reorder.
- **Quota overview**: every provider on one page, with the lowest remaining first. Drag them under **Settings → Subscriptions** to use your own order instead.
- **Quota details**: pace markers, estimated run-out time, history by cycle, and reset credits with their expiry dates.
- **Daily trend**: a continuous quota curve and daily bars for each subscription, with tokens and estimated value from the usage sources you link; pay-as-you-go accounts show balance and daily spend. Quota is recorded from the first launch of this version onward.
- **Local usage**: tokens and estimated API value for today, 7 days or 30 days, by source, model and project, with request rates and an 18-week heatmap. Pick a project to see only its usage.
- **Several computers together**: enter the same sync code on computers in one local network, and each shows every subscription and the combined usage. An account you use on more than one computer appears as one card. Works between macOS and Windows. Off by default.
- **Quota alerts**: a notification when a weekly quota is being used too fast or is down to 10%, or when a 5-hour quota is down to 10% with at least 1 hour until it resets. Two switches, both off by default.
- **Your time zone**: follow the system or choose the time zone in which days start.
- **Open at login and update checks**: PulseBar tells you when a new version is out. It downloads, verifies and installs it only after you click **Update and restart**.
- **11 languages**: switch at any time without restarting.
- **Global shortcut**: ⌃⌥P opens or closes the popover from any app. You can change or clear it.
- **Light, dark or system appearance** for the popover and settings window.

<p align="center">
  <strong>Quota details and daily trend</strong><br><br>
  <img src="docs/screenshots/en/quota-detail.png" width="408" alt="Claude quota details with pace markers, daily trend charts, tokens per 5-hour session and reset credits">
</p>

<p align="center">
  <strong>Local usage</strong><br><br>
  <img src="docs/screenshots/en/usage.png" width="408" alt="Local usage with daily value, request rate, 18-week heatmap, and breakdowns by model and project">
</p>

<p align="center">
  <strong>General settings</strong><br><br>
  <img src="docs/screenshots/en/settings-general.png" width="740" alt="General settings with language, time zone, appearance, menu bar items, alerts, startup and updates">
</p>

<p align="center">
  <strong>Quota sources</strong><br><br>
  <img src="docs/screenshots/en/settings-quota-sources.png" width="740" alt="Quota source settings listing all eight providers">
</p>

## Subscriptions

Add them under **Settings → Subscriptions → Add subscription**. PulseBar only reads and queries the sources you add.

| Provider | What it shows | Access |
| --- | --- | --- |
| Claude | 5-hour, weekly and per-model quotas, extra usage, reset credits | Local sign-in |
| Codex | Short-window, weekly and extra quotas, credits, reset credits | Local sign-in |
| Antigravity | 5-hour and weekly quotas for the Gemini and Claude pools | Local `agy` CLI |
| Grok Build (formerly Cursor) / Grok Bot | Weekly and monthly quotas, or the shared weekly pool on The X Subscription | Local desktop app sign-in |
| Kimi | 5-hour and plan quotas for Kimi Code | API key |
| Kimi Open Platform\* | Pay-as-you-go balance, separate from Kimi Code | API key |
| GLM | 5-hour, weekly, monthly and MCP quotas; reset credits on the international site | API key |
| MiniMax | Short-window and weekly quotas for each model | API key |
| DeepSeek | Account balance | API key |
| OpenCode Go\* | 5-hour, weekly and monthly quotas | API key |
| OpenRouter\* | Account balance with a management key, or the key’s own limit with a regular key | API key |
| Xiaomi MiMo\* | Token Plan quota, or account balance with a pay-as-you-go key | API key |
| Ollama Cloud\* | Monthly included credits, or 5-hour and weekly quotas on legacy plans; purchased credits | API key |
| Volcengine Ark\* | 5-hour, weekly and monthly quotas for the personal Agent Plan and Coding Plan | Local `arkcli` CLI |
| Factory Droid\* | 5-hour, weekly and monthly quotas for standard models and Droid Core; extra usage balance | API key |
| StepFun Step Plan\* | Plan credits and add-on packs, with expiry dates (China site) | API key |
| GitHub Copilot\* | AI Credits or premium requests, chat and completions quotas; needs Copilot CLI 1.0.130 or later, through an experimental interface | Local `copilot` CLI |
| Mistral\* | Plan allowances for Vibe Code and the API: 5-hour, weekly and monthly, depending on the plan | API key |
| xAI API\* | Prepaid balance less this month’s usage | Management key |
| Sakana AI\* † | 5-hour and weekly quotas; pay-as-you-go balance | API key |
| Command Code\* † | 5-hour, weekly and monthly quotas; extra credits | API key |
| Alibaba Cloud Bailian\* | 5-hour, weekly and monthly quotas for Coding Plan and the personal Token Plan | Local `bl` CLI |
| Qwen Cloud\* | Weekly or monthly quota for the individual Token Plan | Local `qwencloud` CLI |
| Grok CLI\* † | Weekly or monthly quota for SuperGrok and other plans; prepaid balance | Local `grok` CLI |
| Qoder\* | Credits for your plan, add-ons and team | Local `qodercli` CLI |
| Muse Code\* | 5-hour and weekly quotas; needs Muse Code 1.4.13 or later, and the JSON output isn’t officially documented | Local `muse` CLI |
| OpenAI API\* | This month’s spending for the whole organization (UTC month; no balance or limit) | Organization admin key |
| Claude API\* | This month’s spending for the whole organization (UTC month; no balance or limit); up to 24 hours behind; the endpoint is in beta | Organization admin key |

\* Built from the provider’s official documentation and sample responses. Not yet checked with a real account.

† The endpoint isn’t in the provider’s public documentation. The format comes from its official client.

You can add the same provider more than once and give each source its own refresh interval. If you have several Claude or Codex accounts, choose the sign-in folder for each source, for example one you set with `CLAUDE_CONFIG_DIR`.

### Privacy and credentials

- **Existing sign-ins are read-only.** PulseBar asks before reading them and never refreshes or rewrites them, because a refresh could sign you out of the official client. If a sign-in expires, sign in again there.
- **API keys you enter** are stored in the macOS Keychain.
- **Quota requests go to the provider.** Local logs and usage statistics are never sent to a server.
- **Update checks** ask for the latest version number once a day from pulsebar.top, which redirects to GitHub. The request says nothing about you or your computer, and you can turn it off under **Settings → About & updates**.
- **Syncing between computers is off by default.** If you turn it on under **Settings → Devices**, quotas, usage statistics and source names go directly, encrypted, to computers in the same local network that use the same sync code. No server is involved. API keys, sign-in credentials, account emails, conversations and project paths are never sent. Anyone who knows the sync code can see this data, so keep it private. The format is described in [docs/sync-protocol.md](docs/sync-protocol.md) (in Chinese).
- **Endpoints can change.** DeepSeek and the sources marked \* but not † use documented public APIs or CLIs, and Antigravity uses `agy usage`. The rest are endpoints the official clients use internally. If a source fails to refresh entirely, PulseBar keeps its last snapshot and shows the reason. If only one part of a combined source such as Grok Build / Grok Bot fails, the part that succeeded is updated and a note explains what is missing.

## Local usage

PulseBar reads the local records of **Claude Code**, **Codex**, **Antigravity CLI (`agy`)**, **Copilot CLI**, **Kimi Code** and **OpenCode**. Reading and counting work entirely offline. Copilot CLI and Kimi Code follow officially published material and have not been checked with real sessions yet. Older Copilot CLI sessions that only hold running totals are not counted. OpenCode turns that use Claude Agent are run by Claude Code and count there.

- **Incremental**: the first launch reads all existing logs in the background. Later scans skip unchanged logs where possible and read resumable JSONL logs incrementally. Results are kept in `~/Library/Application Support/PulseBar/usage.sqlite`, even after the original logs are cleaned up.
- **No double counting**: requests are deduplicated by provider request ID within each source, so resumed, forked, compressed and archived sessions count once.
- **Heatmap**: the last 18 weeks of activity, with days starting in the time zone you choose (the system's by default).
- **Projects**: requests are grouped by the folder they were made in. Claude Code worktrees under `.claude/worktrees` count toward their repository. Antigravity logs do not say which folder was used, and synced usage from other computers does not include projects, so both are shown separately.
- **Rates**: RPM and TPM over 10-minute windows, with the current value, a 24-hour chart and the peak. Only requests with recognizable usage in the local logs are counted, so this does not show how much rate limit headroom you have left.
- **Export**: saves the range you are viewing as CSV, one row per day, source, model and project, ready for Excel. Full paths and accounts are left out.
- **Status line scripts**: turn on “Write status.json” in Settings → About & updates, and each refresh writes remaining quota, reset times and today’s tokens to a file, without accounts, paths or project names. Off by default. For the fields and a Claude Code status line example, see [docs/status-file.md](docs/status-file.md) (in Chinese).
- **Estimated value**: calculated from standard API prices. It is not a bill. Models without a known price are marked as unpriced.
- **Relocated directories**: if `CODEX_HOME` is set, Codex quotas and logs are both read from there. Copilot CLI and Kimi Code use `COPILOT_HOME` and `KIMI_CODE_HOME`, and OpenCode follows `XDG_DATA_HOME`. Apps opened from Finder do not see variables set in your shell.
- **Custom directories**: if you use `CLAUDE_CONFIG_DIR`, add that directory under **Settings → Local usage → Add folder**. It is counted as a separate source, and every source can be turned off.

See [docs/local-usage.md](docs/local-usage.md) (in Chinese) for the design and known limitations.

## Windows

The Windows version is a preview. It covers the same 28 providers, quota history, local usage, export and syncing, with the same colors and the same counting rules, in 11 languages. What is different:

- A small strip sits at the left, right or top edge of the screen. Point at it to open the panel, move away to close it, or drag the panel out to keep it floating. It gets out of the way of full-screen apps.
- Claude Code, Codex, Antigravity CLI, Copilot CLI, Kimi Code and OpenCode records inside WSL are read as separate sources while WSL is running. Antigravity CLI and OpenCode databases there can only be read while those tools are closed. They are looked for in the default folders; folders set with environment variables inside WSL are not.
- `status.json` is written to `%LOCALAPPDATA%\PulseBar\status.json`. There are status line examples for Claude Code on Windows and inside WSL.
- API keys are stored in Windows Credential Manager. The global shortcut is Ctrl+Alt+P.
- If Windows Firewall isn’t letting PulseBar through, other computers can’t see this one’s data. Settings → Devices tells you, and **Allow local network connections** fixes it with administrator permission.
- The settings window still has its earlier four pages: General, Quota sources, Usage sources and Devices. What macOS shows under Menu bar, Alerts and About & updates is in General here; providers are added under Quota sources and custom directories under Usage sources. Quotas in the panel are sorted by lowest remaining and can’t be dragged.
- Quota alerts, opening at login and update checks work as on macOS and are in Settings → General. Antigravity and Grok Build have not been checked with a real account on Windows. CLIs must be installed on Windows itself, not in WSL; for `arkcli`, `bl`, `qodercli` and `grok`, both npm and the official installer work.

Building needs the .NET 10 SDK; the computer that runs it does not need .NET:

```
dotnet publish windows/PulseBar.App -c Release -r win-x64 --self-contained -p:DebugType=none -o windows/dist/PulseBar
```

More in [windows/README.md](windows/README.md) (in Chinese).

## Languages

简体中文 · 繁體中文 · English · 日本語 · 한국어 · Español · Français · Deutsch · Português (Brasil) · Русский · Italiano

PulseBar follows the system language by default. Change it under **Settings → General**; the popover, settings window and menu bar update immediately. To add or edit a translation, see [docs/i18n.md](docs/i18n.md) (in Chinese).

## Requirements

- macOS 15 or later, on Apple silicon or Intel; or 64-bit (x64) Windows
- Swift 6.0 toolchain or later, to build the macOS app from source

## Install

Each release on the [Releases](https://github.com/eiaao/PulseBar/releases) page has a `.dmg` for macOS and a `setup` `.exe` for Windows. Files whose names contain `unsigned` have no developer signature, so the system blocks them the first time.

Update checks only look for regular releases. For a newer pre-release, check the Releases page yourself.

### macOS

1. Drag PulseBar to **Applications** in Finder. Do not open it from the disk image.
2. Open it once. When macOS says it cannot verify the app, choose **Done**, not **Move to Trash**.
3. Within an hour, go to **System Settings → Privacy & Security**, choose **Open Anyway** under **Security**, and enter your login password.

You need to do this again for each new unsigned version. macOS also asks again whether PulseBar may read the API keys and sync code you saved earlier; choose **Always Allow**.

### Windows

1. Run the `setup` file. It needs no administrator rights and no separate .NET.
2. When Windows says it protected your PC, choose **More info**, then **Run anyway**.

If Smart App Control is on in Windows 11, it blocks unsigned apps and has no way to allow just one.

Uninstall PulseBar in Windows Settings. Settings, history and saved keys are kept.

## Build

```bash
# Build the executable with SwiftPM
swift build -c release --product PulseBar

# Or build, bundle and sign dist/PulseBar.app
./Scripts/build_app.sh
open dist/PulseBar.app
```

Use the `.app` for everyday use: it includes the provider logos and translations. `build_app.sh` signs with your Apple Development certificate if you have one, and falls back to ad-hoc signing. Set `SIGN_ID` to choose another identity.

## Development

```bash
PULSEBAR_SUPPORT_DIR="$(mktemp -d)" swift test
python3 Scripts/i18n_lint.py
node Tests/Fixtures/sync/reference.mjs --check
dotnet test windows/PulseBar.Tests   # on Windows
```

To check the local log parsers against copies of real logs, point `PB_SAMPLE_HOME` at a directory containing copies of `.claude`, `.codex` and `.gemini`:

```bash
PB_SAMPLE_HOME="/path/to/sample-home" PB_SAMPLE_DB="/path/to/output.sqlite" swift test --filter SampleScan
```

### Snapshot mode

`--snapshot` renders the interface to PNG files for checking UI changes. It never requests quotas, but it does read local logs, so isolate it from your real data. Use a new temporary directory each time, so settings left over from an earlier run are not picked up:

```bash
root="$(mktemp -d)"
mkdir -p "$root/home" "$root/support"

HOME="$root/home" \
CFFIXED_USER_HOME="$root/home" \
PULSEBAR_SUPPORT_DIR="$root/support" \
dist/PulseBar.app/Contents/MacOS/PulseBar --snapshot "$root/out" --lang en-US

open "$root/out"
```

- `PULSEBAR_SUPPORT_DIR` isolates source settings, the quota cache and databases.
- `CFFIXED_USER_HOME` changes where local logs are read from. Unset `CODEX_HOME` first if your shell sets it, or Codex logs are still read from there.
- **Preferences are not isolated** by these variables. A packaged app shares `top.pulsebar.app` with your installed copy; use a test bundle with a different bundle identifier if that matters.
- Always pass `--snapshot`. Without it the app starts normally, and may read the Keychain and request quotas.
- Add `--light` for the light appearance. `--lang` accepts any supported language, or `qps-ploc`, a pseudo-language for finding layout problems.

More in [docs/i18n.md](docs/i18n.md#隔离真实数据).

## Project structure

```
PulseBar/
├── Package.swift          # SwiftPM manifest
├── Sources/PulseBar/
│   ├── PulseBarApp.swift  # Entry point and --snapshot mode
│   ├── AppState.swift     # App state and refresh
│   ├── *.swift            # Menu bar, popover, quota and usage pages, theme
│   ├── Quota/             # Quota providers, scheduling and history
│   ├── Usage/             # Log readers, storage, pricing and rates
│   ├── Settings/          # Settings window
│   └── I18n/              # Translation loading and live switching
├── Resources/
│   ├── i18n/              # Translations, one JSON file per language
│   └── logos/             # Provider logos
├── windows/               # Windows app (.NET, WPF)
├── Scripts/               # Packaging and translation checks
├── Tests/                 # macOS tests, and sync samples shared with Windows
└── docs/                  # Design documents and screenshots
```

Design documents (in Chinese):

- [Local usage](docs/local-usage.md): log formats, storage, deduplication, rates, time zones and projects
- [Quota alerts](docs/weekly-alerts.md): when an alert is sent
- [Sync protocol](docs/sync-protocol.md): what computers send each other, and how it is encrypted
- [Releasing](docs/release.md): version numbers, signing and update checks
- [Internationalization](docs/i18n.md): language selection, writing translations and layout checks

## Acknowledgements

Quota endpoint formats and handling rules were informed by these open source projects:

- [ClaudeBar](https://github.com/tddworks/ClaudeBar) (Apache-2.0)
- [CodexBar](https://github.com/steipete/CodexBar) (MIT)
- [openusage](https://github.com/robinebers/openusage) (MIT)
- [codeburn](https://github.com/getagentseal/codeburn) (MIT)

Model prices come from each provider's official international pricing page, in US dollars. Prices for older models no longer listed there come from [LiteLLM](https://github.com/BerriAI/litellm). Codex logs are decompressed with [zstd](https://github.com/facebook/zstd).

Provider names and logos belong to their respective owners and are used only to identify their services. PulseBar is not affiliated with these companies.

## License

[MIT](LICENSE). Third-party notices are in [THIRD-PARTY-NOTICES.txt](THIRD-PARTY-NOTICES.txt). Provider names and logos are not covered by the MIT License.
