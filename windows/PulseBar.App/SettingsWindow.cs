using System.IO;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Media.Imaging;
using static PulseBar.I18n;

namespace PulseBar;

/// 左侧的八页，前三页是数据，后五页是偏好。
enum SettingsPane { Subscriptions, LocalUsage, Devices, General, StatusBar, Alerts, Advanced, About }

/// 别处点进配置窗口时要去哪里。
readonly record struct SettingsTarget(SettingsPane? Pane, bool Adding = false, string? Editing = null)
{
    /// 上次看的那页。
    public static readonly SettingsTarget LastPane = new(null);
    public static SettingsTarget Of(SettingsPane pane) => new(pane);
    public static readonly SettingsTarget AddSubscription = new(SettingsPane.Subscriptions, Adding: true);
    /// 订阅页，并打开这个订阅的编辑框。
    public static SettingsTarget EditSubscription(string id) => new(SettingsPane.Subscriptions, Editing: id);
}

/// 独立的配置窗口，布局照 macOS 版：左边选页，右边是分组卡片，改动立即生效。
sealed partial class SettingsWindow : Window
{
    /// 一页：标题、一句说明、右上角操作，固定在标题下面的部分，和可滚动的内容。`Back`：从别的页进来的，标题左边有返回。
    sealed record Page(string Title, string? Subtitle, List<UIElement?> Groups, FrameworkElement? Pinned = null, FrameworkElement? Actions = null, FrameworkElement? Back = null);

    static SettingsWindow? current;
    readonly AppState state;
    readonly ScrollViewer scroll = UI.Scroll(new Border());
    /// 页面在下，弹框在上。页面重搭时弹框不动，正在输入的内容和光标都还在。
    readonly Grid page = new(), sheet = new();
    readonly Border card = new();
    object? sheetOwner;
    Msg? hotKeyHint;
    bool recording;
    SettingsPane pane;
    /// 订阅页里打开了添加页。
    bool adding;
    Border? preview;
    /// 拖动排序时先不重搭界面，否则手里的那行会消失。
    bool dragging;
    /// 添加页的搜索内容；换页就清空。
    string query = "";
    TextBox? search;
    /// 设备页的本机名称输入框：正在输入时不重搭页面，免得打断输入或把旧框的失焦事件当成保存。
    TextBox? deviceNameBox;
    /// 拖动、输入或鼠标按下期间跳过重搭，结束后再补一次。
    bool pendingRender;
    /// 刚进添加页，等输入框出现就能直接打字。
    bool focusSearch;

    public static void Open(AppState state, SettingsTarget target)
    {
        current ??= new(state);
        current.Go(target);
        if (current.WindowState == WindowState.Minimized) current.WindowState = WindowState.Normal;
        current.Show();
        current.Activate();
        if (target.Editing is { } id && state.Original(id) is { } source) QuotaEditor.Open(current, state, source.Info, source);
    }

    public SettingsWindow(AppState state)
    {
        this.state = state;
        var root = new Grid { Children = { page, sheet } };
        Content = root;
        _ = new HoverTips(root);
        sheet.Background = Color.FromArgb(0x8C, 0, 0, 0).Brush();
        sheet.Visibility = Visibility.Collapsed;
        sheet.Children.Add(card);
        (card.CornerRadius, card.Padding, card.BorderThickness, card.VerticalAlignment) = (new(12), new(20), new(1), VerticalAlignment.Center);
        card.Margin = new(0, 16, 0, 16);
        KeyboardNavigation.SetTabNavigation(sheet, KeyboardNavigationMode.Cycle);
        (Width, Height, MinWidth, MinHeight) = (756, 660, 690, 480);
        WindowStartupLocation = WindowStartupLocation.CenterScreen;
        UseLayoutRounding = true;
        TextOptions.SetTextHintingMode(this, TextHintingMode.Fixed);
        Icon = BitmapFrame.Create(new MemoryStream(Tray.Render(64, null, Colors.Transparent, true)));
        void Turned() { if (preview is not null) preview.Child = Preview(); }
        state.Changed += RequestRender;
        state.Carousel.Turned += Turned;
        SourceInitialized += (_, _) => Render();
        // 里面的图片排版时也会冒上来同名事件，只认窗口自己的；并且等这轮排版结束再重搭，否则会崩溃。
        DpiChanged += (_, e) => { if (e.OriginalSource == this) Dispatcher.InvokeAsync(RequestRender); };
        PreviewKeyDown += (_, e) =>
        {
            if (recording) { Record(e); return; }
            if (e.Key != Key.Escape || dragging) return;
            if (sheet.IsVisible) CloseSheet();
            else if (search is not null && query.Length > 0) search.Clear();
            else if (adding) Go(SettingsTarget.Of(SettingsPane.Subscriptions));
            else Close();
        };
        Deactivated += (_, _) => StopRecording();
        PreviewMouseLeftButtonUp += (_, _) => { if (pendingRender && !dragging && !EditingDeviceName) ScheduleRender(); };
        // 从系统设置回来时重新看一眼：登录项和通知权限都可能改过。没变就不重搭，免得打断正在按下的按钮。
        Activated += (_, _) => { if (state.Login.Refresh() | state.Alerts.UpdatePermission()) Render(); _ = state.CheckFirewall(); };
        Closed += async (_, _) =>
        {
            StopRecording();
            state.Changed -= RequestRender;
            state.Carousel.Turned -= Turned;
            sheetOwner = null; // 正在验证的，结果回来也不再添加
            if (current == this) current = null;
            await Task.Delay(3000);
            DockController.Trim();
        };
    }

    public void Go(SettingsTarget target, string find = "")
    {
        if (target.Pane is not { } to) return;
        StopRecording();
        if (sheet.Visibility == Visibility.Visible) CloseSheet(); // 别处跳过来时，留着会挡住新的一页；正在验证的随之作废
        (pane, adding, focusSearch, query, showsEmptyTools, showsTroubleshoot) = (to, target.Adding, target.Adding, find, false, false);
        if (adding) installed = [.. ProviderInfo.All.Where(p => p.Key is null && p.IsInstalled)];
        scroll.ScrollToTop();
        Render();
        if (to == SettingsPane.Devices) _ = CountSkipped();
    }

    /// 字号按这个窗口所在屏幕取整；面板有自己的倍数，用完还原。
    void Scaled(Action build)
    {
        var saved = (UI.Zoom, UI.Dpi);
        (UI.Zoom, UI.Dpi) = (1, VisualTreeHelper.GetDpi(this).DpiScaleX);
        try { build(); } finally { (UI.Zoom, UI.Dpi) = saved; }
    }

    public void Render() => Scaled(Build);

    // MARK: 弹框

    public void ShowSheet(Func<FrameworkElement> build, double width, object? owner = null)
    {
        (sheetOwner, SheetScroll) = (owner, 0);
        card.Width = width;
        (card.Background, card.BorderBrush) = (Theme.Vertical(Theme.CanvasTop, Theme.CanvasBottom), Theme.Ink(0.18).Brush());
        UpdateSheet(build);
        page.IsEnabled = false;
        sheet.Visibility = Visibility.Visible;
        sheet.UpdateLayout();
        card.MoveFocus(new(FocusNavigationDirection.First));
    }

    /// 弹框里滚到了哪里：点一下选项会重搭，留在原来的位置。
    public double SheetScroll { get; set; }
    public void UpdateSheet(Func<FrameworkElement> build) => Scaled(() => card.Child = build());
    public bool Showing(object owner) => sheetOwner == owner;

    public void CloseSheet()
    {
        (sheet.Visibility, card.Child, sheetOwner, page.IsEnabled) = (Visibility.Collapsed, null, null, true);
        if (search is not null) search.Focus(); else Focus();
    }

    public string? ChooseDirectory(string from)
    {
        var dialog = new Microsoft.Win32.OpenFolderDialog { ShowHiddenItems = true, InitialDirectory = Wsl.DistroOf(from) is null && Directory.Exists(from) ? from : Environment.GetFolderPath(Environment.SpecialFolder.UserProfile) };
        return dialog.ShowDialog(this) == true ? dialog.FolderName : null;
    }

    bool EditingDeviceName => deviceNameBox is { IsKeyboardFocused: true };

    void RequestRender()
    {
        if (dragging || EditingDeviceName || Mouse.LeftButton == MouseButtonState.Pressed) { DeferRender(); return; }
        Render();
    }

    void DeferRender()
    {
        pendingRender = true;
        if (!dragging && !EditingDeviceName && Mouse.LeftButton != MouseButtonState.Pressed) ScheduleRender();
    }

    void ScheduleRender() => _ = Dispatcher.InvokeAsync(() =>
    {
        if (!pendingRender || dragging || EditingDeviceName || Mouse.LeftButton == MouseButtonState.Pressed) return;
        pendingRender = false;
        Render();
    }, System.Windows.Threading.DispatcherPriority.Background);

    bool rebuilding;

    void Build()
    {
        rebuilding = true;
        pendingRender = false;
        try
        {
            if (new WindowInteropHelper(this).Handle is var hwnd && hwnd != IntPtr.Zero) Native.PaintCaption(hwnd, Theme.CanvasTop, Theme.TextSecondary, Theme.Dark);
            Background = Theme.Vertical(Theme.CanvasTop, Theme.CanvasBottom);
            Title = t("settings.windowTitle");
            preview = null;
            int? caret = search?.IsKeyboardFocused == true ? search.CaretIndex : null; // 刷新会重搭界面，正在输入时要接着能打字
            search = null;
            deviceNameBox = null;
            var view = pane switch
            {
                SettingsPane.Subscriptions => adding ? AddPane() : SubscriptionsPane(), SettingsPane.LocalUsage => UsagePane(), SettingsPane.Devices => DevicesPane(),
                SettingsPane.General => GeneralPane(), SettingsPane.StatusBar => StatusBarPane(), SettingsPane.Alerts => AlertsPane(), SettingsPane.Advanced => AdvancedPane(), _ => AboutPane(),
            };

            var title = UI.H(8, view.Back, UI.Text(view.Title, 19, Theme.TextPrimary, FontWeights.Bold));
            var head = UI.V(14, UI.V(5, UI.Between(title, view.Actions ?? new Border()), view.Subtitle is { } subtitle ? Wrap(UI.Text(subtitle, 11.5, Theme.TextSecondary)) : null), view.Pinned);
            head.Margin = new(24, 14, 24, 14);
            if (scroll.Parent is DockPanel old) old.Children.Remove(scroll);
            Fill(view.Groups);
            DockPanel.SetDock(head, Dock.Top);
            var right = new DockPanel { Children = { head, scroll } };

            var sidebar = new Border { Width = 188, Padding = new(10, 14, 10, 10), Background = Theme.Well(0.22).Brush(), BorderBrush = Theme.Hairline.Brush(), BorderThickness = new(0, 0, 1, 0), Child = UI.V(16, Section("settings.section.data", SettingsPane.Subscriptions, SettingsPane.LocalUsage, SettingsPane.Devices),
                Section("settings.section.preferences", SettingsPane.General, SettingsPane.StatusBar, SettingsPane.Alerts, SettingsPane.Advanced, SettingsPane.About)) };
            DockPanel.SetDock(sidebar, Dock.Left);
            page.Children.Clear();
            page.Children.Add(new Border { BorderBrush = Theme.Hairline.Brush(), BorderThickness = new(0, 1, 0, 0), Child = new DockPanel { Children = { sidebar, right } } });
            if (search is null) return;
            if (caret is { } at) { search.Focus(); search.CaretIndex = at; }
            else if (focusSearch) search.Loaded += (box, _) => { if (box != search) return; focusSearch = false; search.Focus(); };
        }
        finally { rebuilding = false; }
    }

    void Fill(List<UIElement?> groups)
    {
        var body = UI.V(20, [.. groups]);
        body.Margin = new(24, 0, 24, 24);
        scroll.Content = body;
    }

    static string TitleOf(SettingsPane p) => t("settings.pane." + char.ToLowerInvariant($"{p}"[0]) + $"{p}"[1..]);

    FrameworkElement Section(string title, params SettingsPane[] panes)
    {
        var caption = UI.Text(t(title), 10.5, Theme.TextMuted, FontWeights.Medium);
        caption.Margin = new(10, 0, 9, 1);
        return UI.V(3, [caption, .. panes.Select(Tab)]);
    }

    UIElement Tab(SettingsPane p)
    {
        var on = p == pane;
        var glyph = p switch
        {
            SettingsPane.Subscriptions => Icons.Gauge, SettingsPane.LocalUsage => Icons.Bars, SettingsPane.Devices => Icons.Devices, SettingsPane.General => Icons.Settings,
            SettingsPane.StatusBar => Icons.Edge, SettingsPane.Alerts => Icons.Bell, SettingsPane.Advanced => Icons.Command, _ => Icons.Info,
        };
        var icon = UI.Icon(glyph, 13, on ? Theme.Cyan : Theme.TextSecondary);
        var problems = Problems(state, p);
        var badge = problems == 0 ? new Border() : UI.Box(UI.Text($"{problems}", 10, Colors.Black, FontWeights.Bold), Theme.Amber, new(5, 0, 5, 1), 8);
        var title = UI.Text(TitleOf(p), 13, on ? Theme.TextPrimary : Theme.TextSecondary, on ? FontWeights.SemiBold : null);
        if (p == SettingsPane.About) badge.VerticalAlignment = VerticalAlignment.Center;
        var row = UI.Between(p == SettingsPane.About ? UI.Lead(9, icon, Wrap(title)) : UI.H(9, icon, title), badge);
        return UI.Button(UI.Box(row, on ? Theme.CardElevated : Colors.Transparent, new(10, 7, 9, 7), 7), () => Go(SettingsTarget.Of(p)), TitleOf(p), slow: true);
    }

    /// 这一页有几件事要处理，标在左侧。
    public static int Problems(AppState state, SettingsPane pane) => pane switch
    {
        SettingsPane.Subscriptions => state.Added.Count(e => e.State.Error is not null),
        SettingsPane.LocalUsage => state.AllUsage().Count(s => state.Problem(s) is not null),
        SettingsPane.Devices => state.Sync.Problem is null ? 0 : 1,
        SettingsPane.StatusBar => state.Strip.Thin || state.Strip.Shows(StripKind.Quota) ? state.Slots.All.Take(state.Slots.Pinned).Count(s => s.Problem is not null) : 0,
        SettingsPane.Advanced => state.StatusFileError is null ? 0 : 1,
        SettingsPane.About => state.Updates.Available is null ? 0 : 1,
        _ => 0,
    };

    // MARK: 拖动排序

    /// 用键盘挪过的那一行，重搭以后焦点还在它上面。
    int? focusRow;

    /// 一张卡里可以拖动排序的几行，行高可以不同。按住 `Handle` 上下拖，过半行时别的行让位，松手才换；也能用键盘 ↑↓。
    Border Reorderable(IReadOnlyList<(FrameworkElement Row, UserControl Handle)> rows, Action<int, int> move)
    {
        var list = new StackPanel();
        for (var i = 0; i < rows.Count; i++)
        {
            var (index, (row, handle)) = (i, rows[i]);
            var line = new Border { Height = 1, Background = Theme.Hairline.Brush(), Margin = new(12, 0, 12, 0), VerticalAlignment = VerticalAlignment.Top, Visibility = i == 0 ? Visibility.Collapsed : Visibility.Visible };
            var holder = new Border { Child = new Grid { Children = { row, line } }, CornerRadius = new(9), RenderTransform = new TranslateTransform() };
            list.Children.Add(holder);

            (handle.Focusable, handle.IsTabStop) = (true, true);
            if (focusRow == index) handle.Loaded += (_, _) => { if (focusRow == index) { focusRow = null; handle.Focus(); } };
            handle.KeyDown += (_, e) =>
            {
                var to = index + (e.Key == Key.Up ? -1 : 1);
                if (e.Key is not (Key.Up or Key.Down) || e.OriginalSource != handle) return;
                e.Handled = true;
                if (to < 0 || to >= rows.Count) return;
                focusRow = to;
                move(index, to);
            };
            var (startY, target) = (0.0, index);
            handle.MouseLeftButtonDown += (_, e) =>
            {
                if (!handle.CaptureMouse()) return;
                (dragging, startY, target, e.Handled) = (true, e.GetPosition(list).Y, index, true);
            };
            handle.MouseMove += (_, e) =>
            {
                var offset = e.GetPosition(list).Y - startY;
                if (!handle.IsMouseCaptured || line.Tag is null && Math.Abs(offset) < 4) return; // 只是点了一下
                line.Tag = holder.Background = Theme.CardElevated.Brush();
                line.Visibility = Visibility.Collapsed;
                Panel.SetZIndex(holder, 1);
                target = Shift(list, index, target, offset);
            };
            handle.MouseLeftButtonUp += (_, _) => handle.ReleaseMouseCapture();
            handle.LostMouseCapture += (_, _) =>
            {
                if (!dragging) return;
                dragging = false;
                if (target == index) Render(); else move(index, target);
            };
        }
        return Card(list, 0);
    }

    /// 手里的行跟着鼠标走，别的行让位。返回现在的目标位置。
    static int Shift(StackPanel list, int index, int target, double offset)
    {
        double[] heights = [.. list.Children.Cast<FrameworkElement>().Select(r => r.ActualHeight)];
        TranslateTransform At(int i) => (TranslateTransform)list.Children[i].RenderTransform;
        At(index).Y = Math.Clamp(offset, -heights[..index].Sum(), heights[(index + 1)..].Sum());
        var next = Landing(heights, index, offset);
        if (next == target) return target;
        for (var i = 0; i < heights.Length; i++)
        {
            if (i == index) continue;
            var to = i > index && i <= next ? -heights[index] : i < index && i >= next ? heights[index] : 0;
            At(i).BeginAnimation(TranslateTransform.YProperty, new DoubleAnimation(to, TimeSpan.FromMilliseconds(SystemParameters.ClientAreaAnimation ? 140 : 0)));
        }
        return next;
    }

    /// 第 `index` 行偏了 `offset`（向下为正）以后落在第几行：越过一行的一半才换。
    public static int Landing(IReadOnlyList<double> heights, int index, double offset)
    {
        var (step, passed, at) = (Math.Sign(offset), 0.0, index);
        while (step != 0 && at + step >= 0 && at + step < heights.Count && Math.Abs(offset) > passed + heights[at + step] / 2) passed += heights[at += step];
        return at;
    }

    // MARK: 共用

    static TextBlock Wrap(TextBlock text) { text.TextWrapping = TextWrapping.Wrap; return text; }
    static TextBlock Caption(string text) => UI.Text(text, 12, Theme.TextSecondary, FontWeights.SemiBold);
    static TextBlock Warning(string text) => Wrap(UI.Text(text, 11, Theme.Amber));

    static Border Card(UIElement child, double padding) => UI.Card(child, padding);

    static StackPanel Group(string? title, params FrameworkElement?[] rows)
    {
        var list = new StackPanel();
        foreach (var row in rows.OfType<FrameworkElement>())
        {
            if (list.Children.Count > 0) list.Children.Add(new Border { Height = 1, Background = Theme.Hairline.Brush(), Margin = new(12, 0, 12, 0) });
            row.Margin = new(12, 10, 12, 10);
            list.Children.Add(row);
        }
        return UI.V(8, title is null ? null : Caption(title), Card(list, 0));
    }

    /// 一组的小标题，右边补一句说明。
    static Grid Heading(string title, string note) => UI.Between(Caption(title), UI.Text(note, 11, Theme.TextMuted), 12);

    static FrameworkElement Row(string title, string detail, FrameworkElement control)
    {
        control.VerticalAlignment = VerticalAlignment.Center;
        return UI.Between(UI.V(2, UI.Text(title, 13, Theme.TextPrimary), detail.Length == 0 ? null : Wrap(UI.Text(detail, 11, Theme.TextSecondary))), control, 16);
    }

    /// 一个来源：图标、名称、名称后面的小字（放不下时省略），下面是状态，右边是操作。
    static FrameworkElement Source(string brand, string title, string? note, UIElement status, FrameworkElement control, bool mono = false)
    {
        control.VerticalAlignment = VerticalAlignment.Center;
        var name = UI.Text(title, 13, Theme.TextPrimary, FontWeights.SemiBold);
        var place = string.IsNullOrEmpty(note) ? null : UI.Text(note, mono ? 10 : 10.5, Theme.TextMuted, mono: mono);
        if (place is not null) HoverTips.Set(place, note); // 太长时会省略
        var text = UI.V(2, place is null ? name : UI.Lead(7, name, place), status);
        var badge = UI.Badge(brand, 28);
        badge.Margin = new(0, 0, 10, 0);
        DockPanel.SetDock(badge, Dock.Left);
        return UI.Between(new DockPanel { Children = { badge, text } }, control, 16);
    }

    /// 行尾的“•••”：不常用的操作都收在里面。
    static Button More(params (string Title, Action Run)[] items)
    {
        Button button = null!;
        return button = UI.RoundButton(Icons.More, () => Controls.Drop(button, [.. items.Select(i => i.Title)], -1, i => items[i].Run(), 12), t("common.more"));
    }

    static Border Pick(IEnumerable<string> titles, int selected, double cell, Action<int> select)
    {
        var items = titles.Select(x => (x, (string?)null)).ToList();
        var picker = UI.Segmented(items, selected, select, 12);
        picker.Width = items.Count * (cell + 3) + 6;
        return picker;
    }
}
