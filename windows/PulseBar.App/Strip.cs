using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Threading;
using static PulseBar.I18n;

namespace PulseBar;

enum StripKind { Quota, Tokens, Tpm, Rpm }

/// 信息条的内容和轮换，对应 macOS 版的状态栏设置。
sealed class StripSettings
{
    public sealed record Item(StripKind Kind, bool On = true);
    public static readonly int[] Counts = [1, 2, 3, 4, 5], Intervals = [4, 6, 10, 15];

    /// 只显示 8 像素的细条，不显示文字。
    public bool Thin { get; set; }
    public List<Item> Items { get; set; } = Standard();
    public int Count { get; set; } = 3;
    public bool Rotates { get; set; }
    public int Seconds { get; set; } = 6;

    static List<Item> Standard() => [.. Enum.GetValues<StripKind>().Select(k => new Item(k))];

    /// 设置文件被改坏时用默认值：四项必须各有一个。
    public StripSettings Checked()
    {
        if (Items.Select(i => i.Kind).Order().SequenceEqual(Enum.GetValues<StripKind>()) is false) Items = Standard();
        if (!Counts.Contains(Count)) Count = 3;
        if (!Intervals.Contains(Seconds)) Seconds = 6;
        return this;
    }

    public bool Shows(StripKind kind) => Items.Any(i => i.Kind == kind && i.On);
}

/// 信息条现在该显示哪几个来源。来源比显示数量多时按间隔换下一组；不需要轮换时计时器是停的。
sealed class StripCarousel
{
    readonly AppState state;
    readonly DispatcherTimer timer = new();
    int start;
    public event Action? Turned;

    public StripCarousel(AppState state)
    {
        this.state = state;
        timer.Tick += (_, _) => { start = (start + state.Strip.Count) % Math.Max(1, Eligible.Count); Turned?.Invoke(); };
    }

    /// 有剩余百分比的来源，最紧的在前。
    public List<QuotaEntry> Eligible => WithQuota(state.LiveEntries);
    public static List<QuotaEntry> WithQuota(IEnumerable<QuotaEntry> entries) => [.. entries.Where(e => e.State.Snapshot?.Tightest is not null)];
    public bool Rotating => timer.IsEnabled;

    public void Update()
    {
        var s = state.Strip;
        var needed = !s.Thin && s.Rotates && s.Shows(StripKind.Quota) && Eligible.Count > s.Count;
        if (!needed) start = 0;
        if (timer.Interval.TotalSeconds != s.Seconds) timer.Interval = TimeSpan.FromSeconds(s.Seconds);
        if (timer.IsEnabled != needed) timer.IsEnabled = needed;
    }

    /// 从 `start` 起取，末尾不够就从头补齐。
    public List<QuotaEntry> Shown
    {
        get
        {
            var all = Eligible;
            var count = state.Strip.Count;
            return all.Count <= count ? all : [.. Enumerable.Range(0, count).Select(i => all[(start + i) % all.Count])];
        }
    }
}

/// 信息条的画面。总是深底，和系统、面板的深浅无关。
static class Strip
{
    static readonly Color ink = Colors.White, red = Color.FromRgb(0xF7, 0x5C, 0x66), amber = Color.FromRgb(0xFA, 0xAE, 0x33);

    static TextBlock Label(string text, double size, Color color, bool bold) => new()
    {
        Text = text, FontSize = size, Foreground = color.Brush(), FontWeight = bold ? FontWeights.Bold : FontWeights.Normal, FontFamily = Theme.Number,
        VerticalAlignment = VerticalAlignment.Center, HorizontalAlignment = HorizontalAlignment.Center,
    };

    public static string Title(StripKind kind) => kind switch { StripKind.Quota => t("statusBar.quota"), StripKind.Tokens => t("statusBar.tokens"), StripKind.Tpm => "TPM", _ => "RPM" };

    /// 还没统计出来时为“—”。
    public static string Value(UsageSummary usage, StripKind kind) => kind switch
    {
        StripKind.Tokens => usage.IsEmpty ? "—" : Metric.Tokens(usage.Totals(1).Tokens),
        StripKind.Tpm => usage.Rates is { } r ? Metric.Tokens(Math.Round(r.Current.Tpm)) : "—",
        _ => usage.Rates is { } r ? Metric.Rpm(r.Current.Rpm) : "—",
    };

    /// `wide` 为横排一行，否则竖排一列。`turned` 表示刚换到下一组，新的一组滑入。
    public static FrameworkElement Build(AppState state, bool wide, bool turned = false)
    {
        List<UIElement?> parts = [];
        foreach (var item in state.Strip.Items.Where(i => i.On))
        {
            if (item.Kind != StripKind.Quota)
            {
                var name = Label(item.Kind == StripKind.Tokens ? t("statusBar.today") : Title(item.Kind), 11, Theme.Fade(ink, 0.6), false);
                var value = Label(Value(state.StripUsage, item.Kind), wide ? 12 : 11, ink, true);
                parts.Add(wide ? UI.H(4, name, value) : UI.V(0, name, value));
                continue;
            }
            var shown = state.Carousel.Shown;
            if (shown.Count == 0) continue;
            var group = shown.Select(e =>
            {
                var left = e.State.Snapshot!.Tightest!.Remaining;
                var percent = Label(Metric.Percent(left), wide ? 12 : 11, left <= 15 ? red : ink, true);
                (percent.MinWidth, percent.TextAlignment) = (26, wide ? TextAlignment.Left : TextAlignment.Center); // 轮换时宽度少跳
                return (UIElement)(wide ? UI.H(4, new StripRing(e.Source.BrandId, left), percent) : UI.V(1, new StripRing(e.Source.BrandId, left), percent));
            }).ToArray();
            var quotas = wide ? UI.H(8, group) : UI.V(7, group);
            if (turned) SlideIn(quotas);
            parts.Add(quotas);
        }
        if (parts.Count == 0) parts.Add(UI.Icon(Icons.Pulse, 14, Theme.EdgeIdle));
        return wide ? UI.H(12, [.. parts]) : UI.V(8, [.. parts]);
    }

    static void SlideIn(FrameworkElement e)
    {
        if (!SystemParameters.ClientAreaAnimation) return;
        var move = new TranslateTransform();
        e.RenderTransform = move;
        var time = TimeSpan.FromMilliseconds(220);
        move.BeginAnimation(TranslateTransform.YProperty, new DoubleAnimation(9, 0, time) { EasingFunction = new CubicEase { EasingMode = EasingMode.EaseOut } });
        e.BeginAnimation(UIElement.OpacityProperty, new DoubleAnimation(0, 1, time));
    }

    sealed class StripRing : Drawn
    {
        readonly string brand;
        readonly double left;
        public StripRing(string brand, double left)
        {
            (this.brand, this.left) = (brand, left);
            (Width, Height, HorizontalAlignment, VerticalAlignment) = (18, 18, HorizontalAlignment.Center, VerticalAlignment.Center);
            RenderOptions.SetBitmapScalingMode(this, BitmapScalingMode.HighQuality);
        }

        protected override void OnRender(DrawingContext dc)
        {
            var center = new Point(9, 9);
            dc.DrawEllipse(null, Stroke(Theme.Fade(ink, 0.22), 1.8), center, 8, 8);
            var color = left <= 15 ? red : left <= 30 ? amber : Theme.Brand(brand, dark: true);
            if (left > 0.5) Arc(dc, center, 8, Math.Clamp(left / 100, 0.01, 1), Stroke(color, 2, round: true));
            Theme.DrawMark(dc, brand, new(4, 4, 10, 10), dark: true);
        }
    }
}
