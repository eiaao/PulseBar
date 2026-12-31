namespace PulseBar;

/// 用量页除了今天、7 天、30 天以外能选的时间，规则见 docs/local-usage.md 第二十节。
/// 存的是年月日，不是时刻：换统计时区，选的还是那几天。
public sealed record UsagePeriod(UsagePeriod.Kind Type, DateOnly From = default, DateOnly Through = default)
{
    public enum Kind { ThisMonth, LastMonth, Custom }
    /// 最早可以选到哪天。
    public static readonly DateOnly Earliest = new(2020, 1, 1);

    public static readonly UsagePeriod ThisMonth = new(Kind.ThisMonth), LastMonth = new(Kind.LastMonth);
    public static UsagePeriod Custom(DateOnly from, DateOnly through) => new(Kind.Custom, from, through);

    /// 首尾都算在内的每一天，和这段时间的 UTC 毫秒 `[Start, End)`。到今天为止的不设上界：时钟回拨留下的“未来”记录归今天。
    public sealed record Range(DateTime[] Days, long Start, long? End);

    public Range At(DateTimeOffset now, TimeZoneInfo zone)
    {
        var today = DateOnly.FromDateTime(TimeZoneInfo.ConvertTime(now, zone).DateTime);
        var month = new DateOnly(today.Year, today.Month, 1);
        var (first, last) = Type switch
        {
            Kind.ThisMonth => (month, today),
            Kind.LastMonth => (month.AddMonths(-1), month.AddDays(-1)),
            _ => From <= Through ? (From, Through) : (Through, From),
        };
        if (last > today) last = today;
        if (first > last) first = last;
        DateTime[] days = [.. Enumerable.Range(0, last.DayNumber - first.DayNumber + 1).Select(i => first.AddDays(i).ToDateTime(default))];
        return new(days, UsageSummary.StartUtc(days[0], zone), last == today ? null : UsageSummary.StartUtc(days[^1].AddDays(1), zone));
    }

    /// 趋势图多少天一根：62 天以内一天，400 天以内一周，再长一个月。
    public enum Step { Day, Week, Month }
    public static Step StepOf(int days) => days <= 62 ? Step.Day : days <= 400 ? Step.Week : Step.Month;

    /// 按 `StepOf` 合并，每根标的是它里面的第一天；首尾可能不满一周、一个月。
    public static List<UsageDay> Bars(IReadOnlyList<UsageDay> days, DayOfWeek first) => StepOf(days.Count) switch
    {
        Step.Day => [.. days],
        var step => [.. days.GroupBy(d => step == Step.Month ? new DateTime(d.Date.Year, d.Date.Month, 1) : d.Date.AddDays(-((d.Date.DayOfWeek - first + 7) % 7)))
            .Select(g => new UsageDay(g.First().Date, g.Aggregate(new UsageTotals(), (sum, d) => sum + d.Totals)))],
    };
}
