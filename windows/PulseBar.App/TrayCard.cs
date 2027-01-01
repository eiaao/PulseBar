using System.Windows;
using System.Windows.Controls;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Effects;
using static PulseBar.I18n;

namespace PulseBar;

/// 托盘卡片放在哪、放得下几行。只做计算，不碰窗口。
static class TrayCardLayout
{
    const double Gap = 8;

    enum Edge { Top, Left, Right, Bottom }

    /// 任务栏在哪边：工作区让出来的那边。自动隐藏的任务栏不占工作区，这时看图标离哪边最近。
    static Edge Taskbar(MonitorArea m, PixelRect icon)
    {
        var (b, w) = (m.Bounds, m.Work);
        var (edge, taken) = new[] { (Edge.Bottom, b.Bottom - w.Bottom), (Edge.Top, w.Y - b.Y), (Edge.Left, w.X - b.X), (Edge.Right, b.Right - w.Right) }.MaxBy(e => e.Item2);
        if (taken > 0) return edge;
        return new[] { (Edge.Bottom, b.Bottom - icon.Bottom), (Edge.Top, icon.Y - b.Y), (Edge.Left, icon.X - b.X), (Edge.Right, b.Right - icon.Right) }.MinBy(e => e.Item2).Item1;
    }

    /// 卡片最高能有多高（未乘屏幕缩放），再高就会盖住图标或超出屏幕。
    public static double Room(MonitorArea m, PixelRect icon)
    {
        var w = m.Work;
        var pixels = Taskbar(m, icon) switch { Edge.Bottom => Math.Min(icon.Y, w.Bottom) - w.Y, Edge.Top => w.Bottom - Math.Max(icon.Bottom, w.Y), _ => w.Height };
        return pixels / m.Scale - 2 * Gap;
    }

    /// 从任务栏往屏幕里放，对着图标居中，不超出工作区。
    public static PixelRect Place(MonitorArea m, PixelRect icon, Size card)
    {
        var w = m.Work;
        int gap = (int)Math.Round(Gap * m.Scale), width = (int)Math.Ceiling(card.Width * m.Scale), height = (int)Math.Ceiling(card.Height * m.Scale);
        int x = icon.X + (icon.Width - width) / 2, y = icon.Y + (icon.Height - height) / 2;
        (x, y) = Taskbar(m, icon) switch
        {
            Edge.Bottom => (x, icon.Y - gap - height), Edge.Top => (x, icon.Bottom + gap),
            Edge.Left => (icon.Right + gap, y), _ => (icon.X - gap - width, y),
        };
        return new(Math.Max(w.X + gap, Math.Min(w.Right - gap - width, x)), Math.Max(w.Y + gap, Math.Min(w.Bottom - gap - height, y)), width, height);
    }

    /// 列出几个订阅。放不下时少列几个，腾出一行写还有几个。
    public static int Shown(int count, double room, double row, double more) => count * row <= room ? count : Math.Max(0, (int)((room - more) / row));
}

/// 鼠标停在托盘图标上时的小卡片，代替系统的文字提示。只用来看：不接收鼠标，不抢焦点。
sealed class TrayCard : Window
{
    const double CardWidth = 296, Row = 39, More = 24, Foot = 31, Pad = 6, Column = 70, Shade = 20, NameGap = 4;

    public TrayCard()
    {
        Title = "PulseBar Tray Card";
        (WindowStyle, ResizeMode, ShowInTaskbar, Topmost, ShowActivated, AllowsTransparency) = (WindowStyle.None, ResizeMode.NoResize, false, true, false, true);
        (Background, WindowStartupLocation, UseLayoutRounding) = (Brushes.Transparent, WindowStartupLocation.Manual, true);
        SourceInitialized += (_, _) => { var hwnd = new WindowInteropHelper(this).Handle; Native.MakeTool(hwnd); Native.LetMouseThrough(hwnd); };
    }

    public void ShowAt(PixelRect icon, AppState state)
    {
        var m = Native.MonitorAt(icon.X + icon.Width / 2, icon.Y + icon.Height / 2);
        DockController.ApplyTheme(state);
        var card = Build(state.LiveEntries, state.StripUsage, TrayCardLayout.Room(m, icon), m.Scale, state.Slots);
        card.Measure(new(double.PositiveInfinity, double.PositiveInfinity));
        var at = TrayCardLayout.Place(m, icon, card.DesiredSize);
        // 阴影画在卡片外面，窗口四周多留一圈。
        var shadow = new Border { Background = Theme.CanvasBottom.Brush(), CornerRadius = card.CornerRadius, Effect = new DropShadowEffect { BlurRadius = 16, ShadowDepth = 3, Direction = 270, Opacity = Theme.Dark ? 0.5 : 0.22 } };
        Content = new Grid { Margin = new(Shade), Children = { shadow, card } };
        var shade = (int)Math.Round(Shade * m.Scale);
        var hwnd = new WindowInteropHelper(this).EnsureHandle();
        DockController.Move(hwnd, new(at.X - shade, at.Y - shade, at.Width + 2 * shade, at.Height + 2 * shade));
        Show();
        Native.RaiseTopmost(hwnd); // “隐藏的图标”小窗也总在最前，要排到它上面
    }

    /// 有剩余百分比的来源。
    public static List<QuotaEntry> WithQuota(IEnumerable<QuotaEntry> entries) => [.. entries.Where(e => e.State.Snapshot is { Windows.Count: > 0 })];

    /// `room` 是最高能有多高，`dpi` 是所在屏幕的缩放。`slots`：固定的窗口给不出数时，在最上面写明原因。
    public static Border Build(IReadOnlyList<QuotaEntry> live, UsageSummary usage, double room, double dpi, QuotaSlots? slots = null)
    {
        var before = (UI.Zoom, UI.Dpi);
        (UI.Zoom, UI.Dpi) = (1, dpi); // 字号按这块屏幕取整；面板可能开在另一块屏幕上
        try
        {
            var entries = WithQuota(live);
            var problems = (slots?.All ?? []).Where(s => s.Problem is not null).Select(s => Problem(s)).ToList();
            foreach (var note in problems) note.Measure(new(CardWidth - 26, double.PositiveInfinity));
            var shown = TrayCardLayout.Shown(entries.Count, room - Foot - 2 * Pad - 2 - problems.Sum(p => p.DesiredSize.Height), Row, More);
            var full = entries.Take(shown).All(FullNamesFit);
            var rows = new StackPanel { Margin = new(12, Pad, 12, Pad) };
            foreach (var note in problems) rows.Children.Add(note);
            foreach (var entry in entries.Take(shown)) rows.Children.Add(Line(entry, full, rows.Children.Count > 0));
            if (shown < entries.Count) rows.Children.Add(Note(t("quota.moreItems", ("count", entries.Count - shown)), More));
            if (entries.Count == 0 && Blank(live) is { } blank) rows.Children.Add(Note(blank, Row));
            var foot = new Border { Height = Foot, Padding = new(12, 0, 12, 0), Background = Theme.Ink(0.03).Brush(), BorderBrush = Theme.Hairline.Brush(), BorderThickness = new(0, rows.Children.Count > 0 ? 1 : 0, 0, 0), CornerRadius = new(0, 0, 9, 9), Child = Usage(usage) };
            var card = new Border
            {
                Width = CardWidth, CornerRadius = new(10), BorderThickness = new(1), BorderBrush = Theme.Ink(0.14).Brush(), Background = Theme.Vertical(Theme.CanvasTop, Theme.CanvasBottom),
                UseLayoutRounding = true, Child = rows.Children.Count > 0 ? new StackPanel { Children = { rows, foot } } : foot,
            };
            TextOptions.SetTextHintingMode(card, TextHintingMode.Fixed);
            return card;
        }
        finally { (UI.Zoom, UI.Dpi) = before; }
    }

    /// 一个额度都没有时写什么。只有余额类订阅时不写，只剩下面的用量。
    static string? Blank(IReadOnlyList<QuotaEntry> live) => live.Count == 0 ? t("quotaSources.page.empty")
        : live.FirstOrDefault(e => e.State.Snapshot is null) is { } waiting ? waiting.State.Error?.Text ?? t("quota.waitingFirstRefresh") : null;

    static FrameworkElement Note(string text, double height)
    {
        var note = UI.Text(text, 11, Theme.TextMuted);
        note.HorizontalAlignment = HorizontalAlignment.Center;
        return new Border { Height = height, Child = note };
    }

    static Border Problem(QuotaSlot slot)
    {
        var text = UI.Text(Strip.Tip(slot, DateTimeOffset.Now), 10.5, Theme.TextSecondary);
        text.TextWrapping = TextWrapping.Wrap;
        return new() { Padding = new(0, 5, 0, 6), Child = text };
    }

    static TextBlock Label(string text) => UI.Text(text, 10.5, Theme.TextSecondary);
    static TextBlock Percent(QuotaWindow w) => UI.Text(w.Shown(), 12, w.Ink(), FontWeights.Bold, font: Theme.Number);

    static string PairName(QuotaLayout layout, QuotaWindow w, bool full) => t((layout.Pairs.Any(p => p.Five == w) ? "window.fiveHour" : "window.weekly") + (full ? "" : ".short"));

    /// “每周”在有的语言里很长，和百分比并排放不下。有一行放不下，整张卡就都用短写法。
    static bool FullNamesFit(QuotaEntry entry) => QuotaLayout.Build(entry.Readings(DateTimeOffset.Now)) is var layout
        && (layout.Pairs.Count == 0 || layout.Primary.Take(2).All(w => Fits(PairName(layout, w, true), w)));

    static bool Fits(string name, QuotaWindow w)
    {
        var line = UI.H(NameGap, Label(name), Percent(w));
        line.Measure(new(double.PositiveInfinity, double.PositiveInfinity));
        return line.DesiredSize.Width <= Column;
    }

    static Border Line(QuotaEntry entry, bool full, bool ruled)
    {
        var layout = QuotaLayout.Build(entry.Readings(DateTimeOffset.Now));
        string Called(QuotaWindow w) => layout.Pairs.Count > 0 ? PairName(layout, w, full) : full && Fits(w.Label.Text, w) ? w.Label.Text : w.Label.Short.Text;
        List<QuotaWindow> main = [.. layout.Primary.Take(2)];
        // 只有一项时左边空着，名称长可以多占一点。
        var windows = UI.H(8, [.. main.Select(w => new StackPanel
        {
            MinWidth = Column, MaxWidth = main.Count == 1 ? 110 : Column, VerticalAlignment = VerticalAlignment.Center, Opacity = Origin.Opacity(w, entry, DateTimeOffset.Now),
            Children = { UI.Between(Label(Called(w)), Percent(w), NameGap), new RemainingBar(w) { Thin = true, Margin = new(0, 2, 0, 0) } },
        })]);
        var title = UI.Lead(8, UI.Badge(entry.Source.BrandId, 20), UI.Text(entry.Title, 12, Theme.TextPrimary, FontWeights.SemiBold));
        return new() { Height = Row, BorderBrush = Theme.Hairline.Brush(), BorderThickness = new(0, ruled ? 1 : 0, 0, 0), Child = Origin.Dim(UI.Between(title, windows, 8), entry) };
    }

    static Grid Usage(UsageSummary usage)
    {
        TextBlock Value(StripKind kind) => UI.Text(Strip.Value(usage, kind), 11, Theme.TextPrimary, FontWeights.SemiBold, font: Theme.Number);
        TextBlock Unit(string text) => UI.Text(text, 11, Theme.TextMuted);
        var rates = UI.H(4, Value(StripKind.Tpm), Unit("TPM"));
        rates.HorizontalAlignment = HorizontalAlignment.Center;
        return UI.Between(UI.H(4, Unit(t("statusBar.today")), Value(StripKind.Tokens)), UI.H(18, rates, UI.H(4, Value(StripKind.Rpm), Unit("RPM"))));
    }
}

static partial class Native
{
    /// 鼠标的移动和点击都落到下面的窗口上。只对透明窗口（AllowsTransparency）有效。
    public static void LetMouseThrough(IntPtr hwnd) => SetWindowLongPtrW(hwnd, -20, GetWindowLongPtrW(hwnd, -20) | 0x20);
    /// 排到所有总在最前的窗口上面，不激活、不改位置。
    public static void RaiseTopmost(IntPtr hwnd) => SetWindowPos(hwnd, -1, 0, 0, 0, 0, 0x10 | 0x2 | 0x1);
}
