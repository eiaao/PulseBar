using System.Globalization;
using System.Text.Json;

namespace PulseBar.QuotaCli;

static class QuotaCommand
{
    const string Help = """
        Usage: pulsebar quota [provider] [--text | --json]

        Read the last exported status.json. Enable it in PulseBar Settings > About & Updates.
        No refresh or network access. Only use values marked ok.
        Agents: prefer --text to reduce token use (one line per subscription).
        Use --json for structured fields and UTC timestamps.

        Examples:
          pulsebar quota
          pulsebar quota codex --text
          pulsebar quota claude --json

        Exit codes: 0 complete, 1 degraded, 2 invalid arguments, 3 unavailable snapshot,
                    4 invalid snapshot, 5 no matching subscriptions.
        """;

    public static (int Code, string Output) Run(string[] args, Func<byte[]> read, long now, string version, bool terminal)
    {
        if (args is ["--version"]) return (0, $"pulsebar {version}");
        if (args is ["--help"]) return (0, "pulsebar --help | --version | quota --help\n\n" + Help);
        if (args is ["quota", "--help"]) return (0, Help);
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
        { return (3, "Cannot read status.json. Enable export in PulseBar Settings > About & Updates."); }
        QuotaReport report;
        try { report = QuotaReport.Read(bytes, now, filter); }
        catch (JsonException) { return (4, "Invalid or unsupported status.json."); }
        if (report.Subscriptions.Count == 0) return (5, "No matching subscriptions.");
        return (report.Status == "ok" ? 0 : 1, mode == "--json" ? JsonSerializer.Serialize(report, QuotaJson.Default.QuotaReport)
            : Format(report, mode == "--text", terminal && mode == null));
    }

    static string Duration(long? seconds) => seconds switch
    {
        null => "unknown",
        >= 86400 => $"{seconds / 86400}d{seconds / 3600 % 24}h",
        >= 3600 => $"{seconds / 3600}h{seconds / 60 % 60}m",
        >= 60 => $"{seconds / 60}m{seconds % 60}s",
        _ => $"{seconds}s",
    };

    static string Format(QuotaReport report, bool compact, bool color)
    {
        string Timing(DateTime? reset, DateTime? expiry)
        {
            string Until(DateTime at) => Duration((long)(at - report.AsOf).TotalSeconds);
            return (reset is not { } r ? "" : r <= report.AsOf ? " (reset passed)" : $" (reset in {Until(r)})")
                + (expiry is not { } e ? "" : e <= report.AsOf ? " (expired)" : $" (expires in {Until(e)})");
        }
        string Bar(int percent)
        {
            if (!color) return "";
            var cells = (percent + 5) / 10;
            return $"\x1b[{(percent <= 10 ? 31 : 36)}m[{new string('#', cells)}{new string('-', 10 - cells)}]\x1b[0m ";
        }
        List<string> lines = [];
        if (!compact) lines.Add($"PulseBar quota  |  snapshot age {Duration(report.AgeSeconds)}  |  {report.Status}");
        foreach (var s in report.Subscriptions)
        {
            var title = s.Id + (s.Error != null ? " error=" + s.Error : s.Status == "ok" ? "" : " " + s.Status);
            List<string> items = [];
            var sep = compact ? "=" : "  ";
            foreach (var w in s.Windows)
                items.Add(w.Name + sep + (w.RemainingPercent is int n ? $"{Bar(n)}{n}% left" : w.Status) + Timing(w.ResetsAt, w.ExpiresAt));
            foreach (var b in s.Balances)
                items.Add((b.Kind == "total" ? "balance" : b.Kind) + sep +
                    (b.Value?.ToString("0.############################", CultureInfo.InvariantCulture) ?? b.Status) + " " + b.Unit + Timing(b.ResetsAt, b.ExpiresAt));
            if (compact) lines.Add(string.Join(' ', [title, .. items, "age=" + Duration(s.AgeSeconds)]));
            else
            {
                lines.Add($"{title}  |  age {Duration(s.AgeSeconds)}");
                lines.AddRange(items.Select(item => "  " + item));
            }
        }
        return string.Join('\n', lines);
    }
}
