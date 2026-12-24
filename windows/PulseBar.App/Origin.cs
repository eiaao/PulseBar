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

    /// 一台时写名字，几台时写台数；结果来自离线的那台时写它的名字。`max` 用在不限宽度的地方。
    public static FrameworkElement Label(MergedQuota merged, TimeSpan elapsed, double max = double.PositiveInfinity)
    {
        var device = merged.IsStale ? merged.ResultDevice : merged.Devices is [var only] ? only : null;
        var label = UI.Lead(3, UI.Icon(device is null ? Icons.Several : Icon(device.Os), 9.5, Theme.TextMuted), new Marquee(device?.Title ?? t("quota.devices", ("count", merged.Devices.Count)), elapsed));
        label.MaxWidth = max;
        return label;
    }

    /// 几台电脑共用的合卡上的小图标，和额度页顶部那一行用同一个；具体是哪几台，悬停时由整张卡的提示说明。
    public static FrameworkElement Mark(MergedQuota merged)
    {
        var mark = UI.Icon(Icons.Several, 10, Theme.TextSecondary);
        AutomationProperties.SetName(mark, t("quota.devices", ("count", merged.Devices.Count)));
        return mark;
    }

    /// 详情页标题下面：几台的名字放得下就全写出来，放不下写台数。
    public static FrameworkElement Line(QuotaEntry entry, MergedQuota merged, TimeSpan elapsed)
    {
        var room = entry.StaleAt is null ? 190 : 115;
        var names = UI.Text(merged.DeviceNames, 9.5, Theme.TextMuted);
        names.Measure(new(double.PositiveInfinity, double.PositiveInfinity));
        var line = UI.H(6, merged.Devices.Count > 1 && !merged.IsStale && names.DesiredSize.Width <= room ? names : Label(merged, elapsed, room), entry.StaleAt is { } at ? Age(at, DateTimeOffset.Now) : null);
        (line.ToolTip, line.Background) = (merged.DeviceNames, Brushes.Transparent);
        return line;
    }

    /// 结果来自离线的电脑时，代替额度状态：它是多久以前读到的。
    public static FrameworkElement Age(DateTimeOffset at, DateTimeOffset now)
    {
        var age = UI.H(3, UI.Icon(Icons.Offline, 9, Theme.TextSecondary), UI.Text(UI.ShortAgo(at, now), 9, Theme.TextSecondary, FontWeights.Medium));
        var full = $"{t("devices.offline")} · {UI.Ago(at, now)}";
        (age.ToolTip, age.Background) = (full, Brushes.Transparent);
        AutomationProperties.SetName(age, full);
        return age;
    }

    /// 离线电脑的旧数值变淡；电脑名和更新时间不变淡。
    public static T Dim<T>(T element, QuotaEntry entry) where T : UIElement { if (entry.StaleAt is not null) element.Opacity = 0.55; return element; }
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
