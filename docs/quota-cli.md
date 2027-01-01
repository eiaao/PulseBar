# Read quota from a snapshot

[简体中文](quota-cli.zh-CN.md) · **macOS**. The Windows CLI is pending. The [shared fixtures](../Tests/Fixtures/quota-cli) define the format for both platforms.

## Set up

1. Put PulseBar.app in its permanent location. In Settings → About & updates → Data for Scripts, enable **Write status.json**. It defaults to off. Turning it off requests removal of the last identifiable export. Existing opt-ins keep their previous scope until you turn this off and on again to include balances and credits.
2. Click **Install command**. This creates a user symlink at `~/.local/bin/pulsebar`. If that directory is outside PATH, use `~/.local/bin/pulsebar quota` directly. PulseBar leaves PATH, shell startup files and existing commands alone. Resolve any name conflict yourself.
3. **Remove link** removes only the link pointing at this copy of the app. Remove it before moving or deleting the app. In-place app updates keep the link working. Registration and snapshot export are independent.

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

**Agents should prefer `--text` to save tokens.** Programs should use `--json` for field access. The default groups readings by service and anonymous number. The snapshot age is separate from the age of each reading. The terminal wraps whole fields where possible. Pipes, `NO_COLOR` and `TERM=dumb` give plain output.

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

The same readings with `--text` take one English line per subscription.

```text
codex-1 left 5h=86% reset=4h32m week=55% reset=5d12h credits=10.25 age=38s machine=local
claude-1 left 5h=91% reset=2h10m week=62% reset=4d2h age=38s machine=windows-7c2e1f
deepseek-1 total=63.42 CNY topped_up=60 CNY granted=3.42 CNY total=0.125 USD granted=0.07 USD age=38s machine=local
```

`left` covers all remaining percentages on the line. `reset` and `expires` are countdowns for the preceding item. `reset=passed` and `expired` distinguish the two boundaries. `age` measures time since the reading. Only non-ok statuses appear. For example, `codex-1 error=network 5h=error reset=2m0s credits=error age=38s machine=local` hides both values.

**Which machine?** `machine` names the source of every value and error on the line, regardless of numbering or card order. `local` is the machine that wrote the snapshot. An ID such as `windows-7c2e1f` is a paired machine. Match it to a name in **Settings → Devices**. Credits read elsewhere carry their own source.

```text
Codex #1  45.75 credits  (3m0s ago on this machine)  windows read 30s ago
  on windows-7c2e1f
  week  53% left  reset in 3d4h

codex-1 left week=53% reset=3d4h credits=45.75 credits_age=3m0s credits_machine=local age=30s machine=windows-7c2e1f
```

**Aliases** are optional. Set one for this computer and each paired device in **Settings → Devices**. They stay on this computer, are never synced and are never filled in from the computer name. The default view then says `on mf (this machine)` or `on mac-mini (mac-9abb8e)`. `--text` keeps `machine=` and `credits_machine=` and adds `machine_alias=` and `credits_machine_alias=`. Aliases of only letters, digits and `-_.` are bare. Others are double-quoted with `"` and `\` escaped by `\`. Aliases can change, so programs should match on `id`.

```text
Codex #1  45.75 credits  (3m0s ago on mf)  windows read 30s ago
  on Mac mini (mac-9abb8e)
  week  53% left  reset in 3d4h

codex-1 left week=53% reset=3d4h credits=45.75 credits_age=3m0s credits_machine=local credits_machine_alias=mf age=30s machine=mac-9abb8e machine_alias="Mac mini"
```

**Missing credits or balances?** The `amount_scope` reason means **Write status.json** excludes amounts. Turn it off and back on only if you want to share them. With `remote_amounts`, the remote snapshot lacks numeric amounts and no suitable local reading can supply them. Display strings and history cannot supply a balance. Codex with usable windows shows `partial=remote_amounts`. DeepSeek with no usable items shows `unknown=remote_amounts`. Both exit 1. A missing number is different from `credits=0`.

The helper reads only the optional [status.json](status-file.md) for quota data. It never starts the GUI, contacts the app or a provider, reads credentials, logs or databases, or triggers a refresh. There is no `--refresh`. The Mac default is `~/Library/Application Support/PulseBar/status.json`. Test bundles use their own data name. `PULSEBAR_SUPPORT_DIR` overrides the directory for isolated testing. The app writes atomically with mode 0600. After the GUI quits, the snapshot ages in place. If deletion fails, the file can still be read, even with export off. Restore write access to the directory. The Mac app retries on launch and on data changes. It remembers the identity and modification metadata of its last successful export in local preferences and skips replacements, links, edited files and files without that record, including exports made before this support was added. When removal cannot be confirmed, Settings continues to show a warning. Use **Show in Finder** to inspect the file and delete it manually only if you recognize it and no longer need it. The CLI cannot check the switch or revoke copies.

## Command contract v1

Use `pulsebar quota [provider] [--text | --json]`. Help and version work without a file. For quota, apply these checks in order.

1. Parse the entire command. Accept at most one provider matching ASCII `[a-z0-9]+` and one format, in either order. Repeated flags, `CODEX`, `new-service` and `--refresh` give 2.
2. Open the regular snapshot file (3 if unavailable). Validate all sources before filtering, including unmatched ones (4 on failure). Require version 1, `writtenAt` and a `sources` array. Source `id` and `provider` must be nonempty strings, `name` a string and `windows` an array. Window `id` and `name` are strings and `remaining` is an integer in 0–100. Validate consumed timestamps as integer Unix seconds in 0–253402300799. Optional fields may be absent or null. When present, flags are booleans, `period`, `error` and `partialReason` are strings and `balances` is an array of the numeric amounts and enumerated kinds and units below. Ignore `today` and extra fields.
3. Map unknown [provider IDs](../Tests/Fixtures/quota-cli/providers.json) to `other`, then match exactly. `other` selects all such sources. Filters like `123` and `newservice` are valid and return 5 for no matches. Keep every matching card in export order. Number each mapped provider independently from 1, including failed cards. `codex-2` is local to this snapshot. No account identity persists.

| Exit | Meaning | Output |
| --- | --- | --- |
| 0 | All current, help or version | stdout |
| 1 | Degraded report, check statuses | stdout, same schema as 0 |
| 2 | Invalid arguments or conflicting formats | one stderr line |
| 3 | Missing, disabled or unreadable snapshot | one stderr line |
| 4 | Invalid or unsupported snapshot | one stderr line |
| 5 | No matching sources, including an empty list | one stderr line |

All stdout is UTF-8 with a trailing newline. [Example JSON](../Tests/Fixtures/quota-cli/current.json) is indented for review. The command emits one compact object. Ignore extra fields. Times in output are UTC ISO 8601 to the second. Unknown scalar results are explicit JSON `null`. Missing lists are empty.

| Scope | Fields |
| --- | --- |
| Root | `version` (1), `asOf` (one evaluation clock), `writtenAt`, `ageSeconds` (file), `status`, `subscriptions` |
| Subscription | `id`, `provider`, `machine` (source of the reading), `readAt`, `ageSeconds` (reading), `status`, `error`, `windows`, `balances`, optional `unknownReason` for empty results |
| Window | `name`, `remainingPercent` (integer 0–100), `status`, `resetsAt`, `expiresAt` |
| Balance | `kind` (`total`, `included`, `topped_up`, `granted`), `value` (number), `unit` (`USD`, `CNY`, `EUR`, `credits`), `status`, `resetsAt`, `expiresAt`. Also `readAt` if read separately from the subscription, and `machine` if read on a different machine |
| `machine` | `id` (anonymous), `local` (true for the machine that wrote the snapshot), and `alias` only if one is set. Older snapshots give a `null` subscription `machine`, shown as `machine=unknown` |

### Evaluation order

- `machine` follows the reading actually used, not the card's owner. A winning remote reading names the remote machine. Replacing the whole reading with a local one names the local machine, even if the remote was newer. Remote windows with local credits name the remote on the subscription and the local machine on the credit item. With no reading at all, it names the source of the displayed error. Sync carries no numeric amounts, so local windows with remote amounts cannot occur. The CLI never guesses a missing source. A snapshot `id` not matching `[a-z]+-[0-9a-f]{6}` gives 4, so a device name cannot pass for an ID. An `alias` must have 1–32 Unicode scalars and no control or format characters (Cc, Cf) or line breaks (including U+2028 and U+2029), or the result is also 4.
- Each reading keeps its own success time and failure status. Set root `resultScoped: true` only when this holds. Keep raw percentages and reset times. The panel and sync protocol are unchanged.
- When the selected remote Codex or DeepSeek reading has no numeric amounts, use a complete local reading for the export if amounts are authorized and the remote result has no error or explicit unlimited flag. Use the latest successful local reading on the card with the same provider and matching nonempty account hash, age 0–1200 seconds and exportable amounts. Manual grouping alone is insufficient. Take all currencies, windows, notes and read time together.
- If a usable remote Codex window has no usable local counterpart with the same ID and period, keep the remote windows and time. Only in this case, the local file replaces `balances` with `localCredits` containing a numeric `value` and its own required `readAt` in Unix seconds. Evaluate its age separately. The JSON v1 credit item then carries `readAt` and `--text` shows `credits_age` alongside the windows' `age`. The sending Mac does not need an update. A remote snapshot alone supplies no usable numeric amount.
- Use only values with item status `ok`. A failed refresh yields `error` and masks retained values. Error codes are `auth`, `setup`, `limited`, `network`, `changed`, `other`. No raw messages, names, source IDs, keys, paths, projects or account details are copied to output.
- A missing read time or inconsistent clocks (`readAt > writtenAt` or `writtenAt > asOf`) yield `unknown`. Otherwise `lastKnown: true` (offline result), a reading older than 1,200 seconds, or an item at or past either reset or expiry gives `stale`. Exactly 1,200 seconds is within the age limit. These values are hidden. Expiry never implies a refill. In text, `age` is reading age and omitted reset times are unknown. Durations use the two largest applicable units, truncated.
- After those checks, missing or false `resultScoped` gives `unknown` even when an older v1 file says `partial: false`. Wait for a new export. Unrecognized providers, `measured: false`, MiMo 0% without `measured: true`, and missing expiry for StepFun, Qoder window ID `plan` or Qoder `included` also give `unknown`. Other items are `ok`. All non-ok values are null. No reset time means no countdown.
- With usable items, any non-ok item or `partial` other than false gives a `partial` subscription. Item labels such as `5h=stale` identify individual failures. Source reasons are listed below. An explicit source error always wins for that subscription, even without items. With no usable items, aggregate in order `error`, `stale`, `unknown` (also empty). Use the same rules for the report. Any partial subscription makes the report partial.
- Use `period` when supplied, even if unrecognized. Otherwise use window `id`. Only explicit periods accept `1h` through `23h` without leading zeros. For either field map `5h/five_hour` to `5h`, `weekly/week` to `week`, `monthly/month` to `month`, `daily/day` to `day` and `plan/subscription` to `plan`. Keep `primary` and `secondary`. Everything else becomes `window`. Suffix repeated output names within each subscription from `-2`.
- Keep separate pools in order. Export only authorized numeric remaining amounts, never spending, reset cards or numbers inferred from a display string or rounded percentage. Use decimal arithmetic from input through cache, export and reporting, including subtraction and unit conversions. JSON values are numbers. Render short locale-independent decimals without fixed two-place rounding (`86.21 CNY`, `0.125 USD`). Preserve the number actually stored in older caches until a normal refresh supplies a new reading. Agent text normally uses `balance` for `total` and the kind for other items. Codex credits and DeepSeek use the labels below. Use the [Ollama monthly response](../Tests/Fixtures/quota-cli/ollama.json) for an upgrade test. For an older cache containing only purchased USD, keep `topped_up=3.25 USD` and mark partial. The same response with a recorded `included=12.5 USD` and purchased amount is complete. Prior opt-ins exclude both until renewed.
- Codex uses the usage response's numeric `credits.balance` when `has_credits` is true and `unlimited` is not true. Round only usable Codex credit totals (`kind=total`, `unit=credits`) in both text views to at most two decimal places, ties away from zero. A positive value that rounds to zero displays as `<0.01`. Zero displays as `0`. JSON retains `12345.2229399995` where the default shows `12,345.22 credits` and agent text shows `credits=12345.22`. A single untimed, valid total in credits goes beside the subscription name. Reset cards, rounded display text and percentages supply no credit amount.
- For DeepSeek, keep each currency separate, sorted by currency code at the producer. Export the original `total_balance` as `total`, then each provided `topped_up_balance` and `granted_balance` as `topped_up` and `granted`. Those parts are already in the total. Preserve zeros and omit missing parts. Never add amounts or infer a missing number. Older v1 snapshots with only a total or only parts display exactly those items. Spending history continues to count either both parts or the total for each currency.
- Each authorized, masked subscription is an encodable v1 row. Its `text(asOf:)` and default view use that same row and evaluation time. Keep service-specific parsing in the providers and presentation names in the CLI's [Service](../Sources/PulseBarCLI/Service.swift). The report only filters, numbers and aggregates subscriptions. No provider fetch is part of the CLI.

### Pools and partial results

Both text views use the same safe labels. Preserve the original window order and JSON names such as `5h`, `week`, `week-2`. Never infer pairs from order, reset time or free-form names.

- For Antigravity, map `gemini-5h` and `gemini-weekly` to Gemini, `3p-5h` and `3p-weekly` to Claude pool, and `gemini-argon-wtu-weekly` to Argon. A field such as `claude-pool-week=44%` belongs to that Antigravity subscription. Missing reset times are valid.
- For MiniMax, strip only the final `-5h` or `-weekly` from the ID to identify the pool. Use the reported period even when a `-5h` ID represents a day. Use built-in short labels for `MiniMax-M2.5`, `MiniMax-M3`, `MiniMax-M4` and `general`. Number other nonempty, non-placeholder IDs by first occurrence within each subscription, e.g. `pool2-day`, `pool2-week`. For either provider, number individual windows when pool identity is unavailable, e.g. `w1-week`, `w2-week`. Suffix duplicate labels from `-2`.

Claude, Antigravity and MiniMax export only windows and can be complete over sync. An explicitly unlimited Codex plan also requires no numeric credit amount. Claude extra spending and explicit reset-credit ineligibility do not imply a missing amount. Missing eligibility, a missing or rejected reset-credit response, or a pending check still degrades the reading. Optional input string `partialReason` explains `partial=true` without changing validity or consent. Empty Codex and DeepSeek results stay `unknown`. A recognized reason then appears after `unknown=` and in JSON as `unknownReason`. Export one reason in the order below.

| Agent field after `partial=` or `unknown=` | Evidence |
| --- | --- |
| `remote_amounts` | No usable numeric amount in the remote snapshot or matching local reading. This gives no evidence of a balance on the account. |
| `amount_scope` | Local numeric amounts excluded by export scope |
| `included`, `amount` | Missing Ollama monthly amount or an amount omitted during export |
| `reset_credits`, `reset_expiry`, `note` | Reset credits unavailable, expiry unreadable, or another omitted note. Use the note key only. |
| `display` | Display data only, no numeric amount |
| `unspecified`, `unverified` | CLI labels for a missing or unrecognized reason and a missing completeness flag, respectively |

## Porting and verification

Use [merged-amounts.json](../Tests/Fixtures/quota-cli/merged-amounts.json) with a local reading 180 seconds old after cache reload and a same-account remote reading 30 seconds old through the existing sync format. With amounts enabled, all three views exit 0, use the local read time and show 75% left for Codex. Compare `text` and the ordered decimal `values`. With the old export scope or only the remote member, keep 53% left and exit 1 with `amount_scope` or `remote_amounts` respectively. With a local free Codex account returning only zero credits, preserve 53% left and check the credit and window timestamps separately.

On both platforms, keep the recommendation for agents to use `--text` and include the same time guide in `pulsebar --help` and `pulsebar quota --help`.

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

The input remains v1, with Unix seconds and absent optional fields. [Input extensions](status-file.md) are additive. On Windows use a separate console binary in a dedicated directory to avoid the case-insensitive GUI name `PulseBar.exe`. Keep the same command, per-user registration, snapshot semantics and output. Use the Windows app's status directory. Do not put the GUI directory on PATH.

Evaluate each `*.status.json` at **1800000000** Unix seconds. Compare parsed JSON to `*.json` and exact agent lines to `*.txt`. [machines](../Tests/Fixtures/quota-cli/machines.status.json) covers local, remote, cross-machine and failed remote readings. [aliases](../Tests/Fixtures/quota-cli/aliases.status.json) adds aliases to the same readings. The others omit `machine` and check older snapshots. Expect exit 0 for `current`, 1 for `machines`, `aliases`, `mixed`, `legacy`, `edges` and [clarity](../Tests/Fixtures/quota-cli/clarity.status.json). Check the interleaved pools and per-subscription reasons against [clarity.txt](../Tests/Fixtures/quota-cli/clarity.txt) and the default view at 32 columns. The production CLI has no clock override.

[merge.json](../Tests/Fixtures/quota-cli/merge.json) tests the producer before serialization. Use two Codex members of one account with sync enabled. A comes first among local peers, has 30% left and was read 150 seconds ago. B has 3% left and was read 75 seconds ago. Both reset in 6,000 seconds. `a` and `b` specify devices, `errorA/B` specify subsequent failures. Always select B. A failed B masks the percentage and emits its error. A healthy B retains 3%, with partial status if remote. Check `status` and `exit` for each case.

[amounts.json](../Tests/Fixtures/quota-cli/amounts.json) tests exact amounts and credits. Decode the raw JSON strings in `response` and optional `subscription` directly, with no intermediate binary floats. Reload the resulting cache, enable balances, then compare the ordered JSON numbers as decimals against the `expected` strings, both text formats and the exit code. When supplied, compare `amountText` to the exact sequence of text fields. Use `humanCredits` for the default credit display where provided. In particular, the purchased Ollama amount and the OpenRouter grant must each satisfy `value >= 0.07`. MiMo reports partial due to a note about frozen funds. Run from the project root after an isolated build.

```sh
swift test --filter 'QuotaCLITests|QuotaExportTests|QuotaResultTests|CLIRegistrationTests|StatusFileTests|QuotaExpiryTests|CodexParsing|DeepSeekParsing|deepSeekGivesEveryCurrencyAndPart'
python3 Scripts/test_quota_cli.py "$(swift build --show-bin-path)/PulseBarCLI"
```

Optional `--tokens` on the Python script uses local tiktoken. With tiktoken 0.14.0 and `o200k_base`, the first subscription of `current` used 35 tokens in text and 178 in compact sorted JSON (80.3% fewer). All four used 117 and 509 (77.0% fewer). Both include the final newline and JSON includes the report envelope. These are sample counts for this tokenizer.
