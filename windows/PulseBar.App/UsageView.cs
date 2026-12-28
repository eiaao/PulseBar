using System.Globalization;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using static PulseBar.I18n;

namespace PulseBar;

/// 用量页。选中的范围、指标和折叠状态在重搭时保留。
sealed class UsageView(AppState state, PopoverView view)
{
    static readonly (string Key, int Days)[] ranges = [("today", 1), ("sevenDays", 7), ("thirtyDays", 30)];
    const int ProjectRows = 6, MoreProjects = 100;
    int range = 1;
    int projectRows = ProjectRows;
    bool showTpm;
    readonly HashSet<string> collapsed = [];

    public FrameworkElement Build()
    {
        var usage = state.Usage;
        var (key, count) = ranges[range];
        var totals = usage.Totals(count);
        var days = usage.Daily(count);
        var models = usage.Models(count);
        var projects = usage.Projects(count);
        var selected = SelectedProject(projects);
        var bar = UI.Segmented([.. ranges.Select(r => (t("usage.range." + r.Key), (string?)null))], range, i => { range = i; view.Render(); }, 10);
        bar.Width = 146;
        var icon = UI.Icon(Icons.Export, 11, Theme.TextSecondary);
        icon.HorizontalAlignment = HorizontalAlignment.Center;
        var export = UI.Button(new Border { Width = 26, Height = 26, CornerRadius = new(7), Background = Theme.Ink(0.05).Brush(), Child = icon }, () => view.ExportRequested(count), t("usage.export.title"));
        export.IsEnabled = state.CanExport(count);
        if (!export.IsEnabled) export.Opacity = 0.4;
        var title = UI.H(6, UI.Text(t("usage.title"), 9.5, Theme.TextMuted, FontWeights.Bold, mono: true),
            state.Scan is { Total: > 20 } scan ? UI.Text(t("usage.scanning", ("done", scan.Done), ("total", scan.Total)), 9.5, Theme.Amber, FontWeights.SemiBold) : null);
        var manage = QuotasView.Link(t("usage.manageLocal"), () => view.OpenSettings(SettingsTarget.Of(SettingsPane.LocalUsage)));
        // 还没合计过，不是没有用量。出错时上面的横幅已经写明了原因。
        if (usage.IsEmpty) return UI.V(10, title, state.Error is null ? UI.Card(Placeholder(t("win.usage.loading"), 96)) : null, manage);
        var page = UI.V(10, UI.Between(title, UI.H(8, bar, export)), state.Devices.Count > 0 ? DevicePicker() : null, selected is not null ? FilterBar(selected) : null,
            KeyNumbers(totals, days, key), Trend(days, models, key), usage.Rates is { } rates ? RateCard(rates) : null,
            UI.Columns(6, Tile(t("usage.input"), totals.Input), Tile(t("usage.output"), totals.Output), Tile(t("usage.cacheRead"), totals.CacheRead), Tile(t("usage.cacheWrite"), totals.CacheWrite)),
            HeatmapCard(usage), models.Count == 0 ? null : Breakdown(usage, count, models),
            projects.Count > 0 ? ProjectCard(projects) : null,
            manage);
        page.Opacity = state.UsagePending ? 0.5 : 1; // 选了别的范围，还在合计
        return page;
    }

    /// 正在看的那一行；项目页里按短名兜底。
    UsageProjectRow? SelectedProject(List<UsageProjectRow> projects)
    {
        if (state.UsageProject is not { } selected) return null;
        return projects.FirstOrDefault(p => p.Project.Equals(selected))
            ?? new(selected, selected.Path is { } path ? System.IO.Path.GetFileName(path.TrimEnd('\\', '/')) : null, new());
    }

    /// 正只看一个项目：上面的数字都是它的，在最上面写明，点一下回到全部。
    FrameworkElement FilterBar(UsageProjectRow row)
    {
        var chip = UI.H(6, UI.Icon(Icons.Globe, 11, Theme.Cyan), UI.Text(t("usage.projects.only", ("project", row.Title)), 11, Theme.TextPrimary, FontWeights.SemiBold),
            UI.Text(t("usage.projects.clear"), 10, Theme.Cyan, FontWeights.Medium));
        var bar = UI.Button(UI.Box(chip, Theme.Fade(Theme.Cyan, 0.12), new(10, 6, 10, 6), 8), () => state.ShowProject(null), row.Tip);
        bar.HorizontalAlignment = HorizontalAlignment.Stretch;
        return bar;
    }

    /// 各个项目的用量，点一行只看这个项目，再点一次回到全部。
    FrameworkElement ProjectCard(List<UsageProjectRow> projects)
    {
        var most = Math.Max(1, projects[0].Totals.Tokens);
        // 选中的那行即使排在后面也要看得见。
        List<UsageProjectRow> shown = [.. projects.Where((p, i) => i < projectRows || p.Project.Equals(state.UsageProject))];
        List<UIElement> parts =
        [
            UI.Between(UI.Text(t("usage.projects.title"), 9.5, Theme.TextMuted, FontWeights.Bold, mono: true), UI.Text(t("usage.breakdown.columns"), 9, Theme.TextMuted, FontWeights.Bold, mono: true)),
        ];
        foreach (var row in shown)
        {
            var isSelected = row.Project.Equals(state.UsageProject);
            var icon = UI.Icon(row.Project.Path is not null ? Icons.Folder : row.Project.IsRemote ? Icons.Globe : Icons.Question, 10, isSelected ? Theme.Cyan : Theme.TextMuted);
            icon.Width = 16;
            parts.Add(ProjectRow(row, icon, isSelected, (double)row.Totals.Tokens / most));
        }
        if (projects.Any(p => p.Project.IsRemote))
        {
            var hint = UI.Text(t("usage.project.remoteHint"), 9, Theme.TextMuted);
            hint.TextWrapping = TextWrapping.Wrap;
            hint.Margin = new(0, 4, 0, 0);
            parts.Add(hint);
        }
        if (projects.Count > ProjectRows)
        {
            Button Link(string text, Action act) => UI.Button(UI.Text(text, 10, Theme.TextSecondary, FontWeights.Medium), () => { act(); view.Render(); }, text, slow: true);
            // 每次重画都要排一遍，上千行会卡住界面，所以一次只多排一百行。
            var more = projects.Count <= projectRows ? null
                : Link(projects.Count <= MoreProjects ? t("usage.projects.showAll", ("count", projects.Count)) : t("win.projects.more", ("shown", projectRows), ("count", projects.Count)), () => projectRows = projectRows / MoreProjects * MoreProjects + MoreProjects);
            var links = UI.H(14, more, projectRows > ProjectRows ? Link(t("usage.projects.showLess"), () => projectRows = ProjectRows) : null);
            links.HorizontalAlignment = HorizontalAlignment.Center;
            parts.Add(links);
        }
        return UI.Card(UI.V(4, [.. parts]));
    }

    /// 名字、token 和费用，底色的长短表示占多少；暗一点的表示现在没看它。
    FrameworkElement ProjectRow(UsageProjectRow row, FrameworkElement icon, bool isSelected, double ratio)
    {
        ratio = Math.Clamp(ratio, 0.02, 1);
        var fill = new Grid { ColumnDefinitions = { new() { Width = new(ratio, GridUnitType.Star) }, new() { Width = new(1 - ratio, GridUnitType.Star) } } };
        fill.Children.Add(new Border { CornerRadius = new(6), Background = Theme.Fade(Theme.Cyan, isSelected ? 0.2 : 0.1).Brush() });
        var title = UI.Text(row.Title, 10.5, Theme.TextPrimary, FontWeights.SemiBold);
        title.TextTrimming = TextTrimming.CharacterEllipsis;
        var content = UI.Between(UI.Lead(8, icon, title), Amounts(row.Totals));
        content.Margin = new(8, 5, 8, 5);
        var line = new Grid { Children = { fill, content } };
        if (state.UsageProject is not null && !isSelected) line.Opacity = 0.6;
        return UI.Button(line, () => state.ShowProject(isSelected ? null : row.Project), row.Tip);
    }

    /// 看全部电脑，还是其中一台。
    WrapPanel DevicePicker()
    {
        var panel = new WrapPanel { Margin = new(0, 0, 0, -6) };
        void Add(string title, string icon, UsageMerge.Scope scope)
        {
            var on = state.UsageScope == scope;
            var color = on ? Theme.TextPrimary : Theme.TextSecondary;
            var chip = UI.Button(UI.Box(UI.H(4, UI.Icon(icon, 10, color), UI.Text(title, 10, color, on ? FontWeights.SemiBold : null)), on ? Theme.Fade(Theme.Cyan, 0.18) : Theme.Ink(0.05), new(9, 3, 9, 4), 10), () => state.ShowUsage(scope), title, slow: true);
            (chip.Margin, chip.MaxWidth) = (new(0, 0, 6, 6), 190);
            panel.Children.Add(chip);
        }
        Add(t("usage.allDevices"), Icons.Several, UsageMerge.Scope.All);
        Add(state.Sync.DeviceName, Icons.Pc, new(state.Sync.Me));
        foreach (var d in state.Devices) Add(d.Title, Origin.Icon(d.Os), new(d.Id));
        return panel;
    }

    public static Border Tile(string label, long tokens, string? sub = null, Color accent = default)
    {
        // 名称放不下时缩小，仍和旁边几格一样高。
        var name = UI.Text(label, 8.5, Theme.TextMuted, FontWeights.Bold, mono: true);
        name.Measure(new(double.PositiveInfinity, double.PositiveInfinity));
        var left = UI.V(1, new Viewbox { Child = name, Height = name.DesiredSize.Height, StretchDirection = StretchDirection.DownOnly, HorizontalAlignment = HorizontalAlignment.Left }, UI.Text(Metric.Tokens(tokens), 14.5, Theme.TextPrimary, FontWeights.Bold, font: Theme.Number));
        var card = UI.Card(sub is null ? left : UI.Between(left, UI.Text(sub, 9, accent, FontWeights.Medium), 2), 10);
        (card.Padding, card.CornerRadius) = (new(10, 6, 9, 6), new(10));
        return card;
    }

    static FrameworkElement KeyNumbers(UsageTotals totals, UsageDay[] days, string key)
    {
        TextBlock Small(string s, Color c) => UI.Text(s, 10, c, FontWeights.SemiBold);
        var today = key == "today";
        var left = UI.Card(UI.V(5, UI.H(5, UI.Dot(Theme.Emerald), UI.Text(t("usage.estimatedValue"), 9, Theme.TextSecondary, FontWeights.Bold, mono: true)),
            UI.Text(Metric.Cost(totals), 26, Theme.TextPrimary, FontWeights.Bold, font: Theme.Number),
            UI.H(6, Small(today ? t("usage.todayEstimate") : t("usage.dailyAverage", ("amount", Metric.Usd(totals.Cost / Math.Max(1, days.Length)))), Theme.Emerald),
                today ? null : Small(t("usage.activeDays", ("active", days.Count(d => d.Totals.Tokens > 0)), ("total", days.Length)), Theme.TextMuted)),
            UI.Text(totals.Unpriced > 0 ? t("usage.priceNoteUnpriced", ("tokens", Metric.Tokens(totals.Unpriced))) : t("usage.priceNote"), 9, Theme.TextMuted)), 11, Theme.Emerald);
        var first = Tile(t("usage.totalTokens"), totals.Tokens, t("usage.totalTokensDetail"), Theme.Cyan);
        var second = Tile(t("usage.netTokens"), totals.Input + totals.Output, t("usage.netTokensDetail"), Theme.Amber);
        var right = new Grid { RowDefinitions = { new(), new() { Height = new(8) }, new() } };
        Grid.SetRow(second, 2);
        right.Children.Add(first);
        right.Children.Add(second);
        first.VerticalAlignment = second.VerticalAlignment = VerticalAlignment.Stretch;
        var grid = new Grid { ColumnDefinitions = { new(), new() { Width = new(8) }, new() { Width = new(160) } } };
        Grid.SetColumn(right, 2);
        grid.Children.Add(left);
        grid.Children.Add(right);
        return grid;
    }

    static StackPanel Heading(string icon, Color color, string text) => UI.H(5, UI.Icon(icon, 11.5, color), UI.Text(text, 11.5, Theme.TextPrimary, FontWeights.Bold));

    static FrameworkElement Trend(UsageDay[] days, List<UsageModelRow> models, string key)
    {
        var peak = days.Select(d => d.Totals.Cost).DefaultIfEmpty().Max();
        UIElement note = peak > 0 && key != "today" ? UI.Text(t("usage.chart.peak", ("amount", Metric.Usd(peak))), 9.5, Theme.TextMuted, FontWeights.SemiBold, mono: true) : new Border();
        FrameworkElement chart;
        if (key == "today")
        {
            var max = Math.Max(0.0001, models.Select(m => m.Totals.Cost).DefaultIfEmpty().Max());
            chart = models.Count == 0 ? Placeholder(t("usage.chart.emptyToday"), 68) : UI.V(7, [.. models.Take(4).Select(m => ModelRow(m, max, true))]);
        }
        else if (days.All(d => d.Totals.Tokens == 0)) chart = Placeholder(t("usage.chart.empty"), 96);
        else
        {
            var week = days.Length == 7;
            var labels = Enumerable.Range(0, days.Length).Where(i => week || i % 7 == 1).ToDictionary(i => i, i => days[i].Date.ToString("MM'/'dd"));
            chart = new BarChart([.. days.Select(d => d.Totals.Cost)], labels, Metric.AxisUsd, Theme.Vertical(Theme.Cyan, Theme.Indigo), week ? 22 : 7, week ? 4 : 2) { Height = 96 };
        }
        return UI.Card(UI.V(8, UI.Between(Heading(key == "today" ? Icons.Chip : Icons.Bars, Theme.Cyan, t("usage.chart.title." + key)), note), chart));
    }

    static FrameworkElement Placeholder(string text, double height)
    {
        var label = UI.Text(text, 11, Theme.TextMuted);
        label.HorizontalAlignment = HorizontalAlignment.Center;
        return new Border { Child = label, Height = height };
    }

    FrameworkElement RateCard(UsageRates rates)
    {
        string Time(DateTime d) => d.ToString("HH:mm");
        string DayTime(DateTime d) => d.Date == rates.AsOf.Date ? Time(d) : t("rates.yesterdayAt", ("time", Time(d)));
        string Format(bool tpm, double v) => tpm ? Metric.Tokens(Math.Round(v)) : Metric.Rpm(v);
        static double Value(bool tpm, RateTotals r) => tpm ? r.Tpm : r.Rpm;
        FrameworkElement Headline(bool tpm, string note)
        {
            var peak = rates.Peak(r => Value(tpm, r));
            var unit = UI.Text(tpm ? "TPM" : "RPM", 9, tpm ? Theme.Cyan : Theme.Emerald, FontWeights.Bold, mono: true);
            (unit.VerticalAlignment, unit.Margin) = (VerticalAlignment.Bottom, new(0, 0, 0, 3.5));
            return UI.V(1, UI.H(5, UI.Text(Format(tpm, Value(tpm, rates.Current)), 20, Theme.TextPrimary, FontWeights.Bold, font: Theme.Number), unit), UI.Text(note, 9.5, Theme.TextSecondary),
                UI.Text(peak is { } p ? t("rates.peak", ("value", Format(tpm, Value(tpm, rates.Buckets[p]))), ("time", DayTime(rates.Start(p)))) : t("rates.noRequests"), 9.5, Theme.TextMuted));
        }
        var color = showTpm ? Theme.Cyan : Theme.Emerald;
        var caption = UI.Text(t("rates.last24Hours"), 9.5, Theme.TextMuted, FontWeights.Medium);
        var labels = rates.AxisTimes();
        var chart = new BarChart([.. rates.Buckets.Select(b => Value(showTpm, b))], labels, showTpm ? Metric.AxisTokens : v => v.ToString("0.##"), Theme.Fade(color, 0.9).Brush(), 1.8, 0.6, i =>
        {
            caption.Text = i is { } n ? $"{DayTime(rates.Start(n))}–{Time(rates.Start(n).AddMinutes(UsageRates.WindowMinutes))} · {Format(showTpm, Value(showTpm, rates.Buckets[n]))} {(showTpm ? "TPM" : "RPM")}" : t("rates.last24Hours");
            caption.Foreground = (i is null ? Theme.TextMuted : color).Brush();
        }) { Height = 84 };
        var metric = UI.Segmented([("RPM", null), ("TPM", null)], showTpm ? 1 : 0, i => { showTpm = i == 1; view.Render(); }, 10);
        metric.Width = 100;
        var active = rates.Active.Select(r =>
        {
            var numbers = UI.H(0, UI.Text(Metric.Rpm(r.Totals.Rpm) + " RPM", 9.5, Theme.TextSecondary, mono: true), UI.Text(Metric.Tokens(Math.Round(r.Totals.Tpm)) + " TPM", 9.5, Theme.TextSecondary, mono: true));
            foreach (var (box, width) in numbers.Children.Cast<TextBlock>().Zip([58, 78])) (box.Width, box.TextAlignment) = (width, TextAlignment.Right);
            return (UIElement)UI.Between(UI.H(7, UI.Badge(r.Source.BrandId, 16), UI.Text(r.Model ?? t("usage.unknownModel"), 10.5, Theme.TextPrimary, FontWeights.SemiBold, mono: true), UI.Text(r.Source.Name, 9.5, Theme.TextMuted)), numbers, 4);
        }).ToArray();
        return UI.Card(UI.V(10, UI.Between(Heading(Icons.Gauge, Theme.Emerald, t("rates.title", ("count", UsageRates.WindowMinutes))), HoverTips.Around(UI.Text(t("rates.asOf", ("time", Time(rates.AsOf))), 9.5, Theme.TextMuted, FontWeights.SemiBold), t("rates.asOfHint"))),
            UI.Columns(8, Headline(false, t("rates.requests", ("count", rates.Current.Requests))), Headline(true, t("rates.withoutCacheRead", ("tokens", Metric.Tokens(Math.Round(rates.Current.FreshTpm)))))),
            UI.Between(caption, metric), chart,
            UI.V(5, [UI.Text(t("rates.active"), 10, Theme.TextMuted, FontWeights.SemiBold), .. active.Length > 0 ? active : [UI.Text(t("rates.noActive"), 10.5, Theme.TextSecondary)]])));
    }

    static FrameworkElement HeatmapCard(UsageSummary usage)
    {
        TextBlock Tiny(string key) => UI.Text(t(key), 8, Theme.TextMuted, FontWeights.Bold, mono: true);
        var legend = UI.H(3, [Tiny("usage.heatmap.less"), .. Enumerable.Range(0, 5).Select(l => new Border { Width = 7, Height = 7, CornerRadius = new(2), Background = Heatmap.Level(l).Brush(), VerticalAlignment = VerticalAlignment.Center }), Tiny("usage.heatmap.more")]);
        var detail = UI.Text("", 9.5, Theme.Emerald, FontWeights.Bold, mono: true);
        detail.Visibility = Visibility.Collapsed;
        var map = new Heatmap(usage.Weeks(CultureInfo.CurrentCulture.DateTimeFormat.FirstDayOfWeek), day =>
        {
            if (day is not null) detail.Text = $"{day.Date:MM'/'dd} · {Metric.Cost(day.Totals)} · {Metric.Tokens(day.Totals.Tokens)}";
            (detail.Visibility, legend.Visibility) = day is null ? (Visibility.Collapsed, Visibility.Visible) : (Visibility.Visible, Visibility.Collapsed);
        }) { HorizontalAlignment = HorizontalAlignment.Center };
        var corner = new Grid { Height = 14, Children = { legend, detail } };
        return UI.Card(UI.V(8, UI.Between(Heading(Icons.Grid, Theme.Emerald, t("usage.heatmap.title", ("count", UsageSummary.WeekCount))), corner), map));
    }

    FrameworkElement Breakdown(UsageSummary usage, int count, List<UsageModelRow> models)
    {
        var max = Math.Max(0.0001, models[0].Totals.Cost);
        List<UIElement?> parts = [UI.Between(UI.Text(t("usage.breakdown.title"), 9.5, Theme.TextMuted, FontWeights.Bold, mono: true), UI.Text(t("usage.breakdown.columns"), 9, Theme.TextMuted, FontWeights.Bold, mono: true))];
        foreach (var group in usage.Groups(count))
        {
            var open = !collapsed.Contains(group.Source.Id);
            var row = UI.Between(UI.H(8, UI.Badge(group.Source.BrandId, 18), UI.Text(group.Source.Name, 11.5, Theme.TextPrimary, FontWeights.Bold), UI.Icon(open ? Icons.Down : Icons.Right, 8, Theme.TextMuted)), Amounts(group.Totals));
            row.Margin = new(0, 3, 8, 3);
            var header = UI.Button(row, () => { if (!collapsed.Remove(group.Source.Id)) collapsed.Add(group.Source.Id); view.Render(); }, group.Source.Name, slow: true);
            parts.Add(UI.V(4, [header, .. open ? group.Models.Select(m => { var r = ModelRow(m, max, false); r.Margin = new(26, 0, 0, 0); return r; }) : []]));
        }
        return UI.Card(UI.V(8, [.. parts]));
    }

    static StackPanel Amounts(UsageTotals totals)
    {
        var cost = UI.Text(Metric.Cost(totals), 11, Theme.TextPrimary, FontWeights.Bold, font: Theme.Number);
        (cost.MinWidth, cost.TextAlignment) = (52, TextAlignment.Right);
        return UI.H(8, UI.Text(Metric.Tokens(totals.Tokens), 9.5, Theme.TextSecondary, FontWeights.Medium, mono: true), cost);
    }

    static FrameworkElement ModelRow(UsageModelRow row, double max, bool showSource)
    {
        // 不在来源分组里时，内置来源看图标就知道，自定义的和 WSL 里的要带上名称。
        var note = !showSource ? null : row.Source.Custom ? row.Source.Name : row.Source.Distro is not null ? "WSL" : null;
        var title = UI.Text(note is null ? row.Title : $"{row.Title} · {note}", 10.5, Theme.TextPrimary, FontWeights.SemiBold, mono: true);
        return RankRow(showSource ? UI.Lead(8, UI.Badge(row.Source.BrandId, 18), title) : title, row.Totals, row.Totals.Cost / max, Theme.Brand(row.Source.BrandId));
    }

    /// 名字、token 和费用，底色的长短表示占多少。
    public static FrameworkElement RankRow(FrameworkElement title, UsageTotals totals, double ratio, Color accent)
    {
        ratio = Math.Clamp(ratio, 0.02, 1);
        var fill = new Grid { ColumnDefinitions = { new() { Width = new(ratio, GridUnitType.Star) }, new() { Width = new(1 - ratio, GridUnitType.Star) } } };
        fill.Children.Add(new Border { CornerRadius = new(6), Background = Theme.Fade(accent, 0.13).Brush() });
        var content = UI.Between(title, Amounts(totals));
        content.Margin = new(8, 5, 8, 5);
        return new Grid { Children = { new Border { CornerRadius = new(6), Background = Theme.Ink(0.025).Brush() }, fill, content } };
    }
}
