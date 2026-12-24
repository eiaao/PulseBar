using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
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
        return Tip(label, merged.OriginTip);
    }

    /// 详情页标题下面：几台的名字放得下就全写出来，放不下写台数；显示的是离线那台的结果时写它的名字。
    public static FrameworkElement Line(QuotaEntry entry, MergedQuota merged, TimeSpan elapsed)
    {
        var names = UI.Text(merged.DeviceNames, 9.5, Theme.TextMuted);
        names.Measure(new(double.PositiveInfinity, double.PositiveInfinity));
        return UI.H(6, merged.Devices.Count > 1 && !merged.IsStale && names.DesiredSize.Width <= 190 ? names : Label(merged, elapsed, merged.ResultDevice), entry.StaleAt is { } at ? Age(at, DateTimeOffset.Now) : null);
    }

    /// 鼠标移上去马上出现、移开马上消失的说明，放在字的上方，免得被鼠标箭头盖住；上方放不下时系统会换到下方，不会超出屏幕。
    /// 外面套一层透明的边：字很小，四周多留一点才好对准。
    public static FrameworkElement Tip(FrameworkElement target, string text)
    {
        var words = UI.Text(text, 11, Theme.TextPrimary, FontWeights.Medium);
        (words.TextWrapping, words.MaxWidth, words.MaxHeight) = (TextWrapping.Wrap, 262, 240);
        var tip = new ToolTip { Content = UI.Box(words, Theme.CardElevated, new(9, 5, 9, 6), 7, Theme.Ink(0.16)), Template = bare, HasDropShadow = false, Placement = PlacementMode.Top, VerticalOffset = -2, IsHitTestVisible = false };
        var area = new Border { Child = target, Background = Brushes.Transparent, Padding = new(4), Margin = new(-4), HorizontalAlignment = HorizontalAlignment.Left, ToolTip = tip };
        // 自己开关，不等系统的提示：面板没有激活时它不弹，停久了又会自己收起。
        ToolTipService.SetIsEnabled(area, false);
        tip.PlacementTarget = area;
        area.MouseEnter += (_, _) => tip.IsOpen = true;
        area.MouseLeave += (_, _) => tip.IsOpen = false;
        AutomationProperties.SetHelpText(area, text);
        area.Unloaded += (_, _) => tip.IsOpen = false; // 停在上面时面板收起了，不能留在屏幕上
        return area;
    }
    static readonly ControlTemplate bare = new(typeof(ToolTip)) { VisualTree = new(typeof(ContentPresenter)) };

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
