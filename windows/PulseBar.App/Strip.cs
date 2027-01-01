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

/// 信息条现在该显示哪几格。放不下的那一组按间隔换下一批；不需要轮换时计时器是停的。
sealed class StripCarousel
{
    readonly AppState state;
    readonly DispatcherTimer timer = new();
    int turn;
    public event Action? Turned;

    public StripCarousel(AppState state)
    {
        this.state = state;
        timer.Tick += (_, _) => { if (state.Slots.Overflow(state.Strip.Count) is { } o) turn = (turn + o.Room) % o.Count; Turned?.Invoke(); };
    }

    public bool Rotating => timer.IsEnabled;

    public void Update()
    {
        var s = state.Strip;
        var needed = !s.Thin && s.Rotates && s.Shows(StripKind.Quota) && state.Slots.Overflow(s.Count) is not null;
        if (!needed) turn = 0;
        if (timer.Interval.TotalSeconds != s.Seconds) timer.Interval = TimeSpan.FromSeconds(s.Seconds);
        if (timer.IsEnabled != needed) timer.IsEnabled = needed;
    }

    public List<QuotaSlot> Shown(QuotaSlots slots) => slots.Shown(state.Strip.Count, turn);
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
    public static string? Detail(StripKind kind) => kind switch { StripKind.Tpm => t("statusBar.tpmDetail"), StripKind.Rpm => t("statusBar.rpmDetail"), _ => null };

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
            var slots = state.Slots;
            var shown = state.Carousel.Shown(slots);
            if (shown.Count == 0) continue;
            var now = DateTimeOffset.Now;
            var group = shown.Select(s => Slot(s, slots.Caption(s), wide, now)).ToArray();
            var quotas = wide ? UI.H(8, group) : UI.V(7, group);
            if (turned) SlideIn(quotas);
            parts.Add(quotas);
        }
        if (parts.Count == 0) parts.Add(UI.Icon(Icons.Pulse, 14, Theme.EdgeIdle));
        return wide ? UI.H(12, [.. parts]) : UI.V(8, [.. parts]);
    }

    /// 一格：圆环和百分比，下面（横排时在右边）写固定的是哪个窗口、旧的是多久以前读到的。上次的值变淡，不标红；给不出数的写“—”。
    static UIElement Slot(QuotaSlot slot, string? caption, bool wide, DateTimeOffset now)
    {
        var left = slot.Remaining;
        var percent = Label(left is { } value ? Metric.Percent(value) : "—", wide ? 12 : 11, slot.IsCurrent && left <= 15 ? red : ink, true);
        (percent.MinWidth, percent.TextAlignment) = (26, wide ? TextAlignment.Left : TextAlignment.Center); // 轮换时宽度少跳
        var state = slot.Window is not { } window ? t("statusBar.unavailable") : window.Reading switch
        {
            ReadingState.Current => null, ReadingState.Awaiting => UI.Awaiting(window), _ => UI.ShortAgo(slot.Entry!.State.Snapshot!.FetchedAt, now),
        };
        var ring = new StripRing(slot.Entry?.Source.BrandId ?? slot.Provider, left, slot.IsCurrent);
        if (!slot.IsCurrent) ring.Opacity = percent.Opacity = 0.55;
        // 竖排的条很窄，长的缩小。
        UIElement? Note(string? text) => text is null ? null : new Viewbox { Child = Label(text, 9, Theme.Fade(ink, 0.6), false), StretchDirection = StretchDirection.DownOnly, MaxWidth = wide ? 110 : 40 };
        var cell = wide ? UI.H(4, ring, percent, Note(caption), Note(state)) : UI.V(1, ring, percent, Note(caption), Note(state));
        System.Windows.Automation.AutomationProperties.SetName(cell, Tip(slot, now));
        return cell;
    }

    /// 这一格的完整说明：来源名、窗口和余量，旧的写上次什么时候读到、是多少，另起一行写没更新的原因。
    public static string Tip(QuotaSlot slot, DateTimeOffset now)
    {
        var name = $"{slot.Title} · {slot.Label.Text}";
        var error = slot.Entry?.State.Error?.Text;
        string? reason = error;
        string text;
        if (slot.Window is not { } window)
        {
            text = t("statusBar.tip.none", ("name", name));
            reason = slot.Problem switch
            {
                PinProblem.Removed => t("statusBar.pin.removed"), PinProblem.AccountChanged => t("statusBar.pin.accountChanged"), PinProblem.WindowMissing => t("statusBar.pin.windowMissing"),
                _ => error ?? t("quota.waitingFirstRefresh"),
            };
        }
        else
        {
            var (percent, ago) = (Metric.Percent(window.Remaining).TrimEnd('%'), UI.ShortAgo(slot.Entry!.State.Snapshot!.FetchedAt, now));
            text = window.Reading switch
            {
                ReadingState.Current => t("statusBar.tip.current", ("name", name), ("percent", percent)),
                ReadingState.LastKnown => t("statusBar.tip.lastKnown", ("name", name), ("percent", percent), ("ago", ago)),
                _ => window.Limit == ReadingLimit.Unmeasured ? t("statusBar.tip.none", ("name", name)) : t(window.Limit == ReadingLimit.Expired ? "statusBar.tip.expired" : "statusBar.tip.awaiting", ("name", name), ("ago", ago)),
            };
            if (window.Limit == ReadingLimit.Undated) reason ??= t("quota.credit.expiryUnknown");
            if (reason is null && slot.Entry.Merged is { IsStale: true, ResultDevice: { } device }) reason = $"{device.Title} · {t("devices.offline")}";
        }
        return reason is null ? text : $"{text}\n{reason}";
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
        readonly double? left;
        readonly bool current;
        public StripRing(string brand, double? left, bool current)
        {
            (this.brand, this.left, this.current) = (brand, left, current);
            (Width, Height, HorizontalAlignment, VerticalAlignment) = (18, 18, HorizontalAlignment.Center, VerticalAlignment.Center);
            RenderOptions.SetBitmapScalingMode(this, BitmapScalingMode.HighQuality);
        }

        protected override void OnRender(DrawingContext dc)
        {
            var center = new Point(9, 9);
            dc.DrawEllipse(null, Stroke(Theme.Fade(ink, 0.22), 1.8), center, 8, 8);
            var color = current && left <= 15 ? red : current && left <= 30 ? amber : Theme.Brand(brand, dark: true);
            if (left is > 0.5 and var value) Arc(dc, center, 8, Math.Clamp(value / 100, 0.01, 1), Stroke(color, 2, round: true));
            Theme.DrawMark(dc, brand, new(4, 4, 10, 10), dark: true);
        }
    }
}
