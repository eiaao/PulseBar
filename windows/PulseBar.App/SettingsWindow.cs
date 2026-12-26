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

enum SettingsPane { General, Quota, Usage, Devices }

/// 独立的配置窗口，布局照 macOS 版：左边选页，右边是分组卡片，改动立即生效。
sealed partial class SettingsWindow : Window
{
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
    Border? preview;
    /// 拖动排序时先不重搭界面，否则手里的那行会消失。
    bool dragging;
    /// 额度来源页的搜索内容；换页就清空。
    string query = "";
    TextBox? search;

    /// `edit` 不为空时直接打开这个来源的编辑框（从“去处理”进来）。
    public static void Open(AppState state, SettingsPane? pane, string? edit = null)
    {
        current ??= new(state);
        if (pane is { } p) current.Go(p);
        if (current.WindowState == WindowState.Minimized) current.WindowState = WindowState.Normal;
        current.Show();
        current.Activate();
        if (edit is not null && state.Original(edit) is { } source) QuotaEditor.Open(current, state, source.Info, source);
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
        KeyboardNavigation.SetTabNavigation(sheet, KeyboardNavigationMode.Cycle);
        (Width, Height, MinWidth, MinHeight) = (756, 660, 690, 480);
        WindowStartupLocation = WindowStartupLocation.CenterScreen;
        UseLayoutRounding = true;
        TextOptions.SetTextHintingMode(this, TextHintingMode.Fixed);
        Icon = BitmapFrame.Create(new MemoryStream(Tray.Render(64, null, Colors.Transparent, true)));
        void Changed() { if (!dragging) Render(); }
        void Turned() { if (preview is not null) preview.Child = Preview(); }
        state.Changed += Changed;
        state.Carousel.Turned += Turned;
        SourceInitialized += (_, _) => Render();
        // 里面的图片排版时也会冒上来同名事件，只认窗口自己的；并且等这轮排版结束再重搭，否则会崩溃。
        DpiChanged += (_, e) => { if (e.OriginalSource == this) Dispatcher.InvokeAsync(Render); };
        PreviewKeyDown += (_, e) =>
        {
            if (recording) { Record(e); return; }
            if (e.Key != Key.Escape || dragging) return;
            if (sheet.IsVisible) CloseSheet();
            else if (query.Length > 0 && search?.IsKeyboardFocused == true) search.Clear();
            else Close();
        };
        Deactivated += (_, _) => StopRecording();
        // 从系统设置回来时重新看一眼：登录项和通知权限都可能改过。没变就不重搭，免得打断正在按下的按钮。
        Activated += (_, _) => { if (state.Login.Refresh() | state.Alerts.UpdatePermission()) Render(); _ = state.CheckFirewall(); };
        Closed += async (_, _) =>
        {
            StopRecording();
            state.Changed -= Changed;
            state.Carousel.Turned -= Turned;
            current = null;
            await Task.Delay(3000);
            DockController.Trim();
        };
    }

    public void Go(SettingsPane to, string find = "")
    {
        (pane, query) = (to, find);
        scroll.ScrollToTop();
        Render();
        if (to == SettingsPane.Devices) _ = CountSkipped();
    }

    /// 截图用：看放不下的下半页。
    public void ScrollToEnd() => scroll.ScrollToEnd();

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
        sheetOwner = owner;
        card.Width = width;
        (card.Background, card.BorderBrush) = (Theme.Vertical(Theme.CanvasTop, Theme.CanvasBottom), Theme.Ink(0.18).Brush());
        UpdateSheet(build);
        page.IsEnabled = false;
        sheet.Visibility = Visibility.Visible;
        sheet.UpdateLayout();
        card.MoveFocus(new(FocusNavigationDirection.First));
    }

    public void UpdateSheet(Func<FrameworkElement> build) => Scaled(() => card.Child = build());
    public bool Showing(object owner) => sheet.Visibility == Visibility.Visible && sheetOwner == owner;

    public void CloseSheet()
    {
        (sheet.Visibility, card.Child, sheetOwner, page.IsEnabled) = (Visibility.Collapsed, null, null, true);
        Focus();
    }

    public string? ChooseDirectory(string from)
    {
        var dialog = new Microsoft.Win32.OpenFolderDialog { ShowHiddenItems = true, InitialDirectory = Wsl.DistroOf(from) is null && Directory.Exists(from) ? from : Environment.GetFolderPath(Environment.SpecialFolder.UserProfile) };
        return dialog.ShowDialog(this) == true ? dialog.FolderName : null;
    }

    void Build()
    {
        if (new WindowInteropHelper(this).Handle is var hwnd && hwnd != IntPtr.Zero) Native.PaintCaption(hwnd, Theme.CanvasTop, Theme.TextSecondary, Theme.Dark);
        Background = Theme.Vertical(Theme.CanvasTop, Theme.CanvasBottom);
        Title = t("settings.windowTitle");
        preview = null;
        int? caret = search?.IsKeyboardFocused == true ? search.CaretIndex : null; // 刷新会重搭界面，正在输入时要接着能打字
        search = null;
        var (subtitle, pinned, actions, groups) = pane switch { SettingsPane.Quota => QuotaPane(), SettingsPane.Usage => UsagePane(), SettingsPane.Devices => DevicesPane(), _ => GeneralPane() };

        var note = Wrap(UI.Text(subtitle, 11.5, Theme.TextSecondary));
        var head = UI.V(14, UI.V(5, UI.Between(UI.Text(t("settings.pane." + pane.ToString().ToLowerInvariant()), 19, Theme.TextPrimary, FontWeights.Bold), actions ?? new Border()), note), pinned);
        head.Margin = new(24, 14, 24, 14);
        if (scroll.Parent is DockPanel old) old.Children.Remove(scroll);
        Fill(groups);
        DockPanel.SetDock(head, Dock.Top);
        var right = new DockPanel { Children = { head, scroll } };

        var sidebar = new Border { Width = 188, Padding = new(10, 14, 10, 10), Background = Theme.Well(0.22).Brush(), BorderBrush = Theme.Hairline.Brush(), BorderThickness = new(0, 0, 1, 0), Child = UI.V(3, [.. Enum.GetValues<SettingsPane>().Select(Tab)]) };
        DockPanel.SetDock(sidebar, Dock.Left);
        page.Children.Clear();
        page.Children.Add(new Border { BorderBrush = Theme.Hairline.Brush(), BorderThickness = new(0, 1, 0, 0), Child = new DockPanel { Children = { sidebar, right } } });
        if (caret is { } at && search is not null) { search.Focus(); search.CaretIndex = at; }
    }

    void Fill(List<UIElement?> groups)
    {
        var body = UI.V(20, [.. groups]);
        body.Margin = new(24, 0, 24, 24);
        scroll.Content = body;
    }

    UIElement Tab(SettingsPane p)
    {
        var on = p == pane;
        var icon = UI.Icon(p switch { SettingsPane.General => Icons.Settings, SettingsPane.Quota => Icons.Gauge, SettingsPane.Devices => Icons.Devices, _ => Icons.Bars }, 13, on ? Theme.Cyan : Theme.TextSecondary);
        var title = t("settings.pane." + p.ToString().ToLowerInvariant());
        var problems = p switch { SettingsPane.Quota => state.Added.Count(e => e.State.Error is not null), SettingsPane.Usage => state.AllUsage().Count(s => state.Problem(s) is not null), SettingsPane.Devices => state.Sync.Problem is null ? 0 : 1, _ => 0 };
        UIElement badge = problems == 0 ? new Border() : UI.Box(UI.Text($"{problems}", 10, Colors.Black, FontWeights.Bold), Theme.Amber, new(5, 0, 5, 1), 8);
        var row = UI.Between(UI.H(9, icon, UI.Text(title, 13, on ? Theme.TextPrimary : Theme.TextSecondary, on ? FontWeights.SemiBold : null)), badge);
        return UI.Button(UI.Box(row, on ? Theme.CardElevated : Colors.Transparent, new(10, 7, 9, 7), 7), () => Go(p), title, slow: true);
    }

    // MARK: 通用

    (string, FrameworkElement?, FrameworkElement?, List<UIElement?>) GeneralPane()
    {
        var s = state.Strip;
        void Save(Action change) { change(); state.SaveStrip(); }
        preview = new() { Child = Preview() };
        var bar = UI.Box(UI.Between(UI.Text(t("win.preview"), 11, Color.FromRgb(0x7C, 0x86, 0x9A)), preview), Color.FromRgb(0x0A, 0x0B, 0x0F), new(12, 0, 12, 0), 9, Theme.Hairline);
        bar.Height = 38;
        string?[] languages = [null, .. Languages];
        List<UIElement?> groups =
        [
            Group(t("settings.language.group"), Row(t("settings.language.title"), t("win.language.detail"),
                Controls.Menu([.. languages.Select(l => l is null ? t("settings.language.automatic", ("language", SelfName(SystemLanguage))) : SelfName(l))], Math.Max(0, Array.IndexOf(languages, state.Language)), i => state.Language = languages[i], t("settings.language.title")))),
            Group(t("settings.timeZone.group"), Row(t("settings.timeZone.title"), t("settings.timeZone.detail"), Controls.TimeZones(state.TimeZoneId, id => state.TimeZoneId = id, t("settings.timeZone.title")))),
            Group(t("settings.appearance.group"),
                Row(t("settings.appearance.title"), t("win.appearance.detail"),
                    Pick([t("appearance.system"), t("appearance.light"), t("appearance.dark")], state.Appearance switch { Appearance.System => 0, Appearance.Light => 1, _ => 2 }, 66,
                        i => state.Appearance = new[] { Appearance.System, Appearance.Light, Appearance.Dark }[i])),
                Row(t("win.size.title"), t("win.size.detail"), Pick([t("win.size.small"), t("win.size.normal"), t("win.size.large")], (int)state.PanelSize, 62, i => state.PanelSize = (PanelSize)i))),
            Group(t("win.edge.group"), Row(t("win.edge.title"), t(s.Thin ? "win.edge.thinDetail" : "win.edge.stripDetail"), Pick([t("win.edge.strip"), t("win.edge.thin")], s.Thin ? 1 : 0, 74, i => Save(() => s.Thin = i == 1)))),
        ];
        if (!s.Thin)
        {
            groups.Add(UI.V(8, UI.Between(Caption(t("win.items.title")), UI.Text(t("settings.items.hint"), 11, Theme.TextMuted)), Items()));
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
            groups.Add(Group(t("settings.pane.devices"), Row(t("devices.statusBar"), t("devices.statusBarDetail"), UI.Switch(t("devices.statusBar"), state.StripLocalOnly, () => state.StripLocalOnly = !state.StripLocalOnly))));
        var (alerts, login, updates) = (state.Alerts, state.Login, state.Updates);
        FrameworkElement Alert(string key, QuotaAlerts.Period period) => Row(t(key + ".title"), t(key + ".detail"), UI.Switch(t(key + ".title"), alerts.IsOn(period), () => _ = alerts.Set(period, !alerts.IsOn(period))));
        groups.Add(Group(t("settings.alerts.group"),
            Alert("settings.alerts", QuotaAlerts.Period.Weekly), Alert("settings.alerts.fiveHour", QuotaAlerts.Period.FiveHour),
            !alerts.IsAnyOn ? null : alerts.IsDenied ? Trouble(t("settings.alerts.denied"), "ms-settings:notifications") : alerts.Problem is { } problem ? Warning(problem.Text) : null));
        groups.Add(Group(t("settings.statusFile.group"),
            Row(t("settings.statusFile.title"), t("settings.statusFile.detail"), UI.H(8, state.WritesStatusFile ? Controls.Push(t("settings.statusFile.reveal"), state.RevealStatusFile) : null,
                UI.Switch(t("settings.statusFile.title"), state.WritesStatusFile, () => state.WritesStatusFile = !state.WritesStatusFile))),
            state.StatusFileError is { } unwritten ? Warning(t("settings.statusFile.failed", ("reason", unwritten.Text))) : null));
        groups.Add(Group(t("settings.app.group"),
            Row(t("settings.login.title"), t("settings.login.detail"), UI.Switch(t("settings.login.title"), login.Status == LoginStatus.On, () => { login.Set(login.Status != LoginStatus.On); Render(); })),
            login.Status == LoginStatus.Blocked ? Trouble(t("settings.login.needsApproval"), "ms-settings:startupapps") : login.Problem is { } refused ? Warning(t("settings.login.failed", ("reason", refused.Text))) : null,
            Row(t("settings.update.automatic"), t("settings.update.automaticDetail"), UI.Switch(t("settings.update.automatic"), updates.IsAutomatic, () => _ = updates.SetAutomatic(!updates.IsAutomatic))),
            Row(t("settings.update.version", ("version", updates.Current.Text)), UpdateDetail(updates), updates.Available is not { } version ? CheckButton(updates) : UI.H(8, Controls.Push(t("settings.update.notes"), () => state.Open(AppUpdater.ReleasePage(version))), Controls.Update(updates))),
            updates.CheckFailure is { } missed ? Warning(t("settings.update.failed", ("reason", missed.Text))) : null,
            updates.InstallFailure is { } failure ? Warning(t("popover.updateFailed", ("reason", failure.Text))) : null));
        groups.Add(Group(t("settings.hotKey.group"), Row(t("settings.hotKey.title"), t("settings.hotKey.detail"), HotKeyRecorder())));
        groups.Add(Group(t("settings.refresh.group"), Row(t("settings.refresh.interval"), t("settings.refresh.detail"), Controls.Minutes(state.RefreshMinutes, m => state.RefreshMinutes = m!.Value, t("settings.refresh.interval")))));
        return (t("settings.general.subtitle"), bar, null, groups);
    }

    /// 要到系统设置里才能改的问题，给一个直接过去的按钮。
    FrameworkElement Trouble(string text, string settings) => UI.Between(Warning(text), Controls.Push(t("settings.openSystemSettings"), () => state.Open(settings)), 16);

    /// 只有查成的那次才说得出是不是最新，时间一起写上。
    static string UpdateDetail(AppUpdater updates)
    {
        if (updates.ProgressText is { } progress) return progress;
        if (updates.CheckedAt is not { } at) return t("settings.update.never");
        var time = at.Wall().ToString("MM'/'dd HH':'mm");
        return updates.Available is { } version ? t("settings.update.available", ("version", version.Text), ("time", time)) : t("settings.update.upToDate", ("time", time));
    }

    Button CheckButton(AppUpdater updates)
    {
        var button = Controls.Push(t("settings.update.check"), () => _ = updates.Check(DateTimeOffset.Now));
        button.IsEnabled = updates.Phase == UpdatePhase.Idle;
        return button;
    }

    // MARK: 快捷键

    /// 点一下开始录制，按下新的组合就生效；Esc 取消。
    FrameworkElement HotKeyRecorder()
    {
        var label = UI.Text(recording ? t("hotkey.recording") : state.HotKey?.Title ?? t("hotkey.set"), 12, recording ? Theme.Cyan : Theme.TextPrimary, FontWeights.Medium);
        (label.HorizontalAlignment, label.MinWidth, label.TextAlignment) = (HorizontalAlignment.Center, 92, TextAlignment.Center);
        var button = UI.Button(UI.Box(label, Theme.Ink(0.07), new(8, 4, 8, 5), 6, recording ? Theme.Cyan : Theme.Hairline, 1), () => { if (recording) StopRecording(); else StartRecording(); }, t(recording ? "hotkey.cancelHint" : "hotkey.recordHint"));
        AutomationProperties.SetName(button, t("hotkey.accessibilityLabel"));
        var row = UI.H(6, button, !recording && state.HotKey is not null ? UI.RoundButton(Icons.Close, () => { hotKeyHint = HotKeyCenter.Current?.Set(null); Render(); }, t("hotkey.clear")) : null);
        row.HorizontalAlignment = HorizontalAlignment.Right;
        if ((hotKeyHint ?? HotKeyCenter.Current?.Error) is not { } hint) return row;
        var note = Warning(hint.Text);
        (note.MaxWidth, note.TextAlignment) = (260, TextAlignment.Right);
        return UI.V(4, row, note);
    }

    void StartRecording()
    {
        (recording, hotKeyHint) = (true, null);
        HotKeyCenter.Current?.Pause();
        Render();
        Focus();
    }

    /// 取消录制，恢复原来的快捷键。
    void StopRecording()
    {
        if (!recording) return;
        recording = false;
        HotKeyCenter.Current?.Resume();
        Render();
    }

    void Record(KeyEventArgs e)
    {
        e.Handled = true;
        var key = e.Key == Key.System ? e.SystemKey : e.Key == Key.ImeProcessed ? e.ImeProcessedKey : e.Key;
        if (key == Key.Escape && Keyboard.Modifiers == ModifierKeys.None) { StopRecording(); return; }
        if (key is Key.LeftCtrl or Key.RightCtrl or Key.LeftAlt or Key.RightAlt or Key.LeftShift or Key.RightShift or Key.LWin or Key.RWin or Key.None) return; // 还没按到真正的键
        var pressed = Keyboard.Modifiers;
        if (Keyboard.IsKeyDown(Key.LWin) || Keyboard.IsKeyDown(Key.RWin)) pressed |= ModifierKeys.Windows;
        if (HotKey.Recorded(key, pressed) is not { } hotKey) { hotKeyHint = Msg.Of("hotkey.error.needsModifier"); Render(); return; }
        recording = false;
        hotKeyHint = HotKeyCenter.Current?.Set(hotKey);
        Render();
    }

    FrameworkElement Preview()
    {
        FrameworkElement content = state.Strip.Thin ? EdgeTab.Cells([.. state.LiveEntries.Select(e => e.State.Snapshot?.Tightest)], Side.Top) : Strip.Build(state, wide: true);
        // 放不下时缩小，不截断。
        return new Viewbox { Child = content, StretchDirection = StretchDirection.DownOnly, MaxHeight = 24, MaxWidth = 430, VerticalAlignment = VerticalAlignment.Center };
    }

    const double RowHeight = 44;

    /// 按住左侧把手上下拖来排序；把手也能用键盘 ↑↓ 或右键菜单。
    FrameworkElement Items()
    {
        var s = state.Strip;
        var list = new StackPanel();
        void Move(int from, int to)
        {
            if (to < 0 || to >= s.Items.Count || to == from) return;
            var item = s.Items[from];
            s.Items.RemoveAt(from);
            s.Items.Insert(to, item);
            state.SaveStrip();
        }
        for (var i = 0; i < s.Items.Count; i++)
        {
            var (index, item) = (i, s.Items[i]);
            var title = Strip.Title(item.Kind);
            var grip = new Border
            {
                Width = 30, Height = RowHeight, Background = Brushes.Transparent, Cursor = Cursors.SizeNS, Focusable = true,
                Child = new System.Windows.Shapes.Path { Data = Geometry.Parse("M0,0 L12,0 M0,4 L12,4 M0,8 L12,8"), Stroke = Theme.TextMuted.Brush(), StrokeThickness = 1.4, HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center },
            };
            HoverTips.Set(grip, t("settings.items.hint"));
            AutomationProperties.SetName(grip, t("settings.items.position", ("item", title)));
            var value = item.Kind == StripKind.Quota
                ? t(state.Carousel.Rotating ? "settings.items.shownRotating" : "settings.items.shown", ("count", Math.Min(s.Count, state.Carousel.Eligible.Count))) : Strip.Value(state, item.Kind);
            UIElement current = item.Kind == StripKind.Quota && state.Carousel.Eligible.Count == 0 ? Controls.Push(t("quota.addSource"), () => Go(SettingsPane.Quota)) : UI.Text(value, 12, Theme.TextSecondary, FontWeights.Medium);
            var line = UI.Between(UI.H(4, grip, UI.Text(title, 13, Theme.TextPrimary)), UI.H(12, current, UI.Switch(title, item.On, () => { s.Items[index] = item with { On = !item.On }; state.SaveStrip(); })));
            line.Margin = new(4, 0, 12, 0);
            var row = new Border { Height = RowHeight, Child = line, CornerRadius = new(9), Opacity = item.On ? 1 : 0.6, RenderTransform = new TranslateTransform() };
            row.ContextMenu = new() { Items = { MenuItem("settings.items.moveUp", () => Move(index, index - 1), index > 0), MenuItem("settings.items.moveDown", () => Move(index, index + 1), index < s.Items.Count - 1) } };
            list.Children.Add(row);

            var (startY, target) = (0.0, index);
            grip.PreviewKeyDown += (_, e) =>
            {
                if (e.Key is not (Key.Up or Key.Down)) return;
                e.Handled = true;
                Move(index, index + (e.Key == Key.Up ? -1 : 1));
            };
            grip.MouseLeftButtonDown += (_, e) =>
            {
                if (!grip.CaptureMouse()) return;
                (dragging, startY, target, e.Handled) = (true, e.GetPosition(list).Y, index, true);
                row.Background = Theme.CardElevated.Brush();
                Panel.SetZIndex(row, 1);
            };
            grip.MouseMove += (_, e) => { if (grip.IsMouseCaptured) target = Shift(list, index, target, e.GetPosition(list).Y - startY); };
            grip.MouseLeftButtonUp += (_, _) => grip.ReleaseMouseCapture();
            grip.LostMouseCapture += (_, _) =>
            {
                if (!dragging) return;
                dragging = false;
                if (target == index) Render(); else Move(index, target);
            };
        }
        return Card(list, 0);
    }

    /// 手里的行跟着鼠标走，过半行时别的行让位。返回现在的目标位置。
    public static int Shift(StackPanel list, int index, int target, double offset)
    {
        var last = list.Children.Count - 1;
        offset = Math.Clamp(offset, -index * RowHeight, (last - index) * RowHeight);
        static TranslateTransform At(StackPanel p, int i) => (TranslateTransform)((UIElement)p.Children[i]).RenderTransform;
        At(list, index).Y = offset;
        var next = index + (int)Math.Round(offset / RowHeight);
        if (next == target) return target;
        for (var i = 0; i <= last; i++)
        {
            if (i == index) continue;
            var to = i > index && i <= next ? -RowHeight : i < index && i >= next ? RowHeight : 0;
            At(list, i).BeginAnimation(TranslateTransform.YProperty, new DoubleAnimation(to, TimeSpan.FromMilliseconds(SystemParameters.ClientAreaAnimation ? 140 : 0)));
        }
        return next;
    }

    static MenuItem MenuItem(string key, Action action, bool enabled)
    {
        var item = new MenuItem { Header = t(key), IsEnabled = enabled };
        item.Click += (_, _) => action();
        return item;
    }

    // MARK: 额度来源

    (string, FrameworkElement?, FrameworkElement?, List<UIElement?>) QuotaPane()
    {
        var (view, box) = Controls.Search(query, t("quotaSources.search"), t("quotaSources.clearSearch"));
        // 输入时只换下面的列表，输入框不动。
        box.TextChanged += (_, _) => { query = box.Text; scroll.ScrollToTop(); Scaled(() => Fill(QuotaGroups())); };
        search = box;
        return (t("quotaSources.subtitle"), view, null, QuotaGroups());
    }

    /// 搜索同时过滤已添加的来源和可添加的厂商。
    List<UIElement?> QuotaGroups()
    {
        var all = state.Added.ToList();
        var added = all.Where(e => e.Source.Info.Matches(query, e.Source.Title)).ToList();
        var catalog = ProviderInfo.All.Where(p => p.Matches(query)).ToList();
        var word = query.Trim();
        if (added.Count == 0 && catalog.Count == 0)
        {
            var none = Wrap(UI.Text(t("quotaSources.noMatch", ("query", word)), 12, Theme.TextSecondary));
            (none.HorizontalAlignment, none.Margin) = (HorizontalAlignment.Center, new(0, 40, 0, 40));
            return [none];
        }
        // 只剩一张卡片时也占半行。
        UIElement Cards(ProviderInfo[] pair) => UI.Columns(10, [.. pair.Select(p => Offer(p, all.Count(e => e.Source.Provider == p.Id))), .. pair.Length == 1 ? [new Border()] : Array.Empty<UIElement>()]);
        return
        [
            all.Count == 0 && word.Length == 0 ? Card(UI.Text(t("quotaSources.empty"), 12, Theme.TextSecondary), 14) : added.Count > 0 ? Group(t("quotaSources.added"), [.. added.Select(Added)]) : null,
            catalog.Count > 0 ? UI.V(8, Caption(t("quotaSources.catalog")), UI.V(10, [.. catalog.Chunk(2).Select(Cards)])) : null,
        ];
    }

    FrameworkElement Added(QuotaEntry entry)
    {
        var (source, s) = entry;
        var status = s.Error is { } error ? Warning(error.Text) : Wrap(UI.Text(s.Snapshot is null ? t(s.Fetching ? "quota.fetching" : "quota.waitingFirstRefresh") : string.Join(" · ", new[]
        {
            s.Snapshot.Tightest is { } w ? t("quotaSources.status", ("window", w.Label), ("percent", Metric.Percent(w.Remaining))) : null,
            s.Snapshot.Balances.FirstOrDefault() is { } b ? t("quotaSources.balance", ("label", b.Label), ("value", b.Value)) : null,
            UI.Ago(s.Snapshot.FetchedAt, DateTimeOffset.Now),
        }.OfType<string>()), 11, Theme.TextSecondary));
        var refresh = UI.RoundButton(Icons.Refresh, () => _ = state.RefreshQuota(source.Id, true), t("common.refresh"));
        if (s.Fetching) (refresh.IsEnabled, refresh.Opacity) = (false, 0.4);
        var interval = Controls.Minutes(source.RefreshMinutes, m => state.SetMinutes(source, m), t("quotaSources.intervalHint", ("count", state.RefreshMinutes)), t("quotaSources.followGeneral"), 11);
        return Source(source.BrandId, source.Title, source.Site?.Name.Text ?? source.Root, status, UI.H(6, interval, refresh, UI.RoundButton(Icons.Edit, () => QuotaEditor.Open(this, state, source.Info, source), t("common.edit")),
            UI.RoundButton(Icons.Remove, () => Sheets.Confirm(this, t("quotaSources.removeTitle"), t(source.Info.Key is null ? "quotaSources.removeLocalDetail" : "quotaSources.removeKeyDetail"), t("quotaSources.removeAction", ("source", source.Title)), () => state.Remove(source)), t("common.remove"))));
    }

    UIElement Offer(ProviderInfo p, int count)
    {
        var add = Controls.Push(t(count > 0 ? "quotaSources.addAnother" : "common.add"), () => QuotaEditor.Open(this, state, p, null));
        var regions = UI.V(0, [.. p.Regions.Select(r => (UIElement)UI.Text(r.Name.Text, 9.5, Theme.TextMuted))]);
        var bottom = UI.Between(regions, add);
        DockPanel.SetDock(bottom, Dock.Bottom);
        bottom.Margin = new(0, 8, 0, 0);
        UIElement mark = count > 0 ? UI.Text(t("quotaSources.addedCount", ("count", count)), 10, Theme.Emerald, FontWeights.SemiBold) : new Border();
        var head = UI.Lead(9, UI.Badge(p.Brand, 28), UI.V(1, UI.Between(UI.Text(p.Name, 13, Theme.TextPrimary, FontWeights.SemiBold), mark), UI.Text(t(p.Key is null ? "quotaSources.readsLocalLogin" : "quotaSources.needsKey"), 10, Theme.TextMuted)));
        return Card(new DockPanel { Children = { bottom, UI.V(8, head, Wrap(UI.Text(p.Summary, 11, Theme.TextSecondary))) } }, 12);
    }

    // MARK: 用量来源

    (string, FrameworkElement?, FrameworkElement?, List<UIElement?>) UsagePane()
    {
        List<UIElement?> groups = [];
        if (state.Error is { } error) groups.Add(Warning(error.Text));
        groups.Add(Group(t("usageSources.builtIn"), [.. state.BuiltInUsage().Select(UsageRow)]));
        groups.Add(state.CustomUsage.Count > 0 ? Group(t("usageSources.custom"), [.. state.CustomUsage.Select(UsageRow)])
            : Card(UI.V(4, UI.Text(t("usageSources.customHintTitle"), 12.5, Theme.TextPrimary, FontWeights.Medium), Wrap(UI.Text(t("usageSources.customHintDetail"), 11, Theme.TextSecondary))), 12));
        var rescan = Controls.Push(state.Scan is not { } scan ? t("usageSources.rescan") : scan.Total > 0 ? t("usageSources.scanningProgress", ("done", scan.Done), ("total", scan.Total)) : t("usageSources.scanning"), () => _ = state.RefreshUsage(reread: true));
        HoverTips.Set(rescan, t("usageSources.rescanHint"));
        rescan.IsEnabled = state.Scan is null;
        return (t("usageSources.subtitle"), null, UI.H(8, rescan, Controls.Push(t("usageSources.add"), () => UsageEditor.Open(this, state, null), primary: true)), groups);
    }

    FrameworkElement UsageRow(UsageSource s)
    {
        var on = state.IsOn(s);
        List<string> parts = on ? [] : [t("usageSources.off")];
        if (state.UsageStatus.TryGetValue(s.Id, out var status))
        {
            parts.Add(t("usageSources.logs", ("count", status.Logs)));
            if (status.Latest is { } at) parts.Add(t("usageSources.latest", ("date", at.Wall().ToString("MM'/'dd HH:mm"))));
        }
        else if (on) parts.Add(t(state.Scan is not null ? "usageSources.reading" : "usageSources.noLogs"));
        var control = UI.H(6, s.Custom ? UI.RoundButton(Icons.Edit, () => UsageEditor.Open(this, state, s), t("usageSources.editHint")) : null,
            s.Custom ? UI.RoundButton(Icons.Remove, () => Sheets.Confirm(this, t("usageSources.removeTitle", ("source", s.Name)), t("usageSources.removeDetail", ("path", s.Root)), t("common.remove"), () => state.RemoveUsage(s)), t("common.remove")) : null,
            UI.Switch(s.Name, on, () => state.Toggle(s)));
        var row = Source(s.BrandId, s.Name, s.Root, UI.V(1, UI.Text(string.Join(" · ", parts), 11, Theme.TextSecondary), state.Problem(s) is { } p ? Warning(p.Text) : null), control);
        if (!on) row.Opacity = 0.65;
        return row;
    }

    // MARK: 共用

    static TextBlock Wrap(TextBlock text) { text.TextWrapping = TextWrapping.Wrap; return text; }
    static TextBlock Caption(string text) => UI.Text(text, 12, Theme.TextSecondary, FontWeights.SemiBold);
    static TextBlock Warning(string text) => Wrap(UI.Text(text, 11, Theme.Amber));

    static Border Card(UIElement child, double padding) => UI.Card(child, padding);

    static StackPanel Group(string title, params FrameworkElement?[] rows)
    {
        var list = new StackPanel();
        foreach (var row in rows.OfType<FrameworkElement>())
        {
            if (list.Children.Count > 0) list.Children.Add(new Border { Height = 1, Background = Theme.Hairline.Brush(), Margin = new(12, 0, 12, 0) });
            row.Margin = new(12, 10, 12, 10);
            list.Children.Add(row);
        }
        return UI.V(8, Caption(title), Card(list, 0));
    }

    static FrameworkElement Row(string title, string detail, FrameworkElement control)
    {
        control.VerticalAlignment = VerticalAlignment.Center;
        return UI.Between(UI.V(2, UI.Text(title, 13, Theme.TextPrimary), detail.Length == 0 ? null : Wrap(UI.Text(detail, 11, Theme.TextSecondary))), control, 16);
    }

    static FrameworkElement Source(string brand, string title, string? path, UIElement status, FrameworkElement control)
    {
        control.VerticalAlignment = VerticalAlignment.Center;
        var name = UI.Text(title, 13, Theme.TextPrimary, FontWeights.SemiBold);
        var place = path is null ? null : UI.Text(path, 10, Theme.TextMuted, mono: true);
        if (place is not null) HoverTips.Set(place, path); // 太长时会省略
        var text = UI.V(2, place is null ? name : UI.Lead(7, name, place), status);
        var badge = UI.Badge(brand, 28);
        badge.Margin = new(0, 0, 10, 0);
        DockPanel.SetDock(badge, Dock.Left);
        return UI.Between(new DockPanel { Children = { badge, text } }, control, 16);
    }

    static Border Pick(IEnumerable<string> titles, int selected, double cell, Action<int> select)
    {
        var items = titles.Select(x => (x, (string?)null)).ToList();
        var picker = UI.Segmented(items, selected, select, 12);
        picker.Width = items.Count * (cell + 3) + 6;
        return picker;
    }
}
