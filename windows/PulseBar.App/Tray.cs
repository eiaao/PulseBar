using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Imaging;

namespace PulseBar;

static partial class Native
{
    public const int CornerPreference = 33, CornerRound = 2;
    [DllImport("dwmapi")] static extern int DwmSetWindowAttribute(IntPtr hwnd, int attribute, ref int value, int size);
    /// 标题栏颜色和窗口一致。Windows 10 不支持自定义颜色，只会变深或变浅。
    public static void PaintCaption(IntPtr hwnd, Color back, Color text, bool dark)
    {
        static int Bgr(Color c) => c.R | c.G << 8 | c.B << 16;
        SetWindowAttribute(hwnd, 20, dark ? 1 : 0);
        SetWindowAttribute(hwnd, 35, Bgr(back));
        SetWindowAttribute(hwnd, 36, Bgr(text));
    }
    public static void SetWindowAttribute(IntPtr hwnd, int attribute, int value) => DwmSetWindowAttribute(hwnd, attribute, ref value, 4);

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct NotifyIconData
    {
        public int Size; public IntPtr Window; public int Id, Flags, CallbackMessage; public IntPtr Icon;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string Tip;
        public int State, StateMask;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)] public string Info;
        public int Version;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)] public string InfoTitle;
        public int InfoFlags; public Guid Guid; public IntPtr BalloonIcon;
    }
    [StructLayout(LayoutKind.Sequential)] public struct NativeRect { public int Left, Top, Right, Bottom; }

    [StructLayout(LayoutKind.Sequential)] struct NotifyIconIdentifier { public int Size; public IntPtr Window; public int Id; public Guid Guid; }

    [DllImport("shell32", CharSet = CharSet.Unicode)] public static extern bool Shell_NotifyIconW(int message, ref NotifyIconData data);
    [DllImport("shell32")] static extern int Shell_NotifyIconGetRect(ref NotifyIconIdentifier icon, out NativeRect rect);
    /// 图标现在在屏幕上的位置；系统说不出来时为空。
    public static PixelRect? TrayIconBounds(IntPtr window, int id)
    {
        var icon = new NotifyIconIdentifier { Size = Marshal.SizeOf<NotifyIconIdentifier>(), Window = window, Id = id };
        return Shell_NotifyIconGetRect(ref icon, out var rect) >= 0 ? Rect(rect) : null;
    }
    [DllImport("user32", CharSet = CharSet.Unicode)] public static extern int RegisterWindowMessageW(string name);
    [DllImport("user32")] public static extern IntPtr CreateIconFromResourceEx(byte[] bits, int size, bool icon, int version, int width, int height, int flags);
    [DllImport("user32")] public static extern bool DestroyIcon(IntPtr icon);
    [DllImport("user32")] public static extern bool SetForegroundWindow(IntPtr hwnd);
    [DllImport("user32")] public static extern int GetSystemMetrics(int index);
    [DllImport("user32")] public static extern IntPtr CreatePopupMenu();
    [DllImport("user32", CharSet = CharSet.Unicode)] public static extern bool AppendMenuW(IntPtr menu, int flags, IntPtr id, string? text);
    [DllImport("user32")] public static extern int TrackPopupMenuEx(IntPtr menu, int flags, int x, int y, IntPtr hwnd, IntPtr p);
    [DllImport("user32")] public static extern bool DestroyMenu(IntPtr menu);
}

/// 托盘图标。直接用系统接口，不为它加载整个 WinForms。
sealed class Tray : IDisposable
{
    const int Callback = 0x8001, IconId = 1, Add = 0, Modify = 1, Delete = 2, SetVersion = 4;
    readonly HwndSource window = new(new HwndSourceParameters("PulseBar.Tray") { WindowStyle = 0, Width = 0, Height = 0 });
    readonly int taskbarCreated = Native.RegisterWindowMessageW("TaskbarCreated");
    readonly AppState state;
    readonly TrayCard card = new();
    readonly Action click;
    readonly (string Key, Action Action)[] menu;
    IntPtr icon;
    (string, bool)? shown;
    string tip = "PulseBar";

    public Tray(AppState state, Action click, params (string, Action)[] menu)
    {
        (this.state, this.click, this.menu) = (state, click, menu);
        window.AddHook(Hook);
        Draw(null, Colors.Transparent);
        Register();
        state.Changed += Update;
        Update();
    }

    /// 不加 0x80（NIF_SHOWTIP）：系统不显示自己的文字提示，改为通知我们显示卡片。文字仍要给，读屏软件读的是它。
    Native.NotifyIconData Data() => new()
    { Size = Marshal.SizeOf<Native.NotifyIconData>(), Window = window.Handle, Id = IconId, Flags = 1 | 2 | 4, CallbackMessage = Callback, Icon = icon, Tip = tip, Info = "", InfoTitle = "" };

    void Register()
    {
        var data = Data();
        Native.Shell_NotifyIconW(Add, ref data);
        data.Version = 4;
        Native.Shell_NotifyIconW(SetVersion, ref data);
    }

    /// 图标显示信息条的第一格：有固定的就是它，否则是剩余最少的那个窗口。文字说明列出全部，给读屏软件用。
    void Update()
    {
        var now = DateTimeOffset.Now;
        var first = state.Slots.All.FirstOrDefault();
        List<string> lines = [.. TrayCard.WithQuota(state.LiveEntries)
            .Select(e => $"{e.Title}  " + string.Join(" · ", QuotaLayout.Build(e.Readings(now)).Primary.Take(2).Select(w => $"{w.Label.Short} {w.Shown()}")) + (e.StaleAt(now) is { } at ? $" ({UI.ShortAgo(at, now)})" : ""))];
        if (first is { Pin: not null, IsCurrent: false }) lines.Insert(0, Strip.Tip(first, now).Split('\n')[0]);
        if (!state.StripUsage.IsEmpty)
        {
            var line = $"{I18n.t("statusBar.today")} {Metric.Tokens(state.StripUsage.Totals(1).Tokens)}";
            if (state.StripUsage.Rates is { } r) line += $" · {Metric.Tokens(Math.Round(r.Current.Tpm))} TPM · {Metric.Rpm(r.Current.Rpm)} RPM";
            // 系统最多收 127 个字，用量固定留在最后一行。
            while (lines.Count > 0 && string.Join("\n", lines).Length + line.Length + 1 > 127) lines.RemoveAt(lines.Count - 1);
            lines.Add(line);
        }
        tip = lines.Count == 0 ? "PulseBar" : string.Join("\n", lines);
        if (tip.Length > 127) tip = tip[..127];
        Draw(first is null ? null : first.Remaining is { } left ? Metric.Percent(left).TrimEnd('%') : "—", first is { IsCurrent: true, Window: { } w } ? w.Status().Color() : Theme.TextMuted);
        var data = Data();
        Native.Shell_NotifyIconW(Modify, ref data);
        if (card.IsVisible) ShowCard();
    }

    void ShowCard() { if (Native.TrayIconBounds(window.Handle, IconId) is { } at) card.ShowAt(at, state); }

    void Draw(string? number, Color color)
    {
        var dark = Theme.TaskbarDark;
        var key = (number + color, dark);
        if (shown == key) return;
        shown = key;
        var size = Math.Max(16, Native.GetSystemMetrics(49)); // 小图标尺寸，随缩放变化
        var old = icon;
        var png = Render(size, number, color, dark);
        icon = Native.CreateIconFromResourceEx(png, png.Length, true, 0x30000, size, size, 0);
        if (old != IntPtr.Zero) Native.DestroyIcon(old);
    }

    /// 上面是剩余百分比，下面是进度条；给不出数的写“—”、进度条是空的，没有额度时画脉搏标志。
    public static byte[] Render(int size, string? number, Color color, bool dark)
    {
        var visual = new DrawingVisual();
        using (var dc = visual.RenderOpen())
        {
            var ink = dark ? Colors.White : Colors.Black;
            dc.PushTransform(new ScaleTransform(size / 16.0, size / 16.0));
            if (number is null)
            {
                var g = Geometry.Parse("M0.5,8.5 L4,8.5 L6,3 L9.5,13.5 L11.5,8.5 L15.5,8.5");
                dc.DrawGeometry(null, new Pen(Color.FromRgb(0x38, 0xC7, 0xF5).Brush(), 1.7) { LineJoin = PenLineJoin.Round }, g);
            }
            else
            {
                var text = new FormattedText(number, CultureInfo.InvariantCulture, FlowDirection.LeftToRight, new Typeface(Theme.Number, FontStyles.Normal, FontWeights.Bold, FontStretches.Normal), number.Length > 2 ? 9 : 12, ink.Brush(), size / 16.0);
                dc.DrawText(text, new((16 - text.Width) / 2, 6 - text.Height / 2));
                dc.DrawRoundedRectangle(Theme.Fade(ink, 0.25).Brush(), null, new(0, 13, 16, 3), 1.5, 1.5);
                if (double.TryParse(number, CultureInfo.InvariantCulture, out var left)) dc.DrawRoundedRectangle(color.Brush(), null, new(0, 13, Math.Max(2, 16 * left / 100), 3), 1.5, 1.5);
            }
        }
        var bitmap = new RenderTargetBitmap(size, size, 96, 96, PixelFormats.Pbgra32);
        bitmap.Render(visual);
        var encoder = new PngBitmapEncoder { Frames = { BitmapFrame.Create(bitmap) } };
        using var stream = new MemoryStream();
        encoder.Save(stream);
        return stream.ToArray();
    }

    IntPtr Hook(IntPtr hwnd, int message, IntPtr w, IntPtr l, ref bool handled)
    {
        if (message == taskbarCreated) { card.Hide(); Register(); } // 资源管理器重启后要重新添加；旧托盘不会再通知鼠标移开
        if (message != Callback) return IntPtr.Zero;
        handled = true;
        switch ((int)(l.ToInt64() & 0xFFFF))
        {
            case 0x400 or 0x401: card.Hide(); click(); break; // 单击或键盘选中
            case 0x406: ShowCard(); break; // 鼠标停在图标上
            case 0x407: card.Hide(); break; // 鼠标移开
            case 0x7B: card.Hide(); ShowMenu((short)(w.ToInt64() & 0xFFFF), (short)(w.ToInt64() >> 16 & 0xFFFF)); break;
        }
        return IntPtr.Zero;
    }

    void ShowMenu(int x, int y)
    {
        var handle = Native.CreatePopupMenu();
        for (var i = 0; i < menu.Length; i++) Native.AppendMenuW(handle, 0, i + 1, I18n.t(menu[i].Key));
        Native.SetForegroundWindow(window.Handle); // 否则点别处时菜单不消失
        var chosen = Native.TrackPopupMenuEx(handle, 0x100 | 0x20, x, y, window.Handle, IntPtr.Zero);
        Native.DestroyMenu(handle);
        if (chosen > 0) menu[chosen - 1].Action();
    }

    public void Dispose()
    {
        state.Changed -= Update;
        var data = Data();
        Native.Shell_NotifyIconW(Delete, ref data);
        Native.DestroyIcon(icon);
        window.Dispose();
    }
}
