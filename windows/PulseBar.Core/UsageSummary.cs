using System.Globalization;

namespace PulseBar;

public sealed record UsageDay(DateTime Date, UsageTotals Totals);
public sealed record UsageModelRow(UsageSource Source, string? Model, UsageTotals Totals)
{
    public string Title => Model ?? I18n.t("usage.unknownModel");
}
public sealed record UsageGroup(UsageSource Source, List<UsageModelRow> Models, UsageTotals Totals);

/// 按哪天、哪个时区分的天。两份数据的这个值相同，才能放在一起画。
public readonly record struct DayContext(DateTime Today, string Zone)
{
    public static DayContext Of(DateTimeOffset now, TimeZoneInfo zone) => new(TimeZoneInfo.ConvertTime(now, zone).Date, zone.Id);
}

/// 一段用量：一条请求，或者一刻钟里同一来源、模型、渠道、项目的合计。
public sealed record UsagePart(SyncMember Member, long Ts, string? Model, string? Channel, UsageProject Project, UsageTotals Totals);

public record struct RateTotals(int Requests, long Tokens, long Fresh)
{
    public readonly double Rpm => Requests / (double)UsageRates.WindowMinutes;
    public readonly double Tpm => Tokens / (double)UsageRates.WindowMinutes;
    public readonly double FreshTpm => Fresh / (double)UsageRates.WindowMinutes;
    public void Add(UsageEvent e) { Requests++; Tokens += e.Tokens; Fresh += e.Tokens - e.CacheRead; }
}

/// 近 24 小时的速率。历史按整 10 分钟切窗口；当前值取 AsOf 之前的 10 分钟，免得每到整点归零。
public sealed class UsageRates
{
    public const int WindowMinutes = 10, BucketCount = 24 * 60 / WindowMinutes;
    const long WindowMs = WindowMinutes * 60_000;
    readonly long asOfMs, first;
    readonly TimeZoneInfo zone;
    readonly Dictionary<(UsageSource, string?), RateTotals> rows = [];

    public DateTime AsOf { get; }
    public RateTotals[] Buckets { get; } = new RateTotals[BucketCount];
    public RateTotals Current { get; private set; }

    public UsageRates(DateTimeOffset asOf, TimeZoneInfo zone)
    {
        this.zone = zone;
        AsOf = TimeZoneInfo.ConvertTime(asOf, zone).DateTime;
        asOfMs = asOf.ToUnixTimeMilliseconds();
        first = asOfMs / WindowMs - BucketCount + 1;
    }

    /// 要数的请求在哪段时间里，UTC 毫秒。
    public (long From, long To) Range => (first * WindowMs, asOfMs + 1);

    public DateTime Start(int bucket) => TimeZoneInfo.ConvertTime(DateTimeOffset.FromUnixTimeMilliseconds((first + bucket) * WindowMs), zone).DateTime;

    /// 图上标哪些时刻：当地的 0、6、12、18 点。离两端太近的不标，免得被裁掉。
    /// 不从 `Buckets` 里挑：它们按 UTC 的整 10 分钟切，在 +5:45、+12:45 永远对不上当地的整点。
    public Dictionary<int, string> AxisTimes()
    {
        var shown = (Start(4), Start(BucketCount - 5));
        var days = new[] { shown.Item1, shown.Item2 }.Select(d => d.Date).Distinct();
        var wanted = days.SelectMany(day => new[] { 0, 6, 12, 18 }.Select(hour => day.AddHours(hour)))
            .Where(t => t >= shown.Item1 && t <= shown.Item2)
            .Select(TimeAt).Where(p => p is not null).ToDictionary(p => p!.Value.Index, p => p!.Value.Text);
        return wanted;
    }

    (int Index, string Text)? TimeAt(DateTime local)
    {
        var index = (int)(UsageSummary.StartUtc(local, zone) / WindowMs - first);
        return index < 4 || index > BucketCount - 5 ? null : (index, local.Hour == 0 ? local.ToString("MM'/'dd") : local.ToString("HH:mm"));
    }

    public void Add(UsageEvent e, UsageSource source)
    {
        var index = e.Ts / WindowMs - first;
        if (e.Ts > asOfMs || index < 0) return;
        Buckets[index].Add(e);
        if (e.Ts <= asOfMs - WindowMs) return;
        var current = Current; current.Add(e); Current = current;
        var row = rows.GetValueOrDefault((source, e.Model)); row.Add(e); rows[(source, e.Model)] = row;
    }

    public IEnumerable<(UsageSource Source, string? Model, RateTotals Totals)> Active =>
        rows.OrderByDescending(r => r.Value.Requests).ThenByDescending(r => r.Value.Tokens).Select(r => (r.Key.Item1, r.Key.Item2, r.Value));

    public int? Peak(Func<RateTotals, double> value)
    {
        var best = Enumerable.Range(0, BucketCount).MaxBy(i => value(Buckets[i]));
        return value(Buckets[best]) > 0 ? best : null;
    }
}

/// 最近 18 周的用量，最后一天是今天；或者用户自选的那段时间。按统计时区分天，费用从合计里来，不再逐条现算。
public sealed class UsageSummary
{
    public const int WeekCount = 18, DayCount = WeekCount * 7, ProjectDays = 30;
    public static readonly UsageSummary Empty = new([], [], []);

    /// `Channel`、`Chosen` 只用来判断算进哪个订阅，用量页的合计不看。
    public sealed record CellKey(int Day, UsageSource Source, string? Model, string? Channel = null, bool Chosen = false)
    {
        public UsageItem Item => new(Source, Channel, Model, Chosen);
    }
    public sealed record ProjectKey(int Day, UsageProject Project);

    readonly DateTime[] days;
    readonly Dictionary<CellKey, UsageTotals> cells;
    readonly Dictionary<ProjectKey, UsageTotals> projectCells;
    public UsageRates? Rates { get; }
    /// 按哪天、哪个时区分的天；还没统计过时为空。
    public DayContext? Context { get; }
    public bool IsEmpty => days.Length == 0;

    public UsageSummary(DateTime[] days, Dictionary<CellKey, UsageTotals> cells, Dictionary<ProjectKey, UsageTotals> projectCells, UsageRates? rates = null, DayContext? context = null)
        => (this.days, this.cells, this.projectCells, Rates, Context) = (days, cells, projectCells, rates, context);

    /// 最近 18 周每天的当地零点，从旧到新，最后一天是今天。
    public static DateTime[] Days(DateTimeOffset now, TimeZoneInfo zone, int count = DayCount)
    {
        var today = TimeZoneInfo.ConvertTime(now, zone).Date;
        return [.. Enumerable.Range(0, count).Select(i => today.AddDays(i - count + 1))];
    }

    /// 当地时间换算成 UTC 毫秒，主要用来求每天的零点。夏令时跳过的时刻取跳过之后的那一刻，重复的时刻取先到的那次，
    /// 所以零点换时间的地方（贝鲁特、亚速尔群岛）一天也是从头算起。
    public static long StartUtc(DateTime local, TimeZoneInfo zone)
    {
        var at = DateTime.SpecifyKind(local, DateTimeKind.Unspecified);
        while (zone.IsInvalidTime(at)) at = at.AddMinutes(15);
        return new DateTimeOffset(at, zone.IsAmbiguousTime(at) ? zone.GetAmbiguousTimeOffsets(at).Max() : zone.GetUtcOffset(at)).Ms();
    }

    /// 排好序的数组里，第一个满足条件的位置；都不满足时是数组长度。
    internal static int PartitioningIndex(long[] sorted, long ts)
    {
        int low = 0, high = sorted.Length;
        while (low < high)
        {
            var middle = (low + high) / 2;
            if (sorted[middle] > ts) high = middle; else low = middle + 1;
        }
        return low;
    }

    public UsageDay[] Daily(int last)
    {
        var totals = new UsageTotals[days.Length];
        foreach (var (key, value) in cells) totals[key.Day] += value;
        return days.Zip(totals, (d, v) => new UsageDay(d, v)).TakeLast(last).ToArray();
    }

    /// 指定来源里符合条件的用量，每天合计多少；没有用量的日子不在里面。`sources` 为空时算全部来源。
    public Dictionary<DateTime, UsageTotals> Daily(IReadOnlySet<string>? sources, Func<UsageItem, bool> includes)
    {
        Dictionary<DateTime, UsageTotals> result = [];
        foreach (var (key, value) in cells)
            if (sources?.Contains(key.Source.Id) != false && includes(key.Item)) result[days[key.Day]] = result.GetValueOrDefault(days[key.Day]) + value;
        return result;
    }

    public int Count => days.Length;
    public DateTime? Today => days.Length == 0 ? null : days[^1];

    public UsageTotals Totals(int last) => Daily(last).Aggregate(new UsageTotals(), (sum, d) => sum + d.Totals);

    /// 费用高的在前；未定价的按 token 排在后面。
    public List<UsageModelRow> Models(int last) => cells.Where(c => c.Key.Day >= days.Length - last)
        .GroupBy(c => (c.Key.Source, c.Key.Model))
        .Select(g => new UsageModelRow(g.Key.Source, g.Key.Model, g.Aggregate(new UsageTotals(), (sum, c) => sum + c.Value)))
        .OrderByDescending(r => r.Totals.Cost).ThenByDescending(r => r.Totals.Tokens).ThenBy(r => r.Title).ToList();

    /// 各个项目，token 多的在前。没有目录的也单独成行，加起来等于总计。
    public List<UsageProjectRow> Projects(int last)
    {
        Dictionary<UsageProject, UsageTotals> totals = [];
        foreach (var (key, value) in projectCells.Where(c => c.Key.Day >= days.Length - last)) totals[key.Project] = totals.GetValueOrDefault(key.Project) + value;
        // 名字按 30 天里的全部项目定，换快捷范围时不会变；自选的时间按那段时间里的。
        var names = UsageProject.Names(projectCells.Keys.Select(k => k.Project));
        return [.. totals.Select(pair => new UsageProjectRow(pair.Key, names.GetValueOrDefault(pair.Key), pair.Value))
            .OrderByDescending(r => r.Totals.Tokens).ThenByDescending(r => r.Totals.Cost).ThenBy(r => r.Title)];
    }

    public List<UsageGroup> Groups(int last) => Models(last).GroupBy(m => m.Source)
        .Select(g => new UsageGroup(g.Key, [.. g], g.Aggregate(new UsageTotals(), (sum, m) => sum + m.Totals)))
        .OrderByDescending(g => g.Totals.Cost).ThenByDescending(g => g.Totals.Tokens).ToList();

    internal Dictionary<CellKey, UsageTotals> AllCells => cells;
    internal Dictionary<ProjectKey, UsageTotals> AllProjectCells => projectCells;
    internal DateTime[] AllDays => days;

    /// 热力图：一列一周，从 `first` 排起；本周还没到的日子为 null。
    public UsageDay?[][] Weeks(DayOfWeek first)
    {
        if (IsEmpty) return [];
        var into = (days[^1].DayOfWeek - first + 7) % 7 + 1;
        UsageDay?[] shown = [.. Daily((WeekCount - 1) * 7 + into), .. new UsageDay?[7 - into]];
        return shown.Chunk(7).ToArray();
    }

}

public static class Metric
{
    static string F(string format, double value) => value.ToString(format, System.Globalization.CultureInfo.InvariantCulture);
    public static string Cost(UsageTotals t) => t.Unpriced == 0 ? Usd(t.Cost) : t.Cost == 0 ? I18n.t("usage.unpriced") : Usd(t.Cost) + "+";
    public static string Usd(double v) => v == 0 ? "$0.00" : v < 0.01 ? "<$0.01" : v >= 1000 ? "$" + F("0", v) : "$" + F("0.00", v);
    public static string AxisUsd(double v) => v == 0 ? "$0" : v >= 1000 ? "$" + F("0.#", v / 1000) + "K" : "$" + F(v >= 10 ? "0" : "0.#", v);
    public static string Tokens(double v) => v >= 1e9 ? F("0.00", v / 1e9) + "B" : v >= 1e6 ? F("0.0", v / 1e6) + "M" : v >= 1e3 ? F("0.0", v / 1e3) + "K" : F("0", v);
    public static string AxisTokens(double v) => v >= 1e9 ? F("0.##", v / 1e9) + "B" : v >= 1e6 ? F("0.##", v / 1e6) + "M" : v >= 1e3 ? F("0.##", v / 1e3) + "K" : F("0.##", v);
    public static string Rpm(double v) => F("0.0", v);
    public static string Money(double v, string currency) => Parse.Money((decimal)v, currency);
    /// 占比写一位小数，不进位：没有全部命中不写 100%。按整数算，免得浮点误差少写 0.1。
    public static string Share(long part, long whole) { var tenths = (long)((Int128)part * 1000 / whole); return $"{tenths / 10}.{tenths % 10}%"; }
    public static string HitRate(UsageTotals t) => t.CacheHitRate is null ? "—" : Share(t.CacheRead, t.Input + t.CacheRead + t.CacheWrite);
    public static string Speed(UsageTotals t) => t.OutputSpeed is { } v ? F(v < 100 ? "0.0" : "0", v) + " tok/s" : "—";
    public static string Percent(double v) => F("0", Math.Round(v, MidpointRounding.AwayFromZero)) + "%";
}
