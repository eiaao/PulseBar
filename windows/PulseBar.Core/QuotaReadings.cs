namespace PulseBar;

/// 一个窗口的读数还算不算现在的，由近到旧。规则见 docs/status-bar-quota.md 第一节。
public enum ReadingState { Current, LastKnown, Awaiting }

/// 窗口自己的原因，和刷新成没成功无关：过了重置时间，已经到期作废，该有到期时间却没有，百分比只是占位。
public enum ReadingLimit { None, Reset, Expired, Undated, Unmeasured }

/// 额度读数的规则：界面各处、信息条和以后的命令行都从这里取，不各自判断。不依赖界面，也不读时钟，`now` 由调用方给。
public static class QuotaReadings
{
    /// 自动刷新的间隔最长 15 分钟，超过这么久没更新就不算现在的。
    public static readonly TimeSpan Fresh = TimeSpan.FromMinutes(20);

    /// 最近一次刷新成功、读到还不久。错误、读取时间和数值都是同一个来源的：合成的卡在 `QuotaMerger` 里已经只留给出结果的那个来源。
    public static bool IsFresh(this QuotaEntry entry, DateTimeOffset now) =>
        entry.State is { Error: null, Snapshot: { } snapshot } && now - snapshot.FetchedAt < Fresh && entry.Merged?.IsStale != true;

    /// 重置和到期都过了的按到期算：余量已经作废，等不到重置。
    public static ReadingLimit LimitOf(string provider, QuotaWindow window, DateTimeOffset now) =>
        window.ExpiresAt <= now ? ReadingLimit.Expired : window.ResetsAt <= now ? ReadingLimit.Reset : !IsMeasured(provider, window) ? ReadingLimit.Unmeasured
        : window is { ExpiresAt: null, ResetsAt: null } && (provider == "stepfun" || provider == "qoder" && window.Id == "plan") ? ReadingLimit.Undated : ReadingLimit.None;

    /// 旧版的 MiMo 没写是不是占位，用满了就分不清，按占位算。
    public static bool IsMeasured(string provider, QuotaWindow window) => window.Measured ?? !(provider == "mimo" && window.UsedPercent >= 100);

    /// 全部窗口，按厂商给的次序，各自带着读数状态。
    public static List<QuotaWindow> Readings(this QuotaEntry entry, DateTimeOffset now) =>
        [.. (entry.State.Snapshot?.Windows ?? []).Select(w =>
        {
            var limit = LimitOf(entry.Source.Provider, w, now);
            return w with { Limit = limit, Reading = limit is not (ReadingLimit.None or ReadingLimit.Undated) ? ReadingState.Awaiting : limit == ReadingLimit.None && entry.IsFresh(now) ? ReadingState.Current : ReadingState.LastKnown };
        })];

    /// 代表这个来源的窗口：现在的值里剩得最少的；一个现在的都没有才看上次的，再没有才是待刷新。没有窗口时为空。
    public static QuotaWindow? Tightest(this QuotaEntry entry, DateTimeOffset now) => Readings(entry, now).OrderBy(Rank).FirstOrDefault();

    /// 现在的在前，其次上次的，最后待刷新的；同一种里剩得最少的在前。
    public static (ReadingState, double) Rank(QuotaWindow? window) => window is null ? (ReadingState.Awaiting, 101) : (window.Reading, window.Reading == ReadingState.Awaiting ? 0 : window.Remaining);

    /// 哪些来源的哪些窗口是什么状态，用来看过了一会儿界面要不要重画：到了重置时间、超过 20 分钟，都没有别的事情来通知。
    public static string Signature(IEnumerable<QuotaEntry> entries, DateTimeOffset now) =>
        string.Join('|', entries.Select(e => $"{e.Id}:{(e.IsFresh(now) ? 1 : 0)}{string.Concat(e.Readings(now).Select(w => $"{(int)w.Reading}{(int)w.Limit}"))}"));
}
