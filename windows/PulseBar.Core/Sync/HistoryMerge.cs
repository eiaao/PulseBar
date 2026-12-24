using System.Security.Cryptography;
using System.Text;

namespace PulseBar;

/// 几台机器的额度历史合并，见协议第七节“历史”。
///
/// 它们看的是同一份额度，各自看到的先后次序都是对的，交错在一起才会因为时钟误差排反。
/// 所以是接力：一段时间只用一个来源的记录，它停了才换另一个接上。
public static class HistoryMerge
{
    /// 相邻两行隔得比 `hold` 久，就当这个来源停了：最长的刷新间隔加一分钟。`skew` 是时钟误差。
    static readonly TimeSpan hold = TimeSpan.FromMinutes(16), skew = TimeSpan.FromMinutes(5);

    public sealed record Source(SyncMember Member, List<QuotaSample> Samples, List<SyncCycle> Cycles);

    // MARK: 变化点

    /// 按系列分组，从旧到新。`now` 以后的先不显示：对方的时钟可能快几分钟。
    public static Dictionary<string, List<QuotaSample>> Samples(IEnumerable<Source> sources, DateTimeOffset? now = null) => sources.OrderBy(s => s.Member)
        .SelectMany(s => s.Samples.GroupBy(Group).Select(g => (Group: g.Key, s.Member, Rows: g.OrderBy(r => r.FirstAt).ThenBy(r => r.Series, StringComparer.Ordinal).ToList())))
        .GroupBy(x => x.Group).SelectMany(g => Relay(g.SelectMany(x => Stretches(x.Member, x.Rows)).ToList(), now ?? DateTimeOffset.MaxValue))
        .OrderBy(r => r.FirstAt).GroupBy(r => r.Series).ToDictionary(g => g.Key, g => g.ToList());

    /// 每个百分比窗口一组；同一币种的余额合起来一组，充值和赠送要一起看。
    static string Group(QuotaSample s) => s.Unit == QuotaSample.Percent ? s.Series : "balance:" + s.Unit;

    /// 一段读数：从 `From` 到 `To` 每次读到的都是 `State`。余额分几项时一次读数有好几行，所以合并时只看它，不逐行看，
    /// 否则会拼出从没读到过的半份余额。
    sealed record Span(DateTimeOffset From, DateTimeOffset To, List<QuotaSample> State);

    /// 一个来源一直在看的时间段。
    sealed class Stretch(SyncMember member, QuotaSample first)
    {
        public SyncMember Member => member;
        public List<QuotaSample> Rows { get; } = [first];
        public DateTimeOffset Start => Rows[0].FirstAt;
        public DateTimeOffset End { get; private set; } = first.LastAt;

        public void Add(QuotaSample row) { Rows.Add(row); End = Later(End, row.LastAt); }

        /// 把行还原成读数，行已按 `FirstAt` 排好。行只在连续看到时才延长，所以相邻两个端点上在场的行相同，才说明中间也一样；
        /// 不同就是两次读数之间，那时没有读数。
        public List<Span> Spans()
        {
            List<Span> spans = [];
            List<QuotaSample> active = [];
            var next = 0;
            foreach (var time in Rows.SelectMany(r => new[] { r.FirstAt, r.LastAt }).Distinct().Order())
            {
                active.RemoveAll(r => r.LastAt < time);
                while (next < Rows.Count && Rows[next].FirstAt <= time) active.Add(Rows[next++]);
                if (spans.Count > 0 && spans[^1].State.SequenceEqual(active)) spans[^1] = spans[^1] with { To = time };
                else spans.Add(new(time, time, [.. active]));
            }
            return spans;
        }
    }

    static List<Stretch> Stretches(SyncMember member, List<QuotaSample> rows)
    {
        List<Stretch> result = [];
        foreach (var row in rows)
            if (result.Count > 0 && row.FirstAt - result[^1].End <= hold) result[^1].Add(row); else result.Add(new(member, row));
        return result;
    }

    static List<QuotaSample> Relay(List<Stretch> stretches, DateTimeOffset now)
    {
        // `before`：已经用上的读数，跨过交接也留着。
        List<QuotaSample> result = [];
        List<Span> before = [];
        var reached = DateTimeOffset.MinValue;
        while (true)
        {
            stretches.RemoveAll(s => s.End <= reached);
            // 已经在看的里面挑看得最久的；没有就等最早开始的那个。
            if (stretches.OrderBy(s => Later(s.Start, reached)).ThenByDescending(s => s.End).ThenBy(s => s.Member).FirstOrDefault() is not { } next) return result;
            stretches.Remove(next);
            var spans = next.Spans();
            var first = spans.FindIndex(s => s.To > reached && !(s.To <= reached + skew && Stale(s, before)));
            if (first < 0) continue; // 整段都是旧读数：当它没有
            var used = spans[first];
            var from = before.Count == 0 ? used.From : Later(used.From, reached.AddMilliseconds(1));
            if (from <= now)
            {
                var to = Earlier(spans.Last(s => s.From <= now).To, now);
                result.AddRange(next.Rows.Where(r => r.LastAt >= from && r.FirstAt <= to).Select(r => r with { FirstAt = Later(r.FirstAt, from), LastAt = Earlier(r.LastAt, to) }));
            }
            reached = next.End;
            before.AddRange(spans[first..]);
        }
    }

    /// 时钟有误差，刚接手的几分钟里可能还在报上一段已经经过的旧读数：落在最近 5 分钟用过的读数的范围里，又不等于最后用的那个。
    static bool Stale(Span span, List<Span> before)
    {
        if (before.Count == 0 || Order(before[^1].State, span.State) == 0) return false;
        var recent = before.AsEnumerable().Reverse().TakeWhile(s => s.To >= span.From - skew).Select(s => Order(s.State, span.State)).ToList();
        return recent.Any(o => o <= 0) && recent.Any(o => o >= 0);
    }

    /// 余额比各项之和；百分比先比周期，周期靠后的在后。只有一个有重置时间的，不知道是不是同一周期，比不出先后（NaN）。
    static double Order(List<QuotaSample> a, List<QuotaSample> b)
    {
        if (a[0].Unit != QuotaSample.Percent) return a.Sum(r => r.Value) - b.Sum(r => r.Value);
        if (a[0].ResetsAt is null != b[0].ResetsAt is null) return double.NaN;
        return a[0].ResetsAt - b[0].ResetsAt is { } gap && gap.Duration() > CycleProgress.Tolerance(a[0].Duration) ? gap.TotalSeconds : a[0].Value - b[0].Value;
    }

    static DateTimeOffset Later(DateTimeOffset a, DateTimeOffset b) => a > b ? a : b;
    static DateTimeOffset Earlier(DateTimeOffset a, DateTimeOffset b) => a < b ? a : b;

    // MARK: 周期

    /// 合并后的一轮。`Used` 是最近一次读到的百分比，只有曲线给得出；`Tokens` 是统计 token 用的时间段，各轮互不重叠。
    public sealed class Cycle
    {
        public Msg? Label { get; internal set; }
        public DateTimeOffset? ResetsAt { get; internal set; }
        public double? Duration { get; internal set; }
        public DateTimeOffset First { get; internal set; }
        public DateTimeOffset Last { get; internal set; }
        public double? Used { get; internal set; }
        public double Total { get; internal set; }
        public double Peak { get; internal set; }
        public long Resets { get; internal set; }
        public bool Closed { get; internal set; }
        public bool Incomplete { get; internal set; }
        public (DateTimeOffset From, DateTimeOffset To) Tokens { get; internal set; }
        internal HashSet<SyncMember> Members { get; } = [];
        internal DateTimeOffset Start => ResetsAt is { } at && Duration is > 0 and var length ? at.AddSeconds(-length) : First;
        internal DateTimeOffset Finish => ResetsAt ?? Last;
    }

    /// 一个窗口的每一轮，从旧到新。`curve` 是这个窗口合并后的变化点；短窗口没有。
    /// 同一个窗口 ID 的时长可能变过（Codex 的主窗口从每周变成 5 小时），短周期和长周期各算各的。
    public static List<Cycle> Cycles(string window, bool isShort, IReadOnlyList<Source> sources, IReadOnlyList<QuotaSample> curve)
    {
        var result = isShort ? [] : Replay(curve);
        List<(SyncMember Member, SyncCycle Record)> records = [];
        foreach (var source in sources)
        {
            // 变化点从头盖住的记录，曲线已经算过了。短窗口不记变化点。
            var covered = isShort ? null : source.Samples.Where(s => s.Series == window).Min(s => (long?)s.FirstAt.Ms());
            records.AddRange(source.Cycles.Where(c => c.Window == window && c.First < (covered ?? long.MaxValue) && QuotaWindow.ShortWindow(window, c.Duration) == isShort).Select(c => (source.Member, c)));
        }
        foreach (var (member, record) in records.OrderBy(r => r.Record.First).ThenBy(r => r.Member).ThenBy(r => r.Record.Id))
        {
            var fresh = From(record);
            if (result.FindLast(c => !c.Members.Contains(member) && Same(c, fresh)) is { } cycle)
            {
                // 几台看的是同一份额度，取最大的，不能相加。
                cycle.ResetsAt = cycle.ResetsAt is { } a && fresh.ResetsAt is { } b ? Later(a, b) : cycle.ResetsAt ?? fresh.ResetsAt;
                cycle.Duration ??= fresh.Duration;
                cycle.Label = fresh.Label;
                (cycle.First, cycle.Last) = (Earlier(cycle.First, fresh.First), Later(cycle.Last, fresh.Last));
                (cycle.Total, cycle.Peak, cycle.Resets) = (Math.Max(cycle.Total, fresh.Total), Math.Max(cycle.Peak, fresh.Peak), Math.Max(cycle.Resets, fresh.Resets));
                cycle.Closed |= fresh.Closed;
            }
            else result.Add(cycle = fresh);
            cycle.Members.Add(member);
        }
        result = [.. result.OrderBy(c => c.Finish).ThenBy(c => c.First)];

        var reached = DateTimeOffset.MinValue;
        foreach (var cycle in result)
        {
            var start = Later(cycle.Start, reached);
            cycle.Tokens = (start, Later(start, cycle.Finish));
            reached = Later(reached, cycle.Finish);
            cycle.Closed |= cycle != result[^1];
            cycle.Incomplete = cycle.Closed && !isShort && cycle.Total < 99 && cycle.ResetsAt - cycle.Last > QuotaHistory.IncompleteTail;
        }
        return result;
    }

    static bool Same(Cycle a, Cycle b) => (a.ResetsAt, b.ResetsAt) switch
    {
        ({ } x, { } y) => (x - y).Duration() <= CycleProgress.Tolerance(a.Duration is { } p && b.Duration is { } q ? Math.Min(p, q) : a.Duration ?? b.Duration),
        ({ } end, null) => b.First >= a.Start && b.First < end,
        (null, { } end) => a.First >= b.Start && a.First < end,
        _ => a.First <= b.Last && b.First <= a.Last,
    };

    static Cycle From(SyncCycle c)
    {
        static DateTimeOffset Date(long time) => DateTimeOffset.FromUnixTimeMilliseconds(time);
        return new() { Label = c.Label, ResetsAt = c.ResetsAt is { } at ? Date(at) : null, Duration = c.Duration, First = Date(c.First), Last = Date(c.Last), Total = c.Total, Peak = c.Peak, Resets = c.Resets, Closed = c.Closed };
    }

    /// 用单机的周期规则重放曲线。
    static List<Cycle> Replay(IReadOnlyList<QuotaSample> curve)
    {
        List<Cycle> result = [];
        foreach (var step in QuotaTrend.Replay(curve))
        {
            var (progress, used) = (step.Progress, Math.Max(0, step.Sample.Value));
            if (step.Kind is QuotaTrend.Kind.Baseline or QuotaTrend.Kind.New) result.Add(new() { First = step.Sample.FirstAt });
            var cycle = result[^1];
            (cycle.ResetsAt, cycle.Duration, cycle.Last) = (progress.ResetsAt, progress.Duration, step.Sample.LastAt);
            (cycle.Used, cycle.Total, cycle.Peak, cycle.Resets) = (used, progress.Total, Math.Max(cycle.Peak, used), progress.ResetUses);
        }
        return result;
    }

    // MARK: 详情页用的历史

    /// 还原成单机的类型，和单机一样汇总。`curves` 是合并后的变化点。
    public static (List<CycleSummary> Cycles, List<ShortHistory> Short) Overview(IReadOnlyList<Source> sources, IReadOnlyDictionary<string, List<QuotaSample>> curves, string provider, IReadOnlyList<QuotaWindow> windows, DateTimeOffset now)
    {
        // 每个窗口最近的一期：窗口已经不在当前快照里时，名字和长短看它。
        var latest = sources.SelectMany(s => s.Cycles).GroupBy(c => c.Window).ToDictionary(g => g.Key, g => g.MaxBy(c => c.Last)!);
        return QuotaHistory.Overview(latest.OrderByDescending(l => l.Value.Last).ThenBy(l => l.Key, StringComparer.Ordinal).Select(l => l.Key), windows, now, window =>
        {
            var (current, last) = (windows.FirstOrDefault(w => w.Id == window), latest.GetValueOrDefault(window));
            // 对方版本较新时，可能发来这一版没有的窗口名。
            var label = current?.Label ?? (last!.Label.IsKnown ? last.Label : QuotaWindow.LabelFor(last.Duration));
            var brief = current?.IsShort ?? QuotaWindow.ShortWindow(window, last?.Duration);
            return [.. Cycles(window, brief, sources, curves.GetValueOrDefault(window) ?? []).AsEnumerable().Reverse().Take(QuotaHistory.OverviewLimit).Select(c =>
                new QuotaCycle(RecordId(window, c), provider, window, label, c.Duration, c.Tokens.From, c.ResetsAt, c.First, c.Last, c.Used ?? c.Total, c.Peak, c.Total - c.Peak, c.Total, c.Peak, (int)c.Resets, 1, c.Closed, c.Incomplete))];
        });
    }

    /// 行 ID 在不同机器上会相同，用窗口和重置时间认出是哪一期。
    static long RecordId(string window, Cycle c) => BitConverter.ToInt64(SHA256.HashData(Encoding.UTF8.GetBytes($"{window} {(c.ResetsAt ?? c.First).Ms()}")));
}
