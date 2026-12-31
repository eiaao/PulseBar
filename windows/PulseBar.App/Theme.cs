using System.IO;
using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using Microsoft.Win32;

namespace PulseBar;

/// 颜色和 macOS 版 Theme.swift 一致，每个都有浅、深两个值。
static class Theme
{
    public static bool Dark { get; set; } = true;

    static int Setting(string name) =>
        Registry.GetValue(@"HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize", name, 1) as int? ?? 1;
    public static bool AppsDark => Setting("AppsUseLightTheme") == 0;
    /// 任务栏的深浅可以和应用不同。
    public static bool TaskbarDark => Setting("SystemUsesLightTheme") == 0;

    static Color Rgb(uint v) => Color.FromRgb((byte)(v >> 16), (byte)(v >> 8), (byte)v);
    static Color Pair(uint light, uint dark) => Rgb(Dark ? dark : light);
    static Color Alpha(double light, double dark) => Dark ? Fade(Colors.White, dark) : Fade(Colors.Black, light);
    public static Color Fade(Color c, double opacity) => Color.FromArgb((byte)Math.Round(c.A * opacity), c.R, c.G, c.B);

    // 深色的次要文字比 macOS 版亮一档：普通屏幕上细字更容易发暗。
    public static Color CanvasTop => Pair(0xF6F7F9, 0x101217);
    public static Color CanvasBottom => Pair(0xEEF0F4, 0x0C0D11);
    public static Color CardFill => Pair(0xFFFFFF, 0x171A21);
    public static Color CardElevated => Pair(0xFFFFFF, 0x1D212A);
    public static Color BorderTop => Alpha(0.09, 0.13);
    public static Color BorderBottom => Alpha(0.13, 0.035);
    public static Color Hairline => Alpha(0.10, 0.075);
    public static Color TextPrimary => Pair(0x171A21, 0xF1F4F9);
    public static Color TextSecondary => Pair(0x4C5566, 0xA3ADBF);
    public static Color TextMuted => Pair(0x5F697B, 0x7C869A);
    public static Color Cyan => Pair(0x006C9E, 0x38C7F5);
    public static Color Emerald => Pair(0x00734A, 0x29D494);
    public static Color Amber => Pair(0x8F5200, 0xFAAE33);
    public static Color Orange => Pair(0xB0440F, 0xEC835A);
    public static Color Coral => Pair(0xC42434, 0xF75C66);
    public static Color Indigo => Pair(0x5447D9, 0x7A70FA);
    /// 贴边细条两种主题下都是深底。
    public static readonly Color EdgeIdle = Rgb(0x38C7F5);
    public static Color Ink(double opacity = 1) => Alpha(opacity, opacity);
    public static Color Well(double dark) => Fade(Colors.Black, Dark ? dark : dark * 0.17);

    public static Brush Brush(this Color c) { var b = new SolidColorBrush(c); b.Freeze(); return b; }
    public static Brush Gradient(Color from, Color to, Point start, Point end) { var b = new LinearGradientBrush(from, to, start, end); b.Freeze(); return b; }
    public static Brush Vertical(Color top, Color bottom) => Gradient(top, bottom, new(0, 0), new(0, 1));

    public static readonly FontFamily Sans = new("Segoe UI Variable Text, Segoe UI, Microsoft YaHei UI");
    public static readonly FontFamily Mono = new("Cascadia Mono, Consolas, Microsoft YaHei UI");
    public static readonly FontFamily Number = new("Segoe UI Variable Display, Segoe UI, Microsoft YaHei UI");
    public static readonly FontFamily Icons = new("Segoe Fluent Icons, Segoe MDL2 Assets");

    /// 每家的品牌色；浅色里压暗，否则在白底上看不清。
    public static Color Brand(string id, bool? dark = null)
    {
        var (r, g, b) = id switch
        {
            "claude" => (0.88, 0.50, 0.36), "codex" => (0.16, 0.82, 0.62), "antigravity" => (0.33, 0.62, 1.00), "deepseek" => (0.34, 0.52, 1.00),
            "kimi" => (0.18, 0.84, 0.78), "minimax" => (0.98, 0.34, 0.46), "cursor" => (0.30, 0.78, 0.98), "zai" => (0.25, 0.72, 0.98),
            "opencode" => (0.98, 0.70, 0.40), "openrouter" => (0.58, 0.54, 1.00), "mimo" => (1.00, 0.48, 0.16), "ollama" => (0.72, 0.76, 0.82), "volcengine" => (0.16, 0.62, 1.00), "copilot" => (0.62, 0.50, 0.98), "moonshot" => (0.45, 0.58, 0.98), "factory" => (0.93, 0.45, 0.20), "stepfun" => (0.22, 0.56, 1.00), "mistral" => (1.00, 0.48, 0.18), "xai" => (0.62, 0.68, 0.78), "sakana" => (0.93, 0.30, 0.22), "commandcode" => (0.55, 0.80, 0.45), "bailian" => (0.38, 0.36, 0.93), "qwen" => (0.38, 0.36, 0.93), "grok" => (0.45, 0.47, 0.52), "qoder" => (0.12, 0.66, 0.42), "muse" => (0.10, 0.46, 0.98), _ => (0.22, 0.78, 0.96),
        };
        var k = dark ?? Dark ? 255 : 255 * 0.7;
        return Color.FromRgb((byte)(r * k), (byte)(g * k), (byte)(b * k));
    }

    /// 有图标的品牌，按选图标时的次序。
    public static readonly string[] Brands = ["claude", "codex", "antigravity", "cursor", "kimi", "moonshot", "zai", "minimax", "deepseek", "opencode", "openrouter", "mimo", "ollama", "volcengine", "stepfun", "copilot", "mistral", "xai", "sakana", "commandcode", "bailian", "qwen", "grok", "qoder", "muse"];
    static readonly Dictionary<(string, bool), ImageSource> logos = [];

    /// 没有图标时写的字母，和 macOS 版一样。Factory 的官方图标没有给使用许可。
    public static string Letters(string id) => id == "factory" ? "F" : id[..Math.Min(2, id.Length)].ToUpperInvariant();

    /// 在 `area` 正中画图标，没有图标的写字母。
    public static void DrawMark(DrawingContext dc, string id, Rect area, bool? dark = null)
    {
        var center = new Point(area.X + area.Width / 2, area.Y + area.Height / 2);
        if (Logo(id, dark) is { } logo)
        {
            var k = Math.Min(area.Width / logo.Width, area.Height / logo.Height);
            dc.DrawImage(logo, new(center.X - logo.Width * k / 2, center.Y - logo.Height * k / 2, logo.Width * k, logo.Height * k));
            return;
        }
        var text = new FormattedText(Letters(id), System.Globalization.CultureInfo.InvariantCulture, FlowDirection.LeftToRight, new(Sans, FontStyles.Normal, FontWeights.Bold, FontStretches.Normal), area.Height * 0.8, Brand(id, dark).Brush(), 1);
        dc.DrawText(text, new(center.X - text.Width / 2, center.Y - text.Height / 2));
    }

    /// 别的电脑版本较新时，同步来的图标这一版可能没有，这时为空。
    public static ImageSource? Logo(string id, bool? dark = null)
    {
        if (!Brands.Contains(id)) return null;
        var key = (id, dark ?? Dark);
        if (logos.TryGetValue(key, out var known)) return known;
        var file = id switch { "codex" => "codex-knot", "kimi" => "kimi-dark", _ => id };
        using var stream = Application.GetResourceStream(new Uri($"/PulseBar;component/logos/{file}.png", UriKind.Relative)).Stream;
        var image = new BitmapImage();
        image.BeginInit();
        image.CacheOption = BitmapCacheOption.OnLoad;
        image.DecodePixelWidth = 64; // 最大只显示到 40 左右，不用整张放进内存
        image.StreamSource = stream;
        image.EndInit();
        return logos[key] = Adapt(image, key.Item2);
    }

    /// 黑色标放到深底、白色标放到浅底时，把其中的黑白灰反过来；彩色部分保留。
    static ImageSource Adapt(BitmapSource image, bool dark)
    {
        var bgra = new FormatConvertedBitmap(image, PixelFormats.Bgra32, null, 0);
        var stride = bgra.PixelWidth * 4;
        var p = new byte[stride * bgra.PixelHeight];
        bgra.CopyPixels(p, stride, 0);
        static double Level(byte[] p, int i) => (p[i] + p[i + 1] + p[i + 2]) / 765.0;
        static double Saturation(byte[] p, int i) => (Math.Max(p[i], Math.Max(p[i + 1], p[i + 2])) - Math.Min(p[i], Math.Min(p[i + 1], p[i + 2]))) / 255.0;
        var opaque = Enumerable.Range(0, p.Length / 4).Select(i => i * 4).Where(i => p[i + 3] > 64).ToList();
        var level = opaque.Average(i => Level(p, i));
        if (opaque.Average(i => Saturation(p, i)) < 0.18 && (dark ? level < 0.26 : level > 0.74))
            for (var i = 0; i < p.Length; i += 4)
                if (Saturation(p, i) < 0.25) for (var c = 0; c < 3; c++) p[i + c] = (byte)(255 - p[i + c]);
        var result = BitmapSource.Create(bgra.PixelWidth, bgra.PixelHeight, 96, 96, PixelFormats.Bgra32, null, p, stride);
        result.Freeze();
        return result;
    }
}

enum QuotaStatus { Good, Warn, Serious, Critical }

static class QuotaStatusExtensions
{
    public static QuotaStatus Status(this QuotaWindow w) => w.Remaining >= 50 ? QuotaStatus.Good : w.Remaining >= 25 ? QuotaStatus.Warn : w.Remaining >= 10 ? QuotaStatus.Serious : QuotaStatus.Critical;
    /// 数字怎么写：待刷新的不写旧数，也不猜是满的。
    public static string Shown(this QuotaWindow w) => w.Reading == ReadingState.Awaiting ? "—" : Metric.Percent(w.Remaining);
    /// 圆点、圆环和进度条的颜色；上次的值由外面整块变淡。
    public static Color Tint(this QuotaWindow w) => w.Reading == ReadingState.Awaiting ? Theme.TextMuted : w.Status().Color();
    /// 数字的颜色：只有现在的值才标急。
    public static Color Ink(this QuotaWindow w) => w.Reading == ReadingState.Awaiting ? Theme.TextMuted : w.Reading == ReadingState.LastKnown || w.Status() == QuotaStatus.Good ? Theme.TextPrimary : w.Status().Color();
    /// 圆环和进度条填多少，0–1。
    public static double Fill(this QuotaWindow w) => w.Reading == ReadingState.Awaiting ? 0 : w.Remaining / 100;
    public static Color Color(this QuotaStatus s) => s switch { QuotaStatus.Good => Theme.Emerald, QuotaStatus.Warn => Theme.Amber, QuotaStatus.Serious => Theme.Orange, _ => Theme.Coral };
    public static Color OnDark(this QuotaStatus s) => s switch { QuotaStatus.Good => Rgb(0x29D494), QuotaStatus.Warn => Rgb(0xFAAE33), QuotaStatus.Serious => Rgb(0xEC835A), _ => Rgb(0xF75C66) };
    static Color Rgb(uint v) => System.Windows.Media.Color.FromRgb((byte)(v >> 16), (byte)(v >> 8), (byte)v);
    public static string Label(this QuotaStatus s) => I18n.t("quota.status." + s.ToString().ToLowerInvariant());
    public static string Icon(this QuotaStatus s) => s switch { QuotaStatus.Good => Icons.Good, QuotaStatus.Warn => Icons.Dot, QuotaStatus.Serious => Icons.Warning, _ => Icons.Error };
}

/// Segoe Fluent Icons 的字符。
static class Icons
{
    public const string Good = "\uEC61", Pin = "\uE718", Pinned = "\uE840", Dot = "\uE91F", Warning = "\uE814", Error = "\uEB90", Refresh = "\uE72C", Settings = "\uE713", Power = "\uE7E8",
        Pulse = "M1,8.5 L4,8.5 L6,3 L9.5,13.5 L11.5,8.5 L15,8.5", Gauge = "M8,1.2 A6.8,6.8 0 1 1 7.99,1.2 M8,9 L11,5.6 M4.2,9 L4.3,9 M8,4.4 L8,4.5",
        Bars = "M2.5,15 L2.5,7 M6.5,15 L6.5,2 M10.5,15 L10.5,5 M14.5,15 L14.5,9", Back = "\uE76B", Previous = "M8,4 L4,8 L8,12 M12.5,4 L8.5,8 L12.5,12", Next = "M8,4 L12,8 L8,12 M3.5,4 L7.5,8 L3.5,12", Down = "\uE70D", Up = "\uE70E", Remove = "\uE74D", Right = "\uE76C",
        Sliders = "\uE9E9", Ticket = "\uE8EC", Clock = "\uE823", Calendar = "\uE787", Info = "\uE946", Grid = "\uE80A", Chip = "\uE950", Edit = "\uE70F", Close = "\uE711", Key = "\uE8D7", Globe = "\uE774", Command = "\uE756", Database = "\uE8F1", File = "\uE8A5", Search = "\uE721", Clear = "\uE894", Link = "\uE71B",
        Devices = "\uE977", Several = "M5,2.5 L14.5,2.5 L14.5,9 L5,9 Z M2.5,5.5 L1.5,5.5 L1.5,12.5 L11,12.5 L11,11.5", Pc = "\uE977", Laptop = "\uE7F8", Offline = "\uF384", More = "\uE712", Antenna = "\uEC05", Copy = "\uE8C8", Trend = "M1.5,1.5 L1.5,14.5 L15,14.5 M4,11 L7,7 L9.5,9 L14,3.5", Folder = "\uE8B7", Download = "\uE896", Question = "\uE9CE", Bell = "\uEA8F", Edge = "M1.5,2.5 L14.5,2.5 L14.5,13.5 L1.5,13.5 Z M5,2.5 L5,5.5 L11,5.5 L11,2.5", Export = "\uEDE1";
}
