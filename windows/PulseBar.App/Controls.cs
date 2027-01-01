using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Markup;
using System.Windows.Media;
using System.Windows.Media.Animation;

namespace PulseBar;

/// 配置窗口和卡片里用的输入控件，颜色跟着主题走。
static class Controls
{
    static readonly ControlTemplate field = (ControlTemplate)XamlReader.Parse("""
        <ControlTemplate xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml" TargetType="Control">
          <Border Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1" CornerRadius="6">
            <ScrollViewer x:Name="PART_ContentHost" VerticalAlignment="Center"/>
          </Border>
        </ControlTemplate>
        """);

    static T Style<T>(T box, string name) where T : Control
    {
        (box.Template, box.Background, box.BorderBrush, box.Foreground) = (field, Theme.Well(0.3).Brush(), Theme.Ink(0.16).Brush(), Theme.TextPrimary.Brush());
        (box.Padding, box.Height, box.FontSize, box.FontFamily) = (new(7, 0, 7, 0), 28, UI.Snap(12), Theme.Sans);
        box.GotKeyboardFocus += (_, _) => box.BorderBrush = Theme.Cyan.Brush();
        box.LostKeyboardFocus += (_, _) => box.BorderBrush = Theme.Ink(0.16).Brush();
        AutomationProperties.SetName(box, name);
        return box;
    }

    /// `hint` 在没填时显示。返回放进界面的外框和输入框本身。
    public static (FrameworkElement View, TextBox Box) Text(string name, string value, string hint)
    {
        var box = Style(new TextBox { Text = value, CaretBrush = Theme.TextPrimary.Brush() }, name);
        var ghost = Ghost(hint);
        void Update() => ghost.Visibility = box.Text.Length == 0 ? Visibility.Visible : Visibility.Collapsed;
        box.TextChanged += (_, _) => Update();
        Update();
        return (new Grid { Children = { box, ghost } }, box);
    }

    /// 左边带放大镜的搜索框，有内容时右边出现清空按钮。
    public static (FrameworkElement View, TextBox Box) Search(string value, string hint, string clear)
    {
        var (view, box) = Text(hint, value, hint);
        (box.Height, box.Padding) = (30, new(25, 0, 25, 0));
        var grid = (Grid)view;
        ((FrameworkElement)grid.Children[1]).Margin = new(28, 0, 28, 0);
        var icon = UI.Icon(Icons.Search, 11.5, Theme.TextMuted);
        (icon.HorizontalAlignment, icon.Margin, icon.IsHitTestVisible) = (HorizontalAlignment.Left, new(10, 0, 0, 0), false);
        var button = UI.RoundButton(Icons.Clear, () => { box.Clear(); box.Focus(); }, clear);
        (button.HorizontalAlignment, button.VerticalAlignment, button.Margin) = (HorizontalAlignment.Right, VerticalAlignment.Center, new(0, 0, 4, 0));
        void Update() => button.Visibility = box.Text.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
        box.TextChanged += (_, _) => Update();
        Update();
        grid.Children.Add(icon);
        grid.Children.Add(button);
        return (view, box);
    }

    public static (FrameworkElement View, PasswordBox Box) Secret(string name, string hint)
    {
        var box = Style(new PasswordBox { CaretBrush = Theme.TextPrimary.Brush() }, name);
        var ghost = Ghost(hint);
        box.PasswordChanged += (_, _) => ghost.Visibility = box.Password.Length == 0 ? Visibility.Visible : Visibility.Collapsed;
        return (new Grid { Children = { box, ghost } }, box);
    }

    static TextBlock Ghost(string hint)
    {
        var text = UI.Text(hint, 12, Theme.TextMuted);
        (text.Margin, text.IsHitTestVisible) = (new(10, 0, 10, 0), false);
        return text;
    }

    /// 方框打勾或圆圈选中的一行。
    public static Button Choice(UIElement label, bool on, bool round, Action click, string name)
    {
        var mark = new Border
        {
            Width = 15, Height = 15, CornerRadius = new(round ? 7.5 : 4), BorderThickness = new(1), BorderBrush = (on ? Theme.Cyan : Theme.Ink(0.3)).Brush(), Background = (on ? Theme.Cyan : Colors.Transparent).Brush(), VerticalAlignment = VerticalAlignment.Center,
            Child = !on ? null : round ? new System.Windows.Shapes.Ellipse { Width = 5, Height = 5, Fill = Theme.CardFill.Brush() }
                : new System.Windows.Shapes.Path { Data = Geometry.Parse("M3,6.5 L5.5,9 L10,3.8"), Stroke = Theme.CardFill.Brush(), StrokeThickness = 1.6 },
        };
        var button = UI.Button(UI.H(8, mark, label), click);
        AutomationProperties.SetName(button, name);
        AutomationProperties.SetItemStatus(button, on ? "✓" : "");
        button.HorizontalAlignment = HorizontalAlignment.Left;
        return button;
    }

    /// 显示当前项，点开列出全部；`drop` 不为空时由它来列。
    public static Button Menu(IReadOnlyList<string> items, int selected, Action<int> select, string name, double size = 12, Action? drop = null)
    {
        var small = size < 11;
        var arrow = UI.Icon(Icons.Down, small ? 7 : 8, Theme.TextMuted);
        var button = UI.Button(UI.Box(UI.H(small ? 5 : 8, UI.Text(selected >= 0 && selected < items.Count ? items[selected] : "", size, Theme.TextPrimary, FontWeights.Medium), arrow),
            Theme.Ink(small ? 0.05 : 0.08), small ? new(8, 1.5, 7, 2.5) : new(10, 3.5, 9, 4.5), small ? 9 : 6, Theme.Hairline), () => { }, name);
        AutomationProperties.SetItemStatus(button, items.ElementAtOrDefault(selected) ?? "");
        (button.VerticalAlignment, button.HorizontalAlignment) = (VerticalAlignment.Center, HorizontalAlignment.Left);
        button.Click += (_, _) => { if (drop is null) Drop(button, items, selected, select, size); else drop(); };
        return button;
    }

    static readonly string[] commonZones =
    [
        "Asia/Shanghai", "Asia/Tokyo", "Asia/Seoul", "Asia/Singapore",
        "America/Los_Angeles", "America/New_York",
        "Europe/London", "Europe/Berlin", "Europe/Paris",
        "Australia/Sydney",
    ];

    /// 统计时区：跟随系统、UTC、常用城市优先，全部四百多个 IANA 时区收进“全部地区”。
    public static Button TimeZones(string? selected, Action<string?> select, string name)
    {
        var now = DateTimeOffset.Now;
        string CommonTitle(string id) => $"{id[(id.LastIndexOf('/') + 1)..].Replace('_', ' ')} · {PulseBar.TimeZones.Offset(id, now)}";
        string Title(string id) => id == "UTC" ? id : commonZones.Contains(id) ? CommonTitle(id) : $"{id.Replace('_', ' ')} · {PulseBar.TimeZones.Offset(id, now)}";
        var system = I18n.t("settings.timeZone.automatic", ("zone", Title(PulseBar.TimeZones.System)));
        List<string> common = [.. commonZones.Where(id => PulseBar.TimeZones.All.Contains(id))];
        var regions = PulseBar.TimeZones.All.GroupBy(id => id.Split('/')[0]).ToList();
        List<string> items = [system, "UTC", .. common.Select(CommonTitle), I18n.t("settings.timeZone.allRegions") + " ›"];
        var current = selected is null ? 0 : selected == "UTC" ? 1 : common.IndexOf(selected) is >= 0 and var at ? at + 2 : items.Count - 1;
        Button button = null!;
        void Region(int index)
        {
            var region = regions[index];
            List<string> zones = [.. region];
            Drop(button, [.. zones.Select(id => $"{id[(region.Key.Length + 1)..].Replace('_', ' ')} · {PulseBar.TimeZones.Offset(id, now)}")], selected is null ? -1 : zones.IndexOf(selected), i => select(zones[i]), 12);
        }
        void AllRegions()
        {
            var regionIndex = selected is null ? -1 : regions.FindIndex(r => r.Contains(selected));
            Drop(button, [.. regions.Select(r => r.Key + " ›")], regionIndex, i => button.Dispatcher.InvokeAsync(() => Region(i)), 12);
        }
        button = Menu([.. items, selected is null ? system : Title(selected)], items.Count, _ => { }, name, drop: () => Drop(button, items, current, i =>
        {
            if (i < 2) select(i == 0 ? null : "UTC");
            else if (i < 2 + common.Count) select(common[i - 2]);
            else button.Dispatcher.InvokeAsync(AllRegions); // 等第一层收起再展开
        }, 12));
        return button;
    }

    /// 在按钮下面列出各项，`atPointer` 时在鼠标的位置（右键菜单）；`selected` 小于 0 时不留打勾的位置；可以选好几项的用 `on` 说明哪些已选。
    public static void Drop(FrameworkElement button, IReadOnlyList<string> items, int selected, Action<int> select, double size, bool atPointer = false, Func<int, bool>? on = null)
    {
        var popup = new Popup { PlacementTarget = button, Placement = atPointer ? PlacementMode.MousePoint : PlacementMode.Bottom, StaysOpen = false, AllowsTransparency = true, VerticalOffset = atPointer ? 0 : 3 };
        var rows = items.Select((item, i) =>
        {
            var ticked = on?.Invoke(i) ?? i == selected;
            var row = UI.Button(UI.Box(UI.H(7, selected < 0 && on is null ? null : new Border { Width = 10, Child = ticked ? UI.Text("✓", size, Theme.Cyan, FontWeights.Bold) : null }, UI.Text(item, size, Theme.TextPrimary, ticked ? FontWeights.SemiBold : null)),
                ticked ? Theme.Ink(0.06) : Colors.Transparent, new(7, 3.5, 12, 4.5), 5), () => { popup.IsOpen = false; select(i); });
            AutomationProperties.SetName(row, item);
            if (on is not null) AutomationProperties.SetItemStatus(row, ticked ? "✓" : "");
            return (UIElement)row;
        }).ToArray();
        var list = UI.Scroll(UI.V(1, rows));
        list.MaxHeight = 330;
        var card = UI.Box(list, Theme.CardElevated, new(4), 9, Theme.Ink(0.18), 1);
        (card.MinWidth, card.Margin) = (atPointer ? 0 : button.ActualWidth, new(0, 0, 6, 6));
        card.PreviewKeyDown += (_, e) =>
        {
            if (e.Key == Key.Escape) (popup.IsOpen, e.Handled) = (false, true);
            else if (e.Key is Key.Up or Key.Down) { (Keyboard.FocusedElement as UIElement)?.MoveFocus(new(e.Key == Key.Down ? FocusNavigationDirection.Next : FocusNavigationDirection.Previous)); e.Handled = true; }
        };
        KeyboardNavigation.SetTabNavigation(card, KeyboardNavigationMode.Cycle);
        popup.Child = card;
        popup.IsOpen = true;
        if (rows.Length > 0) ((UIElement)rows[Math.Clamp(selected, 0, rows.Length - 1)]).Focus();
    }

    /// 刷新间隔。`follow` 不为空时第一项是“跟随通用”，对应 null。
    public static Button Minutes(int? value, Action<int?> select, string name, string? follow = null, double size = 12)
    {
        var (values, titles) = MinuteChoices(follow);
        return Menu(titles, values.IndexOf(value), i => select(values[i]), name, size);
    }

    public static (List<int?> Values, List<string> Titles) MinuteChoices(string? follow)
    {
        List<int?> values = [.. follow is null ? Array.Empty<int?>() : [null], .. Enumerable.Range(AppState.MinMinutes, AppState.MaxMinutes).Select(m => (int?)m)];
        return (values, [.. values.Select(c => c is { } m ? I18n.t("common.everyMinutes", ("count", m)) : follow!)]);
    }

    public static Button Push(string title, Action action, bool primary = false)
    {
        var fill = primary ? Theme.Fade(Theme.Cyan, Theme.Dark ? 0.28 : 0.16) : Theme.Ink(0.10);
        var button = UI.Button(UI.Box(UI.Text(title, 12, Theme.TextPrimary, primary ? FontWeights.SemiBold : FontWeights.Medium), fill, new(11, 3.5, 11, 4.5), 6, primary ? Theme.Fade(Theme.Cyan, 0.55) : Theme.Ink(0.12)), action);
        AutomationProperties.SetName(button, title);
        button.VerticalAlignment = VerticalAlignment.Center;
        button.IsEnabledChanged += (_, _) => button.Opacity = button.IsEnabled ? 1 : 0.4;
        return button;
    }

    /// 面板底部和设置里共用。
    public static Button Update(AppUpdater updates)
    {
        var button = Push(I18n.t(updates.InstallFailure is null ? "popover.update.install" : "popover.update.retry"), () => _ = updates.Install(DateTimeOffset.Now), primary: true);
        button.IsEnabled = updates.Phase == UpdatePhase.Idle;
        return button;
    }

    /// 三项指标里的一格：标题、数值、说明。说明放不下时换行。
    /// `arrow` 在标题右边；`badge` 跟在数值后面，放不下时数值缩小，仍和旁边两格一样高。
    public static Border Kpi(string title, string value, string note, Color tint, FrameworkElement? arrow = null, FrameworkElement? badge = null)
    {
        var detail = UI.Text(note, 8.5, tint, FontWeights.Medium);
        detail.TextWrapping = TextWrapping.Wrap;
        FrameworkElement heading = UI.Text(title, 9, Theme.TextMuted, FontWeights.SemiBold), number = UI.Text(value, 15, Theme.TextPrimary, FontWeights.Bold, font: Theme.Number);
        if (arrow is not null) heading = UI.Between(heading, arrow, 2);
        if (badge is not null)
        {
            number.Measure(new(double.PositiveInfinity, double.PositiveInfinity));
            var height = number.DesiredSize.Height;
            DockPanel.SetDock(badge, Dock.Right);
            badge.Margin = new(5, 0, 0, 0);
            number = new DockPanel { Height = height, HorizontalAlignment = HorizontalAlignment.Left, Children = { badge, new Viewbox { Child = number, StretchDirection = StretchDirection.DownOnly } } };
        }
        return UI.Box(UI.V(1, heading, number, detail), Theme.Well(0.26), new(8, 5, 6, 6), 8.5, Theme.Hairline);
    }
}

/// 重置卡上流动的光。每次打开面板只流动一小会儿，之后停住：固定着不关时不会一直占 CPU。
static class Glow
{
    static readonly TimeSpan length = TimeSpan.FromSeconds(20);
    static readonly Color[] colors = [Color.FromRgb(255, 55, 95), Color.FromRgb(191, 90, 242), Color.FromRgb(10, 132, 255), Color.FromRgb(100, 210, 255), Color.FromRgb(102, 212, 207), Color.FromRgb(255, 55, 95)];

    /// `elapsed` 是面板打开了多久：中途重搭界面时接着原来的位置流动。
    static void Run(DependencyObject target, DependencyProperty property, double from, double to, double seconds, double hold, TimeSpan elapsed)
    {
        if (elapsed >= length || !SystemParameters.ClientAreaAnimation) return;
        var move = new DoubleAnimationUsingKeyFrames { Duration = TimeSpan.FromSeconds(seconds + hold), RepeatBehavior = new(length), BeginTime = -elapsed, FillBehavior = FillBehavior.Stop };
        move.KeyFrames.Add(new LinearDoubleKeyFrame(from, TimeSpan.Zero));
        move.KeyFrames.Add(new LinearDoubleKeyFrame(to, TimeSpan.FromSeconds(seconds)));
        Timeline.SetDesiredFrameRate(move, 20);
        ((Animatable)target).BeginAnimation(property, move);
    }

    static LinearGradientBrush Spectrum(double opacity) => new(new GradientStopCollection(colors.Select((c, i) => new GradientStop(c, i / (double)(colors.Length - 1)))), 0) { Opacity = opacity, SpreadMethod = GradientSpreadMethod.Repeat };

    /// 缓慢横移的彩光。
    public static Brush Flow(double opacity, TimeSpan elapsed)
    {
        var (brush, move) = (Spectrum(opacity), new TranslateTransform());
        brush.RelativeTransform = move;
        Run(move, TranslateTransform.XProperty, 0, 1, 9, 0, elapsed);
        return brush;
    }

    /// 沿边框转的亮边。
    public static Brush Ring(double opacity, TimeSpan elapsed)
    {
        var (brush, turn) = (Spectrum(opacity), new RotateTransform(20, 0.5, 0.5));
        brush.RelativeTransform = turn;
        Run(turn, RotateTransform.AngleProperty, 20, 380, 6, 0, elapsed);
        return brush;
    }

    /// 每 5 秒斜扫过一次的高光，平时停在外面。
    public static Brush Sheen(TimeSpan elapsed)
    {
        var clear = Color.FromArgb(0, 255, 255, 255);
        var brush = new LinearGradientBrush([new(clear, 0.38), new(Color.FromArgb(86, 255, 255, 255), 0.5), new(clear, 0.62)], new Point(0, 0.3), new Point(1, 0.7));
        var move = new TranslateTransform(-1.2, 0);
        brush.RelativeTransform = move;
        Run(move, TranslateTransform.XProperty, -1.2, 1.2, 1.6, 3.4, elapsed);
        return brush;
    }
}
