# PulseBar

**English** | [简体中文](README.zh-CN.md)

A macOS menu bar app that shows how much quota you have left across your AI coding tools, and how many tokens you have used on this Mac.

<p align="center">
  <img src="docs/screenshots/en/menubar.png" width="314" alt="PulseBar menu bar strip with quota rings, tokens today, TPM and RPM">
</p>

<p align="center">
  <img src="docs/screenshots/en/quotas.png" width="408" alt="Quota overview with a tile for each provider and a reset credit badge">
</p>

<sub>All screenshots use synthetic demo data. Pages that scroll in the app are shown at full length.</sub>

## Features

- **Menu bar at a glance**: remaining quota for 1–5 sources (rotating if you have more), plus today's tokens, TPM and RPM. Turn each item on or off and drag to reorder.
- **Quota overview**: every provider on one page, with the tightest window called out first.
- **Quota details**: pace markers, estimated run-out time, history by cycle, and reset credits with their expiry dates.
- **Local usage**: tokens and estimated API value for today, 7 days or 30 days, by source and model, with request rates and an 18-week heatmap.
- **11 languages**: switch at any time without restarting.
- **Global shortcut**: ⌃⌥P opens or closes the popover from any app. You can change or clear it.
- **Light, dark or system appearance** for the popover and settings window.

| Quota details and history | Local usage |
| :---: | :---: |
| <img src="docs/screenshots/en/quota-detail.png" width="380" alt="Claude quota details with pace markers, weekly history and reset credits"> | <img src="docs/screenshots/en/usage.png" width="380" alt="Local usage with daily value, request rate, 18-week heatmap and model breakdown"> |

| General settings | Quota sources |
| :---: | :---: |
| <img src="docs/screenshots/en/settings-general.png" width="400" alt="General settings with language, appearance, menu bar items and shortcut"> | <img src="docs/screenshots/en/settings-quota-sources.png" width="400" alt="Quota source settings listing all eight providers"> |

## Quota sources

PulseBar only reads and queries the sources you add.

| Provider | What it shows | Access |
| --- | --- | --- |
| Claude | 5-hour, weekly and per-model quotas, extra usage, reset credits | Local sign-in |
| Codex | Short-window, weekly and extra quotas, credits, reset credits | Local sign-in |
| Antigravity | 5-hour and weekly quotas for the Gemini and Claude pools | Local `agy` CLI |
| Grok Bot / Cursor | Grok Bot weekly and Cursor monthly quotas | Local sign-in |
| Kimi | 5-hour and plan quotas | API key |
| GLM | 5-hour, weekly, monthly and MCP quotas; reset credits on the international site | API key |
| MiniMax | Short-window and weekly quotas for each model | API key |
| DeepSeek | Account balance | API key |

You can add the same provider more than once and give each source its own refresh interval.

### Privacy and credentials

- **Existing sign-ins are read-only.** PulseBar asks before reading them and never refreshes or rewrites them, because a refresh could sign you out of the official client. If a sign-in expires, sign in again there.
- **API keys you enter** are stored in the macOS Keychain.
- **Quota requests go to the provider.** Local logs and usage statistics are never uploaded.
- **Endpoints can change.** Apart from the DeepSeek balance API and `agy usage`, these are endpoints the official clients use internally. If a request fails, PulseBar keeps the last result and shows the reason.

## Local usage

PulseBar reads the local logs of **Claude Code**, **Codex** and **Antigravity CLI (`agy`)**. This part works entirely offline.

- **Incremental**: the first launch reads all existing logs in the background. After that, only changes are read. Results are kept in `~/Library/Application Support/PulseBar/usage.sqlite`, even after the original logs are cleaned up.
- **No double counting**: requests are deduplicated by provider request ID within each source, so resumed, forked, compressed and archived sessions count once.
- **Heatmap**: the last 18 weeks of activity, using your local time zone.
- **Rates**: RPM and TPM over 10-minute windows, with the current value, a 24-hour chart and the peak. Only successful requests are counted, so this does not show how close you are to a rate limit.
- **Estimated value**: calculated from standard API prices. It is not a bill. Models without a known price are marked as unpriced.
- **Custom directories**: if you use `CLAUDE_CONFIG_DIR`, add that directory under **Settings → Usage sources → Add source**. It is counted as a separate source, and every source can be turned off.

See [docs/local-usage.md](docs/local-usage.md) (in Chinese) for the design and known limitations.

## Languages

简体中文 · 繁體中文 · English · 日本語 · 한국어 · Español · Français · Deutsch · Português (Brasil) · Русский · Italiano

PulseBar follows the system language by default. Change it under **Settings → General**; the popover, settings window and menu bar update immediately. To add or edit a translation, see [docs/i18n.md](docs/i18n.md) (in Chinese).

## Requirements

- macOS 15 or later
- Swift 6.0 toolchain or later, to build from source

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
swift test
python3 Scripts/i18n_lint.py
```

To check the local log parsers against copies of real logs, point `PB_SAMPLE_HOME` at a directory containing copies of `.claude`, `.codex` and `.gemini`:

```bash
PB_SAMPLE_HOME=<sample-home> PB_SAMPLE_DB=<output-db> swift test --filter SampleScan
```

### Snapshot mode

`--snapshot` renders the interface to PNG files for checking UI changes. It never requests quotas, but it does read local logs, so isolate it from your real data:

```bash
mkdir -p /tmp/pulsebar/{home,support}

HOME=/tmp/pulsebar/home \
CFFIXED_USER_HOME=/tmp/pulsebar/home \
PULSEBAR_SUPPORT_DIR=/tmp/pulsebar/support \
dist/PulseBar.app/Contents/MacOS/PulseBar --snapshot /tmp/pulsebar/out --lang en-US
```

- `PULSEBAR_SUPPORT_DIR` isolates source settings, the quota cache and databases.
- `CFFIXED_USER_HOME` changes where local logs are read from.
- **Preferences are not isolated** by these variables. A packaged app shares `com.local.pulsebar` with your installed copy; use a test bundle with a different bundle identifier if that matters.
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
├── Scripts/               # App packaging and translation checks
├── Tests/
└── docs/                  # Design documents and screenshots
```

Design documents (in Chinese):

- [Local usage](docs/local-usage.md): log formats, storage, deduplication and rates
- [Internationalization](docs/i18n.md): language selection, writing translations and layout checks

## Acknowledgements

Quota endpoint formats and handling rules were informed by these open source projects:

- [ClaudeBar](https://github.com/tddworks/ClaudeBar) (Apache-2.0)
- [CodexBar](https://github.com/steipete/CodexBar) (MIT)
- [openusage](https://github.com/robinebers/openusage) (MIT)
- [codeburn](https://github.com/getagentseal/codeburn) (MIT)

Model prices come from each provider's official pricing page. Prices for older models no longer listed there come from [LiteLLM](https://github.com/BerriAI/litellm). Codex logs are decompressed with [zstd](https://github.com/facebook/zstd).

Provider names and logos belong to their respective owners and are used only to identify their services. PulseBar is not affiliated with these companies.
