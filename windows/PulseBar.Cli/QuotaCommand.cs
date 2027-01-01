using System.Text.Json;

namespace PulseBar.QuotaCli;

static class QuotaCommand
{
    const string Help = """
        Usage: pulsebar quota [provider] [--text | --json]
               pulsebar --help | --version
               pulsebar quota --help

        Read the last exported status.json. No refresh or network access.
        In PulseBar Settings > About & updates > Data for Scripts,
        enable Write status.json.
        Default: remaining quota, credits and balances by anonymous subscription.
        Agents: prefer --text to reduce token use (one English line per subscription).
        Programs: use --json for field-by-field parsing (schema v1, UTC).

        Time fields
          age=38s          This subscription was last read successfully 38 seconds ago.
          reset=4h32m      This quota window resets in 4 hours 32 minutes.
          expires=2d0h     This plan or balance expires in 2 days.
          snapshot 5s ago  The status file was written 5 seconds ago.
          machine=local    This reading or error comes from this machine.
          machine=mac-9abb8e  It comes from the synced machine with this
                           anonymous id, shown in Settings > Devices.
          machine_alias=mf  The script alias given in Settings > Devices;
                           other characters are quoted and escaped.

        Examples:
          pulsebar quota
          pulsebar quota codex
          pulsebar quota codex --text
          pulsebar quota claude --text
          pulsebar quota deepseek
          pulsebar quota --json
          pulsebar quota codex --json
        """;

    const string Details = """

        Example with --text:
          codex-1 left 5h=86% reset=4h32m week=55% reset=5d12h credits=10.25 age=38s machine=local
          deepseek-1 total=63.42 CNY topped_up=60 CNY granted=3.42 CNY age=38s machine=mac-9abb8e machine_alias="书房 \"PC\""

        left means remaining quota. Missing times are unknown. No status means ok.
        DeepSeek totals already include the listed parts of the same currency.
        Codex credits use up to two decimals. Use --json for the exact amount.
        credits_age is the age of local credits when age refers to synced windows.
        machine marks the machine that provided the reading or error: local for
        this machine, an anonymous id otherwise (machine=unknown in old snapshots).
        machine_alias names that machine with the script alias from Settings > Devices,
        if one is set. Simple names print as-is; the rest are quoted with \ and " escaped.
        credits_machine marks the machine of separately read credits, credits_machine_alias its alias.
        Settings > Devices shows each machine's anonymous id next to its name.
        Missing amounts are not zero. Check individual items and partial reasons.
          partial=reset_credits  Reset credits unavailable, separate from reset times.
          partial=remote_amounts No usable local amount for the synced reading.
          unknown=remote_amounts No usable local amount and no quota windows.
          partial=amount_scope   Write status.json excludes amounts. To opt in,
                                 turn it off and back on in Settings.
          partial=unspecified    No recognized reason in the snapshot.

        ok       current values
        partial  some values usable, others missing or unavailable
        stale    older than 20 minutes, reset passed or expired
        unknown  no verifiable reading or legacy snapshot without result provenance
        error    last refresh failed
        Exit: 0 ok, 1 degraded report, 2 usage, 3 missing/disabled/unreadable,
              4 invalid/unsupported snapshot, 5 no match.
        """;

    public static (int Code, string Output) Run(string[] args, Func<byte[]> read, long now, string version, bool color, int width = 80)
    {
        if (args is ["--version"]) return (0, $"pulsebar {version}");
        if (args is ["--help"]) return (0, Help);
        if (args is ["quota", "--help"]) return (0, Help + "\n" + Details);
        const string usage = "Usage: pulsebar quota [provider] [--text | --json]";
        if (args is not ["quota", ..]) return (2, usage);
        string? mode = null, filter = null;
        foreach (var arg in args.Skip(1))
        {
            if (mode == null && arg is "--text" or "--json") mode = arg;
            else if (filter == null && arg.Length > 0 && arg.All(c => c is >= 'a' and <= 'z' or >= '0' and <= '9')) filter = arg;
            else return (2, usage);
        }

        byte[] bytes;
        try { bytes = read(); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or ArgumentException or NotSupportedException)
        { return (3, "Cannot read status.json. Enable Write status.json in PulseBar Settings > About & updates > Data for Scripts."); }
        QuotaReport report;
        try { report = QuotaReport.Read(bytes, now, filter); }
        catch (JsonException) { return (4, "Invalid or unsupported status.json."); }
        if (report.Subscriptions.Count == 0) return (5, "No matching subscriptions.");
        var output = mode switch
        {
            "--json" => JsonSerializer.Serialize(report, QuotaJson.Default.QuotaReport),
            "--text" => string.Join('\n', report.Subscriptions.Select(s => s.Text(report.AsOf))),
            _ => new QuotaDisplay(report.AsOf, width, color).Render(report),
        };
        return (report.Status == "ok" ? 0 : 1, output);
    }
}
