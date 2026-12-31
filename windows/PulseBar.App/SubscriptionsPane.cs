using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using static PulseBar.I18n;

namespace PulseBar;

/// 设置 → 订阅：已经添加的，一行一个；从这里进添加页。
sealed partial class SettingsWindow
{
    Page SubscriptionsPane()
    {
        var entries = state.Subscriptions;
        return new(TitleOf(SettingsPane.Subscriptions), t("quotaSources.page.subtitle"), entries.Count == 0 ? [NoSubscriptions()] :
        [
            UI.V(8, Reorderable([.. entries.Select(Subscription)], state.MoveQuota), entries.Count == 1 ? null : Wrap(UI.Text(t("quotaSources.page.hint"), 11, Theme.TextMuted))),
        ], Actions: entries.Count == 0 ? null : AddButton());
    }

    Button AddButton() => Controls.Push(t("quotaSources.add"), () => Go(SettingsTarget.AddSubscription), primary: true);

    FrameworkElement NoSubscriptions()
    {
        var icon = UI.Icon(Icons.Gauge, 28, Theme.Cyan);
        var title = UI.Text(t("quotaSources.page.empty"), 14, Theme.TextPrimary, FontWeights.SemiBold);
        var detail = Wrap(UI.Text(t("quota.empty.detail"), 11.5, Theme.TextSecondary));
        (detail.TextAlignment, detail.LineHeight) = (TextAlignment.Center, 18);
        var add = AddButton();
        foreach (var item in new FrameworkElement[] { icon, title, detail, add }) item.HorizontalAlignment = HorizontalAlignment.Center;
        return Card(UI.V(12, icon, title, detail, add), 28);
    }

    /// 整行都能按住拖动。
    (FrameworkElement, UserControl) Subscription(QuotaEntry entry)
    {
        var (source, s) = entry;
        var snapshot = s.Snapshot;
        var now = DateTimeOffset.Now;
        var tightest = entry.Tightest(now);
        // 出错时直接写原因；读到了就写右边的数字是哪一项、什么时候读的。
        var detail = s.Error is { } error ? Warning(error.Text) : Wrap(UI.Text(snapshot is null ? t("quota.waitingFirstRefresh") : string.Join(" · ", new[]
        {
            tightest is { Limit: not ReadingLimit.None } ? $"{tightest.Label} · {UI.Reset(tightest, now)}" : tightest is not null ? t("quota.windowRemaining", ("window", tightest.Label)) : snapshot.Balances.FirstOrDefault()?.Label.Text, UI.Ago(snapshot.FetchedAt, now),
        }.OfType<string>()), 11, Theme.TextSecondary));
        FrameworkElement? value = null;
        if (s.Error is not null) value = UI.Button(UI.Box(UI.Text(t("quota.handleError"), 11, Colors.Black, FontWeights.SemiBold), Theme.Amber, new(9, 3, 9, 4), 6), Edit, t("quota.handleError"), slow: true);
        else if (tightest is not null)
        {
            var left = UI.Box(new Border { Width = 74 * tightest.Fill(), CornerRadius = new(2.5), Background = tightest.Tint().Brush(), HorizontalAlignment = HorizontalAlignment.Left }, Theme.Ink(0.09), new(0), 2.5);
            (left.Width, left.Height, left.VerticalAlignment) = (74, 5, VerticalAlignment.Center);
            var percent = UI.Text(tightest.Shown(), 12.5, Theme.TextPrimary, FontWeights.SemiBold, font: Theme.Number);
            (percent.Width, percent.TextAlignment) = (40, TextAlignment.Right);
            left.Opacity = percent.Opacity = Origin.Opacity(tightest, entry, now);
            value = Origin.Dim(UI.H(8, left, percent), entry);
        }
        else if (snapshot?.Balances.FirstOrDefault() is { } balance) value = UI.Text(balance.Value.Text, 12.5, Theme.TextPrimary, FontWeights.SemiBold, font: Theme.Number);
        if (value is not null) value.VerticalAlignment = VerticalAlignment.Center;

        Button more = null!;
        more = UI.RoundButton(Icons.More, () => Actions(more, false), t("common.more"));
        var line = Source(source.BrandId, entry.Title, string.Join(" · ", new[] { snapshot?.Plan, source.Site?.Name.Text, source.Root }.OfType<string>()), detail,
            UI.H(10, s.Fetching ? UI.Icon(Icons.Refresh, 10, Theme.TextMuted) : null, value, more));
        line.Margin = new(12, 10, 12, 10);
        var row = new UserControl { Content = line, Background = Brushes.Transparent }; // Border 不会把名字告诉读屏软件
        AutomationProperties.SetName(row, t("settings.items.position", ("item", entry.Title)));
        row.MouseRightButtonUp += (_, e) => { e.Handled = true; Actions(row, true); };
        return (row, row);

        void Edit() => QuotaEditor.Open(this, state, source.Info, source);

        /// “•••”和右键里都是这几项。
        void Actions(FrameworkElement anchor, bool atPointer)
        {
            (string Title, Action Run)[] items =
            [
                (t("common.refresh"), () => _ = state.RefreshQuota(source.Id, true)), (t("common.edit"), Edit), (t("settings.refresh.interval") + " ›", () => Dispatcher.InvokeAsync(Interval)), // 等第一层收起再展开
                (t("common.remove"), () => Sheets.Confirm(this, t("quotaSources.page.removeTitle"), t(source.Info.Key is null ? "quotaSources.removeLocalDetail" : "quotaSources.removeKeyDetail"), t("quotaSources.removeAction", ("source", entry.Title)), () => state.Remove(source))),
            ];
            Controls.Drop(anchor, [.. items.Select(i => i.Title)], -1, i => items[i].Run(), 12, atPointer);

            void Interval()
            {
                var (values, titles) = Controls.MinuteChoices(t("quotaSources.followGeneral"));
                Controls.Drop(anchor, titles, values.IndexOf(source.RefreshMinutes), i => state.SetMinutes(source, values[i]), 12, atPointer);
            }
        }
    }

    // MARK: 添加订阅

    /// 打开添加页时，这台电脑上装了哪些读本机登录的工具。
    List<ProviderInfo> installed = [];

    Page AddPane()
    {
        var (view, box) = Controls.Search(query, t("quotaSources.add.search", ("count", ProviderInfo.All.Length)), t("quotaSources.clearSearch"));
        // 输入时只换下面的列表，输入框不动。
        box.TextChanged += (_, _) => { query = box.Text; scroll.ScrollToTop(); Scaled(() => Fill(Catalog())); };
        search = box;
        return new(t("quotaSources.add"), t("quotaSources.add.subtitle"), Catalog(), view, Back: UI.RoundButton(Icons.Back, () => Go(SettingsTarget.Of(SettingsPane.Subscriptions)), t("quotaSources.add.back")));
    }

    List<UIElement?> Catalog()
    {
        var added = state.Added.CountBy(e => e.Source.Provider).ToDictionary();
        var matches = ProviderInfo.All.Where(p => p.Matches(query)).ToList();
        if (matches.Count == 0)
        {
            var none = Wrap(UI.Text(t("quotaSources.noMatch", ("query", query.Trim())), 12, Theme.TextSecondary));
            (none.HorizontalAlignment, none.Margin) = (HorizontalAlignment.Center, new(0, 40, 0, 40));
            return [none];
        }
        UIElement Tiles(string title, string note, List<ProviderInfo> items, Func<ProviderInfo, string> detail) => UI.V(8, Heading(title, note), Adaptive([.. items.Select(p => Tile(p, detail(p), added.GetValueOrDefault(p.Id)))]));
        List<UIElement?> groups = [];
        var found = installed.Where(p => !added.ContainsKey(p.Id)).ToList();
        if (query.Trim().Length == 0 && found.Count > 0) groups.Add(Tiles(t("quotaSources.found"), t("quotaSources.found.note"), found, _ => t("quotaSources.found.installed")));
        foreach (var category in Enum.GetValues<ProviderCategory>())
        {
            var items = matches.Where(p => p.Category == category).ToList();
            var key = category switch { ProviderCategory.CodingTool => "codingTool", ProviderCategory.ChinaPlan => "chinaPlan", _ => "modelAPI" };
            if (items.Count > 0) groups.Add(Tiles(t("quotaSources.category." + key), t("quotaSources.category.count", ("count", items.Count)), items, p => t(p.Key is null ? "quotaSources.readsLocalLogin" : "quotaSources.needsKey")));
        }
        return groups;
    }

    /// 等宽的几列，每列至少 190，窗口越宽列越多。
    static WrapPanel Adaptive(List<FrameworkElement> items)
    {
        const double gap = 8;
        var panel = new WrapPanel { Margin = new(0, 0, -gap, -gap) };
        foreach (var item in items) { item.Margin = new(0, 0, gap, gap); panel.Children.Add(item); }
        panel.SizeChanged += (_, e) => { if (e.WidthChanged) panel.ItemWidth = Math.Floor(e.NewSize.Width / Math.Max(1, Math.Floor(e.NewSize.Width / (190 + gap)))); };
        return panel;
    }

    /// 一家厂商，整块可点。能读到什么、有哪些站点写在悬停提示里。
    FrameworkElement Tile(ProviderInfo p, string detail, int count)
    {
        // 已经添加的写在这里，右边的加号留着：还能再加一个账号。
        var note = UI.Text(count > 0 ? t("quotaSources.addedCount", ("count", count)) : detail, 10.5, count > 0 ? Theme.Emerald : Theme.TextSecondary, count > 0 ? FontWeights.Medium : null);
        var row = UI.Between(UI.Lead(8, UI.Badge(p.Brand, 24), UI.V(1, UI.Text(p.Name, 12.5, Theme.TextPrimary, FontWeights.Medium), note)), UI.Text("＋", 12, Theme.Cyan, FontWeights.SemiBold));
        var card = Card(row, 9);
        card.CornerRadius = new(9);
        var tip = string.Join("\n", [p.Summary, .. p.Regions.Select(r => r.Name.Text), .. count > 0 ? [t("quotaSources.addAnother")] : Array.Empty<string>()]);
        var button = UI.Button(card, () => QuotaEditor.Open(this, state, p, null), tip, slow: true);
        AutomationProperties.SetName(button, p.Name);
        return button;
    }
}
