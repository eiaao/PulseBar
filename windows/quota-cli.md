# Read quota from Windows

[简体中文](README.md#用命令行查额度)

1. Open **Settings → About & updates → Data for Scripts** and turn on **Write status.json**. Export starts off. Existing users who already enabled export keep the earlier scope until they turn it off and back on. Enabling it now includes available balances and credits alongside quota windows, reset times and today’s token count.
2. Choose **Register command**. Fully quit your terminal application and reopen it. PulseBar appends the bundled `cli` directory to your user PATH. If the folder or another command is already on PATH, use the full path shown in Settings. Check resolution with `Get-Command pulsebar -All` in PowerShell or `where pulsebar` in cmd. In the GUI installation directory, cmd can pick the GUI executable first.
3. **Unregister** removes only the entry this copy added. Registration and export are independent. Installed updates replace the command in place. Unregister before moving an unpacked copy.

```powershell
pulsebar --help
pulsebar --version
pulsebar quota --help
pulsebar quota
pulsebar quota codex
pulsebar quota claude --text
pulsebar quota --json
& "$env:LOCALAPPDATA\top.pulsebar.app\current\cli\pulsebar.exe" quota codex --json
```

The last example uses the default installation path without registration. In cmd use the following form.

```bat
"%LOCALAPPDATA%\top.pulsebar.app\current\cli\pulsebar.exe" quota --text
```

With Windows interoperability enabled, WSL can run `pulsebar.exe quota --text` when it inherits the updated Windows PATH. Otherwise use the mounted path to the Windows executable.

```sh
"/mnt/c/Users/<Windows user>/AppData/Local/top.pulsebar.app/current/cli/pulsebar.exe" quota --text
```

## Reading results

The default view groups readings by anonymous subscription. Codex credits appear beside the account number. DeepSeek totals include the listed parts of the same currency. On narrow terminals, times can move to another line while amounts stay with their units. Only interactive output uses color. Set `NO_COLOR=1` or `TERM=dumb` to turn it off.

**Agents: prefer --text to reduce token use.** Each anonymous subscription gets one English line. Multiple accounts keep export order. The IDs are meaningful within one snapshot only. The provider filter accepts lowercase ASCII letters and digits. Unrecognized services appear as `other`. For programmatic use choose `--json`, with fixed English keys, UTC timestamps and explicit nulls. The two flags are mutually exclusive.

```text
codex-1 left 5h=86% reset=4h32m credits=12345.22 age=38s machine=local
codex-2 partial=amount_scope left 5h=77% age=42s machine=mac-9abb8e machine_alias="书房 \"PC\""
minimax-1 left pool1-5h=83% pool2-day=61% pool2-week=19% pool1-week=37% age=38s machine=local
deepseek-1 total=12.5 USD topped_up=10 USD granted=2.5 USD age=38s machine=windows-7c2e1f
```

`left` means remaining quota. The first subscription was last read successfully 38 seconds ago. Its five-hour window resets in 4 hours 32 minutes. `expires` gives the time until expiry. The default view shows when PulseBar wrote the snapshot separately. Missing amounts are omitted. An explicit zero remains visible.

`machine` marks the machine that provided the reading or error: `local` for this machine, an anonymous id otherwise, and `machine=unknown` in snapshots written before the field existed. `machine_alias` names that machine with the script alias set in Settings → Devices, if one is set; names with only letters, digits, `-`, `_` and `.` print as-is, the rest are quoted with `\` and `"` escaped. The default view writes `on this machine` or `on <id>`, or with an alias `on mf (this machine)` and `on 书房 "PC" (windows-7c2e1f)`; separately read credits show for example `(3m0s ago on mf)`. Settings → Devices shows each machine's anonymous id next to its name and sets these aliases. In JSON v1, `subscriptions[].machine` is `{"id": "...", "local": true|false}` with an optional `alias`, or `null` in old snapshots. A malformed id or alias fails validation with exit 4.

| Exit | Meaning | Stream |
| --- | --- | --- |
| 0 | Complete result, help or version | stdout |
| 1 | Degraded result, same structure | stdout |
| 2 | Invalid arguments | One stderr line |
| 3 | Snapshot missing or unreadable | One stderr line |
| 4 | Invalid or unsupported snapshot | One stderr line |
| 5 | No matching subscription | One stderr line |

Use only individual values marked `ok`. Failed refreshes mask old numbers as `error`. An offline result, a reading older than 1,200 seconds or a passed reset or expiry produces `stale`. Missing times, inconsistent clocks and legacy v1 snapshots without confirmed result selection produce `unknown`. A subscription with usable values and missing information is `partial`. Complete remote windows can be `ok`.

Both text views round valid Codex credit totals to at most two decimal places. The default shows `12,345.22 credits`. A positive amount that rounds to zero appears as `<0.01`. Use `--json` for the exact number, such as `12345.2229399995`. MiniMax pool numbers apply within one subscription. Antigravity distinguishes Gemini, Claude pool and Argon. JSON v1 keeps window order and short names such as `week` and `week-2`.

When a synced card selects another computer, PulseBar can still export a complete local Codex or DeepSeek reading. Both reads must have succeeded, the account must match, and the local amounts must be authorized and at most 20 minutes old. The local windows, amounts and read time travel together. The panel keeps its original selection.

If the local Codex reading lacks an active window with the same ID and period, `age` describes the synced windows and `credits_age` describes the local credits. In that case `credits_machine` marks the machine of the credits (with `credits_machine_alias` beside it) while `machine` and `machine_alias` stay on the synced one, and the default view writes for example `(3m0s ago on this machine)` — or `(3m0s ago on mf)` when the local machine has a script alias. The CLI checks each reading separately. In JSON v1, only those credits have their own `readAt` and `machine`. Older commands still read the windows.

With `amount_scope`, turn **Write status.json** off and back on only if you want to include amounts. With `remote_amounts`, sync omits numeric amounts and no suitable local reading is available. Codex with valid windows shows `partial=remote_amounts`. DeepSeek without usable items shows `unknown=remote_amounts`. Both exit 1. For empty Codex and DeepSeek results, JSON v1 includes `unknownReason` when the snapshot gives a recognized reason.

With `reset_credits`, the reset card count is unavailable even if the window reset time is known. Older exports can show `unspecified` for an unknown reason or `unverified` for a missing completeness flag.

The command only reads `%LOCALAPPDATA%\PulseBar\status.json`. It never starts the GUI, refreshes, contacts providers, or reads preferences, credentials, logs or private databases. For a custom `--data` directory, set `PULSEBAR_SUPPORT_DIR` to that absolute directory in the calling process. The snapshot ages after the app exits. Turning export off removes only an unchanged file PulseBar can identify. If removal fails, restore access and let the app retry on startup or the next data update. Check edited, replaced or unverified legacy files manually. They may still be readable. Copies cannot be revoked.
