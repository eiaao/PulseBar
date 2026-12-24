using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Threading;

namespace PulseBar;

/// 鼠标移上去出现、移开马上消失的说明，放在目标上方，上方放不下时系统会换到下方，不会超出屏幕。
/// 不用系统的 ToolTip 服务：窗口没有激活时它不弹，而面板从不抢焦点；停久了会自己收起；禁用的按钮上也没有。
/// 每个窗口在最外层装一个，鼠标动一下就找它下面写了说明的那一层；界面重搭、窗口隐藏时跟着更新或收起，不会留在屏幕上。
sealed class HoverTips
{
    static readonly DependencyProperty TextProperty = DependencyProperty.RegisterAttached("Text", typeof(string), typeof(HoverTips));
    static readonly DependencyProperty SlowProperty = DependencyProperty.RegisterAttached("Slow", typeof(bool), typeof(HoverTips));
    static readonly ControlTemplate bare = new(typeof(ToolTip)) { VisualTree = new(typeof(ContentPresenter)) };
    /// 说明只是重复上面的字时，停一会儿才出现，免得鼠标划过时一路弹。
    static readonly TimeSpan SlowDelay = TimeSpan.FromMilliseconds(600);

    /// `slow`：大块的卡片，或者说明和上面写的字一样。
    public static T Set<T>(T element, string? text, bool slow = false) where T : FrameworkElement
    {
        element.SetValue(TextProperty, text);
        element.SetValue(SlowProperty, slow);
        return element;
    }

    /// 图标、小字这类不是按钮的：四周多留一点才好对准，也给读屏软件当补充说明。
    public static FrameworkElement Around(FrameworkElement target, string text)
    {
        var area = new Border { Child = target, Background = Brushes.Transparent, Padding = new(4), Margin = new(-4), HorizontalAlignment = HorizontalAlignment.Left };
        AutomationProperties.SetHelpText(area, text);
        return Set(area, text);
    }

    readonly FrameworkElement root;
    readonly ToolTip bubble = new() { Template = bare, HasDropShadow = false, Placement = PlacementMode.Top, VerticalOffset = -3, IsHitTestVisible = false, Focusable = false };
    readonly DispatcherTimer delay = new() { Interval = SlowDelay };
    FrameworkElement? target;

    /// 正在显示的说明；没有显示时为空。
    public string? Shown => bubble.IsOpen ? (string?)target?.GetValue(TextProperty) : null;
    public ToolTip Bubble => bubble;

    public HoverTips(FrameworkElement root)
    {
        this.root = root;
        ToolTipService.SetIsEnabled(bubble, false);
        root.PreviewMouseMove += (_, e) => { if (AnyPressed(e)) Hide(); else At(e.GetPosition(root)); }; // 按着键是在拖动
        root.PreviewMouseDown += (_, _) => Hide();
        root.MouseLeave += (_, _) => Hide();
        root.IsVisibleChanged += (_, _) => Hide();
        delay.Tick += (_, _) => Open();
    }

    static bool AnyPressed(MouseEventArgs e) => e.LeftButton == MouseButtonState.Pressed || e.RightButton == MouseButtonState.Pressed;

    void At(Point point)
    {
        var found = Under(point);
        if (found == target) return;
        Hide();
        if (found is null) return;
        target = found;
        target.Unloaded += Rebuilt;
        if ((bool)found.GetValue(SlowProperty)) delay.Start(); else Open();
    }

    /// 自己找，不看鼠标事件落在谁身上：禁用的按钮收不到事件，但正需要说明为什么不能点。
    FrameworkElement? Under(Point point)
    {
        DependencyObject? hit = null;
        VisualTreeHelper.HitTest(root, v => v is UIElement { IsVisible: false } or UIElement { IsHitTestVisible: false } ? HitTestFilterBehavior.ContinueSkipSelfAndChildren : HitTestFilterBehavior.Continue,
            r => { hit = r.VisualHit; return HitTestResultBehavior.Stop; }, new PointHitTestParameters(point));
        for (; hit is not null; hit = hit == root ? null : VisualTreeHelper.GetParent(hit))
            if (hit is FrameworkElement e && e.GetValue(TextProperty) is string { Length: > 0 }) return e;
        return null;
    }

    void Open()
    {
        delay.Stop();
        if (target is null) return;
        var words = UI.Text((string)target.GetValue(TextProperty), 11, Theme.TextPrimary, FontWeights.Medium);
        (words.TextWrapping, words.MaxWidth, words.MaxHeight) = (TextWrapping.Wrap, 262, 240);
        bubble.Content = UI.Box(words, Theme.CardElevated, new(9, 5, 9, 6), 7, Theme.Ink(0.16));
        bubble.PlacementTarget = target;
        bubble.IsOpen = true;
    }

    /// 数据刷新会把整页重搭，鼠标可能还停在原处：等新的排好版，再看它下面是什么。
    void Rebuilt(object sender, RoutedEventArgs e)
    {
        Hide();
        root.Dispatcher.InvokeAsync(() => { if (root.IsMouseOver && Mouse.LeftButton == MouseButtonState.Released) At(Mouse.GetPosition(root)); }, DispatcherPriority.Input);
    }

    void Hide()
    {
        delay.Stop();
        bubble.IsOpen = false;
        if (target is not null) target.Unloaded -= Rebuilt;
        target = null;
    }
}
