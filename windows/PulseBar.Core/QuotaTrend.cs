using System.Text.RegularExpressions;

namespace PulseBar;

/// 一个周期的累计。周期和重置卡怎么判断只写在这里，周期记录和每日变化共用。
public readonly record struct CycleProgress(DateTimeOffset FirstSeenAt, DateTimeOffset? ResetsAt, double? Duration, double LastUsed, double SegmentPeak, double Base, int ResetUses)
{
    /// 同周期内回落这么多个百分点，算用了重置卡。
    const double CardDrop = 10;

    public double Total => Base + SegmentPeak;

    public static CycleProgress Start(double used, DateTimeOffset? resetsAt, double? duration, DateTimeOffset at) => new(at, resetsAt, duration, used, used, 0, 0);

    /// 加入同一周期的新读数。小幅回落是厂商抖动，不影响最高值。
    public CycleProgress Add(double used, DateTimeOffset? resetsAt, double? duration)
    {
        var card = LastUsed - used >= CardDrop;
        return this with
        {
            Base = card ? Base + Math.Max(SegmentPeak, LastUsed) : Base, SegmentPeak = card ? used : Math.Max(SegmentPeak, used), ResetUses = ResetUses + (card ? 1 : 0),
            LastUsed = used, ResetsAt = resetsAt ?? ResetsAt, Duration = duration ?? Duration,
        };
    }

    /// 重置时间相差多少以内算同一个，厂商给的会漂移。
    public static TimeSpan Tolerance(double? duration) => duration is not > 0 ? TimeSpan.FromHours(6) : duration <= 12 * 3600 ? TimeSpan.FromMinutes(20) : duration <= 36 * 3600 ? TimeSpan.FromHours(2) : TimeSpan.FromHours(6);

    /// 两次给的重置时间说的是不是同一个周期。额度提醒也用它。
    public static bool SameCycle(DateTimeOffset old, DateTimeOffset reset, double? duration, DateTimeOffset now)
    {
        var (delta, tolerance) = (reset - old, Tolerance(duration));
        if (delta.Duration() <= tolerance) return true;
        if (delta > tolerance) return false; // 重置时间明显往后推，进入下一周期
        // 明显更早（换了套餐或重置点提前）：没到新的重置点就当作同周期修正。
        return now < reset && delta.Duration().TotalSeconds < (duration ?? 7 * 86400) * 0.5;
    }

    /// 新读数是否仍属于这个周期。
    public bool Contains(double used, DateTimeOffset? newReset, double? newDuration, DateTimeOffset now)
    {
        var duration = newDuration ?? Duration;
        var tolerance = Tolerance(duration);
        var dropped = LastUsed - used >= CardDrop;
        if (ResetsAt is { } old && newReset is { } reset) return SameCycle(old, reset, duration, now);
        if (ResetsAt is { } known)
            // 暂时没带重置时间：到点前后用量掉下来是正常重置，不是用了重置卡。
            return !(now > known.AddMinutes(-2) && dropped) && now < known.AddMinutes(2);
        if (newReset is { } filled)
            return duration is > 0 and var d ? FirstSeenAt >= filled.AddSeconds(-d) - tolerance : filled > FirstSeenAt;
        // 两边都没有重置时间：按窗口时长或用量骤降判断。
        if (duration is > 0 and var length && (now - FirstSeenAt).TotalSeconds >= length) return false;
        return !(dropped && now - FirstSeenAt >= TimeSpan.FromHours(24));
    }
}

/// 一段没有变化、也没有中断的时间。`Unit` 是 percent 或币种代码。
public sealed record QuotaSample(string Series, string Unit, DateTimeOffset FirstAt, DateTimeOffset LastAt, double Value, DateTimeOffset? ResetsAt, double? Duration)
{
    public const string Percent = "percent";
    /// 合并历史时要不要读：余额只画最近的图，不用更早的。
    public bool IsKept(DateTimeOffset now) => Unit == Percent || LastAt >= now - QuotaHistory.Lookback;
}

public enum ForecastKind { Collecting, Stale, Full, RunsOut, AtReset, Idle }
public readonly record struct Forecast(ForecastKind Kind, DateTimeOffset At = default, double Percent = 0);

/// 由原始变化点推算出的连续曲线和每日数值。分天用本机时区，换时区重算即可。
public sealed class QuotaTrend
{
    /// 相邻两次记录隔得比这久，曲线断开；又跨过零点的，当天标“含离线期间”。
    public static readonly TimeSpan OfflineGap = TimeSpan.FromMinutes(30);
    public const int DayCount = 30;
    /// 按统计时区分天；换时区重算即可。
    readonly TimeZoneInfo zone;

    /// 同一段内连线，不同段之间断开。
    public readonly record struct Point(DateTimeOffset At, double Value, int Segment);
    /// 一次重置。`IsExact`：时刻由厂商给的重置时间推出；否则是读数时发现的，会晚一个刷新间隔。
    /// `OfflineFrom` 有值时重置发生在离线期间，只知道在它和 `At`（恢复后的第一次读数）之间。
    public readonly record struct Reset(DateTimeOffset At, bool IsExact, DateTimeOffset? OfflineFrom)
    {
        /// 可能发生在这一天。离线跨了几天的，每一天都算。
        public bool MayBeOn(DateTime day) => (OfflineFrom ?? At).Wall().Date <= day && day <= At.Wall().Date;
    }
    public sealed class Day { public DateTime Date; public double Amount, TopUp; public bool Offline; }
    /// 当前周期里额度和 token 都有记录的那段时间，以及期间额度涨了多少。
    public readonly record struct Range(DateTimeOffset Start, DateTimeOffset End, double Gain);
    /// 额度涨 1 个百分点的那段时间。一次涨了几个的，几个点共用同一段时间，用量平分。
    public readonly record struct GainedPoint(DateTimeOffset Start, DateTimeOffset End, int SharedBy);

    public List<Point> Points { get; } = [];
    public List<Reset> Resets { get; } = [];
    public Day[] Days { get; }
    /// 最近一次记录的值；余额是各部分之和。
    public double Latest { get; private set; }
    public Forecast Forecast { get; private set; }
    public Range? Span { get; private set; }
    /// 最近涨的 `PointEstimate.MaxPoints` 个百分点，从旧到新，可以跨周期。
    public GainedPoint[] GainedPoints { get; private set; } = [];
    /// 近 7 天平均每天花费；只有按量付费用。
    public double DailySpend { get; private set; }
    /// 照这个速度余额还能用几天；没有花费时为空。欠费时余额是负的，算 0 天。
    public double? DaysLeft => DailySpend > 0 ? Math.Max(0, Latest / DailySpend) : null;

    QuotaTrend(DateTimeOffset now, TimeZoneInfo zone) { this.zone = zone; Days = [.. DayStarts(now, zone).Select(d => new Day { Date = d })]; }

    public static DateTime[] DayStarts(DateTimeOffset now, TimeZoneInfo zone) =>
        [.. Enumerable.Range(0, DayCount).Select(i => TimeZoneInfo.ConvertTime(now, zone).Date.AddDays(i - DayCount + 1))];

    // MARK: 逐条重放

    internal enum Kind { Baseline, Same, Card, New }
    /// `ResetAt` 是重置线画在哪里；`CycleStart` 只在能确定新周期从何时开始时才有值。
    internal sealed record Step(QuotaSample Sample, DateTimeOffset? PreviousAt, Kind Kind, double Increment, DateTimeOffset? ResetAt, DateTimeOffset? CycleStart, CycleProgress Progress);

    internal static List<Step> Replay(IEnumerable<QuotaSample> samples)
    {
        List<Step> steps = [];
        foreach (var s in samples) steps.Add(After(steps.LastOrDefault(), s));
        return steps;
    }

    static Step After(Step? last, QuotaSample s)
    {
        var used = Math.Max(0, s.Value);
        var fresh = CycleProgress.Start(used, s.ResetsAt, s.Duration, s.FirstAt);
        // 第一条记录之前用掉的不知道是哪天的，不算进任何一天。
        if (last is null) return new(s, null, Kind.Baseline, 0, null, null, fresh);
        var previousAt = last.Sample.LastAt;
        if (last.Progress.Contains(used, s.ResetsAt, s.Duration, s.FirstAt))
        {
            var progress = last.Progress.Add(used, s.ResetsAt, s.Duration);
            var card = progress.ResetUses > last.Progress.ResetUses;
            return new(s, previousAt, card ? Kind.Card : Kind.Same, progress.Total - last.Progress.Total, card ? s.FirstAt : null, null, progress);
        }
        // 起点按新周期自己的重置时间倒推：中间可能隔了好几个没看到的周期。
        DateTimeOffset? start = s is { ResetsAt: { } r, Duration: { } d } ? r.AddSeconds(-d) : null;
        var shown = start ?? s.FirstAt;
        shown = shown < previousAt ? previousAt : shown;
        return new(s, previousAt, Kind.New, fresh.Total, shown > s.FirstAt ? s.FirstAt : shown,
            // 比上次看到旧周期还早，说明倒推不准（例如厂商提前重置）。
            start >= previousAt && start <= s.FirstAt ? start : null, fresh);
    }

    /// 新读数能不能并进最后一行；能就返回并好的那一行。
    /// 只在值没变、中间没断开，而且并完重放的结果和逐次记录一样时才并：厂商的重置时间会漂移，
    /// 每次都在容差内，但只留最后一个的话，一步就可能超出容差，被当成换了周期。
    public static QuotaSample? Merge(QuotaSample fresh, IReadOnlyList<QuotaSample> rows)
    {
        if (rows.Count == 0 || rows[^1].Value != fresh.Value || fresh.FirstAt - rows[^1].LastAt > OfflineGap) return null;
        var steps = Replay(rows);
        var last = steps[^1];
        var used = Math.Max(0, fresh.Value);
        if (!last.Progress.Contains(used, fresh.ResetsAt, fresh.Duration, fresh.FirstAt)) return null;
        var merged = rows[^1] with { LastAt = fresh.FirstAt, ResetsAt = fresh.ResetsAt ?? rows[^1].ResetsAt, Duration = fresh.Duration ?? rows[^1].Duration };
        var again = After(steps.Count > 1 ? steps[^2] : null, merged);
        return again.Kind == last.Kind && again.Increment == last.Increment && again.Progress == last.Progress.Add(used, fresh.ResetsAt, fresh.Duration)
            && again.ResetAt == last.ResetAt && again.CycleStart == last.CycleStart ? merged : null;
    }

    // MARK: 额度

    /// `usageAsOf`：本机用量统计到什么时候，之后的 token 还没入库。
    public static QuotaTrend? Quota(IReadOnlyList<QuotaSample> samples, DateTimeOffset now, TimeZoneInfo zone, DateTimeOffset? usageAsOf)
    {
        var steps = Replay(samples);
        if (steps.Count == 0) return null;
        var trend = new QuotaTrend(now, zone) { Latest = steps[^1].Sample.Value };
        var left = Start(trend.Days[0].Date, zone);
        var segment = 0;
        foreach (var step in steps)
        {
            var s = step.Sample;
            if (step.ResetAt is not null || step.PreviousAt is { } p && s.FirstAt - p > OfflineGap) segment++;
            if (s.LastAt >= left)
            {
                var from = s.FirstAt < left ? left : s.FirstAt;
                trend.Append(new(from, s.Value, segment));
                if (s.LastAt > from) trend.Append(new(s.LastAt, s.Value, segment));
            }
            if (step.ResetAt is { } reset)
                trend.Resets.Add(step.CycleStart is null && step.PreviousAt is { } seen && s.FirstAt - seen > OfflineGap ? new(s.FirstAt, false, seen) : new(reset, step.CycleStart is not null, null));
            trend.AddToDay(s.FirstAt, step.PreviousAt, step.Increment > 0 || step.ResetAt is not null, d => d.Amount += step.Increment);
        }
        trend.Forecast = Predict(steps, now);
        if (usageAsOf is { } asOf) (trend.Span, trend.GainedPoints) = (Current(steps, asOf), Gained(steps, asOf));
        return trend;
    }

    /// 按近 3 天的速度推算；记录满 6 小时才给。
    static Forecast Predict(List<Step> steps, DateTimeOffset now)
    {
        var (used, asOf, reset) = (steps[^1].Sample.Value, steps[^1].Sample.LastAt, steps[^1].Progress.ResetsAt);
        if (reset <= now) return new(ForecastKind.Stale);
        if (used >= 100) return new(ForecastKind.Full);
        var since = asOf.AddDays(-3);
        if (steps[0].Sample.FirstAt > since) since = steps[0].Sample.FirstAt;
        var elapsed = (asOf - since).TotalSeconds;
        if (elapsed < 6 * 3600) return new(ForecastKind.Collecting);
        var rate = steps.Where(s => s.Sample.FirstAt > since).Sum(s => s.Increment) / elapsed;
        if (rate > 0)
        {
            var seconds = (100 - used) / rate;
            // 慢到几十年后才用满的，当作用不满。
            if (seconds < 86400 * 3650 && asOf.AddSeconds(seconds) is var full && (reset is null || full < reset)) return new(ForecastKind.RunsOut, full);
        }
        return reset is { } at ? new(ForecastKind.AtReset, Percent: used + rate * (at - asOf).TotalSeconds) : new(ForecastKind.Idle);
    }

    /// 起点能确定时从周期开始算；不能确定时从第一次看到这个周期算起，那之前的消耗也不计。
    static Range? Current(List<Step> steps, DateTimeOffset usageAsOf)
    {
        var first = Math.Max(0, steps.FindLastIndex(s => s.Kind == Kind.New));
        var start = steps[first].CycleStart ?? steps[first].Sample.FirstAt;
        var end = steps[^1].Sample.LastAt < usageAsOf ? steps[^1].Sample.LastAt : usageAsOf;
        return start < end ? new(start, end, steps.Skip(steps[first].CycleStart is null ? first + 1 : first).Where(s => s.Sample.FirstAt <= end).Sum(s => s.Increment)) : null;
    }

    /// 从刚涨到一个整数，到刚涨到下一个整数。额度一回落（换周期、用重置卡）就断开，从之后第一次涨重新算起：
    /// 回落的那次和之后第一次涨之间，不知道额度的小数部分是多少。
    static GainedPoint[] Gained(List<Step> steps, DateTimeOffset usageAsOf)
    {
        List<GainedPoint> result = [];
        var last = (int)steps[0].Sample.Value;
        DateTimeOffset? reachedAt = null;
        foreach (var step in steps.Skip(1).Where(s => s.Sample.FirstAt <= usageAsOf))
        {
            var (value, at) = ((int)step.Sample.Value, step.Sample.FirstAt);
            if (step.Kind != Kind.Same || value < last) reachedAt = null;
            else if (value > last)
            {
                if (reachedAt is { } start) result.AddRange(Enumerable.Repeat(new GainedPoint(start, at, value - last), value - last));
                reachedAt = at;
            }
            last = value;
        }
        return [.. result.TakeLast(PointEstimate.MaxPoints)];
    }

    // MARK: 余额

    /// 同一币种的余额，每个系列是其中一笔（充值、赠送或总额）。厂商有时给分项、有时只给总额，两种不能相加。
    /// 下降算花费，上升算充值：相邻两次形式相同时各笔分开算；形式变了就只能比总额。
    public static QuotaTrend? Balance(IReadOnlyList<List<QuotaSample>> series, DateTimeOffset now, TimeZoneInfo zone)
    {
        var times = series.SelectMany(s => s).SelectMany(s => new[] { s.FirstAt, s.LastAt }).Distinct().Order().ToList();
        if (times.Count == 0) return null;
        var trend = new QuotaTrend(now, zone);
        var left = Start(trend.Days[0].Date, zone);
        var next = new int[series.Count];
        var segment = 0;
        (DateTimeOffset At, Dictionary<int, QuotaSample> Rows)? previous = null;
        foreach (var at in times)
        {
            // 这一刻看到的各笔。行只在连续看到时才合并，没覆盖到这一刻的就是当时没给。
            Dictionary<int, QuotaSample> rows = [];
            for (var i = 0; i < series.Count; i++)
            {
                while (next[i] < series[i].Count && series[i][next[i]].LastAt < at) next[i]++;
                if (next[i] < series[i].Count && series[i][next[i]].FirstAt <= at) rows[i] = series[i][next[i]];
            }
            var total = rows.Values.Sum(r => r.Value);
            var same = previous is { } was && was.Rows.Count == rows.Count && rows.All(r => was.Rows.GetValueOrDefault(r.Key) == r.Value);
            if (previous is { } p && !same)
            {
                double[] changes = p.Rows.Keys.ToHashSet().SetEquals(rows.Keys) ? [.. rows.Select(r => r.Value.Value - p.Rows[r.Key].Value)] : [total - p.Rows.Values.Sum(r => r.Value)];
                trend.AddToDay(at, p.At, changes.Any(c => c != 0), d => { foreach (var c in changes) if (c < 0) d.Amount -= c; else d.TopUp += c; });
                if (at - p.At > OfflineGap) segment++;
            }
            if (at >= left)
            {
                // 跨过图左边界的那一段从边界画起。
                if (previous is { } q && q.At < left && same) trend.Append(new(left, total, segment));
                if (trend.Points.Count == 0 || trend.Points[^1].At != at) trend.Append(new(at, total, segment));
            }
            trend.Latest = total;
            previous = (at, rows);
        }
        var week = trend.Days[^7..];
        var from = Start(week[0].Date, zone);
        trend.DailySpend = week.Sum(d => d.Amount) / Math.Max(1, (now - (times[0] > from ? times[0] : from)).TotalDays);
        return trend;
    }

    void AddToDay(DateTimeOffset at, DateTimeOffset? previousAt, bool changed, Action<Day> change)
    {
        var local = TimeZoneInfo.ConvertTime(at, zone).DateTime;
        if (Days.LastOrDefault(d => d.Date <= local) is not { } day) return; // 比图上最早一天还早
        change(day);
        if (changed && previousAt is { } p && at - p > OfflineGap && TimeZoneInfo.ConvertTime(p, zone).DateTime.Date != local.Date) day.Offline = true;
    }

    /// 图上某一天的当地零点是什么绝对时刻。
    static DateTimeOffset Start(DateTime date, TimeZoneInfo zone) =>
        DateTimeOffset.FromUnixTimeMilliseconds(UsageSummary.StartUtc(date, zone));

    /// 每次刷新都变的来源一个月有几万个点。同一段里 20 分钟内只留首尾，图上看不出差别。
    void Append(Point p)
    {
        if (Points.Count >= 2 && Points[^2].Segment == p.Segment && Points[^1].Segment == p.Segment && p.At - Points[^2].At < TimeSpan.FromMinutes(20)) Points[^1] = p;
        else Points.Add(p);
    }
}

/// 详情页“每日变化”和“额度消耗记录”要的全部数据，在后台算好，界面直接用。
public sealed class QuotaDetails
{
    /// “1%”至少要涨满这么多个百分点才估算，太少误差大。
    public const double MinimumGain = 5;

    /// 图上的每一天（零点），从旧到新。最后一天和今天不同时，这份数据不能用。
    public required DateTime[] Days { get; init; }
    /// 每日用量，键是窗口 ID（整个订阅是空文字），再按当天零点；没有本机日志的窗口不在里面。
    public Dictionary<string, Dictionary<DateTime, UsageTotals>> Usage { get; } = [];
    public Dictionary<string, QuotaTrend> Windows { get; } = [];
    /// 1% 约等于多少用量，键是窗口 ID。Claude 按最近涨的 10 个点（`PointEstimate`），其他厂商按当前周期的累计。
    public Dictionary<string, UsageTotals> PerPoint { get; } = [];
    /// `PerPoint` 是怎么估的、和之前相比怎样，键是窗口 ID。只有 Claude 有。
    public Dictionary<string, PointEstimate> PointEstimates { get; } = [];
    /// 有余额的币种在前。
    public List<(string Currency, QuotaTrend Trend)> Money { get; private set; } = [];
    /// 5 小时窗口每一轮的用量，键是 `QuotaCycle.Id`。
    public Dictionary<long, UsageTotals> Rounds { get; } = [];
    public List<CycleSummary> Cycles { get; init; } = [];
    public List<ShortHistory> Short { get; init; } = [];
    /// 近 30 天各台机器的 token 数，键是设备 ID；只有本机时为空。
    public Dictionary<string, long> Shares { get; set; } = [];
    /// 今天、7 天、30 天、全部各用了多少；没有关联用量来源时为空。
    public LinkedUsage? Linked { get; set; }
    /// 用量比本机旧 30 分钟以上的机器。
    public List<string> WaitingFor { get; set; } = [];
    public Msg? Error { get; set; }

    /// 每日变化里可以看的长周期窗口。GLM 的 MCP 是工具调用额度，不是模型用量。
    /// 到期作废的点数不记历史；从别的电脑同步来的没有到期时间，靠“没有记录，也没有重置时间和周期长度”认出来。
    public List<QuotaWindow> TrendWindows(IEnumerable<QuotaWindow> windows, string provider) => [.. windows.Where(w => !w.IsShort && !(provider == "glm" && w.Id == "mcp")
        && (Windows.ContainsKey(w.Id) || w.IsRecorded && (w.ResetsAt is not null || w.DurationSeconds is not null)))];

    /// `points`：这个窗口每涨 1 个百分点的用量，从旧到新。
    public void Estimate(string window, UsageTotals[] points)
    {
        if (PointEstimate.Of(points) is { } estimate) (PerPoint[window], PointEstimates[window]) = (estimate.PerPoint, estimate);
    }

    public void Fill(Dictionary<string, List<QuotaSample>> samples, DateTimeOffset now, TimeZoneInfo zone, DateTimeOffset? usageAsOf)
    {
        foreach (var (id, rows) in samples)
            if (rows[0].Unit == QuotaSample.Percent && QuotaTrend.Quota(rows, now, zone, usageAsOf) is { } trend) Windows[id] = trend;
        Money = [.. samples.Values.Where(s => s[0].Unit != QuotaSample.Percent).GroupBy(s => s[0].Unit)
            .Select(g => (Currency: g.Key, Trend: QuotaTrend.Balance([.. g], now, zone)!)).OrderByDescending(m => m.Trend.Latest > 0).ThenBy(m => m.Currency, StringComparer.Ordinal)];
    }
}

/// 本机用量怎么归到额度来源：关联的用量来源里，属于这家（或这个额度池）的模型。各家的认法和依据见 docs/local-usage.md 第十八节。
public static partial class UsageLink
{
    /// 能从日志里认出用量的厂商。其余的只看额度或余额。
    public static bool Supported(string provider) => Family(provider) is not null;

    /// 花的是自己额度的工具：在里面用哪家的模型都算它自己的。
    static LogKind? Tool(string provider) => provider switch { "antigravity" => LogKind.Agy, "copilot" => LogKind.Copilot, _ => null };

    /// 算用量时属于哪个系列；同一系列的两个订阅关联同一个来源，同一批 token 会算两次。
    /// Kimi Code 套餐和 Kimi 开放平台卖的是同一批模型，多数日志分不出花的是哪个。
    public static string? Family(string provider) => provider switch
    {
        "claude" or "codex" or "antigravity" or "copilot" or "glm" or "kimi" or "minimax" or "deepseek" or "xai" or "mistral" or "stepfun" or "mimo" or "sakana" => provider,
        "moonshot" => "kimi",
        _ => null,
    };

    /// 这家的订阅能关联哪些用量来源：花自己额度的工具只能关联自己的日志，别家都不能关联它们的。
    public static List<UsageSource> Linkable(string provider, IEnumerable<UsageSource> usage) =>
        [.. usage.Where(u => Tool(provider) is { } own ? u.Kind == own : u.Kind is not (LogKind.Agy or LogKind.Copilot))];

    /// 没选过时的默认关联。读自家工具登录的，只算同一个目录里的日志；其余的关联全部能关联的，再按模型挑：
    /// 填 key 的没有自己的目录，哪个工具里都可能用到。Kimi Code 登录的是套餐，不算开放平台的。
    static IEnumerable<UsageSource> Defaults(QuotaSource s, List<UsageSource> linkable) => s.Info.HasRoot
        ? linkable.Where(u => u.Kind == (s.Provider == "claude" ? LogKind.Claude : LogKind.Codex) && string.Equals(u.Root, s.Directory, StringComparison.OrdinalIgnoreCase))
        : linkable.Where(u => u.Kind != LogKind.Kimi || s.Provider != "moonshot");

    /// 每个额度来源实际关联的用量来源。一个用量来源在同一系列里只归一个订阅：用户选过的优先，其次按添加顺序给默认值。
    /// OpenCode 的日志写了渠道，分得出是同一系列的哪一家：都没选过时，两家都默认关联它。
    public static Dictionary<string, List<string>> Resolve(IReadOnlyList<QuotaSource> sources, IReadOnlyList<UsageSource> usage)
    {
        Dictionary<(string, string), List<QuotaSource>> owners = [];
        Dictionary<string, List<string>> result = [];
        foreach (var s in sources.OrderBy(s => s.UsageSources is null))
        {
            if (Family(s.Provider) is not { } family) continue;
            var linkable = Linkable(s.Provider, usage);
            var wanted = s.UsageSources is { } picked ? linkable.Where(u => picked.Contains(u.Id)) : Defaults(s, linkable);
            result[s.Id] = [.. wanted.Where(Take).Select(u => u.Id)];
            bool Take(UsageSource u)
            {
                if (owners.TryAdd((family, u.Id), [s])) return true;
                var others = owners[(family, u.Id)];
                if (u.Kind != LogKind.OpenCode || others.Any(o => o.UsageSources is not null || o.Provider == s.Provider)) return false;
                others.Add(s);
                return true;
            }
        }
        return result;
    }

    /// 去掉转发工具在型号前面加的名字，转成小写：`anthropic/claude-opus-4.6`、`ccs-claude-zhipu--glm-5.3[1M]`。
    /// 归属和查价格都用它。归属只看开头，不用管后缀。
    public static string BaseName(string model)
    {
        var dashes = model.LastIndexOf("--", StringComparison.Ordinal);
        return model[Math.Max(dashes < 0 ? 0 : dashes + 2, model.LastIndexOf('/') + 1)..].ToLowerInvariant();
    }

    /// `window` 为空时看整个订阅。模型名未知的只有 Codex 和 Copilot 能确定归属。
    public static bool Includes(string? model, string provider, string? window)
    {
        window = window?.ToLowerInvariant() ?? "";
        // Copilot CLI 花的是高级请求（AI Credits）那份额度，不是聊天和代码补全的。
        if (provider == "copilot") return window == "" || window.StartsWith("premium_interactions", StringComparison.Ordinal);
        // Codex 主额度的窗口是 primary、secondary；附加额度是“名字-p”“名字-s”，名字对应模型名的一部分。
        var pool = window.EndsWith("-p", StringComparison.Ordinal) || window.EndsWith("-s", StringComparison.Ordinal) ? window[..^2].Replace(' ', '-') : null;
        if (model is null) return provider == "codex" && pool is null;
        var name = BaseName(model);
        bool Is(string prefix) => name.StartsWith(prefix, StringComparison.Ordinal);
        switch (provider)
        {
            // `model:opus` 这类窗口只管一个模型。
            case "claude": return Is("claude-") && (!window.StartsWith("model:", StringComparison.Ordinal) || name.Contains(window[6..]));
            // OpenCode 这类工具的日志里有别家的模型，不能都算进来。Codex 自己的还有 codex-auto-review、o3 这样的名字。
            case "codex": return pool is not null ? name.Contains(pool) : Is("gpt-") || Is("codex") || OpenAiO().IsMatch(name);
            case "antigravity":
                // 日志里没有模型名时用的是展示名，例如“Gemini 4 Neon”，所以不带连字符。
                if (window.StartsWith("3p", StringComparison.Ordinal)) return !Is("gemini");
                return window.StartsWith("gemini-argon", StringComparison.Ordinal) ? Is("gemini") && name.Contains("argon") : window == "" || Is("gemini");
            case "glm": return Is("glm-") && window != "mcp"; // MCP 额度按工具调用次数算，和 token 无关
            // Kimi Code 的模型名有 kimi-for-coding，也有 k3.1-pro；moonshot-v1 是开放平台的旧型号。
            case "kimi" or "moonshot": return Is("kimi") || Is("moonshot-") || KimiK().IsMatch(name);
            case "deepseek": return Is("deepseek-");
            case "xai": return Is("grok-");
            // Vibe Code 和 API 各有一份额度，从日志分不出花的是哪份，所以只算整个订阅的。
            case "mistral": return window == "" && Mistral().IsMatch(name);
            case "stepfun": return Step().IsMatch(name);
            case "mimo": return Is("mimo-");
            case "sakana": return Is("fugu") || Is("sakana-");
            case "minimax":
                if (!Is("minimax-")) return false;
                // 窗口 ID 是“接口给的名字-weekly”。名字可能是具体模型、带星号的系列，或统称 general。
                var own = window.EndsWith("-5h", StringComparison.Ordinal) ? window[..^3] : window.EndsWith("-weekly", StringComparison.Ordinal) ? window[..^7] : window;
                return own is "" or "general" || (own.EndsWith('*') ? Is(own[..^1]) : name == own || Is(own + "-") || Is(own + "["));
            default: return false;
        }
    }

    [GeneratedRegex(@"^o[0-9]")] private static partial Regex OpenAiO();
    [GeneratedRegex(@"^k[0-9]")] private static partial Regex KimiK();
    [GeneratedRegex(@"^step-[0-9]")] private static partial Regex Step();
    [GeneratedRegex(@"^(open-|labs-)?(mistral|mixtral|ministral|magistral|codestral|devstral|pixtral|voxtral)-")] private static partial Regex Mistral();
}
