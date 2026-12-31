using System.Globalization;
using static PulseBar.QuotaCli.QuotaDisplay;

namespace PulseBar.QuotaCli;

sealed partial record Subscription
{
    QuotaService Service => new(Provider);
    string? Problem => Error != null ? "error=" + Error : Status == "ok" ? null : Status;

    public string Text(DateTime now)
    {
        List<string> words = [Id];
        if (Problem is { } problem) words.Add(problem);
        if (Windows.Any(w => w.RemainingPercent != null)) words.Add("left");
        foreach (var w in Windows)
        {
            words.Add($"{w.Name}=" + (w.RemainingPercent is int n ? $"{n}%" : w.Status));
            words.AddRange(Timing(now, w.ResetsAt, w.ExpiresAt, compact: true));
        }
        foreach (var b in Balances)
        {
            var key = Service.AmountKey(b);
            words.Add($"{key}={Value(b)}" + (key == "credits" ? "" : " " + b.Unit));
            words.AddRange(Timing(now, b.ResetsAt, b.ExpiresAt, compact: true));
        }
        words.Add("age=" + Duration(AgeSeconds));
        return string.Join(' ', words);
    }

    public IEnumerable<string> Terminal(QuotaDisplay display)
    {
        List<string> header = [$"{Service.Title} #{Id[(Provider.Length + 1)..]}"];
        if (Problem is { } problem) header.Add(problem);
        List<(string Label, Amount Amount)> amounts = [];
        foreach (var b in Balances)
        {
            var key = Service.AmountKey(b);
            // Codex 的独立积分放在账号旁边。有期限的金额保留在明细里，以免丢失时间。
            if (key == "credits" && b.ResetsAt == null && b.ExpiresAt == null)
                header.Add(b.Value == null ? $"credits {b.Status}" : $"{Value(b)} credits");
            else
                amounts.Add((key switch
                {
                    "total" => "Total", "topped_up" => "Topped Up", "granted" => "Granted",
                    "included" => "Included", _ => "Balance",
                }, b));
        }
        header.Add(AgeSeconds is null ? "read time unknown" : $"read {Duration(AgeSeconds)} ago");
        yield return display.Group(header, Status);

        int windowWidth = Math.Max(4, Windows.Select(w => w.Name.Length).DefaultIfEmpty().Max());
        foreach (var w in Windows)
        {
            var value = w.RemainingPercent is int n ? $"{n,3}% left" : w.Status;
            yield return display.Row(w.Name, windowWidth, value, w.ResetsAt, w.ExpiresAt, gap: 1);
        }
        int labelWidth = amounts.Select(a => a.Label.Length).DefaultIfEmpty().Max();
        foreach (var (label, b) in amounts)
            yield return display.Row(label, labelWidth, $"{Value(b)} {b.Unit}", b.ResetsAt, b.ExpiresAt, gap: 2);
    }
}

/// 先按可见宽度排列字段，再加颜色。金额与单位是一个字段，不从中间拆开。
readonly record struct QuotaDisplay(DateTime Now, int Width, bool Color)
{
    internal static string Value(Amount amount) =>
        amount.Value?.ToString("0.############################", CultureInfo.InvariantCulture) ?? amount.Status;

    internal static string Duration(long? seconds) => seconds switch
    {
        null => "unknown",
        >= 86400 => $"{seconds / 86400}d{seconds / 3600 % 24}h",
        >= 3600 => $"{seconds / 3600}h{seconds / 60 % 60}m",
        >= 60 => $"{seconds / 60}m{seconds % 60}s",
        _ => $"{seconds}s",
    };

    internal static IEnumerable<string> Timing(DateTime now, DateTime? reset, DateTime? expiry, bool compact)
    {
        string Until(DateTime at) => Duration((long)(at - now).TotalSeconds);
        if (reset is { } r)
            yield return (compact ? "reset=" : "reset ") + (r <= now ? "passed" : (compact ? "" : "in ") + Until(r));
        if (expiry is { } e)
            yield return e <= now ? "expired" : (compact ? "expires=" : "expires in ") + Until(e);
    }

    string Wrap(IEnumerable<string> parts, int indent)
    {
        List<string> lines = [];
        var line = "";
        foreach (var part in parts)
        {
            if (line.Length > 0 && line.Length + 2 + part.Length <= Width)
            {
                line += "  " + part;
                continue;
            }
            if (line.Length > 0) lines.Add(line);
            int padding = lines.Count == 0 ? indent : indent + 2;
            line = new string(' ', Math.Clamp(Width - part.Length, 0, padding)) + part;
        }
        lines.Add(line);
        return string.Join('\n', lines);
    }

    internal string Group(List<string> parts, string status)
    {
        var text = Wrap(parts, 0);
        return Color ? $"\x1b[1;{(status == "ok" ? 36 : 33)}m{text}\x1b[0m" : text;
    }

    internal string Row(string name, int labelWidth, string value, DateTime? reset, DateTime? expiry, int gap)
    {
        var first = name.PadRight(labelWidth + gap) + value;
        var parts = new List<string>();
        if (2 + first.Length <= Width) parts.Add(first);
        else
        {
            parts.Add(name);
            parts.Add(value.TrimStart());
        }
        parts.AddRange(Timing(Now, reset, expiry, compact: false));
        return Wrap(parts, 2);
    }

    public string Render(QuotaReport report)
    {
        var age = report.AgeSeconds is null ? "snapshot age unknown" : $"snapshot {Duration(report.AgeSeconds)} ago";
        List<string> groups = [Group(["PulseBar quota", report.Status, age], report.Status)];
        foreach (var subscription in report.Subscriptions)
            groups.Add(string.Join('\n', subscription.Terminal(this)));
        return string.Join("\n\n", groups);
    }
}
