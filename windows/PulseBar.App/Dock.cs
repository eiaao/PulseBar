using System.IO;
using System.Runtime;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Threading;

namespace PulseBar;

enum Side { Left, Right, Top }
enum PanelSize { Small, Normal, Large }

/// 面板停在哪。`At` 是沿这条边的位置（0–1）；`X`、`Y` 有值时是悬浮窗的左上角（屏幕像素）。
sealed record DockPlace(Side Side = Side.Right, double At = 0.45, string? Monitor = null, int? X = null, int? Y = null);

/// 屏幕像素矩形。多显示器缩放可以各不相同，所以位置一律用像素算。
readonly record struct PixelRect(int X, int Y, int Width, int Height)
{
    public int Right => X + Width;
    public int Bottom => Y + Height;
    public bool Covers(PixelRect r) => X <= r.X && Y <= r.Y && Right >= r.Right && Bottom >= r.Bottom;
}

sealed record MonitorArea(string Name, PixelRect Bounds, PixelRect Work, double Scale, bool Primary);

/// 细条、面板的位置和吸附规则。只做计算，不碰窗口。
static class DockLayout
{
    public const double PanelWidth = 408, PanelHeight = 660, Gap = 8, SnapDistance = 24;
    const double CaptionButtons = 150; // 右上角留给最大化窗口的最小化、关闭按钮

    /// 标准大小就是 macOS 版的尺寸。
    public static double Zoom(PanelSize size) => size switch { PanelSize.Small => 0.9, PanelSize.Large => 1.2, _ => 1 };

    public static PixelRect Tab(MonitorArea m, DockPlace p, Size size)
    {
        int Px(double v) => (int)Math.Round(v * m.Scale);
        var w = m.Work;
        int width = (int)Math.Ceiling(size.Width * m.Scale), height = (int)Math.Ceiling(size.Height * m.Scale);
        if (p.Side == Side.Top) return new(Clamp((int)(w.X + p.At * w.Width - width / 2.0), w.X + Px(8), w.Right - width - Px(CaptionButtons)), w.Y, width, height);
        return new(p.Side == Side.Left ? w.X : w.Right - width, Clamp((int)(w.Y + p.At * w.Height - height / 2.0), w.Y + Px(4), w.Bottom - height - Px(4)), width, height);
    }

    public static PixelRect Panel(MonitorArea m, DockPlace p, Size tabSize, double zoom)
    {
        int Px(double v) => (int)Math.Round(v * m.Scale);
        var w = m.Work;
        int gap = Px(Gap), width = Px(PanelWidth * zoom), height = Math.Min(Px(PanelHeight * zoom), w.Height - 2 * gap);
        if (p is { X: { } x, Y: { } y }) return new(Clamp(x, w.X, w.Right - width), Clamp(y, w.Y, w.Bottom - height), width, height);
        var tab = Tab(m, p, tabSize);
        return p.Side switch
        {
            Side.Top => new(Clamp(tab.X + tab.Width / 2 - width / 2, w.X + gap, w.Right - width - gap), w.Y + gap, width, height),
            var side => new(side == Side.Left ? w.X + gap : w.Right - width - gap, Clamp(tab.Y + tab.Height / 2 - height / 2, w.Y + gap, w.Bottom - height - gap), width, height),
        };
    }

    /// 面板连同它和所贴边缘之间的空隙。鼠标停在屏幕最边上也算在面板里。
    public static bool Inside(PixelRect panel, Side side, int x, int y) =>
        x < panel.Right + (side == Side.Right ? 100 : 0) && x >= panel.X - (side == Side.Left ? 100 : 0) &&
        y >= panel.Y - (side == Side.Top ? 100 : 0) && y < panel.Bottom;

    /// 拖细条：贴到离鼠标最近的一边。
    public static DockPlace Nearest(MonitorArea m, int x, int y)
    {
        var w = m.Work;
        var side = new[] { (Side.Left, x - w.X), (Side.Right, w.Right - x), (Side.Top, y - w.Y) }.MinBy(d => d.Item2).Item1;
        return new(side, side == Side.Top ? (x - w.X) / (double)w.Width : (y - w.Y) / (double)w.Height, m.Name);
    }

    /// 拖面板：松手时离边够近就吸附，否则悬浮在原处。
    public static DockPlace Drop(MonitorArea m, PixelRect r)
    {
        var w = m.Work;
        var (side, distance) = new[] { (Side.Top, r.Y - w.Y), (Side.Left, r.X - w.X), (Side.Right, w.Right - r.Right) }.MinBy(d => d.Item2);
        if (distance > SnapDistance * m.Scale) return new(Monitor: m.Name, X: r.X, Y: r.Y);
        var at = side == Side.Top ? (r.X + r.Width / 2.0 - w.X) / w.Width : (r.Y + r.Height / 2.0 - w.Y) / w.Height;
        return new(side, Math.Clamp(at, 0, 1), m.Name);
    }

    static int Clamp(int v, int min, int max) => Math.Max(min, Math.Min(max, v));
}

/// 贴在屏幕边缘的条：默认是一行信息（贴左右时竖排），也可以只显示 8 像素的细条。
sealed class EdgeTab : Window
{
    const double Cell = 20, WideCell = 24, Space = 4, Pad = 7;

    public EdgeTab()
    {
        Title = "PulseBar Edge";
        (WindowStyle, ResizeMode, ShowInTaskbar, Topmost, ShowActivated, AllowsTransparency) = (WindowStyle.None, ResizeMode.NoResize, false, true, false, true);
        (Background, WindowStartupLocation, Cursor) = (Brushes.Transparent, WindowStartupLocation.Manual, Cursors.Hand);
        UseLayoutRounding = true;
        SourceInitialized += (_, _) => Native.MakeTool(new WindowInteropHelper(this).Handle);
    }

    /// 返回需要的大小（未乘屏幕缩放）。
    public Size Render(AppState state, Side side, bool turned)
    {
        var thin = state.Strip.Thin;
        var frame = Frame(thin ? Cells(ThinSlots(state), side) : Strip.Build(state, side == Side.Top, turned), side, thin);
        Content = frame;
        frame.Measure(new(double.PositiveInfinity, double.PositiveInfinity));
        return frame.DesiredSize;
    }

    /// 细条的格子：固定的在前，其余的每个订阅一格；还没有额度窗口的是空格。
    public static List<QuotaSlot?> ThinSlots(AppState state)
    {
        List<QuotaSlot> slots = [.. state.Slots.All];
        return [.. slots, .. state.LiveEntries.Where(e => !slots.Any(s => s.Entry?.Id == e.Id)).Select(_ => (QuotaSlot?)null)];
    }

    /// 细条：每个订阅一格，剩得越少填得越短，紧张的整格变色。上次的值是灰的；给不出数的是空的。
    public static StackPanel Cells(IReadOnlyList<QuotaSlot?> slots, Side side)
    {
        var wide = side == Side.Top;
        var cells = new StackPanel { Orientation = wide ? Orientation.Horizontal : Orientation.Vertical };
        // 还没添加额度来源时，用两格青色占位。
        IReadOnlyList<(double Fill, Color Color, bool Tight)> items = slots.Count == 0 ? [(1, Theme.EdgeIdle, false), (1, Theme.EdgeIdle, false)]
            : [.. slots.Select(s => s?.Window is not { } w ? (0, Colors.Transparent, false) : w.Reading == ReadingState.Current ? (w.Fill(), w.Status().OnDark(), w.Status() >= QuotaStatus.Serious) : (w.Fill(), Color.FromRgb(0x5C, 0x64, 0x73), false))];
        foreach (var (fill, color, tight) in items)
        {
            var bar = new Border { Background = color.Brush(), CornerRadius = new(2) };
            if (wide) (bar.Width, bar.HorizontalAlignment) = (WideCell * fill, HorizontalAlignment.Left);
            else (bar.Height, bar.VerticalAlignment) = (Cell * fill, VerticalAlignment.Bottom);
            cells.Children.Add(new Border
            {
                Width = wide ? WideCell : 4, Height = wide ? 4 : Cell, CornerRadius = new(2), Child = bar,
                Margin = cells.Children.Count == 0 ? default : wide ? new(Space, 0, 0, 0) : new(0, Space, 0, 0),
                Background = (tight ? Theme.Fade(color, 0.55) : Color.FromRgb(0x2C, 0x31, 0x3C)).Brush(),
            });
        }
        return cells;
    }

    static Border Frame(UIElement child, Side side, bool thin)
    {
        var wide = side == Side.Top;
        var round = thin ? 5 : 8;
        return new()
        {
            Child = child, Background = Color.FromRgb(0x0E, 0x10, 0x15).Brush(), BorderBrush = Color.FromArgb(0x60, 255, 255, 255).Brush(),
            Padding = thin ? wide ? new(Pad - 1, 2, Pad - 1, 1) : new(side == Side.Right ? 1 : 2, Pad - 1, side == Side.Right ? 2 : 1, Pad - 1)
                : wide ? new(11, 2, 11, 3) : new(4, 9, 4, 9),
            BorderThickness = side switch { Side.Top => new(1, 0, 1, 1), Side.Right => new(1, 1, 0, 1), _ => new(0, 1, 1, 1) },
            CornerRadius = side switch { Side.Top => new(0, 0, round, round), Side.Right => new(round, 0, 0, round), _ => new(0, round, round, 0) },
        };
    }
}

/// 面板窗口。圆角和阴影交给系统（DWM），比透明窗口省内存；点击也不抢走输入焦点。
sealed class PanelWindow : Window
{
    public PopoverView View { get; }

    public PanelWindow(PopoverView view)
    {
        View = view;
        Title = "PulseBar";
        (WindowStyle, ResizeMode, ShowInTaskbar, Topmost, ShowActivated) = (WindowStyle.None, ResizeMode.NoResize, false, true, false);
        WindowStartupLocation = WindowStartupLocation.Manual;
        Content = view;
        SourceInitialized += (_, _) =>
        {
            var hwnd = new WindowInteropHelper(this).Handle;
            Native.MakeTool(hwnd);
            Native.SetWindowAttribute(hwnd, Native.CornerPreference, Native.CornerRound);
        };
    }
}

/// 细条和面板的开合、拖动、吸附。
sealed class DockController
{
    static readonly TimeSpan OpenDelay = TimeSpan.FromMilliseconds(150), CloseDelay = TimeSpan.FromMilliseconds(400), SlideTime = TimeSpan.FromMilliseconds(160);

    readonly AppState state;
    readonly EdgeTab tab = new();
    readonly PanelWindow panel;
    readonly DispatcherTimer dwell = new() { Interval = OpenDelay }, watch = new() { Interval = TimeSpan.FromMilliseconds(50) }, trim = new() { Interval = TimeSpan.FromSeconds(3) };
    readonly IntPtr tabHandle, panelHandle;
    DockPlace place;
    PixelRect panelRect;
    DateTime? leftAt;
    DateTime closedAt;
    /// 从托盘打开时鼠标离面板很远，进来过一次才开始按“移开就收回”算。
    bool entered;
    bool dragging, suspended, quitting;
    (int X, int Y)? pressed;
    EventHandler? slide;

    /// 测试时换掉真实鼠标。
    public Func<(int X, int Y)> Cursor { get; init; } = Native.CursorPosition;
    public Func<bool> ButtonDown { get; init; } = () => Native.GetAsyncKeyState(1) < 0;

    public bool IsOpen { get; private set; }
    public DockPlace Place => place;
    public PopoverView View => panel.View;
    public PixelRect TabRect { get; private set; }
    public PixelRect PanelRect => panelRect;
    bool Floating => place.X is not null;

    public DockController(AppState state)
    {
        this.state = state;
        place = state.Dock;
        panel = new(new PopoverView(state));
        tabHandle = new WindowInteropHelper(tab).EnsureHandle();
        panelHandle = new WindowInteropHelper(panel).EnsureHandle();
        HwndSource.FromHwnd(tabHandle).AddHook(Hook);
        Native.WatchFullScreen(tabHandle, true);

        dwell.Tick += (_, _) => { if (ButtonDown()) return; dwell.Stop(); Open(); }; // 按着键经过（比如拖滚动条）时先不展开
        watch.Tick += (_, _) => Watch();
        trim.Tick += (_, _) => { trim.Stop(); if (!IsOpen) Trim(); };
        tab.MouseEnter += (_, _) => { if (pressed is null) dwell.Start(); };
        tab.MouseLeave += (_, _) => dwell.Stop();
        tab.MouseLeftButtonDown += (_, _) => { dwell.Stop(); pressed = Cursor(); tab.CaptureMouse(); };
        tab.MouseMove += (_, _) => DragTab();
        tab.MouseLeftButtonUp += (_, _) => { var moved = dragging; EndTabDrag(); if (!moved) Open(); };
        tab.LostMouseCapture += (_, _) => EndTabDrag();
        View.HeaderPressed += DragPanel;
        View.PinChanged += Rearm;
        View.SettingsRequested = ShowSettings;
        View.ExportRequested = Export;
        panel.Deactivated += (_, _) => { if (IsOpen && !entered && !View.Pinned && !Floating) Close(); };
        panel.PreviewKeyDown += (_, e) => { if (View.HandleKey(e.Key)) e.Handled = true; else if (e.Key == Key.Escape && !Floating) Close(); };
        state.Changed += () => { if (quitting) return; ApplyTheme(); state.Carousel.Update(); if (IsOpen) View.Render(); PlaceTab(); };
        state.Carousel.Turned += () => { if (quitting) return; PlaceTab(turned: true); };
        state.SizeChanged += Replace;
        tab.Closing += (_, _) => quitting = true; // 退出时窗口逐个关闭，别再去显示已经关掉的
        panel.Closing += (_, _) => quitting = true;
    }

    public void Start() { state.Carousel.Update(); PlaceTab(); if (Floating) Open(); }

    // MARK: 开合

    public void Open(bool activate = false)
    {
        dwell.Stop();
        if (IsOpen) return;
        ApplyTheme();
        IsOpen = true;
        (entered, leftAt) = (!activate, null);
        Measure();
        View.Show(PopoverView.Page.Quotas);
        Move(panelHandle, SlideFrom(0));
        panel.Show();
        if (activate) panel.Activate();
        Slide();
        PlaceTab();
        Rearm();
        state.OnPopoverOpen();
    }

    public void Close()
    {
        if (!IsOpen || quitting) return;
        IsOpen = false;
        watch.Stop();
        StopSlide();
        View.Pinned = false;
        panel.Hide();
        View.Clear();
        state.ForgetDetails();
        closedAt = DateTime.UtcNow;
        trim.Stop();
        trim.Start();
        PlaceTab();
    }

    void ApplyTheme() => ApplyTheme(state);
    public static void ApplyTheme(AppState state) => Theme.Dark = state.Appearance switch { Appearance.Dark => true, Appearance.Light => false, _ => Theme.AppsDark };

    /// 点托盘图标。面板先因失去焦点收起、随后才收到点击时，不要又打开。
    public void Toggle()
    {
        if (IsOpen) Close();
        else if (DateTime.UtcNow - closedAt > TimeSpan.FromMilliseconds(250)) Open(activate: true);
    }

    /// 面板总在最前，会挡住配置窗口，所以先收起；固定或悬浮的留着。
    public void ShowSettings(SettingsTarget target)
    {
        if (!View.Pinned && !Floating) Close();
        ApplyTheme();
        SettingsWindow.Open(state, target);
    }

    /// 先算好再问存到哪里。面板和打开配置窗口时一样先收起；固定或悬浮的留着，保存窗口排在它前面。
    async void Export(int days)
    {
        try
        {
            var (name, data) = await state.UsageCsv(days);
            if (!View.Pinned && !Floating) Close();
            var dialog = new Microsoft.Win32.SaveFileDialog { FileName = name, DefaultExt = ".csv", Filter = "CSV|*.csv" };
            if ((IsOpen ? dialog.ShowDialog(panel) : dialog.ShowDialog()) == true) File.WriteAllBytes(dialog.FileName, data);
        }
        catch (Exception e)
        {
            var (title, reason) = (I18n.t("usage.export.failed"), Msg.From(e).Text);
            if (IsOpen) MessageBox.Show(panel, reason, title, MessageBoxButton.OK, MessageBoxImage.Warning);
            else MessageBox.Show(reason, title, MessageBoxButton.OK, MessageBoxImage.Warning);
        }
    }

    /// 固定或悬浮时一直开着，不用查鼠标。
    void Rearm()
    {
        leftAt = null;
        watch.IsEnabled = IsOpen && !View.Pinned && !Floating;
    }

    void Watch()
    {
        if (dragging) return;
        var (x, y) = Cursor();
        if (DockLayout.Inside(panelRect, place.Side, x, y)) (entered, leftAt) = (true, null);
        else if (!entered || ButtonDown()) leftAt = null;
        else if (leftAt is null) leftAt = DateTime.UtcNow;
        else if (DateTime.UtcNow - leftAt >= CloseDelay) Close();
    }

    /// 收起几秒后把界面用过的内存还给系统；马上又打开就不做，免得卡。
    public static void Trim()
    {
        GCSettings.LargeObjectHeapCompactionMode = GCLargeObjectHeapCompactionMode.CompactOnce;
        GC.Collect(2, GCCollectionMode.Aggressive, true, true);
    }

    /// 从所贴的边往里滑一小段。
    void Slide()
    {
        StopSlide();
        if (Floating || !SystemParameters.ClientAreaAnimation) { Move(panelHandle, panelRect); return; }
        var started = DateTime.UtcNow;
        slide = (_, _) =>
        {
            var t = Math.Min(1, (DateTime.UtcNow - started) / SlideTime);
            Move(panelHandle, SlideFrom(1 - Math.Pow(1 - t, 3)));
            if (t >= 1) StopSlide();
        };
        CompositionTarget.Rendering += slide;
    }

    void Measure()
    {
        var m = Monitor();
        View.SetZoom(DockLayout.Zoom(state.PanelSize), m.Scale);
        panelRect = DockLayout.Panel(m, place, tab.Render(state, place.Side, false), UI.Zoom);
    }

    PixelRect SlideFrom(double done)
    {
        if (Floating) return panelRect;
        var offset = (int)Math.Round(24 * (1 - done));
        return place.Side switch
        {
            Side.Top => panelRect with { Y = panelRect.Y - offset },
            Side.Left => panelRect with { X = panelRect.X - offset },
            _ => panelRect with { X = panelRect.X + offset },
        };
    }

    void StopSlide() { if (slide is not null) CompositionTarget.Rendering -= slide; slide = null; }

    // MARK: 位置

    MonitorArea Monitor()
    {
        var all = Native.Monitors();
        return all.FirstOrDefault(m => m.Name == place.Monitor) ?? all.First(m => m.Primary);
    }

    void PlaceTab(bool turned = false)
    {
        if (IsOpen || Floating || suspended) { dwell.Stop(); tab.Hide(); return; }
        TabRect = DockLayout.Tab(Monitor(), place, tab.Render(state, place.Side, turned));
        Move(tabHandle, TabRect);
        tab.Show();
    }

    /// 移到缩放不同的显示器时，系统会先按比例改一次大小，所以再设一次。
    public static void Move(IntPtr hwnd, PixelRect r)
    {
        Native.SetBounds(hwnd, r);
        if (Native.Bounds(hwnd) != r) Native.SetBounds(hwnd, r);
    }

    void Replace()
    {
        PlaceTab();
        if (!IsOpen) return;
        StopSlide();
        Measure();
        View.Render();
        Move(panelHandle, panelRect);
    }

    // MARK: 拖动

    void DragTab()
    {
        if (pressed is not { } from) return;
        var (x, y) = Cursor();
        if (!dragging && Math.Abs(x - from.X) + Math.Abs(y - from.Y) < 6) return;
        dragging = true;
        place = DockLayout.Nearest(Native.MonitorAt(x, y), x, y);
        PlaceTab();
    }

    void EndTabDrag()
    {
        if (pressed is null) return;
        var moved = dragging;
        (pressed, dragging) = (null, false);
        tab.ReleaseMouseCapture();
        if (moved) state.Dock = place;
    }

    void DragPanel()
    {
        StopSlide();
        var before = Native.Bounds(panelHandle);
        dragging = true;
        panel.DragMove(); // 松手才返回
        dragging = false;
        var after = Native.Bounds(panelHandle);
        if (Math.Abs(after.X - before.X) + Math.Abs(after.Y - before.Y) >= 6) Drop(after);
    }

    public void Drop(PixelRect at)
    {
        var (x, y) = Cursor();
        place = DockLayout.Drop(Native.MonitorAt(x, y), at);
        state.Dock = place;
        entered = true;
        Replace();
        Rearm();
    }

    // MARK: 系统消息

    IntPtr Hook(IntPtr hwnd, int message, IntPtr w, IntPtr l, ref bool handled)
    {
        if (message == Native.AppBarMessage && w == Native.FullScreenChanged)
        {
            var on = l != IntPtr.Zero;
            // 稍等一下再看前台窗口，通知到的时候它可能还没铺满。
            tab.Dispatcher.InvokeAsync(async () => { await Task.Delay(200); Suspend(on && Native.ForegroundCovers(Monitor().Bounds)); });
        }
        else if (message is 0x7E or 0x2E0 || message == 0x1A && w == 0x2F) tab.Dispatcher.InvokeAsync(Replace); // 分辨率、缩放、工作区变了
        else if (message == 0x1A && state.Appearance == Appearance.System && Theme.Dark != Theme.AppsDark) tab.Dispatcher.InvokeAsync(state.Redraw); // 系统换了深浅色
        else if (message == 0x1E) tab.Dispatcher.InvokeAsync(state.ClockChanged); // 系统的时间或时区变了
        return IntPtr.Zero;
    }

    /// 同一块屏幕上有全屏程序时先让开。
    void Suspend(bool on)
    {
        if (suspended == on) return;
        suspended = on;
        if (on) Close();
        PlaceTab();
        if (!on && Floating) Open();
    }

    public void Dispose() => Native.WatchFullScreen(tabHandle, false);
}

static partial class Native
{
    public const int AppBarMessage = 0x8002, FullScreenChanged = 2;

    [StructLayout(LayoutKind.Sequential)] struct NativePoint { public int X, Y; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct MonitorInfo { public int Size; public NativeRect Bounds, Work; public int Flags; [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string Name; }
    [StructLayout(LayoutKind.Sequential)] struct AppBarData { public int Size; public IntPtr Window; public int Message, Edge; public NativeRect Rect; public IntPtr Param; }
    delegate bool MonitorCallback(IntPtr monitor, IntPtr dc, IntPtr rect, IntPtr data);

    [DllImport("user32")] public static extern short GetAsyncKeyState(int key);
    [DllImport("user32")] static extern bool GetCursorPos(out NativePoint p);
    [DllImport("user32")] static extern bool EnumDisplayMonitors(IntPtr dc, IntPtr clip, MonitorCallback callback, IntPtr data);
    [DllImport("user32")] static extern IntPtr MonitorFromPoint(NativePoint p, int flags);
    [DllImport("user32", CharSet = CharSet.Unicode)] static extern bool GetMonitorInfoW(IntPtr monitor, ref MonitorInfo info);
    [DllImport("shcore")] static extern int GetDpiForMonitor(IntPtr monitor, int type, out int x, out int y);
    [DllImport("user32")] static extern bool SetWindowPos(IntPtr hwnd, IntPtr after, int x, int y, int w, int h, int flags);
    [DllImport("user32")] static extern bool GetWindowRect(IntPtr hwnd, out NativeRect r);
    [DllImport("user32")] static extern IntPtr GetWindowLongPtrW(IntPtr hwnd, int index);
    [DllImport("user32")] static extern IntPtr SetWindowLongPtrW(IntPtr hwnd, int index, IntPtr value);
    [DllImport("user32")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32", CharSet = CharSet.Unicode)] static extern int GetClassNameW(IntPtr hwnd, char[] name, int size);
    [DllImport("shell32")] static extern IntPtr SHAppBarMessage(int message, ref AppBarData data);

    static PixelRect Rect(NativeRect r) => new(r.Left, r.Top, r.Right - r.Left, r.Bottom - r.Top);

    public static (int, int) CursorPosition() { GetCursorPos(out var p); return (p.X, p.Y); }
    public static PixelRect Bounds(IntPtr hwnd) { GetWindowRect(hwnd, out var r); return Rect(r); }
    /// 不激活、不改层级。
    public static void SetBounds(IntPtr hwnd, PixelRect r) => SetWindowPos(hwnd, IntPtr.Zero, r.X, r.Y, r.Width, r.Height, 0x10 | 0x4 | 0x200);
    /// 工具窗口：不进 Alt+Tab，点击时不抢输入焦点。
    public static void MakeTool(IntPtr hwnd) => SetWindowLongPtrW(hwnd, -20, GetWindowLongPtrW(hwnd, -20) | 0x08000000 | 0x80);

    static MonitorArea Describe(IntPtr monitor)
    {
        var info = new MonitorInfo { Size = Marshal.SizeOf<MonitorInfo>() };
        GetMonitorInfoW(monitor, ref info);
        GetDpiForMonitor(monitor, 0, out var dpi, out _);
        return new(info.Name, Rect(info.Bounds), Rect(info.Work), dpi / 96.0, (info.Flags & 1) != 0);
    }

    public static List<MonitorArea> Monitors()
    {
        List<MonitorArea> all = [];
        EnumDisplayMonitors(IntPtr.Zero, IntPtr.Zero, (m, _, _, _) => { all.Add(Describe(m)); return true; }, IntPtr.Zero);
        return all;
    }

    public static MonitorArea MonitorAt(int x, int y) => Describe(MonitorFromPoint(new() { X = x, Y = y }, 2));

    /// 让系统在全屏程序出现或消失时发消息，不用自己定时查。
    public static void WatchFullScreen(IntPtr hwnd, bool on)
    {
        var data = new AppBarData { Size = Marshal.SizeOf<AppBarData>(), Window = hwnd, Message = AppBarMessage };
        SHAppBarMessage(on ? 0 : 1, ref data);
    }

    public static bool ForegroundCovers(PixelRect screen)
    {
        var hwnd = GetForegroundWindow();
        var name = new char[64];
        var shell = new string(name, 0, GetClassNameW(hwnd, name, name.Length)) is "Progman" or "WorkerW"; // 桌面本身也铺满屏幕
        return !shell && Bounds(hwnd).Covers(screen);
    }
}
