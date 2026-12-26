using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using static PulseBar.I18n;

namespace PulseBar;

/// 面板内容：顶部、当前页、底部。数据变了就整页重搭，页面不大，几毫秒的事。
sealed class PopoverView : Border
{
    public enum Page { Quotas, Usage }

    /// 界面里的尺寸都照 macOS 版写，再整体缩放。
    public void SetZoom(double zoom, double dpi)
    {
        (UI.Zoom, UI.Dpi) = (zoom, dpi);
        LayoutTransform = new ScaleTransform(zoom, zoom);
    }

    readonly AppState state;
    readonly ScrollViewer scroll = UI.Scroll(new Border());
    public Page Current { get; private set; }
    public string? Detail { get; private set; }
    public UsageView Usage { get; }
    /// 只在刚打开时播放圆环动画，数据刷新时不重播。
    public bool Animate { get; set; }
    /// 固定后鼠标移开也不收回。
    public bool Pinned { get; set { if (field == value) return; field = value; PinChanged?.Invoke(); } }
    public event Action? PinChanged;
    /// 在顶栏空白处按下，用来拖动面板。
    public event Action? HeaderPressed;
    /// 打开配置窗口；不指定时停在上次那页，指定来源时直接编辑它。
    public Action<SettingsPane?, string?> SettingsRequested { get; set; } = (_, _) => { };
    public void OpenSettings(SettingsPane? pane, string? edit = null) => SettingsRequested(pane, edit);
    /// 把用量页最近几天的内容存成文件。
    public Action<int> ExportRequested { get; set; } = _ => { };
    /// 详情页卡片里的选择，换来源时重置。
    public DetailChoices Choices { get; private set; } = new();
    DateTime shownAt;
    /// 打开这一页多久了，流光据此接着放或停下。
    public TimeSpan Elapsed => DateTime.UtcNow - shownAt;
    /// 截图用：不限高度，展开全部内容。
    public bool FullHeight { get; init; }

    public PopoverView(AppState state)
    {
        this.state = state;
        Usage = new(state, this);
        Width = DockLayout.PanelWidth;
        TextOptions.SetTextHintingMode(this, TextHintingMode.Fixed);
        UseLayoutRounding = true;
        Tips = new(this);
    }

    public HoverTips Tips { get; }

    public void Show(Page page, string? detail = null)
    {
        if (detail != Detail) Choices = new();
        (Current, Detail, Animate, shownAt) = (page, detail, true, DateTime.UtcNow);
        scroll.ScrollToTop();
        Render();
    }

    public void Clear() { Child = null; scroll.Content = null; }

    public void Render()
    {
        FrameworkElement body = Current switch
        {
            Page.Usage => Usage.Build(),
            _ => QuotasView.Build(state, this),
        };
        Animate = false;
        body.Margin = new(14, 12, 14, 12);
        var hasError = state.Error is not null;
        var root = new Grid();
        foreach (var height in new[] { GridLength.Auto, GridLength.Auto, FullHeight ? GridLength.Auto : new(1, GridUnitType.Star), GridLength.Auto }) root.RowDefinitions.Add(new() { Height = height });
        void Add(UIElement e, int row) { Grid.SetRow(e, row); root.Children.Add(e); }
        var entry = Current == Page.Quotas ? state.Entries.FirstOrDefault(e => e.Source.Id == Detail) : null;
        var header = Lined(entry is not null ? DetailHeader(entry) : Header(), bottom: true);
        header.Background = Brushes.Transparent; // 空白处也能按住拖动
        header.MouseLeftButtonDown += (_, _) => HeaderPressed?.Invoke();
        Add(header, 0);
        if (hasError) Add(ErrorBanner(), 1);
        if (FullHeight) Add(body, 2);
        else
        {
            if (scroll.Parent is Grid old) old.Children.Remove(scroll);
            scroll.Content = body;
            Add(scroll, 2);
        }
        Add(Lined(entry is not null ? DetailFooter(entry) : state.Updates.Available is { } version ? UI.V(0, UpdateBar(version), Footer()) : Footer(), bottom: false), 3);

        var accent = state.Entries.FirstOrDefault(e => e.State.Snapshot?.Tightest is not null) is { } first ? Theme.Brand(first.Source.BrandId) : Theme.Cyan;
        var glow = new RadialGradientBrush(Theme.Fade(accent, 0.14), Theme.Fade(accent, 0)) { MappingMode = BrushMappingMode.Absolute, Center = new(0, 0), GradientOrigin = new(0, 0), RadiusX = 260, RadiusY = 260 };
        Background = Theme.Vertical(Theme.CanvasTop, Theme.CanvasBottom);
        Child = new Border { Background = glow, Child = root };
    }

    static Border Lined(UIElement child, bool bottom) => new() { Child = child, BorderBrush = Theme.Hairline.Brush(), BorderThickness = bottom ? new(0, 0, 0, 1) : new(0, 1, 0, 0) };

    Button PinButton() => UI.RoundButton(Pinned ? Icons.Pinned : Icons.Pin, () => { Pinned = !Pinned; Render(); }, t(Pinned ? "win.unpin" : "win.pin"), Pinned);

    static FrameworkElement Bar(UIElement left, UIElement right)
    {
        var bar = UI.Between(left, right);
        bar.Margin = new(14, 12, 14, 10);
        return bar;
    }

    FrameworkElement DetailHeader(QuotaEntry entry)
    {
        var all = state.Entries;
        var snapshot = entry.State.Snapshot;
        var account = snapshot?.Account is { } name ? UI.Text(name, 9.5, Theme.TextMuted) : null;
        if (account is not null) { account.MaxWidth = 190; HoverTips.Set(account, account.Text); } // 太长时截短，鼠标停上去看全
        return Bar(UI.H(8, UI.RoundButton(Icons.Back, () => Show(Page.Quotas), t("quota.back")), UI.Badge(entry.Source.BrandId, 22),
                UI.V(0, UI.H(5, UI.Text(entry.Source.Title, 13, Theme.TextPrimary, FontWeights.Bold), snapshot?.Plan is { } plan ? UI.Tag(plan) : null),
                    entry.Source.Site is { } site ? UI.Text(site.Name.Text, 9.5, Theme.TextMuted) : null,
                    entry.Merged is { } merged && entry.NeedsOrigin(all) ? Origin.Line(entry, merged, Elapsed) : null, account)),
            UI.H(6, GroupMenu(entry, all), all.Count < 2 ? null : UI.Text($"{all.FindIndex(e => e.Source.Id == Detail) + 1}/{all.Count}", 9.5, Theme.TextMuted, mono: true),
                all.Count < 2 ? null : UI.RoundButton(Icons.Previous, () => Step(-1), t("quota.previous")), all.Count < 2 ? null : UI.RoundButton(Icons.Next, () => Step(1), t("quota.next")), PinButton()));
    }

    /// 自动归卡认不出或认错时，手动合并、拆开。
    Button? GroupMenu(QuotaEntry entry, List<QuotaEntry> all)
    {
        if (entry.Merged is not { } merged) return null;
        List<(string Title, Action Run)> items = [.. all.Where(e => e.Id != entry.Id && e.Source.Provider == entry.Source.Provider)
            .Select(e => (t("quota.mergeWith", ("source", $"{e.Source.Title} · {string.Join(t("common.listSeparator"), e.Merged!.Devices.Select(d => d.Title))}")), (Action)(() => state.Group(entry, e))))];
        if (merged.Members.Count > 1) items.Add((t("quota.split"), () => state.Group(entry, null)));
        if (state.IsGrouped(entry)) items.Add((t("quota.autoGroup"), () => state.Ungroup(entry)));
        if (items.Count == 0) return null;
        Button menu = null!;
        return menu = UI.RoundButton(Icons.More, () => Controls.Drop(menu, [.. items.Select(i => i.Title)], -1, i => items[i].Run(), 11), t("quota.group"));
    }

    FrameworkElement DetailFooter(QuotaEntry entry)
    {
        var now = DateTimeOffset.Now;
        var updated = UI.Ago(entry.State.Snapshot?.FetchedAt, now);
        // 只在别的电脑上、又还没读到过额度的卡片，也不归本机刷新。
        var device = entry.Merged?.ResultDevice ?? (entry.IsRemote ? entry.Merged!.Devices[0] : null);
        var source = UI.Text(device is null ? t("quota.footer", ("updated", updated), ("count", state.MinutesOf(entry.Source))) : t("quota.footerDevice", ("updated", updated), ("device", device.Title)), 9.5, Theme.TextMuted);
        var wait = UI.Until(entry.State.RetryAt, now);
        var refresh = UI.Button(UI.H(4, UI.Icon(Icons.Refresh, 10, Theme.TextSecondary), UI.Text(wait is null ? t("common.refresh") : t("quota.refreshIn", ("duration", wait)), 10, Theme.TextSecondary, FontWeights.Medium)),
            () => _ = state.RefreshQuota(entry.Id, true), t(wait is null ? "quota.refreshNow" : "quota.refreshLocked"));
        refresh.IsEnabled = wait is null && !entry.State.Fetching;
        var footer = UI.Between(source, entry.IsRemote ? new Border() : refresh);
        footer.Margin = new(14, 10, 14, 10);
        return footer;
    }

    FrameworkElement Header()
    {
        var pulse = UI.Icon(Icons.Pulse, 13, Theme.Cyan);
        pulse.HorizontalAlignment = HorizontalAlignment.Center;
        var logo = new Border
        {
            Width = 22, Height = 22, CornerRadius = new(6), Child = pulse, BorderBrush = Theme.Fade(Theme.Cyan, 0.45).Brush(), BorderThickness = new(0.75),
            Background = Theme.Gradient(Theme.Fade(Theme.Cyan, 0.28), Theme.Fade(Theme.Indigo, 0.22), new(0, 0), new(1, 1)),
        };
        var busy = state.Refreshing || state.Scan is not null;
        var left = UI.H(6, logo, UI.H(1.4, [.. "PULSEBAR".Select(c => UI.Text(c.ToString(), 12, Theme.TextPrimary, FontWeights.Bold, mono: true))]), UI.Dot(busy ? Theme.Amber : Theme.Emerald));
        var today = UI.Box(UI.H(4, UI.Text(t("popover.today"), 8.5, Theme.TextMuted, FontWeights.Bold, mono: true),
            UI.Text(state.StripUsage.IsEmpty ? "—" : Metric.Cost(state.StripUsage.Totals(1)), 11.5, Theme.Emerald, FontWeights.Bold, font: Theme.Number)),
            Theme.Fade(Theme.Emerald, 0.10), new(7, 3, 7, 3), 10, Theme.Fade(Theme.Emerald, 0.26));
        today.VerticalAlignment = VerticalAlignment.Center;
        var right = UI.H(8, today, UI.RoundButton(Icons.Refresh, () => state.Refresh(true), t("popover.refresh")), PinButton(), UI.RoundButton(Icons.Settings, () => OpenSettings(null), t("popover.settings")));
        var tabs = UI.Segmented([(t("popover.tab.quotas"), Icons.Gauge), (t("popover.tab.usage"), Icons.Bars)], Current == Page.Usage ? 1 : 0,
            i => Show(i == 0 ? Page.Quotas : Page.Usage));
        var header = UI.V(10, UI.Between(left, right), tabs);
        header.Margin = new(14, 12, 14, 10);
        return header;
    }

    FrameworkElement ErrorBanner()
    {
        var text = UI.Text(state.Error!.Text, 10.5, Theme.TextSecondary);
        text.TextWrapping = TextWrapping.Wrap;
        return UI.Box(text, Theme.Fade(Theme.Amber, 0.09), new(14, 7, 14, 7), 0);
    }

    /// 有新版本时多出来的一行：点了才下载、安装并重启。
    FrameworkElement UpdateBar(AppVersion version)
    {
        var (updates, failure) = (state.Updates, state.Updates.InstallFailure);
        var text = UI.Text(updates.ProgressText ?? (failure is null ? t("popover.update", ("version", version.Text)) : t("popover.updateFailed", ("reason", failure.Text))), 10.5, Theme.TextSecondary);
        text.TextWrapping = TextWrapping.Wrap;
        var icon = failure is null ? UI.Icon(Icons.Download, 10.5, Theme.Cyan) : UI.Icon(Icons.Warning, 10.5, Theme.Amber);
        return UI.Box(UI.Between(UI.Lead(7, icon, text), Controls.Update(updates), 10), Theme.Fade(Theme.Cyan, 0.09), new(14, 7, 14, 7), 0);
    }

    FrameworkElement Footer()
    {
        TextBlock Label(string s, Color c) => UI.Text(s, 9.5, c, FontWeights.SemiBold, mono: true);
        var left = UI.H(5, Label(t("popover.active", ("count", state.Entries.Count)), Theme.TextSecondary), Label("·", Theme.TextMuted),
            Label(state.LastUpdated is { } at && !state.Demo ? t("popover.synced", ("time", at.Wall().ToString("HH:mm:ss"))) : "PULSEBAR", Theme.TextMuted));
        var quit = UI.Button(UI.Box(UI.H(3, UI.Icon(Icons.Power, 9.5, Theme.TextSecondary), UI.Text(t("popover.quit"), 10, Theme.TextSecondary, FontWeights.Medium)),
            Theme.Ink(0.045), new(7, 2.5, 7, 2.5), 10, Theme.Hairline), () => Application.Current.Shutdown(), t("popover.quit"), slow: true);
        var footer = UI.Between(left, quit);
        footer.Margin = new(14, 8, 14, 8);
        return footer;
    }

    /// 详情页的 ←/→/Esc。返回 false 表示没处理。
    public bool HandleKey(Key key)
    {
        if (key == Key.Escape && Detail is not null) { Show(Page.Quotas); return true; }
        if (Detail is null || key is not (Key.Left or Key.Right)) return false;
        Step(key == Key.Left ? -1 : 1);
        return true;
    }

    public void Step(int delta)
    {
        var entries = state.Entries;
        var index = entries.FindIndex(e => e.Source.Id == Detail);
        if (index >= 0) Show(Page.Quotas, entries[(index + delta + entries.Count) % entries.Count].Source.Id);
    }
}
