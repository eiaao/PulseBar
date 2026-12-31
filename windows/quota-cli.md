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

**Agents: prefer --text to reduce token use.** Each anonymous subscription gets one English line. Multiple accounts keep export order. The IDs are meaningful within one snapshot only. The provider filter accepts lowercase ASCII letters and digits. Unrecognized services appear as `other`. For programmatic use choose `--json`, with fixed English keys, UTC timestamps and explicit nulls. The two flags are mutually exclusive. Only the default interactive display uses colors and bars. Set `NO_COLOR=1` to disable both.

| Exit | Meaning | Stream |
| --- | --- | --- |
| 0 | Complete result, help or version | stdout |
| 1 | Degraded result, same structure | stdout |
| 2 | Invalid arguments | One stderr line |
| 3 | Snapshot missing or unreadable | One stderr line |
| 4 | Invalid or unsupported snapshot | One stderr line |
| 5 | No matching subscription | One stderr line |

Use only individual values marked `ok`. Failed refreshes mask old numbers as `error`. An offline result, a reading older than 1,200 seconds or a passed reset or expiry produces `stale`. Missing times, inconsistent clocks and legacy v1 snapshots without confirmed result selection produce `unknown`. A subscription with usable values and omissions, notes or a remote result is `partial`.

The command only reads `%LOCALAPPDATA%\PulseBar\status.json`. It never starts the GUI, refreshes, contacts providers, or reads preferences, credentials, logs or private databases. For a custom `--data` directory, set `PULSEBAR_SUPPORT_DIR` to that absolute directory in the calling process. The snapshot ages after the app exits. Turning export off removes only an unchanged file PulseBar can identify. If removal fails, restore access and let the app retry on startup or the next data update. Check edited, replaced or unverified legacy files manually. They may still be readable. Copies cannot be revoked.
