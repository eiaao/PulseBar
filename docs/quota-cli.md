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
pulsebar quota claude --text
pulsebar quota --json
pulsebar quota codex --json
```

**Agents should prefer `--text` to save tokens.** Each anonymous subscription takes one English line. Programs should use `--json` for field access. The default display adds snapshot age and uses bars and color on interactive terminals only. Set `NO_COLOR` to suppress both. Example agent output follows.

```text
codex-1 5h=86% left (reset in 4h32m) week=55% left (reset in 5d12h) age=38s
codex-2 week=70% left (reset in 3d4h) balance=127.5 credits age=38s
```

The helper reads only the optional [status.json](status-file.md) for quota data. It never starts the GUI, contacts the app or a provider, reads credentials, logs or databases, or triggers a refresh. There is no `--refresh`. The Mac default is `~/Library/Application Support/PulseBar/status.json`. Test bundles use their own data name. `PULSEBAR_SUPPORT_DIR` overrides the directory for isolated testing. The app writes atomically with mode 0600. After the GUI quits, the snapshot ages in place. If deletion fails, the file can still be read, even with export off. Restore write access to the directory. The Mac app retries on launch and on data changes. It remembers the identity and modification metadata of its last successful export in local preferences and skips replacements, links, edited files and files without that record, including exports made before this support was added. When removal cannot be confirmed, Settings continues to show a warning. Use **Show in Finder** to inspect the file and delete it manually only if you recognize it and no longer need it. The CLI cannot check the switch or revoke copies.

## Command contract v1

Use `pulsebar quota [provider] [--text | --json]`. Help and version work without a file. For quota, apply these checks in order.

1. Parse the entire command. Accept at most one provider matching ASCII `[a-z0-9]+` and one format, in either order. Repeated flags, `CODEX`, `new-service` and `--refresh` give 2.
2. Open the regular snapshot file (3 if unavailable). Validate all sources before filtering, including unmatched ones (4 on failure). Require version 1, `writtenAt` and a `sources` array. Source `id` and `provider` must be nonempty strings, `name` a string and `windows` an array. Window `id` and `name` are strings and `remaining` is an integer in 0–100. Validate consumed timestamps as integer Unix seconds in 0–253402300799. Optional fields may be absent or null. When present, flags are booleans, `period` and `error` are strings and `balances` is an array of the numeric amounts and enumerated kinds and units below. Ignore `today` and extra fields.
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
| Subscription | `id`, `provider`, `readAt`, `ageSeconds` (reading), `status`, `error`, `windows`, `balances` |
| Window | `name`, `remainingPercent` (integer 0–100), `status`, `resetsAt`, `expiresAt` |
| Balance | `kind` (`total`, `included`, `topped_up`, `granted`), `value` (number), `unit` (`USD`, `CNY`, `EUR`, `credits`), `status`, `resetsAt`, `expiresAt` |

### Evaluation order

- The exporter uses the existing card result. Its retained reading, last successful read time and latest failure must all belong to that member. Failures on other members cannot replace a successful result. Set root `resultScoped: true` only when this holds. This optional input flag does not change the output schema. Preserve raw v1 percentages for existing scripts, including reset windows with their original times.
- Use only values with item status `ok`. A failed refresh yields `error` and masks retained values. Error codes are `auth`, `setup`, `limited`, `network`, `changed`, `other`. No raw messages, names, source IDs, keys, paths, projects or account details are copied to output.
- A missing read time or inconsistent clocks (`readAt > writtenAt` or `writtenAt > asOf`) yield `unknown`. Otherwise `lastKnown: true` (offline result), a reading older than 1,200 seconds, or an item at or past either reset or expiry gives `stale`. Exactly 1,200 seconds is within the age limit. These values are hidden. Expiry never implies a refill. In text, `age` is reading age and omitted reset times are unknown. Durations use the two largest applicable units, truncated.
- After those checks, missing or false `resultScoped` gives `unknown` even when an older v1 file says `partial: false`. Wait for a new export. Unrecognized providers, `measured: false`, MiMo 0% without `measured: true`, and missing expiry for StepFun, Qoder window ID `plan` or Qoder `included` also give `unknown`. Other items are `ok`. All non-ok values are null. No reset time means no countdown.
- With usable items, any non-ok item or `partial` other than false gives a `partial` subscription. This includes notes, remote results and omitted amounts. An explicit source error always wins for that subscription, even without items. With no usable items, aggregate in order `error`, `stale`, `unknown` (also empty). Use the same rules for the report. Any partial subscription makes the report partial.
- Use `period` when supplied, even if unrecognized. Otherwise use window `id`. Only explicit periods accept `1h` through `23h` without leading zeros. For either field map `5h/five_hour` to `5h`, `weekly/week` to `week`, `monthly/month` to `month`, `daily/day` to `day` and `plan/subscription` to `plan`. Keep `primary` and `secondary`. Everything else becomes `window`. Suffix repeated output names within each subscription from `-2`.
- Keep separate pools in order. Export only authorized numeric remaining amounts, never spending, reset cards or numbers inferred from a display string or rounded percentage. Use decimal arithmetic from input through cache, export and reporting, including subtraction and unit conversions. JSON values are numbers. Render short locale-independent decimals without fixed two-place rounding (`86.21 CNY`, `0.125 USD`). Preserve the number actually stored in older caches until a normal refresh supplies a new reading. The text label for `total` is `balance`. Other labels match their kind. Use the [Ollama monthly response](../Tests/Fixtures/quota-cli/ollama.json) for an upgrade test. For an older cache containing only purchased USD, keep `topped_up=3.25 USD` and mark partial. The same response with a recorded `included=12.5 USD` and purchased amount is complete. Prior opt-ins exclude both until renewed.

## Porting and verification

The input remains v1, with Unix seconds and absent optional fields. [Input extensions](status-file.md) are additive. On Windows use a separate console binary in a dedicated directory to avoid the case-insensitive GUI name `PulseBar.exe`. Keep the same command, per-user registration, snapshot semantics and output. Use the Windows app's status directory. Do not put the GUI directory on PATH.

Evaluate each `*.status.json` at **1800000000** Unix seconds. Compare parsed JSON to `*.json` and exact agent lines to `*.txt`. Expect exit 0 for `current`, 1 for `mixed`, `legacy` and `edges`. The production CLI has no clock override. [merge.json](../Tests/Fixtures/quota-cli/merge.json) tests the producer before serialization. Use two Codex members of one account with sync enabled. A comes first among local peers, has 30% left and was read 150 seconds ago. B has 3% left and was read 75 seconds ago. Both reset in 6,000 seconds. `a` and `b` specify devices, `errorA/B` specify subsequent failures. Always select B. A failed B masks the percentage and emits its error. A healthy B retains 3%, with partial status if remote. Check `status` and `exit` for each case. [amounts.json](../Tests/Fixtures/quota-cli/amounts.json) tests exact amounts and credits. Decode the raw JSON strings in `response` and optional `subscription` directly, with no intermediate binary floats. Reload the resulting cache, enable balances, then compare the ordered JSON numbers as decimals against the `expected` strings, both text formats and the exit code. In particular, the purchased Ollama amount and the OpenRouter grant must each satisfy `value >= 0.07`. MiMo reports partial due to a note about frozen funds. Run from the project root after an isolated build.

```sh
swift test --filter 'QuotaCLITests|QuotaExportTests|QuotaResultTests|CLIRegistrationTests|StatusFileTests'
python3 Scripts/test_quota_cli.py "$(swift build --show-bin-path)/PulseBarCLI"
```

Optional `--tokens` on the Python script uses local tiktoken. With tiktoken 0.14.0 and `o200k_base`, the first subscription of `current` used 39 tokens in text and 174 in compact sorted JSON (77.6% fewer). All four used 123 and 493 (75.1% fewer). Both include the final newline and JSON includes the report envelope. These are sample counts for this tokenizer.
