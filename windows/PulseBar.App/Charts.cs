using System.Globalization;
using System.Windows;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Animation;

namespace PulseBar;

abstract class Drawn : FrameworkElement
{
    protected void Label(DrawingContext dc, string text, double size, Color color, Point at, TextAlignment align = TextAlignment.Left, bool mono = true, FontWeight? weight = null)
    {
        size = UI.Snap(size);
        var f = new FormattedText(text, CultureInfo.CurrentUICulture, FlowDirection.LeftToRight,
            new Typeface(mono ? Theme.Mono : Theme.Sans, FontStyles.Normal, weight ?? FontWeights.Medium, FontStretches.Normal), size, color.Brush(), VisualTreeHelper.GetDpi(this).PixelsPerDip);
        dc.DrawText(f, new(at.X - (align == TextAlignment.Right ? f.Width : align == TextAlignment.Center ? f.Width / 2 : 0), at.Y - f.Height / 2));
    }

    protected static Pen Stroke(Color color, double width, bool round = false)
    {
        var pen = new Pen(color.Brush(), width);
        if (round) pen.StartLineCap = pen.EndLineCap = PenLineCap.Round;
        pen.Freeze();
        return pen;
    }

    protected static void Arc(DrawingContext dc, Point c, double r, double fraction, Pen pen)
    {
        if (fraction <= 0) return;
        if (fraction > 0.9995) { dc.DrawEllipse(null, pen, c, r, r); return; }
        var angle = fraction * 2 * Math.PI;
        var g = new StreamGeometry();
        using (var x = g.Open())
        {
            x.BeginFigure(new(c.X, c.Y - r), false, false);
            x.ArcTo(new(c.X + r * Math.Sin(angle), c.Y - r * Math.Cos(angle)), new(r, r), 0, fraction > 0.5, SweepDirection.Clockwise, true, false);
        }
        g.Freeze();
        dc.DrawGeometry(null, pen, g);
    }
}

/// 打开时从零长到位的图形。
abstract class Growing : Drawn
{
    public static readonly DependencyProperty ProgressProperty = DependencyProperty.Register(nameof(Progress), typeof(double), typeof(Growing),
        new FrameworkPropertyMetadata(1.0, FrameworkPropertyMetadataOptions.AffectsRender));
    public double Progress { get => (double)GetValue(ProgressProperty); set => SetValue(ProgressProperty, value); }

    protected void Grow(double seconds)
    {
        if (SystemParameters.ClientAreaAnimation)
            BeginAnimation(ProgressProperty, new DoubleAnimation(0, 1, TimeSpan.FromSeconds(seconds)) { EasingFunction = new CubicEase { EasingMode = EasingMode.EaseOut } });
    }
}

/// 同心环：一个窗口一个环，中间放 logo。`pace` 画出按时间进度应剩多少的刻度。
sealed class Rings : Growing
{
    readonly List<QuotaWindow> windows;
    readonly QuotaEntry entry;
    readonly bool pace;

    public Rings(List<QuotaWindow> windows, QuotaEntry entry, double size, bool pace, bool animate)
    {
        (this.windows, this.entry, this.pace) = (windows, entry, pace);
        Width = Height = size;
        VerticalAlignment = VerticalAlignment.Center;
        if (animate) Grow(0.8);
    }

    protected override void OnRender(DrawingContext dc)
    {
        double size = Width, line = size * 0.085, gap = size * 0.035;
        var center = new Point(size / 2, size / 2);
        for (var i = 0; i < windows.Count; i++)
        {
            var w = windows[i];
            var color = Theme.Fade(w.Tint(), Origin.Opacity(w, entry, DateTimeOffset.Now));
            var radius = size / 2 - i * (line + gap) - line / 2;
            dc.DrawEllipse(null, Stroke(Theme.Ink(0.07), line), center, radius, radius);
            if (w.Reading == ReadingState.Awaiting) continue;
            var sweep = Math.Max(0.004, w.Fill()) * Progress;
            if (Theme.Dark) Arc(dc, center, radius, sweep, Stroke(Theme.Fade(color, 0.16), line * 1.55, round: true));
            Arc(dc, center, radius, sweep, Stroke(color, line, round: true));
            if (!pace || w.Reading != ReadingState.Current || w.ExpectedUsed(DateTimeOffset.Now) is not { } expected) continue;
            var angle = (100 - expected) / 100 * 2 * Math.PI;
            var out_ = new Vector(Math.Sin(angle), -Math.Cos(angle));
            dc.DrawLine(Stroke(Theme.Ink(), 2, round: true), center + out_ * (radius - line / 2 - 1), center + out_ * (radius + line / 2 + 1));
        }
        var inner = size - 2 * windows.Count * (line + gap);
        var badge = Math.Max(12, Math.Min(inner * 0.62, size * 0.34));
        var rect = new Rect(center.X - badge / 2, center.Y - badge / 2, badge, badge);
        var accent = Theme.Brand(entry.Source.BrandId);
        dc.DrawRoundedRectangle(Theme.Fade(accent, 0.13).Brush(), Stroke(Theme.Fade(accent, 0.32), 0.75), rect, badge * 0.28, badge * 0.28);
        rect.Inflate(-badge * 0.2, -badge * 0.2);
        RenderOptions.SetBitmapScalingMode(this, BitmapScalingMode.HighQuality);
        Theme.DrawMark(dc, entry.Source.BrandId, rect);
    }
}

/// 横条：剩余多少。
sealed class RemainingBar : Growing
{
    readonly QuotaWindow window;

    public RemainingBar(QuotaWindow window, bool animate = false)
    {
        this.window = window;
        if (animate) Grow(1);
    }

    /// 细的一条，不画光晕。
    public bool Thin { get; init; }

    protected override Size MeasureOverride(Size available) => new(0, Thin ? 3 : 5);

    protected override void OnRender(DrawingContext dc)
    {
        double w = ActualWidth, h = ActualHeight;
        var color = window.Tint();
        dc.DrawRoundedRectangle(Theme.Ink(0.07).Brush(), null, new(0, 0, w, h), h / 2, h / 2);
        var filled = window.Fill() > 0 ? Math.Max(Thin ? 4 : 5, w * window.Fill()) * Progress : 0;
        if (Theme.Dark && filled > 0 && !Thin) dc.DrawRoundedRectangle(Theme.Fade(color, 0.16).Brush(), null, new(-1.5, -1.5, filled + 3, h + 3), h / 2 + 1.5, h / 2 + 1.5);
        dc.DrawRoundedRectangle(Theme.Gradient(Theme.Fade(color, 0.75), color, new(0, 0), new(1, 0)), null, new(0, 0, filled, h), h / 2, h / 2);
    }
}

/// 柱状图。`hover` 收到指着的柱子序号，离开时为 null。
sealed class BarChart(double[] values, Dictionary<int, string> labels, Func<double, string> axis, Brush fill, double barWidth, double radius, Action<int?>? hover = null) : Drawn
{
    public const double Left = 34;
    const double Bottom = 14;
    int? hovered;
    /// 指着的那格加底色。
    public bool Band { get; init; }
    /// 哪几根柱子上方画提示点。
    public bool[] Marks { get; init; } = [];
    /// 由别的图带着一起标出。
    public void Hover(int? index) { if (hovered == index) return; hovered = index; InvalidateVisual(); }

    protected override void OnRender(DrawingContext dc)
    {
        dc.DrawRectangle(Brushes.Transparent, null, new(RenderSize)); // 让空白处也收到鼠标
        double plot = ActualWidth - Left, height = ActualHeight - Bottom - 5, slot = plot / values.Length;
        var step = Step(values.Max());
        var top = Math.Max(step, Math.Ceiling(values.Max() / step - 1e-9) * step);
        if (Band && hovered is { } at) dc.DrawRectangle(Theme.Ink(0.07).Brush(), null, new(Left + at * slot, 5, slot, height));
        var dash = new Pen(Theme.Ink(0.07).Brush(), 0.6) { DashStyle = new([5, 5], 0) };
        for (var v = 0.0; v <= top + step / 2; v += step)
        {
            var y = 5 + height * (1 - v / top);
            dc.DrawLine(dash, new(Left, y), new(ActualWidth, y));
            Label(dc, axis(v), 9, Theme.TextMuted, new(Left - 5, y), TextAlignment.Right);
        }
        for (var i = 0; i < values.Length; i++)
        {
            var x = Left + slot * (i + 0.5);
            if (values[i] > 0)
            {
                var h = Math.Max(1, height * values[i] / top);
                var rect = new Rect(x - barWidth / 2, 5 + height - h, barWidth, h);
                var r = Math.Min(radius, h / 2);
                if (hovered is { } on && on != i) dc.PushOpacity(0.4); else dc.PushOpacity(1);
                dc.PushClip(new RectangleGeometry(rect));
                dc.DrawRoundedRectangle(fill, null, new(rect.X, rect.Y, rect.Width, rect.Height + r), r, r); // 只圆上面两个角
                dc.Pop();
                dc.Pop();
            }
            if (i < Marks.Length && Marks[i]) dc.DrawEllipse(Theme.Amber.Brush(), null, new(x, Math.Max(3, height * (1 - values[i] / top))), 2.25, 2.25);
            if (labels.TryGetValue(i, out var text)) Label(dc, text, 9, Theme.TextMuted, new(x, ActualHeight - 6), TextAlignment.Center);
        }
    }

    /// 取整的刻度间隔，使刻度大约两到三格。
    public static double Step(double max)
    {
        if (max <= 0) return 1;
        var unit = Math.Pow(10, Math.Floor(Math.Log10(max / 2)));
        return new[] { 1, 2, 2.5, 5, 10 }.Select(m => m * unit).First(s => s >= max / 2 * 0.999);
    }

    protected override void OnMouseMove(MouseEventArgs e)
    {
        if (hover is null) return;
        var x = e.GetPosition(this).X - Left;
        Set(x < 0 ? null : Math.Min(values.Length - 1, (int)(x / (ActualWidth - Left) * values.Length)));
    }
    protected override void OnMouseLeave(MouseEventArgs e) { if (hover is not null) Set(null); }
    void Set(int? index) { if (hovered == index) return; hovered = index; hover!(index); InvalidateVisual(); }
}

/// 一列一周的活跃热力图。
sealed class Heatmap(UsageDay?[][] weeks, Action<UsageDay?> hover) : Drawn
{
    const double Cell = 16, Gap = 3, Left = 16, Top = 14;
    UsageDay? hovered;

    public static Color Level(int level) => level switch
    {
        0 => Theme.Ink(0.055), 1 => Theme.Fade(Theme.Emerald, 0.26), 2 => Theme.Fade(Theme.Emerald, 0.48), 3 => Theme.Fade(Theme.Emerald, 0.72), _ => Theme.Fade(Theme.Emerald, 0.96),
    };

    protected override Size MeasureOverride(Size available) => new(Left + weeks.Length * (Cell + Gap) - Gap, Top + 7 * (Cell + Gap) - Gap);

    protected override void OnRender(DrawingContext dc)
    {
        dc.DrawRectangle(Brushes.Transparent, null, new(RenderSize));
        if (weeks.Length == 0) return;
        var max = Math.Max(1, weeks.SelectMany(w => w).Max(d => d?.Totals.Tokens ?? 0));
        var culture = I18n.Culture;
        for (var row = 0; row < 7; row += 2) Label(dc, culture.DateTimeFormat.ShortestDayNames[row], 8.5, Theme.TextMuted, new(0, Top + row * (Cell + Gap) + Cell / 2), mono: false);
        for (var i = 0; i < weeks.Length; i++)
        {
            int? Month(int index) => index >= 0 && index < weeks.Length ? weeks[index][0]?.Date.Month : null;
            // 换月的那一列标月份；第一列剩不到两周就换月时不标，免得挤在一起。
            if (i == 0 ? Month(1) == Month(0) : Month(i - 1) != Month(i))
                Label(dc, weeks[i][0]!.Date.ToString("MMM", culture), 8.5, Theme.TextMuted, new(Left + i * (Cell + Gap), 5), mono: false);
            for (var row = 0; row < 7; row++)
            {
                if (weeks[i][row] is not { } day) continue;
                var ratio = day.Totals.Tokens / (double)max;
                var level = ratio <= 0 ? 0 : ratio < 0.25 ? 1 : ratio < 0.5 ? 2 : ratio < 0.75 ? 3 : 4;
                var on = hovered == day;
                dc.DrawRoundedRectangle(Level(level).Brush(), Stroke(on ? Theme.Ink() : Theme.Ink(level > 0 ? 0.14 : 0.04), on ? 1.2 : 0.6),
                    new(Left + i * (Cell + Gap) + 0.3, Top + row * (Cell + Gap) + 0.3, Cell - 0.6, Cell - 0.6), 3.5, 3.5);
            }
        }
    }

    protected override void OnMouseMove(MouseEventArgs e)
    {
        var p = e.GetPosition(this);
        int col = (int)Math.Floor((p.X - Left) / (Cell + Gap)), row = (int)Math.Floor((p.Y - Top) / (Cell + Gap));
        Set(col >= 0 && col < weeks.Length && row is >= 0 and < 7 ? weeks[col][row] : null);
    }
    protected override void OnMouseLeave(MouseEventArgs e) => Set(null);
    void Set(UsageDay? day) { if (hovered == day) return; hovered = day; hover(day); InvalidateVisual(); }
}
