using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using static PulseBar.I18n;

namespace PulseBar;

/// 详情页里几张卡片的选择。换来源时重置，数据刷新重搭界面时保留。
sealed class DetailChoices
{
    /// 每日变化：天数、指标、窗口或币种。
    public int Days = 7;
    public string? Metric, Series;
    /// 每日变化：展开“1%”和之前相比的小图。
    public bool Comparison;
    /// 消耗记录：5 小时还是周/月、哪个窗口。
    public bool? Short;
    public string? Window;
    /// 用量：模型全部列出来。
    public bool AllModels;
}

/// 详情页“每日变化”：上图是额度或余额的连续曲线，下图是同一时间轴上的每日柱。
static class TrendCard
{
    sealed record Bar(DateTime Date, QuotaTrend.Day? Quota, UsageTotals Usage);

    static string Points(double v) => v > 0 && v < 10 ? v.ToString("0.0", System.Globalization.CultureInfo.InvariantCulture) + "%" : Metric.Percent(v);
    static string Money(double v, string currency) => PulseBar.Metric.Money(v, currency);
    static string AxisMoney(double v, string currency) => (currency switch { "CNY" => "¥", "USD" => "$", _ => "" }) + Metric.AxisTokens(v);

    /// 没有可画的窗口，也没有用量时为空，整张卡片不显示。
    public static FrameworkElement? Build(PopoverView view, QuotaEntry entry, QuotaDetails data)
    {
        var (source, choices) = (entry.Source, view.Choices);
        var balance = entry.IsBalance;
        List<(string Id, string Label)> series;
        QuotaWindow? window = null;
        QuotaTrend? trend;
        string? selected, currency = null;
        if (balance)
        {
            series = [.. data.Money.Select(m => (m.Currency, m.Currency))];
            var money = data.Money.FirstOrDefault(m => m.Currency == choices.Series, data.Money.FirstOrDefault());
            (selected, currency, trend) = (money.Currency, money.Currency ?? "", money.Trend);
        }
        else
        {
            var windows = data.TrendWindows(entry.Readings(DateTimeOffset.Now), source.Provider);
            if (windows.Count == 0 && data.Usage.Count == 0 && (data.Error is null || !UsageLink.Supported(source.Provider))) return null;
            series = [.. windows.Select(w => (w.Id, w.Label.Text))];
            // 默认看主周额度；没有就看第一个长周期窗口。
            window = windows.FirstOrDefault(w => w.Id == choices.Series) ?? windows.FirstOrDefault(w => !w.Id.StartsWith("model:") && w.DurationSeconds is >= 6 * 86400 and <= 8 * 86400) ?? windows.FirstOrDefault();
            (selected, trend) = (window?.Id, window is null ? null : data.Windows.GetValueOrDefault(window.Id));
        }
        // 余额类只画余额，用量在上面的卡片里。
        var usage = balance ? [] : data.Usage.GetValueOrDefault(window?.Id ?? "") ?? [];
        var hasUsage = usage.Count > 0;
        Bar[] bars = [.. data.Days.TakeLast(choices.Days).Select(d => new Bar(d, trend?.Days.FirstOrDefault(x => x.Date == d), usage.GetValueOrDefault(d)))];
        var total = bars.Aggregate(new UsageTotals(), (sum, b) => sum + b.Usage);
        string[] metrics = currency is not null ? trend is null ? [] : ["spend"] : [.. trend is null ? Array.Empty<string>() : ["quota"], .. hasUsage ? new[] { "tokens", "cost" } : []];
        var accent = Theme.Brand(source.BrandId);
        var resets = LevelChart.Visible(trend, [.. bars.Select(b => b.Date)]);

        var range = UI.Segmented([(t("usage.range.sevenDays"), null), (t("usage.range.thirtyDays"), null)], choices.Days == 7 ? 0 : 1, i => { choices.Days = i == 0 ? 7 : 30; view.Render(); }, 10);
        range.Width = 124;
        List<UIElement?> parts = [UI.Between(UI.H(6, UI.Icon(Icons.Trend, 11, accent), UI.Text(t("trend.title"), 11.5, Theme.TextPrimary, FontWeights.Bold)), range)];
        if (data.Error is { } error) parts.Add(Problem(t("trend.loadFailed", ("reason", error))));
        if (entry.State.RecordError is { } record) parts.Add(Problem(t("trend.recordFailed", ("reason", record))));

        if (metrics.Length > 0)
        {
            var metric = metrics.Contains(choices.Metric) ? choices.Metric! : metrics[0];
            // 能和之前比较时，“1%”那一格可以点开。
            var estimate = window is null ? null : data.PointEstimates.GetValueOrDefault(window.Id);
            var comparison = estimate?.Compared is { } compared ? new PointComparison(compared, estimate.PerPoint, choices) : null;
            parts.Add(UI.Columns(6, [.. Kpis(data, bars, trend, window, currency, hasUsage, total, comparison)]));
            parts.Add(comparison?.Panel);

            var idle = t(currency is not null ? "trend.level.balance" : trend is null ? "trend.daily" : "trend.level.quota");
            var caption = UI.Text(idle, 9.5, Theme.TextMuted, FontWeights.SemiBold);
            FrameworkElement menu = series.Count > 1 ? Controls.Menu([.. series.Select(s => s.Label)], series.FindIndex(s => s.Id == selected), i => { choices.Series = series[i].Id; view.Render(); }, t("trend.title"), 9.5) : new Border();
            var captionRow = UI.Between(caption, menu);
            captionRow.MinHeight = 20;
            caption.Margin = new(0, -7, 0, -7); // 两行时伸进上下的间距，图不会跳动
            parts.Add(captionRow);

            LevelChart? level = null;
            BarChart? daily = null;
            // 悬停的那天在两张图上一起标出来。
            void Hover(int? i)
            {
                caption.Text = i is { } n ? Summary(bars[n], resets, currency, hasUsage) : idle;
                if (i is { } day && resets.Any(r => r.MayBeOn(bars[day].Date)))
                {
                    caption.Measure(new(double.PositiveInfinity, double.PositiveInfinity));
                    if (caption.DesiredSize.Width > captionRow.ColumnDefinitions[0].ActualWidth - 6) caption.Text = Summary(bars[day], resets, currency, hasUsage, "\n");
                }
                caption.Foreground = (i is null ? Theme.TextMuted : Theme.Cyan).Brush();
                level?.Hover(i);
                daily?.Hover(i);
            }
            if (trend is not null)
                parts.Add(level = new(trend, [.. bars.Select(b => b.Date)], accent, currency is null ? 100 : 0, v => currency is null ? $"{v:0}%" : AxisMoney(v, currency), Hover) { Height = 84 });
            if (metrics.Length > 1)
            {
                var pick = UI.Segmented([.. metrics.Select(m => (t("trend.metric." + m), (string?)null))], Array.IndexOf(metrics, metric), i => { choices.Metric = metrics[i]; view.Render(); }, 10);
                pick.Width = metrics.Length * 70;
                parts.Add(UI.Between(UI.Text(trend is null ? "" : t("trend.daily"), 9.5, Theme.TextMuted, FontWeights.SemiBold), pick));
            }
            else parts.Add(UI.Text(t("trend.metric." + metric), 9.5, Theme.TextMuted, FontWeights.SemiBold));

            if (metric == "cost" && total.Cost == 0 && total.Unpriced > 0) parts.Add(new Border { MinHeight = 60, Child = Note(t("trend.costUnpriced")) });
            else
            {
                var week = choices.Days == 7;
                var labels = Enumerable.Range(0, bars.Length).Where(i => week || (bars.Length - 1 - i) % 5 == 1).ToDictionary(i => i, i => bars[i].Date.ToString("MM'/'dd"));
                double[] values = [.. bars.Select(b => metric switch { "tokens" => b.Usage.Tokens, "cost" => b.Usage.Cost, _ => b.Quota?.Amount ?? 0 })];
                Func<double, string> axis = metric switch { "quota" => v => $"{v:0.##}%", "spend" => v => AxisMoney(v, currency!), "tokens" => Metric.AxisTokens, _ => Metric.AxisUsd };
                parts.Add(daily = new(values, labels, axis, Theme.Fade(metric switch { "tokens" => Theme.Cyan, "cost" => Theme.Emerald, _ => accent }, 0.85).Brush(), week ? 22 : 6, week ? 4 : 2, Hover)
                { Height = 84, Band = true, Marks = metric is "quota" or "spend" ? [.. bars.Select(b => b.Quota?.Offline == true)] : [] });
            }

            var hasReset = resets.Count > 0;
            var hasOffline = metric is "quota" or "spend" && bars.Any(b => b.Quota?.Offline == true);
            List<UIElement?> notes = [];
            if (hasReset || hasOffline)
                notes.Add(UI.H(12, hasReset ? UI.H(4, new CycleKey(accent), UI.Text(t("trend.reset"), 9, Theme.TextMuted)) : null,
                    hasOffline ? UI.H(4, UI.Dot(Theme.Amber, 4.5), UI.Text(t("trend.includesOffline"), 9, Theme.TextMuted)) : null));
            if (metric == "cost" && total.Cost > 0 && total.Unpriced > 0) notes.Add(Note(t("trend.costPartial", ("tokens", Metric.Tokens(total.Unpriced)))));
            if (window is not null && data.PerPoint.ContainsKey(window.Id)) notes.Add(Note(EstimateNote(estimate, data.Shares.Count > 0).Text));
            if (notes.Count > 0) parts.Add(UI.V(3, [.. notes]));
        }
        else if (window is not null || balance) parts.Add(Note(t("trend.empty")));
        return UI.Card(UI.V(10, [.. parts]));
    }

    /// `estimate` 为空时是按当前周期累计算的（Claude 以外的厂商）。
    public static Msg EstimateNote(PointEstimate? estimate, bool shared) => estimate is null ? Msg.Of(shared ? "trend.estimateNoteShared" : "trend.estimateNote")
        : Msg.Of(shared ? "trend.estimateNoteRecentShared" : "trend.estimateNoteRecent", ("points", estimate.UsedPoints));

    static TextBlock Note(string text) => Sheets.Wrap(text, 9.5, Theme.TextMuted);
    static TextBlock Problem(string text) => Sheets.Wrap(text, 10, Theme.Amber);

    /// 这一天的重置：知道时刻的写在一起，`~` 是读数时发现的；离线期间的不写时刻。
    internal static List<string> ResetTexts(IEnumerable<QuotaTrend.Reset> resets, DateTime day)
    {
        var today = resets.Where(r => r.MayBeOn(day)).ToList();
        var times = today.Where(r => r.OfflineFrom is null).Select(r => (r.IsExact ? "" : "~") + r.At.Wall().ToString("HH':'mm")).ToList();
        List<string> texts = [];
        if (times.Count > 0) texts.Add(t("trend.day.reset", ("time", string.Join(" / ", times))));
        if (times.Count < today.Count) texts.Add(t("trend.day.resetOffline"));
        return texts;
    }

    /// `split` 隔开重置和用量；一行放不下时换行，两边都看得到。
    static string Summary(Bar bar, List<QuotaTrend.Reset> resets, string? currency, bool hasUsage, string split = " · ")
    {
        List<string> head = [bar.Date.ToString("MM'/'dd"), .. ResetTexts(resets, bar.Date)], parts = [];
        if (bar.Quota is { } day)
        {
            parts.Add(currency is null ? t("trend.day.used", ("percent", Points(day.Amount))) : t("trend.day.spent", ("amount", Money(day.Amount, currency))));
            if (currency is not null && day.TopUp > 0) parts.Add(t("trend.toppedUp", ("amount", Money(day.TopUp, currency))));
        }
        if (hasUsage) { parts.Add(Metric.Tokens(bar.Usage.Tokens)); parts.Add(Metric.Cost(bar.Usage)); }
        // 已经写了“离线期间重置”的不再重复，免得末尾被省略。
        if (bar.Quota?.Offline == true && !resets.Any(r => r.OfflineFrom is not null && r.MayBeOn(bar.Date))) parts.Add(t("trend.includesOffline"));
        return string.Join(split, new[] { head, parts }.Where(p => p.Count > 0).Select(p => string.Join(" · ", p)));
    }

    static IEnumerable<UIElement> Kpis(QuotaDetails data, Bar[] bars, QuotaTrend? trend, QuotaWindow? window, string? currency, bool hasUsage, UsageTotals total, PointComparison? comparison)
    {
        var today = bars[^1].Usage;
        Border Usage(string title, UsageTotals x) => Controls.Kpi(title, Metric.Tokens(x.Tokens), Metric.Cost(x), Theme.Emerald);
        if (trend is null)
        {
            yield return Usage(t("trend.today"), today);
            yield return Usage(t("trend.dailyAverage"), total.DividedBy(bars.Length));
            yield return Usage(t("trend.total"), total);
            yield break;
        }
        var day = trend.Days[^1];
        if (currency is not null)
        {
            yield return Controls.Kpi(t("trend.spentToday"), Money(day.Amount, currency), day.TopUp > 0 ? t("trend.toppedUp", ("amount", Money(day.TopUp, currency))) : day.Offline ? t("trend.includesOffline") : " ", day.TopUp > 0 ? Theme.Emerald : Theme.Amber);
            yield return Controls.Kpi(t("trend.dailyAverage"), Money(trend.DailySpend, currency), t("trend.lastSevenDays"), Theme.TextSecondary);
            var left = trend.DaysLeft;
            yield return Controls.Kpi(t("trend.daysLeft"), left is null ? "—" : left > 999 ? "999+" : $"{Math.Floor(left.Value):0}", t(left is null ? "trend.noSpend" : "trend.daysLeftDetail"), Theme.Cyan);
            yield break;
        }
        yield return Controls.Kpi(t("trend.today"), Points(day.Amount), day.Offline ? t("trend.includesOffline") : hasUsage ? Metric.Tokens(today.Tokens) : " ", day.Offline ? Theme.Amber : Theme.TextSecondary);
        if (hasUsage)
            yield return (FrameworkElement?)comparison?.Tile ?? (data.PerPoint.TryGetValue(window!.Id, out var per) ? Controls.Kpi(t("trend.perPoint"), Metric.Tokens(per.Tokens), Metric.Cost(per), Theme.Cyan)
                : Controls.Kpi(t("trend.perPoint"), "—", t("trend.perPointPending", ("points", QuotaDetails.MinimumGain)), Theme.Cyan));
        // 已经作废、只是占位或不知道什么时候到期的，历史照画，不推算。
        var (value, note, tint) = (window!.Limit == ReadingLimit.None ? trend.Forecast.Kind : ForecastKind.Stale) switch
        {
            ForecastKind.Collecting => ("—", "trend.forecast.collecting", Theme.TextMuted), ForecastKind.Stale => ("—", "history.waiting", Theme.TextMuted), ForecastKind.Idle => ("—", "trend.forecast.idle", Theme.TextMuted),
            ForecastKind.Full => ("100%", "trend.forecast.full", Theme.Coral), ForecastKind.RunsOut => (UI.Until(trend.Forecast.At, DateTimeOffset.Now, "compact") ?? "—", "trend.forecast.runsOut", Theme.Amber),
            _ => (Metric.Percent(trend.Forecast.Percent), "trend.forecast.atReset", Theme.Emerald),
        };
        yield return Controls.Kpi(t("trend.forecast.title"), value, t(note), tint);
    }
}

/// 图例：两块断开的底板，各有一段上升的线。
sealed class CycleKey : Drawn
{
    readonly Color accent;
    public CycleKey(Color accent) { this.accent = accent; (Width, Height, VerticalAlignment) = (18, 11, VerticalAlignment.Center); }

    protected override void OnRender(DrawingContext dc)
    {
        var (plate, pen) = (Theme.Fade(accent, 0.22).Brush(), Stroke(accent, 1.3, round: true));
        foreach (var x in new[] { 0, 10 }) dc.DrawRoundedRectangle(plate, null, new(x, 0.5, 8, 10), 2, 2);
        dc.DrawLine(pen, new(1.8, 7.6), new(6.2, 3.4));
        dc.DrawLine(pen, new(11.8, 8.6), new(16.2, 5.6));
    }
}

/// 连续曲线。记录断开的地方不连线；每个周期一块底板，断开处是重置。`least` 是纵轴至少画到多少。
sealed class LevelChart(QuotaTrend trend, DateTime[] days, Color accent, double least, Func<double, string> axis, Action<int?> hover) : Drawn
{
    int? hovered;
    public void Hover(int? index) { if (hovered == index) return; hovered = index; InvalidateVisual(); }

    /// 图上看得到的重置：从第一天零点到最后一天结束。系统时间往回调过，历史里就会有以后的。
    internal static List<QuotaTrend.Reset> Visible(QuotaTrend? trend, DateTime[] days) => [.. (trend?.Resets ?? []).Where(r => r.At.Wall() is var at && at >= days[0] && at < days[^1].AddDays(1))];

    /// 一个周期的底板。`Opening` 是开始它的那次重置，图上最早的一块没有。
    internal readonly record struct Plate(double Start, double End, QuotaTrend.Reset? Opening);

    /// 只有底板和填充在重置处断开，曲线仍按真实时间画，和下面的柱子对齐。
    /// 空隙全部从前一个周期里让出来；周期很短时少让一些，至少给它留一半。离线期间的重置，空隙就是那段离线时间。
    internal static List<Plate> Plates(IEnumerable<QuotaTrend.Reset> resets, Func<DateTimeOffset, double> position, double left, double right, double gap)
    {
        List<Plate> plates = [];
        var start = left;
        QuotaTrend.Reset? opening = null;
        foreach (var reset in resets)
        {
            var at = Math.Max(start, position(reset.At));
            var end = reset.OfflineFrom is { } from ? Math.Clamp(position(from), start, at) : at;
            plates.Add(new(start, Math.Min(end, at - Math.Min(gap, Math.Max(at - start - 2, (at - start) / 2))), opening));
            (start, opening) = (at, reset);
        }
        plates.Add(new(start, right, opening));
        return plates;
    }

    protected override void OnRender(DrawingContext dc)
    {
        dc.DrawRectangle(Brushes.Transparent, null, new(RenderSize));
        const double left = BarChart.Left, top = 5;
        double width = ActualWidth - left, height = ActualHeight - top - 4, slot = width / days.Length;
        var from = days[0];
        double X(DateTimeOffset at) => left + (at.Wall() - from).TotalDays * slot;
        // 起点在图外的那一段从左边界画起。
        var before = trend.Points.LastOrDefault(p => p.At.Wall() < from);
        var shown = trend.Points.Where(p => p.At.Wall() >= from).ToList();
        if (before != default && shown.Count > 0 && shown[0].Segment == before.Segment) shown.Insert(0, before with { At = DateTimeOffset.FromUnixTimeMilliseconds(UsageSummary.StartUtc(from, Clock.Zone)) });
        var highest = shown.Select(p => p.Value).DefaultIfEmpty().Max();
        var limit = least > 0 ? Math.Max(least, highest) : Math.Max(highest * 1.1, 0.01);
        var step = least > 0 ? limit / 2 : BarChart.Step(limit);
        double Y(double v) => top + height * (1 - v / limit);
        // 没有重置就不画底板。
        var plates = Plates(Visible(trend, days), X, left, ActualWidth, days.Length <= 7 ? 5 : 3.5);
        var split = plates.Count > 1;
        Rect Box(double start, double end) => new(start, top, end - start, height);
        RectangleGeometry Rounded(Plate p) => new(Box(p.Start, p.End), Math.Min(5, (p.End - p.Start) / 2), 5);
        var shape = new GeometryGroup { FillRule = FillRule.Nonzero };
        foreach (var plate in plates) shape.Children.Add(Rounded(plate));
        if (split) dc.DrawGeometry(Theme.Ink(0.06).Brush(), null, shape);
        if (hovered is { } on)
        {
            // 重置处的空隙不盖住；整天都离线的，底色仍要画出来。
            var area = shape.Clone();
            for (var i = 1; i < plates.Count; i++)
                if (plates[i].Opening?.OfflineFrom is not null) area.Children.Add(new RectangleGeometry(Box(plates[i - 1].End, plates[i].Start)));
            if (split) dc.PushClip(area);
            dc.DrawRectangle(Theme.Ink(0.07).Brush(), null, new(left + on * slot, top, slot, height));
            if (split) dc.Pop();
        }
        var dash = new Pen(Theme.Ink(0.07).Brush(), 0.6) { DashStyle = new([5, 5], 0) };
        for (var v = 0.0; v <= limit + 1e-9; v += step)
        {
            if (split) dc.PushClip(shape);
            dc.DrawLine(dash, new(left, Y(v)), new(ActualWidth, Y(v)));
            if (split) dc.Pop();
            Label(dc, axis(v), 9, Theme.TextMuted, new(left - 5, Y(v)), TextAlignment.Right);
        }
        var fill = Theme.Vertical(Theme.Fade(accent, 0.28), Theme.Fade(accent, 0.03));
        var pen = Stroke(accent, 1.6, round: true);
        foreach (var segment in shown.GroupBy(p => p.Segment))
        {
            var points = segment.Select(p => new Point(X(p.At), Y(p.Value))).ToList();
            // 只有一个点的段画不出线，单独画点。
            if (points.Count == 1) { dc.DrawEllipse(accent.Brush(), null, points[0], 2, 2); continue; }
            StreamGeometry Path(bool closed)
            {
                var g = new StreamGeometry();
                using (var x = g.Open())
                {
                    x.BeginFigure(closed ? new(points[0].X, top + height) : points[0], closed, closed);
                    x.PolyLineTo(closed ? [.. points, new(points[^1].X, top + height)] : points, !closed, true);
                }
                g.Freeze();
                return g;
            }
            if (split) dc.PushClip(shape);
            dc.DrawGeometry(fill, null, Path(true));
            if (split) dc.Pop();
            dc.DrawGeometry(null, pen, Path(false));
        }
        // 指着重置那天时，新底板的左边缘亮起来。
        foreach (var plate in plates.Where(p => hovered is { } day && p.Opening is { OfflineFrom: null } reset && reset.MayBeOn(days[day])))
        {
            dc.PushClip(Rounded(plate));
            dc.DrawRectangle(Theme.TextSecondary.Brush(), null, new(plate.Start, top, 1.5, height));
            dc.Pop();
        }
    }

    protected override void OnMouseMove(MouseEventArgs e)
    {
        var x = e.GetPosition(this).X - BarChart.Left;
        hover(x < 0 ? null : Math.Min(days.Length - 1, (int)(x / (ActualWidth - BarChart.Left) * days.Length)));
    }
    protected override void OnMouseLeave(MouseEventArgs e) => hover(null);
}

/// 详情页“额度消耗记录”：5 小时窗口的每一轮，或者周、月周期。
static class HistoryCard
{
    public static FrameworkElement? Build(PopoverView view, QuotaEntry entry, QuotaDetails data)
    {
        if (data.Cycles.Count + data.Short.Count == 0) return null;
        var (choices, accent) = (view.Choices, Theme.Brand(entry.Source.BrandId));
        // 没选过时有周、月记录就先看它。
        var brief = data.Cycles.Count == 0 || data.Short.Count > 0 && choices.Short == true;
        var history = data.Short.FirstOrDefault(s => s.Window == choices.Window) ?? data.Short.FirstOrDefault();
        var summary = data.Cycles.FirstOrDefault(s => s.Window == choices.Window) ?? data.Cycles.FirstOrDefault();

        FrameworkElement tabs = new Border();
        if (data.Short.Count > 0 && data.Cycles.Count > 0)
        {
            var duration = history!.Rounds[^1].Duration;
            tabs = UI.Segmented([(QuotaWindow.LabelFor(duration ?? 5 * 3600).Text, null), (t(data.Cycles.All(c => c.Monthly) ? "window.monthly" : "window.weekly"), null)], brief ? 0 : 1,
                i => { choices.Short = i == 0; view.Render(); }, 10);
            tabs.Width = 124;
        }
        var title = UI.Between(UI.H(6, UI.Icon(Icons.Bars, 10, accent), UI.Text(t("history.title"), 11.5, Theme.TextPrimary, FontWeights.Bold)), tabs);
        return UI.Card(UI.V(10, [title, .. brief ? Rounds(view, data, history!, accent) : Cycles(view, data, summary!, accent)]));
    }

    static string Date(DateTimeOffset d) => d.Wall().ToString("MM'/'dd");

    /// 左边：悬停的那一期，没悬停时是概况；右边：有多个额度池时的选择菜单。
    static (Grid Row, Action<int?> Hover) Caption(PopoverView view, string idle, List<(string Id, string Label)> windows, string selected, Func<int, string> describe)
    {
        var text = UI.Text(idle, 9.5, Theme.TextMuted, FontWeights.SemiBold);
        FrameworkElement menu = windows.Count > 1 ? Controls.Menu([.. windows.Select(w => w.Label)], windows.FindIndex(w => w.Id == selected), i => { view.Choices.Window = windows[i].Id; view.Render(); }, t("history.title"), 9.5) : new Border();
        var row = UI.Between(text, menu);
        row.MinHeight = 20;
        return (row, i => { text.Text = i is { } n ? describe(n) : idle; text.Foreground = (i is null ? Theme.TextMuted : Theme.Cyan).Brush(); });
    }

    static UIElement[] Rounds(PopoverView view, QuotaDetails data, ShortHistory h, Color accent)
    {
        string Describe(int i)
        {
            var r = h.Rounds[i];
            var text = t("history.short.round." + (r.Closed ? "closed" : "open") + (r.ResetUses > 0 ? "WithResets" : ""),
                ("range", $"{Date(r.Start)} {r.Start.Wall():HH:mm}–{r.End.Wall():HH:mm}"), ("percent", Metric.Percent(r.Total)), ("resets", r.ResetUses));
            return data.Rounds.TryGetValue(r.Id, out var u) ? $"{text} · {Metric.Tokens(u.Tokens)} · {Metric.Cost(u)}" : text;
        }
        var (caption, hover) = Caption(view, t("history.short.caption", ("count", h.Rounds.Count)), [.. data.Short.Select(s => (s.Window, s.Label.Text))], h.Window, Describe);
        var finished = h.Recent.Where(r => r.Closed && data.Rounds.ContainsKey(r.Id)).Select(r => data.Rounds[r.Id].Tokens).ToList();
        var average = finished.Count > 0 ? Metric.Tokens(finished.Average()) : h.Average is { } a ? Metric.Percent(a) : "—";

        // 有本机日志时画每轮 token：5 小时额度每轮都清零，百分比加不起来。
        var tokens = h.Rounds.Any(r => data.Rounds.ContainsKey(r.Id));
        double Value(QuotaCycle r) => tokens ? data.Rounds.GetValueOrDefault(r.Id).Tokens : r.Total;
        var top = h.Rounds.Max(Value);
        List<CycleBars.Bar> bars = [];
        // 每天的第一轮标日期；离上一个标签不到三根柱子就不标，免得叠在一起。
        var (previous, labeled) = ("", -3);
        for (var i = 0; i < h.Rounds.Count; i++)
        {
            var (round, day) = (h.Rounds[i], Date(h.Rounds[i].Start));
            var show = day != previous && i - labeled >= 3;
            if (show) labeled = i;
            previous = day;
            bars.Add(CycleBars.Of(round, Value(round), show ? day : "", accent));
        }
        return [caption, UI.Columns(6,
                Controls.Kpi(t("history.short.used"), t("history.short.usedValue", ("count", h.Recent.Count)), t("history.short.usedDetail"), Theme.TextSecondary),
                Controls.Kpi(t("history.short.average"), average, t(h.Average is null ? "history.short.averagePending" : "history.short.averageDetail"), Theme.Cyan),
                Controls.Kpi(t("history.short.maxedOut"), t("history.short.maxedOutValue", ("count", h.MaxedOut)), t("history.short.maxedOutDetail"), h.MaxedOut > 0 ? Theme.Amber : Theme.TextSecondary)),
            new CycleBars(bars, QuotaHistory.ShortChartLimit, 3, tokens ? Math.Max(1, top) * 1.08 : top > 100 ? top * 1.08 : 100,
                [(tokens ? top : 100, tokens ? Metric.Tokens(top) : "100%", Theme.Ink(tokens ? 0.4 : 0.25))], hover)];
    }

    static UIElement[] Cycles(PopoverView view, QuotaDetails data, CycleSummary s, Color accent)
    {
        var unit = $"history.{(s.Monthly ? "month" : "week")}.";
        string Describe(int i)
        {
            var c = s.Cycles[i];
            var range = c.Closed ? $"{Date(c.Start)}–{Date(c.End)}" : c.CycleStart is { } start ? t(unit + "rangeSince", ("date", Date(start))) : t(unit + "rangeOpen");
            var text = t(c.ResetUses > 0 ? "history.cycle.usedWithResets" : "history.cycle.used", ("range", range), ("percent", Metric.Percent(c.Total)), ("resets", c.ResetUses));
            return c.Incomplete ? t("history.cycle.partial", ("summary", text)) : text;
        }
        var (caption, hover) = Caption(view, s.Completed > 0 ? t(unit + "archived", ("count", s.Completed)) : t(unit + "collecting"), [.. data.Cycles.Select(c => (c.Window, c.Label.Text))], s.Window, Describe);
        var average = s.Average is { } avg ? Controls.Kpi(t(unit + "average"), Metric.Percent(avg), t(unit + "averageDetail", ("count", s.Completed)), Theme.Cyan)
            : s.Projected is { } p ? Controls.Kpi(t(unit + "average"), "~" + Metric.Percent(p), t(unit + "projected"), Theme.Amber) : Controls.Kpi(t(unit + "average"), "—", t("history.averagePending"), Theme.TextMuted);
        var peak = Controls.Kpi(t(unit + "peak"), Metric.Percent(s.Peak.Total), s.Peak.ResetUses > 0 ? t("history.includesResets", ("count", s.Peak.ResetUses)) : s.Peak.Closed ? Date(s.Peak.Start) : t(unit + "peakIsCurrent"), s.Peak.Total >= 100 ? Theme.Amber : Theme.TextSecondary);
        string Now()
        {
            if (s.Current is not { } c) return t("history.waiting");
            if (c.ResetUses > 0) return t("history.includesResets", ("count", c.ResetUses));
            if (s.Average is not { } a) return t("history.inProgress");
            var delta = (int)Math.Round(c.Total - a);
            return delta > 5 ? t(unit + "aboveAverage", ("points", delta)) : delta < -5 ? t(unit + "belowAverage", ("points", -delta)) : t(unit + "nearAverage");
        }
        var highest = s.Cycles.Max(c => c.Total);
        List<(double, string, Color)> lines = [(100, "100%", Theme.Ink(0.25))];
        if (s.Average is > 5 and var mean && Math.Abs(mean - 100) > 10) lines.Add((mean, t("history.referenceAverage"), Theme.Fade(Theme.Cyan, 0.6)));
        return [caption, UI.Columns(6, average, peak, Controls.Kpi(t(unit + "current"), Metric.Percent(s.Current?.Total ?? 0), Now(), Theme.Emerald)),
            new CycleBars([.. s.Cycles.Select(c => CycleBars.Of(c, c.Total, c.Closed ? Date(c.Start) : t(unit + "axisCurrent"), accent))], 8, 6, Math.Max(100, highest * 1.08), lines, hover)];
    }
}

/// 每期一根柱子，右边是最近的；不满时左边用空格子占位。进行中的一期用虚线框。
sealed class CycleBars(List<CycleBars.Bar> bars, int slots, double gap, double limit, List<(double Value, string Label, Color Color)> lines, Action<int?> hover) : Drawn
{
    public readonly record struct Bar(double Value, string Label, bool Closed, bool Reset, Color Color);
    public static Bar Of(QuotaCycle c, double value, string label, Color accent) => new(value, label, c.Closed, c.ResetUses > 0, c.Total > 100 ? Theme.Amber : c.Total >= 90 ? Theme.Coral : accent);

    const double Area = 68, Top = 6;
    int? hovered;
    int Empty => slots - bars.Count;
    double Slot => (ActualWidth + gap) / slots;

    protected override Size MeasureOverride(Size available) => new(0, Top + Area + 17);

    protected override void OnRender(DrawingContext dc)
    {
        dc.DrawRectangle(Brushes.Transparent, null, new(RenderSize));
        var width = Slot - gap;
        var radius = Math.Min(4, width / 3);
        for (var i = 0; i < slots; i++)
        {
            var x = i * Slot;
            var index = i - Empty;
            dc.DrawRoundedRectangle(Theme.Ink(index < 0 ? 0.025 : 0.045).Brush(), index < 0 ? Stroke(Theme.Ink(0.04), 0.6) : null, new(x, Top, width, Area), radius, radius);
            if (index < 0) continue;
            var bar = bars[index];
            var h = bar.Value > 0 ? Math.Max(4, Area * Math.Clamp(bar.Value / limit, 0, 1)) : 2;
            var on = hovered == index;
            var pen = new Pen((on ? Theme.Ink() : Theme.Fade(bar.Color, bar.Closed ? 0.35 : 0.85)).Brush(), on ? 1.2 : 0.9);
            if (!bar.Closed) pen.DashStyle = new([3, 2], 0);
            dc.DrawRoundedRectangle(Theme.Vertical(Theme.Fade(bar.Color, bar.Closed ? 1 : 0.55), Theme.Fade(bar.Color, bar.Closed ? 0.62 : 0.22)), pen, new(x, Top + Area - h, width, h), radius, radius);
            if (bar.Reset) dc.DrawEllipse(Theme.Amber.Brush(), null, new(x + width / 2, Math.Max(3, Top + Area - h - 4)), 2.25, 2.25);
        }
        foreach (var (value, label, color) in lines)
        {
            var y = Top + Area * (1 - Math.Clamp(value / limit, 0, 1));
            dc.DrawLine(new Pen(color.Brush(), 0.75) { DashStyle = new([4, 4], 0) }, new(0, y), new(ActualWidth, y));
            if (Empty > 1 || slots <= 8) Label(dc, label, 7.5, color, new(1, y + 7));
        }
        for (var i = 0; i < bars.Count; i++)
            if (bars[i].Label.Length > 0) Label(dc, bars[i].Label, 8.5, bars[i].Closed ? Theme.TextMuted : Theme.TextPrimary, new(Math.Clamp((i + Empty) * Slot + width / 2, 15, ActualWidth - 15), Top + Area + 10), TextAlignment.Center);
    }

    protected override void OnMouseMove(MouseEventArgs e) => Set((int)Math.Floor(e.GetPosition(this).X / Slot) - Empty is var i && i >= 0 && i < bars.Count ? i : null);
    protected override void OnMouseLeave(MouseEventArgs e) => Set(null);
    void Set(int? i) { if (hovered == i) return; hovered = i; hover(i); InvalidateVisual(); }
}
