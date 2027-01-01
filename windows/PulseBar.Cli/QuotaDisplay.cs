using System.Globalization;
using System.Text;
using static PulseBar.QuotaCli.QuotaDisplay;

namespace PulseBar.QuotaCli;

sealed partial record Subscription
{
    QuotaService Service => new(Provider);

    string Value(Amount amount, bool compact)
    {
        if (amount.Value is not { } value) return amount.Status;
        if (Service.AmountKey(amount) != "credits")
            return value.ToString("0.############################", CultureInfo.InvariantCulture);
        var rounded = decimal.Round(value, 2, MidpointRounding.AwayFromZero);
        if (value > 0 && rounded == 0) return "<0.01";
        return rounded.ToString(compact ? "0.##" : "#,##0.##", CultureInfo.InvariantCulture);
    }

    static string CreditAge(DateTime readAt, DateTime now) => Duration(readAt <= now ? (long)(now - readAt).TotalSeconds : null);

    /// 本机写 local，其余用匿名机器号；旧快照没有它。
    internal static string Where(Machine? machine) => machine is { } m ? m.Local ? "local" : m.Id : "unknown";
    /// 报告里的写法：有别名先写别名，再括注是本机还是机器号；旧快照没有它。
    internal static string Place(Machine? machine) => machine switch
    {
        null => "unknown machine",
        { Local: true, Alias: { } a } => $"{a} (this machine)",
        { Alias: { } a } => $"{a} ({machine.Id})",
        { Local: true } => "this machine",
        _ => machine.Id,
    };
    /// 一行文字里写的别名：只含文字、数字、-、_、. 时原样；其余加引号并转义 \ 和 "。
    static string Script(string alias)
    {
        foreach (var r in alias.EnumerateRunes())
            if (!Safe(r)) return "\"" + alias.Replace("\\", "\\\\").Replace("\"", "\\\"") + "\"";
        return alias;
        static bool Safe(Rune r) => Rune.IsLetter(r) || Rune.IsNumber(r) || r.Value is '-' or '_' or '.';
    }

    /// 积分括注里的机器：有别名只写别名，本机在这行里已经说明。
    static string Credit(Machine? machine) => machine?.Alias is { } alias ? alias : Place(machine);

    public string Text(DateTime now)
    {
        List<string> words = [Id];
        if (Error != null) words.Add("error=" + Error);
        else if (Status != "ok") words.Add(Reason == null ? Status : $"{Status}={Reason}");
        if (Windows.Any(w => w.RemainingPercent != null)) words.Add("left");
        foreach (var w in Windows)
        {
            words.Add($"{w.TextKey}=" + (w.RemainingPercent is int n ? $"{n}%" : w.Status));
            words.AddRange(Timing(now, w.ResetsAt, w.ExpiresAt, compact: true));
        }
        foreach (var b in Balances)
        {
            var key = Service.AmountKey(b);
            words.Add($"{key}={Value(b, compact: true)}" + (key == "credits" ? "" : " " + b.Unit));
            if (b.ReadAt is { } at) words.Add("credits_age=" + CreditAge(at, now));
            if (b.Machine is { } m)
            {
                words.Add("credits_machine=" + Where(m));
                if (m.Alias is { } a) words.Add("credits_machine_alias=" + Script(a));
            }
            words.AddRange(Timing(now, b.ResetsAt, b.ExpiresAt, compact: true));
        }
        words.Add("age=" + Duration(AgeSeconds));
        words.Add("machine=" + Where(Machine));
        if (Machine?.Alias is { } alias) words.Add("machine_alias=" + Script(alias));
        return string.Join(' ', words);
    }

    public IEnumerable<string> Terminal(QuotaDisplay display)
    {
        List<string> header = [$"{Service.Title} #{Id[(Provider.Length + 1)..]}"];
        if (Error != null) header.Add("ERROR " + Error);
        else if (Status != "ok") header.Add(Status);
        string? creditStatus = null;
        List<(string Label, Amount Amount)> amounts = [];
        foreach (var b in Balances)
        {
            var key = Service.AmountKey(b);
            // Codex 的独立积分放在账号旁边。有期限的金额保留在明细里，以免丢失时间。
            if (key == "credits" && Balances.Count == 1 && b.ResetsAt == null && b.ExpiresAt == null)
            {
                if (b.Value == null) creditStatus = b.Status;
                else
                {
                    header.Add($"{Value(b, compact: false)} credits");
                    // 括注里本机积分只写别名，本身就在这行说明了来源。
                    if (b.ReadAt is { } at) header.Add($"({CreditAge(at, display.Now)} ago on {Credit(b.Machine)})");
                }
            }
            else
                amounts.Add((key switch
                {
                    "total" => "Total", "topped_up" => "Topped Up", "granted" => "Granted",
                    "included" => "Included", "credits" => "Total", _ => "Balance",
                }, b));
        }
        var subject = Balances.FirstOrDefault()?.ReadAt == null ? "" : "windows ";
        header.Add(subject + (AgeSeconds is null ? "read time unknown" : $"read {Duration(AgeSeconds)} ago"));
        // 单独成段，窄终端按它自己的宽度折行。
        header.Add("on " + Place(Machine));
        yield return display.Group(header, Status);
        if (creditStatus != null) yield return display.Row("Credits", "Credits".Length, creditStatus, null, null, gap: 2);

        int windowWidth = Windows.Select(w => w.Title.Length).DefaultIfEmpty().Max();
        foreach (var w in Windows)
        {
            var value = w.RemainingPercent is int n ? $"{n,3}% left" : w.Status;
            yield return display.Row(w.Title, windowWidth, value, w.ResetsAt, w.ExpiresAt, gap: 1);
        }
        int labelWidth = amounts.Select(a => a.Label.Length).DefaultIfEmpty().Max();
        foreach (var (label, b) in amounts)
            yield return display.Row(label, labelWidth, $"{Value(b, compact: false)} {b.Unit}", b.ResetsAt, b.ExpiresAt, gap: 2);
        if (Reason != null) yield return display.Explain(Reason, Provider == "codex" && Balances.Count == 0);
    }
}

/// 先按可见宽度排列字段，再加颜色。金额与单位是一个字段，不从中间拆开。
readonly record struct QuotaDisplay(DateTime Now, int Width, bool Color)
{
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

    internal string Explain(string reason, bool missingCredits)
    {
        var detail = reason switch
        {
            "remote_amounts" => "Remote snapshot omits amounts",
            "amount_scope" => "Amounts outside export scope",
            "included" => "Plan amount unavailable",
            "amount" => "Amount unavailable",
            "reset_credits" => "Reset credits unavailable",
            "reset_expiry" => "Reset credit expiry unknown",
            "note" => "Additional note in app",
            "display" => "No numeric amount",
            "unverified" => "Completeness unknown",
            _ => "Snapshot reason unknown",
        };
        var parts = new List<string>();
        if (detail.Length > Width && detail.LastIndexOf(' ', Math.Max(0, Width - 2)) is > 0 and var split)
        {
            parts.Add(detail[..split]);
            detail = detail[(split + 1)..];
        }
        parts.Add(detail);
        if (missingCredits && reason is "remote_amounts" or "amount_scope" or "display" or "amount" or "unspecified")
            parts.Add("See quota --help");
        return Wrap(parts, 2);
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
