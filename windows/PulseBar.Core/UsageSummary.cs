namespace PulseBar;

public sealed record UsageDay(DateTime Date, UsageTotals Totals);
public sealed record UsageModelRow(UsageSource Source, string? Model, UsageTotals Totals)
{
    public string Title => Model ?? I18n.t("usage.unknownModel");
}
public sealed record UsageGroup(UsageSource Source, List<UsageModelRow> Models, UsageTotals Totals);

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
    readonly Dictionary<(UsageSource, string?), RateTotals> rows = [];

    public DateTime AsOf { get; }
    public RateTotals[] Buckets { get; } = new RateTotals[BucketCount];
    public RateTotals Current { get; private set; }

    public UsageRates(DateTimeOffset asOf)
    {
        AsOf = asOf.LocalDateTime;
        asOfMs = asOf.ToUnixTimeMilliseconds();
        first = asOfMs / WindowMs - BucketCount + 1;
    }

    public DateTime Start(int bucket) => DateTimeOffset.FromUnixTimeMilliseconds((first + bucket) * WindowMs).LocalDateTime;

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

/// 最近 18 周的用量，最后一天是今天。按本机时区分天，费用现算，都不入库。
public sealed class UsageSummary
{
    public const int WeekCount = 18, DayCount = WeekCount * 7;
    public static readonly UsageSummary Empty = new([], [], null);

    readonly DateTime[] days;
    readonly Dictionary<(int Day, UsageSource Source, string? Model), UsageTotals> cells;
    public UsageRates? Rates { get; }
    public bool IsEmpty => days.Length == 0;

    public UsageSummary(DateTime[] days, Dictionary<(int, UsageSource, string?), UsageTotals> cells, UsageRates? rates) =>
        (this.days, this.cells, Rates) = (days, cells, rates);

    public static UsageSummary Load(UsageStore store, IEnumerable<UsageSource> sources, DateTimeOffset? scannedAt)
    {
        var days = Enumerable.Range(0, DayCount).Select(i => DateTime.Today.AddDays(i - DayCount + 1)).ToArray();
        var starts = days.Select(d => new DateTimeOffset(d).ToUnixTimeMilliseconds()).ToArray();
        var known = sources.ToDictionary(s => s.Id);
        var rates = scannedAt is { } at ? new UsageRates(at) : null;
        Dictionary<(int, UsageSource, string?), UsageTotals> cells = [];
        store.ForEachEvent(starts[0], (id, e) =>
        {
            if (!known.TryGetValue(id, out var source)) return; // 已关闭的来源
            rates?.Add(e, source);
            var day = Array.BinarySearch(starts, e.Ts);
            var key = (day < 0 ? ~day - 1 : day, source, e.Model);
            cells[key] = cells.GetValueOrDefault(key) + UsagePricing.Totals(e);
        });
        return new(days, cells, rates);
    }

    public UsageDay[] Daily(int last)
    {
        var totals = new UsageTotals[days.Length];
        foreach (var (key, value) in cells) totals[key.Day] += value;
        return days.Zip(totals, (d, v) => new UsageDay(d, v)).TakeLast(last).ToArray();
    }

    /// 指定来源里符合条件的模型，每天合计多少；没有用量的日子不在里面。
    public Dictionary<DateTime, UsageTotals> Daily(IReadOnlySet<string> sources, Func<string?, bool> includes)
    {
        Dictionary<DateTime, UsageTotals> result = [];
        foreach (var (key, value) in cells)
            if (sources.Contains(key.Source.Id) && includes(key.Model)) result[days[key.Day]] = result.GetValueOrDefault(days[key.Day]) + value;
        return result;
    }

    public DateTime? Today => days.Length == 0 ? null : days[^1];

    public UsageTotals Totals(int last) => Daily(last).Aggregate(new UsageTotals(), (sum, d) => sum + d.Totals);

    /// 费用高的在前；未定价的按 token 排在后面。
    public List<UsageModelRow> Models(int last) => cells.Where(c => c.Key.Day >= days.Length - last)
        .GroupBy(c => (c.Key.Source, c.Key.Model))
        .Select(g => new UsageModelRow(g.Key.Source, g.Key.Model, g.Aggregate(new UsageTotals(), (sum, c) => sum + c.Value)))
        .OrderByDescending(r => r.Totals.Cost).ThenByDescending(r => r.Totals.Tokens).ThenBy(r => r.Title).ToList();

    public List<UsageGroup> Groups(int last) => Models(last).GroupBy(m => m.Source)
        .Select(g => new UsageGroup(g.Key, [.. g], g.Aggregate(new UsageTotals(), (sum, m) => sum + m.Totals)))
        .OrderByDescending(g => g.Totals.Cost).ThenByDescending(g => g.Totals.Tokens).ToList();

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
    public static string Percent(double v) => F("0", Math.Round(v, MidpointRounding.AwayFromZero)) + "%";
}
