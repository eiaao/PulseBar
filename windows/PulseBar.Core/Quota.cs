namespace PulseBar;

/// 一个额度窗口。`Label` 里的 `name` 参数是它属于哪个额度池，主额度没有这个参数。
/// `DurationSeconds` 厂商没给就留空，不猜。
public sealed record QuotaWindow(string Id, Msg Label, double UsedPercent, DateTimeOffset? ResetsAt, double? DurationSeconds)
{
    /// 只有 MiMo 写：false 表示厂商没给有效的总量，已用 100% 只是占位；true 是量出来的。旧缓存和旧版电脑没有这一项。
    public bool? Measured { get; init; }
    /// 读到的余量什么时候作废，和重置是两回事：不会补满。厂商没给就不填。
    public DateTimeOffset? ExpiresAt { get; init; }
    /// 这个读数现在还算不算数，由 `QuotaReadings` 填；不存，也不同步。
    [System.Text.Json.Serialization.JsonIgnore] public ReadingState Reading { get; init; }
    /// 这个窗口自己不能当作现在余量的原因，也由 `QuotaReadings` 填。
    [System.Text.Json.Serialization.JsonIgnore] public ReadingLimit Limit { get; init; }
    /// 只会到期、不会重置的额度没有周期，不记历史，也不画趋势和预测。
    [System.Text.Json.Serialization.JsonIgnore] public bool IsRecorded => ResetsAt is not null || ExpiresAt is null;
    [System.Text.Json.Serialization.JsonIgnore] public double Remaining => Math.Clamp(100 - UsedPercent, 0, 100);
    /// 5 小时一类的短窗口：每天清零几次，不记每日变化。
    [System.Text.Json.Serialization.JsonIgnore] public bool IsShort => ShortWindow(Id, DurationSeconds);
    /// 周额度。厂商标的种类和长度都要对得上：Grok Build 的月度账期也可能只有 7 天。
    [System.Text.Json.Serialization.JsonIgnore] public bool IsWeekly => Label.Key?.EndsWith(".weekly") == true && DurationSeconds is >= 6 * 86400 and <= 8 * 86400;
    [System.Text.Json.Serialization.JsonIgnore] public bool IsFiveHour => Label.Key?.EndsWith(".fiveHour") == true && DurationSeconds is { } seconds && IsFiveHours(seconds);
    public static bool ShortWindow(string id, double? seconds) => seconds is > 0 and <= 24 * 3600 || id == "5h" || id.EndsWith("-5h");

    /// 接口给的起止时间可能差几分钟，按四舍五入到小时算。
    public static bool IsFiveHours(double seconds) => Math.Round(seconds / 3600, MidpointRounding.AwayFromZero) == 5;

    /// 按时长起名。`pool` 不为空时，这个窗口属于那个额度池。
    public static Msg LabelFor(double? seconds, Msg? pool = null)
    {
        var hours = (seconds ?? 0) / 3600;
        var period = hours <= 0 ? "generic" : hours >= 24 * 27 ? "monthly" : hours >= 24 * 6 ? "weekly" : hours >= 23 ? "daily" : IsFiveHours(hours * 3600) ? "fiveHour" : "hours";
        var rounded = (int)Math.Round(hours, MidpointRounding.AwayFromZero);
        return pool is null ? Msg.Of("window." + period, ("hours", rounded)) : Msg.Of("window.scoped." + period, ("hours", rounded), ("name", pool));
    }

    /// 所属的额度池，用短名称；主额度为空。
    [System.Text.Json.Serialization.JsonIgnore] public Msg? Pool => Label.Args.FirstOrDefault(a => a.Name == "name").Value is not { } name ? null : name.IsVerbatim ? Msg.ShortPool(name.Text) : name;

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
}

public sealed record ResetCredit(Msg Label, int Count, DateTimeOffset? ExpiresAt, Msg? Refills);
public sealed record Balance(Msg Label, Msg Value, Msg? Detail);
/// 按量付费账户里一笔余额的数值，用来记录每日花费。`Kind` 是 topped_up、granted 或 total。
public sealed record BalanceAmount(string Currency, string Kind, double Value);

/// 直接取自响应的可用数值。与记账用的 Amounts 不同，含积分、冻结后的可用余额及套餐到期时间。
public sealed record QuotaBalance(string Kind, string Unit, decimal Value, DateTimeOffset? ResetsAt = null, DateTimeOffset? ExpiresAt = null);

public sealed record ProviderSnapshot(string? Plan, DateTimeOffset FetchedAt)
{
    /// 登录账号，显示在详情页；目前只有 Antigravity 给，旧缓存里没有这一项。
    public string? Account { get; init; }
    public List<QuotaWindow> Windows { get; init; } = [];
    public List<ResetCredit> Resets { get; init; } = [];
    public List<Balance> Balances { get; init; } = [];
    /// 主数据成功、附加信息失败时写在这里，不让失败看起来像“没有”。
    public List<Msg> Notes { get; init; } = [];
    public List<QuotaBalance> QuotaBalances { get; init; } = [];
    public List<BalanceAmount> Amounts { get; init; } = [];
    /// 上次向服务端查 Claude 重置卡的时间；这个查询单独限频，其余时候沿用上次的结果。
    public DateTimeOffset? ResetsFetchedAt { get; init; }
    /// 上次成功读到重置卡的时间，读到零张也算；查询被拒、沿用旧结果时不变。多台机器合并时取最新的那份。
    public DateTimeOffset? ResetsReadAt { get; init; }
    /// 用了重置卡、张数还没补查到时，最早什么时候再查；不在等补查时为空（Claude）。
    public DateTimeOffset? ResetsRetryAt { get; init; }
    /// 账号标识（哈希），认出几台机器登录的是不是同一个账号；读不到账号时为空。
    public string? AccountKey { get; init; }

    /// 这次没读到重置卡：同一账号的沿用上次成功的结果，读取时间也不变。
    public ProviderSnapshot KeepResets(ProviderSnapshot? previous) => previous is null || previous.AccountKey != AccountKey ? this : this with { Resets = previous.Resets, ResetsReadAt = previous.ResetsReadAt };
}

/// 把窗口整理成“5h + 周”的对照。成对的池至少两个时用矩阵，正好一个时突出它，否则按原顺序列。
public sealed record QuotaLayout(List<(Msg? Name, QuotaWindow Five, QuotaWindow Week)> Pairs, List<QuotaWindow> Primary, List<QuotaWindow> Extras, List<QuotaWindow> Rings)
{
    public static QuotaLayout Build(List<QuotaWindow> windows)
    {
        static bool Five(QuotaWindow w) => !w.Id.StartsWith("model:") && (w.DurationSeconds is { } d ? QuotaWindow.IsFiveHours(d) : w.Id == "5h" || w.Id.EndsWith("-5h"));
        static bool Week(QuotaWindow w) => !w.Id.StartsWith("model:") && (w.DurationSeconds is >= 6 * 86400 and <= 8 * 86400 || w.Id == "weekly" || w.Id.EndsWith("-weekly"));
        var pairs = windows.Where(w => Five(w) || Week(w)).GroupBy(w => w.Pool?.Encoded)
            .Select(g => (Name: g.First().Pool, Five: g.FirstOrDefault(Five), Week: g.FirstOrDefault(Week)))
            .Where(p => p.Five is not null && p.Week is not null).Select(p => (p.Name, Five: p.Five!, Week: p.Week!)).ToList();
        var primary = pairs.Count > 0 ? pairs.SelectMany(p => new[] { p.Five, p.Week }).ToList() : windows.Take(2).ToList();
        var extras = windows.Except(primary).OrderBy(QuotaReadings.Rank).ToList();
        var rings = pairs.Count == 1 ? [.. primary, .. extras.Take(1)] : TightestThree([.. primary, .. extras]);
        return new(pairs, primary, extras, rings);
    }

    static List<QuotaWindow> TightestThree(List<QuotaWindow> all)
    {
        var keep = all.OrderBy(QuotaReadings.Rank).Take(3).ToHashSet();
        return all.Where(keep.Contains).ToList();
    }
}

public sealed class ProviderException(Msg message, DateTimeOffset? retryAt = null) : MsgException(message)
{
    public DateTimeOffset? RetryAt => retryAt;
    public SyncFailure Failure => FailureOf(Msg.Key);

    /// 错误的种类，同步给别的机器用。分类和 macOS 版的 `ProviderError` 相同。
    public static SyncFailure FailureOf(string? key) => key switch
    {
        "provider.antigravity.signedOut" or "provider.claude.tokenExpired" or "provider.claude.loginInvalid" or "provider.codex.loginInvalid" or "provider.codex.loginInvalidShort"
            or "provider.grokbot.loginExpired" or "provider.grokbot.loginInvalid" or "provider.grokbot.noUserID" or "provider.grokbot.signedOut"
            or "provider.keyRejected" or "provider.keyRejectedCheckRegion" or "provider.glm.resetsRejected" or "provider.minimax.keyRejected" or "provider.deepseek.keyRejected" or "provider.moonshot.keyRejected" or "provider.ark.signedOut" or "provider.copilot.signedOut" or "provider.xai.keyRejected" or "provider.spending.keyRejected" or "provider.cli.signedOut" => SyncFailure.Auth,
        "error.database.cannotOpen" or "error.file.unreadable" or "error.keychain.readFailed" or "error.missingKey" or "provider.antigravity.notFound" or "provider.ark.notFound" or "provider.claude.notFound" or "provider.claude.notFoundIn" or "provider.copilot.notFound" or "provider.copilot.outdated"
            or "provider.claude.noSubscription" or "provider.codex.noSubscription" or "provider.codex.notFound" or "provider.grokbot.noKeychainItem" or "provider.grokbot.notFound" or "provider.cli.notFound" or "provider.muse.notFound" or "provider.muse.outdated" => SyncFailure.Setup,
        "error.rateLimited" => SyncFailure.Limited,
        "error.responseChanged" or "provider.grokbot.decryptFailed" or "provider.grokbot.unknownTokenFormat" => SyncFailure.Changed,
        _ when key?.StartsWith("error.network.") == true => SyncFailure.Network,
        _ => SyncFailure.Other,
    };
}

/// 重启后先显示上次的额度。`Error` 是最近一次失败的原因，成功后清掉。
public sealed class QuotaState
{
    public ProviderSnapshot? Snapshot { get; set; }
    public Msg? Error { get; set; }
    /// 错误的种类，同步给别的机器用；原文里有目录名，不外传。
    public SyncFailure? Failure { get; set; }
    public DateTimeOffset? LastAttempt { get; set; }
    public DateTimeOffset? RetryAt { get; set; }
    [System.Text.Json.Serialization.JsonIgnore] public bool Fetching { get; set; }
    /// 这次刷新没能写进历史记录的原因。
    [System.Text.Json.Serialization.JsonIgnore] public Msg? RecordError { get; set; }
}

/// 界面上的一张额度卡。
public sealed record QuotaEntry(QuotaSource Source, QuotaState State)
{
    /// 来自哪几台机器；没有打开同步时为空。
    public MergedQuota? Merged { get; init; }
    public string Id => Source.Id;
    /// 界面上的称呼；重名时带着电脑名或编号，见 `QuotaNames`。
    public string Title { get => field ?? Source.Title; init; }
    /// 只在别的机器上有：本机不能刷新、不能改。
    public bool IsRemote => Merged?.IsRemote == true;
    /// 按余额显示，不画环。有的厂商同一个来源可能是套餐，也可能是按量付费（MiMo）：只读到余额时按余额类。
    /// Claude 和 Codex 不算：企业账号只有额外用量或 Credits，仍是订阅，还要看每日用量。
    public bool IsBalance => !IsSpending && (State.Snapshot is { Windows.Count: 0, Balances.Count: > 0 } && Source.Provider is not ("claude" or "codex") || Source.Info.IsBalance);
    /// 只有某个月已花多少，不能当成余额。
    public bool IsSpending => Source.Info.IsSpending;
    /// 余额和花费：各占一行，排在有窗口的后面。
    public bool IsMoney => IsBalance || IsSpending;
    /// 不是现在的读数时，它是什么时候读到的：刷新失败、太久没更新，或者来自早已离线的机器。
    public DateTimeOffset? StaleAt(DateTimeOffset now) => this.IsFresh(now) ? null : State.Snapshot?.FetchedAt;

    /// 要不要写明来自哪台电脑：几台合成的、本机没有的、结果来自离线机器的，以及和别的电脑上的卡片重名的。其余本机的卡不写。
    public bool NeedsOrigin(IEnumerable<QuotaEntry> entries) => Merged is { } merged && (merged.Devices.Count > 1 || merged.IsRemote || merged.IsStale
        || entries.Any(e => e.Title == Title && e.Merged?.Devices.Select(d => d.Id).SequenceEqual(merged.Devices.Select(d => d.Id)) != true));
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
    /// 自定义的 agy、arkcli 路径。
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
