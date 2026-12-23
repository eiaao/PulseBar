namespace PulseBar;

/// 一个额度窗口。`Kind` 是词条 window.* 的后半段，"verbatim" 时直接显示 Name；`Name` 是它属于哪个额度池，主额度为空，以 @ 开头的是词条。
/// `DurationSeconds` 厂商没给就留空，不猜。
public sealed record QuotaWindow(string Id, string Kind, string? Name, double UsedPercent, DateTimeOffset? ResetsAt, double? DurationSeconds)
{
    public double Remaining => Math.Clamp(100 - UsedPercent, 0, 100);
    public string Label => TextOf(Kind, Name, DurationSeconds, false);
    public string Short => TextOf(Kind, Name, DurationSeconds, true);
    /// 5 小时一类的短窗口：每天清零几次，不记每日变化。
    public bool IsShort => DurationSeconds is > 0 and var d ? d <= 24 * 3600 : Id == "5h" || Id.EndsWith("-5h");

    /// 窗口名字按种类和额度池现拼，历史记录里也只存这两项，切换语言后跟着变。
    public static string TextOf(string kind, string? name, double? seconds, bool brief)
    {
        var shown = name is null ? "" : brief ? PoolName(name) : Resolve(name);
        return kind == "verbatim" ? shown : I18n.t($"window.{kind}{(brief ? ".short" : "")}", ("name", shown), ("unit", shown), ("hours", Math.Round((seconds ?? 0) / 3600)));
    }

    static string Resolve(string name) => name.StartsWith('@') ? I18n.t(name[1..]) : name;
    /// “MiniMax-M3”缩成“M3”，窄的地方才放得下。
    public static string PoolName(string name) => Resolve(name) is var n && n.StartsWith("minimax-", StringComparison.OrdinalIgnoreCase) && n.Length > 8 ? n[8..] : n;

    /// 按时间进度应该用掉的百分比；重置时间不明时为空。
    public double? ExpectedUsed(DateTimeOffset now)
    {
        if (ResetsAt is not { } at || DurationSeconds is not (> 0 and var duration)) return null;
        var left = (at - now).TotalSeconds;
        return left > 0 && left <= duration ? (duration - left) / duration * 100 : null;
    }

    /// 按当前速度会在重置前用完时，还能用多久。
    public TimeSpan? RunsOutIn(DateTimeOffset now)
    {
        if (ExpectedUsed(now) is not { } expected || UsedPercent <= expected || UsedPercent <= 0) return null;
        var left = (ResetsAt!.Value - now).TotalSeconds;
        var seconds = Remaining / (UsedPercent / Math.Max(1, DurationSeconds!.Value - left));
        return seconds < left ? TimeSpan.FromSeconds(seconds) : null;
    }

    public static string KindFor(double? seconds, bool scoped)
    {
        var hours = (seconds ?? 0) / 3600;
        var period = hours <= 0 ? "generic" : hours >= 24 * 27 ? "monthly" : hours >= 24 * 6 ? "weekly" : hours >= 23 ? "daily" : Math.Round(hours) == 5 ? "fiveHour" : "hours";
        return scoped ? "scoped." + period : period;
    }

    public static QuotaWindow ForDuration(string id, string? name, double used, DateTimeOffset? resetsAt, double? seconds) => new(id, KindFor(seconds, name is not null), name, used, resetsAt, seconds);
}

public sealed record ResetCredit(Msg Label, int Count, DateTimeOffset? ExpiresAt, Msg? Refills);
public sealed record Balance(Msg Label, Msg Value, Msg? Detail);
/// 按量付费账户里一笔余额的数值，用来记录每日花费。`Kind` 是 topped_up、granted 或 total。
public sealed record BalanceAmount(string Currency, string Kind, double Value);

public sealed record ProviderSnapshot(string? Plan, DateTimeOffset FetchedAt)
{
    public List<QuotaWindow> Windows { get; init; } = [];
    public List<ResetCredit> Resets { get; init; } = [];
    public List<Balance> Balances { get; init; } = [];
    /// 主数据成功、附加信息失败时写在这里，不让失败看起来像“没有”。
    public List<Msg> Notes { get; init; } = [];
    public List<BalanceAmount> Amounts { get; init; } = [];
    /// 上次向服务端查 Claude 重置卡的时间；这个查询单独限频，其余时候沿用上次的结果。
    public DateTimeOffset? ResetsFetchedAt { get; init; }
    [System.Text.Json.Serialization.JsonIgnore] public QuotaWindow? Tightest => Windows.MinBy(w => w.Remaining);
}

/// 把窗口整理成“5h + 周”的对照。成对的池至少两个时用矩阵，正好一个时突出它，否则按原顺序列。
public sealed record QuotaLayout(List<(string? Name, QuotaWindow Five, QuotaWindow Week)> Pairs, List<QuotaWindow> Primary, List<QuotaWindow> Extras, List<QuotaWindow> Rings)
{
    public static QuotaLayout Build(List<QuotaWindow> windows)
    {
        static bool Five(QuotaWindow w) => !w.Id.StartsWith("model:") && (w.DurationSeconds is { } d ? Math.Round(d / 3600) == 5 : w.Id == "5h" || w.Id.EndsWith("-5h"));
        static bool Week(QuotaWindow w) => !w.Id.StartsWith("model:") && (w.DurationSeconds is >= 6 * 86400 and <= 8 * 86400 || w.Id == "weekly" || w.Id.EndsWith("-weekly"));
        var pairs = windows.Where(w => Five(w) || Week(w)).GroupBy(w => w.Name)
            .Select(g => (g.Key, Five: g.FirstOrDefault(Five), Week: g.FirstOrDefault(Week)))
            .Where(p => p.Five is not null && p.Week is not null).Select(p => (Name: p.Key is null ? null : QuotaWindow.PoolName(p.Key), Five: p.Five!, Week: p.Week!)).ToList();
        var primary = pairs.Count > 0 ? pairs.SelectMany(p => new[] { p.Five, p.Week }).ToList() : windows.Take(2).ToList();
        var extras = windows.Except(primary).OrderBy(w => w.Remaining).ToList();
        var rings = pairs.Count == 1 ? [.. primary, .. extras.Take(1)] : TightestThree([.. primary, .. extras]);
        return new(pairs!, primary, extras, rings);
    }

    static List<QuotaWindow> TightestThree(List<QuotaWindow> all)
    {
        var keep = all.OrderBy(w => w.Remaining).Take(3).ToHashSet();
        return all.Where(keep.Contains).ToList();
    }
}

public sealed class ProviderException(Msg message, DateTimeOffset? retryAt = null) : MsgException(message)
{
    public DateTimeOffset? RetryAt => retryAt;
}

/// 用户添加的一个额度来源。同一家可以添加多次。
public sealed record QuotaSource
{
    public required string Id { get; init; }
    public required string Provider { get; init; }
    /// 用户起的名字，空就用厂商名。
    public string? Nickname { get; init; }
    public string? Region { get; init; }
    /// Claude、Codex 的数据目录，可以在 WSL 里；为空用本机默认目录。
    public string? Root { get; init; }
    /// Claude 的“读取重置卡”。
    public bool ReadResets { get; init; } = true;
    /// 自定义的 agy 路径。
    public string? ToolPath { get; init; }
    /// 为空表示跟随通用设置。
    public int? RefreshMinutes { get; init; }
    /// 关联的用量来源；为空表示没改过，用 `UsageLink` 里的默认值。
    public List<string>? UsageSources { get; init; }
    /// 用户同意读取本机登录的时间。
    public DateTimeOffset? ConsentedAt { get; init; }

    [System.Text.Json.Serialization.JsonIgnore] public ProviderInfo Info => ProviderInfo.All.First(p => p.Id == Provider);
    [System.Text.Json.Serialization.JsonIgnore] public string BrandId => Info.Brand;
    [System.Text.Json.Serialization.JsonIgnore] public string Directory => Root ?? ProviderInfo.DefaultRoot(Provider);
    [System.Text.Json.Serialization.JsonIgnore] public string? Distro => Wsl.DistroOf(Directory);
    [System.Text.Json.Serialization.JsonIgnore] public string Title => Nickname ?? (Distro is null ? Info.Name : Info.Name + " · WSL");
    [System.Text.Json.Serialization.JsonIgnore] public ProviderRegion? Site => Info.Regions.FirstOrDefault(r => r.Id == Region) ?? Info.Regions.FirstOrDefault();
}
