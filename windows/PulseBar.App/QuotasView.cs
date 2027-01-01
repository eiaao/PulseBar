using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Media;
using static PulseBar.I18n;

namespace PulseBar;

/// 额度页：总览磁贴，点进去是详情。
static class QuotasView
{
    public static FrameworkElement Build(AppState state, PopoverView view)
    {
        var entries = state.Entries;
        if (entries.Count == 0) return Empty(view);
        return entries.FirstOrDefault(e => e.Source.Id == view.Detail) is { } entry ? BuildDetail(state, view, entry) : Overview(state, entries, view);
    }

    static FrameworkElement Overview(AppState state, List<QuotaEntry> entries, PopoverView view)
    {
        var rows = entries.Where(e => !e.IsMoney).Chunk(2).Select(row => (UIElement)UI.Columns(8, row
            .Select(e => (UIElement)UI.Button(Tile(e, e.NeedsOrigin(entries), view), () => view.Show(PopoverView.Page.Quotas, e.Source.Id), e.Title, slow: true)).Concat(row.Length == 1 ? [new Border()] : []).ToArray()));
        var balances = entries.Where(e => e.IsMoney).Select(e => (UIElement)UI.Button(BalanceRow(e, e.NeedsOrigin(entries), view), () => view.Show(PopoverView.Page.Quotas, e.Source.Id), e.Title, slow: true));
        return UI.V(9, Summary(state, entries, view), UI.V(8, [.. rows, .. balances]), Link(t("quota.manageSubscriptions"), () => view.OpenSettings(SettingsTarget.Of(SettingsPane.Subscriptions))));
    }

    public static Button Link(string text, Action action)
    {
        var button = UI.Button(UI.H(5, UI.Icon(Icons.Sliders, 11, Theme.TextMuted), UI.Text(text, 10.5, Theme.TextMuted, FontWeights.Medium)), action, text, slow: true);
        (button.HorizontalAlignment, button.Margin) = (HorizontalAlignment.Center, new(0, 2, 0, 0));
        return button;
    }

    /// 余额类来源（例如 DeepSeek）和花费类来源（OpenAI API、Claude API）：一行，不画环。
    static Border BalanceRow(QuotaEntry entry, bool showsOrigin, PopoverView view)
    {
        var now = DateTimeOffset.Now;
        var (source, s) = entry;
        var balance = s.Snapshot?.Balances.FirstOrDefault();
        // 花费不能让人看成余额；查询失败时金额是上次的，也要写明是哪个月。
        var subtitle = entry.IsSpending ? string.Join(" · ", new[] { balance?.Label.Text, s.Error?.Text ?? t("provider.spending.utcMonth") }.OfType<string>())
            : (s.Error ?? balance?.Detail)?.Text ?? t("quota.payAsYouGoBalance");
        var left = UI.Lead(9, UI.Badge(source.BrandId, 24), UI.V(1, UI.Between(UI.Text(entry.Title, 12, Theme.TextPrimary, FontWeights.SemiBold), showsOrigin ? Origin.Label(entry.Merged!, view.Elapsed) : new Border()), // 昵称太长时截昵称
           
            UI.Text(subtitle, 9.5, s.Error is null ? Theme.TextMuted : Theme.Amber)));
        var value = balance is null ? null : UI.V(0, Origin.Dim(UI.Text(balance.Value.Text, 16, Theme.TextPrimary, FontWeights.Bold, font: Theme.Number), entry), entry.StaleAt(now) is { } at ? Origin.Age(entry, at, now) : null);
        foreach (var line in value?.Children.Cast<FrameworkElement>() ?? []) line.HorizontalAlignment = HorizontalAlignment.Right;
        var card = UI.Card(UI.Between(left, UI.H(6, s.Fetching ? UI.Icon(Icons.Refresh, 10, Theme.TextMuted) : null, value)), 10);
        return card;
    }

    static FrameworkElement Summary(AppState state, List<QuotaEntry> entries, PopoverView view)
    {
        // 点进去是本机来源的列表，数的也是它们；别的电脑的错误在磁贴和详情里写明，要到那台去处理。
        var errors = state.Added.Count(e => e.State.Error is not null);
        UIElement left;
        var now = DateTimeOffset.Now;
        if (entries.Select(e => (Entry: e, Window: e.Tightest(now))).Where(x => x.Window is not null).OrderBy(x => QuotaReadings.Rank(x.Window)).FirstOrDefault() is { Window: { } w, Entry: var first })
        {
            // 一个现在的都没有时，写上次的，不标急。
            var current = w.Reading == ReadingState.Current;
            left = UI.H(7, UI.Icon(current ? w.Status().Icon() : Icons.Clock, 11, current ? w.Status().Color() : Theme.TextMuted), UI.Text(t("quota.tightest"), 10.5, Theme.TextSecondary),
                UI.Text(t("quota.tightestWindow", ("source", first.Title), ("window", w.Label.Short)), 10.5, Theme.TextPrimary, FontWeights.SemiBold),
                UI.Text(w.Shown(), 10.5, current ? Theme.TextPrimary : Theme.TextMuted, FontWeights.Bold, font: Theme.Number));
        }
        else left = UI.Text(entries.Any(e => e.State.Fetching) ? t("quota.fetching") : t("quota.noData"), 10.5, Theme.TextSecondary);
        var problems = errors == 0 ? null : UI.Button(UI.H(3, UI.Icon(Icons.Info, 10, Theme.Amber), UI.Text(t("common.needsAttention", ("count", errors)), 10, Theme.Amber, FontWeights.SemiBold)),
            () => view.OpenSettings(SettingsTarget.Of(SettingsPane.Subscriptions)), t("quota.handleError"));
        // 一共同步了几台电脑。
        FrameworkElement? devices = null;
        if (state.Devices.Count > 0)
        {
            var count = state.Devices.Count + 1;
            devices = UI.H(3, UI.Icon(Icons.Several, 11, Theme.TextMuted), UI.Text($"{count}", 10, Theme.TextMuted, FontWeights.Medium));
            System.Windows.Automation.AutomationProperties.SetName(devices, t("quota.devices", ("count", count)));
            devices = HoverTips.Around(devices, string.Join(" · ", state.Devices.Select(d => d.Title).Prepend(state.Sync.DeviceName)));
        }
        return UI.Box(UI.Between(left, UI.H(8, problems, devices)), Theme.Ink(0.03), new(11, 6, 11, 6), 9, Theme.Hairline);
    }

    static FrameworkElement Empty(PopoverView view)
    {
        var gauge = new Grid { Height = 110 };
        for (var i = 0; i < 3; i++)
            gauge.Children.Add(new System.Windows.Shapes.Ellipse { Width = 56 + i * 22, Height = 56 + i * 22, Stroke = Theme.Fade(Theme.Cyan, 0.18 - i * 0.05).Brush(), StrokeThickness = 1 });
        var icon = UI.Icon(Icons.Gauge, 24, Theme.Cyan);
        icon.HorizontalAlignment = HorizontalAlignment.Center;
        gauge.Children.Add(icon);
        var title = UI.Text(t("quotaSources.page.empty"), 14, Theme.TextPrimary, FontWeights.SemiBold);
        var detail = UI.Text(t("quota.empty.detail"), 11, Theme.TextSecondary);
        (detail.TextAlignment, detail.LineHeight, detail.TextWrapping) = (TextAlignment.Center, 18, TextWrapping.Wrap);
        var add = UI.Button(UI.Box(UI.Text("＋ " + t("quotaSources.add"), 12, Theme.TextPrimary, FontWeights.SemiBold), Theme.Fade(Theme.Cyan, 0.18), new(14, 6, 14, 6), 15, Theme.Fade(Theme.Cyan, 0.5)),
            () => view.OpenSettings(SettingsTarget.AddSubscription), t("quotaSources.add"));
        title.HorizontalAlignment = detail.HorizontalAlignment = add.HorizontalAlignment = HorizontalAlignment.Center;
        var panel = UI.V(14, gauge, title, detail, add);
        return new Border { Child = panel, Padding = new(0, 60, 0, 0) };
    }

    // MARK: 磁贴

    static Border Tile(QuotaEntry entry, bool showsOrigin, PopoverView view)
    {
        var now = DateTimeOffset.Now;
        var (source, s) = entry;
        var snapshot = s.Snapshot;
        var windows = entry.Readings(now);
        var tightest = entry.Tightest(now);
        // 只有现在的值才标状态、告急，和信息条一致。
        var status = tightest is { Reading: ReadingState.Current } ? tightest.Status() : (QuotaStatus?)null;
        FrameworkElement mark = s.Fetching ? UI.Icon(Icons.Refresh, 10, Theme.TextMuted) : entry.StaleAt(now) is { } at ? UI.H(4, s.Error is null ? null : UI.Icon(Icons.Info, 11, Theme.Amber), Origin.Age(entry, at, now))
            : s.Error is { } error ? HoverTips.Around(UI.Icon(Icons.Info, 11, Theme.Amber), error.Text) : status is { } st ? UI.H(3, UI.Icon(st.Icon(), st == QuotaStatus.Warn ? 7 : 9, st.Color()), UI.Text(st.Label(), 9.5, st.Color(), FontWeights.SemiBold))
            : tightest is { Reading: ReadingState.LastKnown } ? Origin.Age(entry, snapshot!.FetchedAt, now)
            : tightest is not null ? UI.H(3, UI.Icon(Icons.Clock, 9, Theme.TextMuted), UI.Text(UI.Awaiting(tightest), 9.5, Theme.TextMuted, FontWeights.Medium)) : new Border();
        var title = UI.Text(entry.Title, 12.5, Theme.TextPrimary, FontWeights.SemiBold);
        var header = UI.Between(snapshot?.Plan is { } plan ? UI.Lead(5, title, UI.Tag(plan)) : title, mark, 3);

        FrameworkElement body;
        string? footnote = null;
        if (windows.Count > 0)
        {
            var layout = QuotaLayout.Build(windows);
            var metrics = Metrics(entry, layout, now);
            metrics.VerticalAlignment = VerticalAlignment.Center;
            var grid = new Grid { ColumnDefinitions = { new() { Width = new(56) }, new() } };
            var rings = new Rings(layout.Rings, entry, 48, false, view.Animate) { HorizontalAlignment = HorizontalAlignment.Left };
            Grid.SetColumn(metrics, 1);
            grid.Children.Add(rings);
            grid.Children.Add(metrics);
            body = grid;
            if (layout.Pairs.Count != 1 && windows.Count > 1)
                footnote = t("quota.windowReset", ("window", tightest!.Label.Short), ("reset", UI.Reset(tightest, now)));
        }
        else
        {
            var text = UI.Text(s.Error?.Text ?? t("quota.waitingFirstRefresh"), 10, s.Error is null ? Theme.TextMuted : Theme.TextSecondary);
            (text.TextWrapping, text.MaxHeight, text.Width) = (TextWrapping.Wrap, 56, 120);
            body = UI.H(7, UI.Badge(source.BrandId, 28), text);
        }
        var content = new DockPanel { LastChildFill = true };
        if (Footer(entry, showsOrigin, view) is { } footer) { DockPanel.SetDock(footer, Dock.Bottom); footer.Margin = new(0, 8, 0, 0); content.Children.Add(footer); }
        var main = UI.V(8, header, Origin.Dim(UI.V(8, body, footnote is null ? null : UI.Text(footnote, 9.5, Theme.TextMuted)), entry));
        main.VerticalAlignment = VerticalAlignment.Top;
        content.Children.Add(main);
        var alert = status is QuotaStatus.Serious or QuotaStatus.Critical ? status.Value.Color() : (Color?)null;
        var card = UI.Card(content, 11, alert, alert is { } c ? Theme.Fade(c, 0.45) : null);
        card.MinHeight = 100;
        return card;
    }

    static FrameworkElement Metrics(QuotaEntry entry, QuotaLayout layout, DateTimeOffset now)
    {
        T Faded<T>(T element, QuotaWindow w) where T : UIElement { element.Opacity = Origin.Opacity(w, entry, now); return element; }
        List<UIElement?> rows = [];
        // 附加项里最紧的一个，和另外还有几个。
        UIElement Extra(QuotaWindow extra)
        {
            var color = extra.Ink() == Theme.TextPrimary ? Theme.TextSecondary : extra.Ink();
            var more = layout.Extras.Count - 1;
            return UI.Between(Faded(UI.Lead(4, UI.Dot(Theme.Fade(extra.Tint(), 0.85), 4.5), UI.Text(extra.Label.Short.Text, 9.5, Theme.TextMuted)), extra),
                UI.H(3, Faded(UI.Text(extra.Shown(), 10.5, color, FontWeights.Bold, font: Theme.Number), extra), more > 0 ? UI.Text("+" + more, 8.5, Theme.TextMuted, mono: true) : null), 2);
        }
        if (layout.Pairs.Count >= 2)
        {
            Grid Row(UIElement name, UIElement a, UIElement b)
            {
                var g = new Grid { ColumnDefinitions = { new(), new() { Width = new(33) }, new() { Width = new(33) } } };
                Grid.SetColumn(a, 1); Grid.SetColumn(b, 2);
                foreach (var e in new[] { name, a, b }) g.Children.Add(e);
                return g;
            }
            TextBlock Right(TextBlock x) { x.HorizontalAlignment = HorizontalAlignment.Right; return x; }
            TextBlock Cell(QuotaWindow w) => Right(UI.Text(w.Shown(), 10.5, w.Ink(), FontWeights.Bold, font: Theme.Number));
            TextBlock Head(string key) => Right(UI.Text(t(key), 8.5, Theme.TextMuted, FontWeights.Bold, mono: true));
            rows.Add(Row(new Border(), Head("window.fiveHour.short"), Head("window.weekly.short")));
            rows.AddRange(layout.Pairs.Take(3).Select(p => Row(UI.Text(p.Name?.Text ?? t("quota.mainPool"), 10, Theme.TextSecondary, FontWeights.Medium), Cell(p.Five), Cell(p.Week))));
            var hidden = Math.Max(0, layout.Pairs.Count - 3) + layout.Extras.Count;
            if (layout.Pairs.Count == 2 && hidden > 0) rows.Add(Extra(layout.Extras[0]));
            else if (hidden > 0) rows.Add(UI.Text(t("quota.moreItems", ("count", hidden)), 9, Theme.TextMuted));
            return UI.V(3, [.. rows]);
        }
        if (layout.Primary.Count == 1 && layout.Extras.Count == 0)
        {
            var only = layout.Primary[0];
            return UI.V(1, Faded(UI.Text(only.Shown(), 21, Theme.TextPrimary, FontWeights.Bold, font: Theme.Number), only), UI.Text(only.Label.Text, 10, Theme.TextSecondary, FontWeights.Medium),
                UI.Text(UI.Reset(only, now), 9, Theme.TextMuted));
        }
        var paired = layout.Pairs.Count == 1;
        if (paired && layout.Pairs[0].Name is { } pool) rows.Add(UI.Text(pool.Text, 8.5, Theme.TextMuted, FontWeights.SemiBold));
        foreach (var w in layout.Primary)
        {
            var tag = UI.Text(paired ? t(w == layout.Pairs[0].Five ? "window.fiveHour.short" : "window.weekly.short") : w.Label.Short.Text, 10.5, Theme.TextSecondary, FontWeights.SemiBold);
            tag.MinWidth = 17;
            var percent = UI.Text(w.Shown(), 12.5, Theme.TextPrimary, FontWeights.Bold, font: Theme.Number);
            rows.Add(paired ? UI.Between(UI.H(4, UI.Dot(w.Tint()), tag, percent), UI.Text(w.ResetsAt is null ? "" : UI.Until(w.ResetsAt, now, "compact") ?? t("statusBar.awaiting"), 9, Theme.TextMuted, FontWeights.Medium, mono: true), 2)
                : Faded(UI.Between(UI.Lead(4, UI.Dot(w.Tint()), tag), percent, 2), w)); // 名称可能很长，截名称，不截数字
        }
        if (layout.Extras.Count > 0) rows.Add(Extra(layout.Extras[0]));
        return UI.V(3, [.. rows]);
    }

    /// 最下面一行：左边是电脑名（几台合成的写台数）或余额，右边是重置卡。重置卡在每张卡上位置和长度都一样，左边的让着它。
    static FrameworkElement? Footer(QuotaEntry entry, bool showsOrigin, PopoverView view)
    {
        var snapshot = entry.State.Snapshot;
        var resets = snapshot?.Resets.Sum(r => r.Count) ?? 0;
        var balance = snapshot?.Balances.FirstOrDefault();
        if (resets == 0 && balance is null && !showsOrigin) return null;
        var money = balance is null ? null : Origin.Dim(UI.Text($"{balance.Label} {balance.Value}", 9.5, Theme.TextMuted), entry);
        var left = showsOrigin ? Origin.Label(entry.Merged!, view.Elapsed) : (FrameworkElement?)money ?? new Border();
        FrameworkElement right = resets == 0 ? new Border() : new Border
        {
            CornerRadius = new(10), Padding = new(6, 1.5, 6, 1.5), BorderThickness = new(1), BorderBrush = Glow.Ring(1, view.Elapsed), Background = Glow.Flow(0.26, view.Elapsed),
            Child = UI.H(3, UI.Icon(Icons.Ticket, 9.5, Theme.TextPrimary), UI.Text(t("quota.resetCreditsCount", ("count", resets)), 9.5, Theme.TextPrimary, FontWeights.Bold)),
        };
        Origin.Dim(right, entry);
        var row = UI.Between(left, right, 4);
        if (!showsOrigin) return row;
        // 和重置卡一样高：旁边的磁贴有没有重置卡，电脑名都在同一条线上。左边写了它，余额往上放一行，免得长金额被截断。
        row.MinHeight = 18;
        return money is null ? row : UI.V(4, money, row);
    }

    // MARK: 详情

    internal static Border? ErrorNotice(QuotaEntry entry, DateTimeOffset now, Action<SettingsTarget> openSettings)
    {
        if (entry.State.Error is not { } error) return null;
        var device = entry.Merged?.ErrorDevice;
        var text = Sheets.Wrap(device is null ? error.Text : $"{device.Title} · {error.Text}", 11, Theme.TextPrimary);
        var target = entry.Merged is { } merged ? merged.ErrorSource : entry.Id;
        Button? handle = null;
        if (target is not null)
        {
            handle = Controls.Push(t("quota.handleError"), () => openSettings(SettingsTarget.EditSubscription(target)));
            handle.HorizontalAlignment = HorizontalAlignment.Left;
        }
        var retry = UI.Until(entry.State.RetryAt, now) is { } wait ? UI.Text(t("quota.retryIn", ("duration", wait)), 10, Theme.TextMuted) : null;
        return UI.Box(UI.V(5, text, retry, handle), Theme.Fade(Theme.Amber, 0.08), new(11), 10, Theme.Fade(Theme.Amber, 0.35));
    }

    static FrameworkElement BuildDetail(AppState state, PopoverView view, QuotaEntry entry)
    {
        var now = DateTimeOffset.Now;
        var (source, s) = entry;
        var snapshot = s.Snapshot;
        List<UIElement?> parts = [ErrorNotice(entry, now, view.OpenSettings)];

        FrameworkElement Notice(string text, string icon, Color color) => UI.Lead(5, UI.Icon(icon, 11, color), Sheets.Wrap(text, 10.5, color));
        if (entry.StaleAt(now) is { } readAt) parts.Add(Notice(t("quota.lastKnown", ("ago", UI.ShortAgo(readAt, now))), Icons.Clock, Theme.TextSecondary));
        if (entry.Merged is { } merged)
        {
            if (merged.LocalProblem is { } problem) parts.Add(Notice(t("quota.localProblem", ("reason", problem), ("device", merged.ResultDevice!.Title)), Icons.Warning, Theme.Amber));
            foreach (var failed in merged.Problems) parts.Add(Notice($"{failed.Where} · {failed.Reason}", Icons.Warning, Theme.Amber));
            if (merged.ResultDevice is { } from && entry.Readings(now).Any(w => w.Limit == ReadingLimit.Reset)) parts.Add(Notice(t("quota.expired", ("device", from.Title)), Icons.Clock, Theme.TextSecondary));
        }
        if (snapshot is { Windows.Count: > 0 }) parts.Add(Hero(entry, view.Animate, now));
        else if (snapshot is { Balances.Count: > 0 }) parts.Add(Balances(snapshot)); // 没有额度条时，余额最重要
        var details = state.Details(entry);
        if (details is not null) parts.Add(LinkedUsageCard.Build(state, view, entry, details));
        var history = details is null ? null : HistoryCard.Build(view, entry, details);
        if (snapshot is null && s.Error is null && history is null) parts.Add(UI.Text(t("quota.waitingFirstRefreshDetail"), 11, Theme.TextMuted));
        var trend = details is null || snapshot is null ? null : TrendCard.Build(view, entry, details);
        if (!entry.IsBalance) parts.Add(trend);
        parts.Add(history);
        if (details is { Shares.Count: > 1 }) parts.Add(Shares(entry, details));
        if (snapshot is { Resets.Count: > 0 })
        {
            var cards = new WrapPanel { Margin = new(0, 0, -14, 0) };
            var hue = 0;
            foreach (var credit in snapshot.Resets) cards.Children.Add(ResetCard(credit, source.BrandId, new[] { 0.58, 0.78, 0.08, 0.45 }[hue++ % 4], now, view));
            parts.Add(UI.V(7, UI.Text(t("quota.resetCredits"), 11, Theme.TextSecondary, FontWeights.SemiBold), cards));
        }
        if (snapshot is { Windows.Count: > 0, Balances.Count: > 0 }) parts.Add(Balances(snapshot));
        if (entry.IsBalance && (snapshot is { Amounts.Count: > 0 } || details?.Money.Count > 0)) parts.Add(trend); // key 限额没有余额可记
        foreach (var note in snapshot?.Notes ?? []) parts.Add(UI.H(5, UI.Icon(Icons.Info, 10, Theme.TextMuted), new Border { MaxWidth = 340, Child = Sheets.Wrap(note.Text, 10, Theme.TextMuted) }));
        return UI.V(12, [.. parts]);
    }

    static Border Balances(ProviderSnapshot snapshot) => UI.Card(UI.V(8, [.. snapshot.Balances.Select(b => UI.Between(
        UI.V(1, UI.Text(b.Label.Text, 11, Theme.TextSecondary), b.Detail is null ? null : UI.Text(b.Detail.Text, 9.5, Theme.TextMuted)),
        UI.Text(b.Value.Text, 14, Theme.TextPrimary, FontWeights.Bold, font: Theme.Number)))]));

    /// 近 30 天这个订阅的 token，各台电脑各占多少。
    static Border Shares(QuotaEntry entry, QuotaDetails details)
    {
        var total = Math.Max(1, details.Shares.Values.Sum());
        List<UIElement?> parts = [UI.Between(UI.Text(t("quota.shares"), 11.5, Theme.TextPrimary, FontWeights.Bold), UI.Text(t("quota.sharesDetail"), 9.5, Theme.TextMuted))];
        foreach (var d in entry.Merged!.Devices.Where(d => details.Shares.ContainsKey(d.Id)).OrderByDescending(d => details.Shares[d.Id]))
        {
            var (tokens, share) = (details.Shares[d.Id], details.Shares[d.Id] / (double)total);
            var bar = new Grid { Height = 4, ColumnDefinitions = { new() { Width = new(share, GridUnitType.Star) }, new() { Width = new(1 - share, GridUnitType.Star) } } };
            var back = new Border { CornerRadius = new(2), Background = Theme.Ink(0.08).Brush() };
            Grid.SetColumnSpan(back, 2);
            bar.Children.Add(back);
            bar.Children.Add(new Border { CornerRadius = new(2), MinWidth = 3, Background = Theme.Brand(entry.Source.BrandId).Brush() });
            parts.Add(UI.V(3, UI.Between(UI.Lead(5, UI.Icon(Origin.Icon(d.Os), 10.5, Theme.TextMuted), UI.Text(d.Title, 10.5, Theme.TextSecondary)),
                UI.Text($"{Metric.Tokens(tokens)} · {Metric.Percent(share * 100)}", 10.5, Theme.TextPrimary, FontWeights.SemiBold, font: Theme.Number)), bar));
        }
        return UI.Card(UI.V(8, [.. parts]));
    }

    /// 左边是圆环，右边每个额度一行。
    static Border Hero(QuotaEntry entry, bool animate, DateTimeOffset now)
    {
        var windows = entry.Readings(now);
        var rings = QuotaLayout.Build(windows).Rings;
        var rows = UI.V(9, [.. windows.Select(w => { var row = Bar(w, animate, now); row.Opacity = Origin.Opacity(w, entry, now); return row; })]);
        rows.VerticalAlignment = VerticalAlignment.Center;
        return UI.Card(Origin.Dim(UI.Lead(14, new Rings(rings, entry, rings.Count > 2 ? 84 : 74, true, animate), rows), entry));
    }

    /// 一个额度：名称、重置时间、剩余百分比，下面是进度条，竖线 = 按时间应剩多少。
    static StackPanel Bar(QuotaWindow w, bool animate, DateTimeOffset now)
    {
        var status = w.Status();
        TextBlock Name() => UI.Text(w.Label.Text, 12, Theme.TextPrimary, FontWeights.SemiBold);
        TextBlock OneLine(string style)
        {
            var line = Name();
            line.Inlines.Add(new Run("  " + UI.Reset(w, now, style)) { FontSize = UI.Snap(10), FontWeight = FontWeights.Normal, Foreground = Theme.TextMuted.Brush() });
            return line;
        }
        TextBlock Wrapping(TextBlock text) { text.TextWrapping = TextWrapping.Wrap; return text; }
        var percent = UI.Text(w.Shown(), 15, w.Ink(), FontWeights.Bold, font: Theme.Number);
        percent.VerticalAlignment = VerticalAlignment.Top;
        // 状态在界面上只用颜色表示，读屏软件要念出来。
        AutomationProperties.SetName(percent, string.Join(t("common.listSeparator"), w.Reading switch { ReadingState.Awaiting => [UI.Awaiting(w)], ReadingState.LastKnown => [$"{percent.Text} {t("quota.remaining")}"], _ => new[] { $"{percent.Text} {t("quota.remaining")}", status.Label() } }));
        // 放不下时先缩短重置时间，再把它换到下一行；百分比总是完整的。
        var title = new FirstThatFits(OneLine("long"), OneLine("compact"), UI.V(1, Wrapping(Name()), UI.Text(UI.Reset(w, now), 10, Theme.TextMuted)));

        title.Margin = new(0, 3, 0, 0); // 和大一号的百分比对齐基线

        var track = new Grid { Children = { new RemainingBar(w, animate) } };
        // 旧的值不能和现在的时间比，不画刻度，也不推算多久用完。
        if (w.Reading != ReadingState.Current || w.ExpectedUsed(now) is not { } expected) return UI.V(5, UI.Between(title, percent), track);
        var tick = HoverTips.Around(new Border { Width = 2, Height = 11, CornerRadius = new(1), Background = Theme.Ink().Brush() },
            t("quota.pace.expected", ("percent", Math.Round(100 - expected))) + "\n" + t("quota.paceLegend"));
        tick.Margin = new(-4, -7, -4, -7); // 上下各伸出进度条 3，不把它撑高
        Grid.SetColumn(tick, 1);
        track.Children.Add(new Grid { ColumnDefinitions = { new() { Width = new(100 - expected, GridUnitType.Star) }, new() { Width = GridLength.Auto }, new() { Width = new(expected, GridUnitType.Star) } }, Children = { tick } });

        var over = w.UsedPercent - expected;
        TextBlock? Exhaust() => w.RunsOutIn(now) is { } left && UI.Until(now + left, now) is { } text
            ? UI.Text(t("quota.pace.exhaustIn", ("duration", text)), 10, status == QuotaStatus.Good ? Theme.TextMuted : status.Color()) : null;
        Border? Over()
        {
            if (over <= 8) return null;
            var badge = UI.Box(UI.Text(t("quota.pace.over", ("points", Math.Round(over))), 9.5, Theme.Amber, FontWeights.SemiBold), Theme.Fade(Theme.Amber, 0.13), new(5, 0, 5, 1), 8);
            badge.HorizontalAlignment = HorizontalAlignment.Left;
            return badge;
        }
        var warns = Exhaust() is not null || over > 8;
        return UI.V(5, UI.Between(title, percent), track, warns ? new FirstThatFits(UI.H(6, Exhaust(), Over()), UI.V(3, Exhaust() is { } text ? Wrapping(text) : null, Over())) : null);
    }

    static Border ResetCard(ResetCredit credit, string brand, double hue, DateTimeOffset now, PopoverView view)
    {
        var white = Colors.White;
        var soon = credit.ExpiresAt is { } at && at - now < TimeSpan.FromDays(7);
        var expiry = credit.ExpiresAt is null ? t("quota.credit.expiryUnknown") : UI.Until(credit.ExpiresAt, now) is { } left ? t("quota.credit.expiresIn", ("duration", left)) : t("quota.credit.expired");
        var color = soon ? Color.FromRgb(0xFA, 0xAE, 0x33) : Theme.Fade(white, 0.6);
        var bottom = UI.Between(UI.H(4, UI.Icon(soon ? Icons.Warning : Icons.Clock, 9.5, color), UI.Text(expiry, 9.5, color)), UI.Text("×" + credit.Count, 24, white, FontWeights.Bold, font: Theme.Number), 2);
        DockPanel.SetDock(bottom, Dock.Bottom);
        var content = new DockPanel { LastChildFill = true, Children = { bottom, UI.V(1, UI.Between(UI.Badge(brand, 16), UI.Text(t("quota.resetBadge"), 8.5, Theme.Fade(white, 0.55), FontWeights.Bold)),
            new Border { Height = 5 }, UI.Text(credit.Label.Text, 12.5, white, FontWeights.Bold), credit.Refills is null ? null : UI.Text(credit.Refills.Text, 9.5, Theme.Fade(white, 0.65))) } };
        Border Layer(UIElement child, Brush fill) => new() { CornerRadius = new(12), Background = fill, Child = child };
        var light = Layer(Layer(new Border { Padding = new(10, 9, 10, 5), Child = content }, Glow.Sheen(view.Elapsed)), Glow.Flow(0.26, view.Elapsed));
        light.BorderThickness = new(1.25);
        light.BorderBrush = Glow.Ring(0.75, view.Elapsed);
        return new() { Width = 185, Height = 104, CornerRadius = new(12), Margin = new(0, 0, 10, 8), Child = light,
            Background = Theme.Gradient(Hsb(0.92, 0.6, 0.42), Hsb(hue, 0.68, 0.45), new(0, 0), new(1, 1)) };
    }

    static Color Hsb(double h, double s, double b)
    {
        double F(double n) { var k = (n + h * 6) % 6; return b - b * s * Math.Max(0, Math.Min(Math.Min(k, 4 - k), 1)); }
        return Color.FromRgb((byte)(F(5) * 255), (byte)(F(3) * 255), (byte)(F(1) * 255));
    }
}
