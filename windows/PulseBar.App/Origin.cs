using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Media.Animation;
using static PulseBar.I18n;

namespace PulseBar;

/// 卡片上写明来自哪台电脑、是不是旧的。
static class Origin
{
    public static string Icon(string os) => os == "windows" ? Icons.Pc : Icons.Laptop;

    /// 一台时写名字，几台合成的写“几台机器”。最宽 84，放不下就滚动；悬停写出全部名字。`only`：几台合成的卡也只写这一台。
    public static FrameworkElement Label(MergedQuota merged, TimeSpan elapsed, MergedQuota.Device? only = null)
    {
        var device = only ?? (merged.Devices is [var one] ? one : null);
        var name = new Marquee(device?.Title ?? t("quota.devices", ("count", merged.Devices.Count)), elapsed);
        FrameworkElement label = device is null ? name : UI.Lead(3, UI.Icon(Icon(device.Os), 9.5, Theme.TextMuted), name);
        label.MaxWidth = 84;
        return HoverTips.Around(label, merged.OriginTip);
    }

    /// 详情页标题下面：几台的名字放得下就全写出来，放不下写台数；显示的是离线那台的结果时写它的名字。
    public static FrameworkElement Line(QuotaEntry entry, MergedQuota merged, TimeSpan elapsed)
    {
        var names = UI.Text(merged.DeviceNames, 9.5, Theme.TextMuted);
        names.Measure(new(double.PositiveInfinity, double.PositiveInfinity));
        return UI.H(6, merged.Devices.Count > 1 && !merged.IsStale && names.DesiredSize.Width <= 190 ? names : Label(merged, elapsed, merged.ResultDevice), entry.StaleAt(DateTimeOffset.Now) is { } at ? Age(entry, at, DateTimeOffset.Now) : null);
    }

    /// 不是现在的读数时，代替额度状态：它是多久以前读到的。来自离线电脑的画断开的图标，其余的画钟。
    public static FrameworkElement Age(QuotaEntry entry, DateTimeOffset at, DateTimeOffset now)
    {
        var offline = entry.Merged?.IsStale == true;
        var age = UI.H(3, UI.Icon(offline ? Icons.Offline : Icons.Clock, 9, Theme.TextSecondary), UI.Text(UI.ShortAgo(at, now), 9, Theme.TextSecondary, FontWeights.Medium));
        var full = offline ? $"{t("devices.offline")} · {UI.Ago(at, now)}" : t("quota.lastKnown", ("ago", UI.ShortAgo(at, now)));
        if (entry.State.Error is { } error) full += "\n" + error.Text;
        AutomationProperties.SetName(age, full);
        return HoverTips.Around(age, full);
    }

    /// 上次的数值变淡；电脑名和更新时间不变淡。
    /// 来源刚读到、只是这个窗口不知道什么时候到期：只有它变淡。来源不是现在的读数时，外面已经整块变淡。
    public static double Opacity(QuotaWindow w, QuotaEntry entry, DateTimeOffset now) => w.Reading == ReadingState.LastKnown && entry.IsFresh(now) ? 0.55 : 1;
    public static T Dim<T>(T element, QuotaEntry entry) where T : UIElement { if (entry.StaleAt(DateTimeOffset.Now) is not null) element.Opacity = 0.55; return element; }
}

/// 一行小字，放不下就来回滚动；系统关了动画时截断。面板打开一分钟后停住：固定着不关时不会一直占 CPU。
sealed class Marquee : Decorator
{
    const double Hold = 1.5, Speed = 22;
    static readonly TimeSpan length = TimeSpan.FromMinutes(1);
    readonly TimeSpan elapsed;
    readonly TranslateTransform move = new();
    double distance;

    /// `elapsed` 是面板打开了多久：中途重搭界面时接着原来的位置滚。
    public Marquee(string text, TimeSpan elapsed)
    {
        this.elapsed = elapsed;
        (ClipToBounds, VerticalAlignment) = (true, VerticalAlignment.Center);
        var line = UI.Text(text, 9.5, Theme.TextMuted);
        if (SystemParameters.ClientAreaAnimation) (line.TextTrimming, line.RenderTransform) = (TextTrimming.None, move);
        Child = line;
    }

    protected override Size MeasureOverride(Size available)
    {
        Child.Measure(SystemParameters.ClientAreaAnimation ? new(double.PositiveInfinity, available.Height) : available);
        return new(Math.Min(Child.DesiredSize.Width, available.Width), Child.DesiredSize.Height);
    }

    protected override Size ArrangeOverride(Size final)
    {
        Child.Arrange(new(0, 0, Math.Max(final.Width, Child.DesiredSize.Width), final.Height));
        var overflow = Math.Ceiling(Child.DesiredSize.Width - final.Width);
        if (overflow <= 1) overflow = 0;
        if (overflow != distance) Scroll(distance = overflow);
        return final;
    }

    /// 停一会儿，滚到头，再停一会儿，滚回来。
    void Scroll(double far)
    {
        move.BeginAnimation(TranslateTransform.XProperty, null);
        if (far == 0 || elapsed >= length || !SystemParameters.ClientAreaAnimation) return;
        var travel = far / Speed;
        var scroll = new DoubleAnimationUsingKeyFrames { Duration = TimeSpan.FromSeconds(2 * (Hold + travel)), RepeatBehavior = new(length), BeginTime = -elapsed, FillBehavior = FillBehavior.Stop };
        foreach (var (x, at) in new[] { (0, 0), (0, Hold), (-far, Hold + travel), (-far, 2 * Hold + travel), (0, 2 * (Hold + travel)) }) scroll.KeyFrames.Add(new LinearDoubleKeyFrame(x, TimeSpan.FromSeconds(at)));
        Timeline.SetDesiredFrameRate(scroll, 30);
        move.BeginAnimation(TranslateTransform.XProperty, scroll);
    }
}
