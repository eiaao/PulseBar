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
    public sealed record Period(UsageTotals Totals, List<Model> Models, List<string> Sources);

    public IReadOnlyDictionary<Range, Period> Periods { get; }
    /// 最早一条用量在哪天；一条都没有时为空。
    public DateTime? Since { get; }

    /// `recent` 是“每日变化”用的那份汇总里属于这个订阅的部分，天数从 `days` 的第一天数起；`earlier` 是更早的。
    /// 今天、7 天、30 天只从前者合计，所以和每日图总是一致。
    internal LinkedUsage(DateTime[] days, Dictionary<UsageSummary.CellKey, UsageTotals> recent, Dictionary<UsageSummary.CellKey, UsageTotals> earlier, DateTime? earliest)
    {
        Since = earliest ?? (recent.Count == 0 ? null : days[recent.Keys.Min(k => k.Day)]);
        Periods = Enum.GetValues<Range>().ToDictionary(r => r, r => Sum(r switch
        {
            Range.Today => Last(1), Range.SevenDays => Last(7), Range.ThirtyDays => Last(30), _ => recent.Concat(earlier),
        }));
        IEnumerable<KeyValuePair<UsageSummary.CellKey, UsageTotals>> Last(int count) => recent.Where(c => c.Key.Day >= days.Length - count);
    }

    static Period Sum(IEnumerable<KeyValuePair<UsageSummary.CellKey, UsageTotals>> cells)
    {
        var all = cells.ToList();
        static UsageTotals Total(IEnumerable<KeyValuePair<UsageSummary.CellKey, UsageTotals>> part) => part.Aggregate(new UsageTotals(), (sum, c) => sum + c.Value);
        return new(Total(all),
            [.. all.GroupBy(c => c.Key.Model).Select(g => new Model(g.Key, Total(g))).OrderByDescending(m => m.Totals.Cost).ThenByDescending(m => m.Totals.Tokens).ThenBy(m => m.Name, StringComparer.Ordinal)],
            [.. all.GroupBy(c => c.Key.Source).Select(g => (g.Key.Name, Total(g).Tokens)).OrderByDescending(s => s.Tokens).ThenBy(s => s.Name, StringComparer.Ordinal).Select(s => s.Name)]);
    }
}
