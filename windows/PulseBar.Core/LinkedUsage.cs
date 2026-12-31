namespace PulseBar;

/// 一个订阅关联到的用量，按详情页的四个范围各合计一份；切换范围时直接取，不再读库。
public sealed class LinkedUsage
{
    public enum Range { Today, SevenDays, ThirtyDays, All }

    /// 几个来源里的同一模型合成一行。
    public sealed record Model(string? Name, UsageTotals Totals)
    {
        public string Title => Name ?? I18n.t("usage.unknownModel");
    }

    /// `Models` 和用量页一样，费用高的在前，未定价的按 token 排在后面；`Sources` 是用量来自哪些工具，token 多的在前。
    /// `Assigned`：合计里看不出渠道、因为用户选了那个来源才算进来的 token；`Other`、`Unknown`：没有算进来的，见 `UsageShare`。
    public sealed record Period(UsageTotals Totals, List<Model> Models, List<string> Sources, long Assigned, long Other, long Unknown);

    public IReadOnlyDictionary<Range, Period> Periods { get; }
    /// 算进来的最早一条在哪天；一条都没有时为空。
    public DateTime? Since { get; }

    /// `recent` 是“每日变化”用的那份汇总里属于这个订阅的部分，天数从 `days` 的第一天数起；`earlier` 是更早的。
    /// 今天、7 天、30 天只从前者合计，所以和每日图总是一致。
    internal LinkedUsage(DateTime[] days, IEnumerable<KeyValuePair<UsageSummary.CellKey, UsageTotals>> recentCells, IEnumerable<KeyValuePair<UsageSummary.CellKey, UsageTotals>> earlierCells, DateTime? earliest, Func<UsageItem, UsageShare> share)
    {
        List<Cell> Shared(IEnumerable<KeyValuePair<UsageSummary.CellKey, UsageTotals>> cells) => [.. cells.Select(c => new Cell(c.Key, c.Value, share(c.Key.Item))).Where(c => c.Share != UsageShare.None)];
        var (recent, earlier) = (Shared(recentCells), Shared(earlierCells));
        Since = earliest ?? recent.Where(c => c.Share.Counts()).Select(c => (DateTime?)days[c.Key.Day]).Min();
        Periods = Enum.GetValues<Range>().ToDictionary(r => r, r => Sum(r switch
        {
            Range.Today => Last(1), Range.SevenDays => Last(7), Range.ThirtyDays => Last(30), _ => recent.Concat(earlier),
        }));
        IEnumerable<Cell> Last(int count) => recent.Where(c => c.Key.Day >= days.Length - count);
    }

    readonly record struct Cell(UsageSummary.CellKey Key, UsageTotals Totals, UsageShare Share);

    static Period Sum(IEnumerable<Cell> cells)
    {
        var all = cells.ToList();
        var counted = all.Where(c => c.Share.Counts()).ToList();
        static UsageTotals Total(IEnumerable<Cell> part) => part.Aggregate(new UsageTotals(), (sum, c) => sum + c.Totals);
        long Tokens(UsageShare share) => all.Where(c => c.Share == share).Sum(c => c.Totals.Tokens);
        return new(Total(counted),
            [.. counted.GroupBy(c => c.Key.Model).Select(g => new Model(g.Key, Total(g))).OrderByDescending(m => m.Totals.Cost).ThenByDescending(m => m.Totals.Tokens).ThenBy(m => m.Name, StringComparer.Ordinal)],
            [.. counted.GroupBy(c => c.Key.Source).Select(g => (g.Key.Name, Total(g).Tokens)).OrderByDescending(s => s.Tokens).ThenBy(s => s.Name, StringComparer.Ordinal).Select(s => s.Name)],
            Tokens(UsageShare.Assigned), Tokens(UsageShare.Other), Tokens(UsageShare.Unknown));
    }
}
