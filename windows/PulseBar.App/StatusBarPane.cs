using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using static PulseBar.I18n;

namespace PulseBar;

/// 设置 → 贴边（macOS 版的“状态栏”）：收起时显示信息条还是细条、信息条显示哪些内容、额度圆环。
sealed partial class SettingsWindow
{
    Page StatusBarPane()
    {
        var s = state.Strip;
        void Save(Action change) { change(); state.SaveStrip(); }
        preview = new() { Child = Preview() };
        var bar = UI.Box(UI.Lead(12, UI.Text(t("settings.preview.title"), 11, Color.FromRgb(0x7C, 0x86, 0x9A)), preview), Color.FromRgb(0x0A, 0x0B, 0x0F), new(12, 0, 12, 0), 9, Theme.Hairline);
        bar.Height = 38;
        List<UIElement?> groups = [Group(null, Row(t("win.edge.title"), t(s.Thin ? "win.edge.thinDetail" : "win.edge.stripDetail"), Pick([t("win.edge.strip"), t("win.edge.thin")], s.Thin ? 1 : 0, 74, i => Save(() => s.Thin = i == 1))))];
        if (!s.Thin)
        {
            groups.Add(UI.V(8, Heading(t("settings.items.title"), t("settings.items.hint")), Items()));
            if (s.Shows(StripKind.Quota))
            {
                var total = state.Carousel.Eligible.Count;
                groups.Add(Group(t("settings.rings.group"),
                    Row(t("settings.rings.count"), t("settings.rings.countDetail"), Pick(StripSettings.Counts.Select(c => $"{c}"), Array.IndexOf(StripSettings.Counts, s.Count), 28, i => Save(() => s.Count = StripSettings.Counts[i]))),
                    Row(t("settings.rings.rotate"), total > s.Count ? t("settings.rings.rotateDetail", ("total", total), ("count", s.Count)) : t("settings.rings.rotateNotNeeded", ("total", total)),
                        UI.Switch(t("settings.rings.rotate"), s.Rotates, () => Save(() => s.Rotates = !s.Rotates))),
                    s.Rotates ? Row(t("settings.rings.interval"), t("settings.rings.intervalDetail"), Pick(StripSettings.Intervals.Select(c => t("settings.rings.seconds", ("count", c))), Array.IndexOf(StripSettings.Intervals, s.Seconds), 50, i => Save(() => s.Seconds = StripSettings.Intervals[i]))) : null));
            }
        }
        if (state.IsSyncing)
            groups.Add(Group(t("settings.statusBar.computers"), Row(t("devices.statusBar"), t("devices.statusBarDetail"), UI.Switch(t("devices.statusBar"), state.StripLocalOnly, () => state.StripLocalOnly = !state.StripLocalOnly))));
        return new(TitleOf(SettingsPane.StatusBar), t("settings.statusBar.subtitle"), groups, bar);
    }

    FrameworkElement Preview()
    {
        FrameworkElement content = state.Strip.Thin ? EdgeTab.Cells([.. state.LiveEntries.Select(e => e.State.Snapshot?.Tightest)], Side.Top) : Strip.Build(state, wide: true);
        // 放不下时缩小，不截断。
        return new Viewbox { Child = content, StretchDirection = StretchDirection.DownOnly, MaxHeight = 24, HorizontalAlignment = HorizontalAlignment.Right, VerticalAlignment = VerticalAlignment.Center };
    }

    /// 按住左侧把手上下拖来排序；把手也能用键盘 ↑↓ 或右键菜单。
    Border Items()
    {
        var s = state.Strip;
        void Move(int from, int to)
        {
            var item = s.Items[from];
            s.Items.RemoveAt(from);
            s.Items.Insert(to, item);
            state.SaveStrip();
        }
        List<(FrameworkElement, UserControl)> rows = [];
        for (var i = 0; i < s.Items.Count; i++)
        {
            var (index, item) = (i, s.Items[i]);
            var title = Strip.Title(item.Kind);
            var grip = new UserControl
            {
                Width = 30, Height = 44, Background = Brushes.Transparent, Cursor = Cursors.SizeNS,
                Content = new System.Windows.Shapes.Path { Data = Geometry.Parse("M0,0 L12,0 M0,4 L12,4 M0,8 L12,8"), Stroke = Theme.TextMuted.Brush(), StrokeThickness = 1.4, HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center },
            };
            HoverTips.Set(grip, t("settings.items.hint"));
            AutomationProperties.SetName(grip, t("settings.items.position", ("item", title)));
            var value = item.Kind == StripKind.Quota
                ? t(state.Carousel.Rotating ? "settings.items.shownRotating" : "settings.items.shown", ("count", Math.Min(s.Count, state.Carousel.Eligible.Count))) : Strip.Value(state.StripUsage, item.Kind);
            UIElement current = item.Kind == StripKind.Quota && state.Carousel.Eligible.Count == 0 ? Controls.Push(t("quotaSources.add"), () => Go(SettingsTarget.AddSubscription)) : UI.Text(value, 12, Theme.TextSecondary, FontWeights.Medium);
            var line = UI.Between(UI.H(4, grip, UI.Text(title, 13, Theme.TextPrimary)), UI.H(12, current, UI.Switch(title, item.On, () => { s.Items[index] = item with { On = !item.On }; state.SaveStrip(); })));
            (line.Margin, line.Opacity) = (new(4, 0, 12, 0), item.On ? 1 : 0.6);
            line.ContextMenu = new() { Items = { MenuItem("settings.items.moveUp", () => Move(index, index - 1), index > 0), MenuItem("settings.items.moveDown", () => Move(index, index + 1), index < s.Items.Count - 1) } };
            rows.Add((line, grip));
        }
        return Reorderable(rows, Move);
    }

    static MenuItem MenuItem(string key, Action action, bool enabled)
    {
        var item = new MenuItem { Header = t(key), IsEnabled = enabled };
        item.Click += (_, _) => action();
        return item;
    }
}
