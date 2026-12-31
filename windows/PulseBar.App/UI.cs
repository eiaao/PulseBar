using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Markup;
using System.Windows.Media;

namespace PulseBar;

/// 用代码搭界面的小工具，写法尽量对应 macOS 版的 SwiftUI。
static class UI
{
    /// 界面放大倍数和屏幕缩放，由 `PopoverView.SetZoom` 设定。
    public static double Zoom = 1, Dpi = 1;

    /// 字号取整到屏幕像素，并且不小于 11 个实际像素，否则笔画会糊。
    public static double Snap(double size, double min = 11) => Math.Max(min, Math.Round(size * Zoom * Dpi)) / (Zoom * Dpi);

    public static TextBlock Text(string text, double size, Color color, FontWeight? weight = null, bool mono = false, FontFamily? font = null) => new()
    {
        Text = text, FontSize = font == Theme.Icons ? size : Snap(size), Foreground = color.Brush(), FontWeight = weight ?? FontWeights.Normal, FontFamily = font ?? (mono ? Theme.Mono : Theme.Sans),
        VerticalAlignment = VerticalAlignment.Center, TextTrimming = TextTrimming.CharacterEllipsis,
    };

    /// 一般是图标字体里的字符；字体里没有合适的几个用线条画，写成以 M 开头的 16×16 路径。
    public static FrameworkElement Icon(string glyph, double size, Color color) => glyph[0] != 'M' ? Text(glyph, size, color, font: Theme.Icons) : new Viewbox
    {
        Width = size, Height = size, VerticalAlignment = VerticalAlignment.Center,
        Child = new System.Windows.Shapes.Path
        {
            Data = Geometry.Parse(glyph), Stroke = color.Brush(), Width = 16, Height = 16,
            StrokeThickness = glyph == Icons.Bars ? 3 : 1.6, StrokeLineJoin = PenLineJoin.Round,
            StrokeStartLineCap = glyph == Icons.Bars ? PenLineCap.Flat : PenLineCap.Round, StrokeEndLineCap = glyph == Icons.Bars ? PenLineCap.Flat : PenLineCap.Round,
        },
    };

    public static StackPanel H(double spacing, params UIElement?[] items) => Stack(Orientation.Horizontal, spacing, items);
    public static StackPanel V(double spacing, params UIElement?[] items) => Stack(Orientation.Vertical, spacing, items);

    static StackPanel Stack(Orientation orientation, double spacing, IEnumerable<UIElement?> items)
    {
        var panel = new StackPanel { Orientation = orientation };
        foreach (var item in items.OfType<FrameworkElement>())
        {
            if (panel.Children.Count > 0)
            {
                var m = item.Margin;
                item.Margin = orientation == Orientation.Horizontal ? new(m.Left + spacing, m.Top, m.Right, m.Bottom) : new(m.Left, m.Top + spacing, m.Right, m.Bottom);
            }
            panel.Children.Add(item);
        }
        return panel;
    }

    /// 左右两端对齐；放不下时先截短左边。
    public static Grid Between(UIElement left, UIElement right, double gap = 6)
    {
        var grid = new Grid { ColumnDefinitions = { new() { Width = new(1, GridUnitType.Star) }, new() { Width = GridLength.Auto } } };
        var holder = new ContentControl { Content = left, HorizontalAlignment = HorizontalAlignment.Left, VerticalAlignment = VerticalAlignment.Center, Margin = new(0, 0, gap, 0), Focusable = false };
        Grid.SetColumn(right, 1);
        grid.Children.Add(holder);
        grid.Children.Add(right);
        return grid;
    }

    /// 左边一个固定宽的图标，右边文字占满剩下的宽度，放不下时省略或换行。
    public static DockPanel Lead(double spacing, FrameworkElement icon, FrameworkElement text)
    {
        icon.Margin = new(0, icon.Margin.Top, spacing, 0);
        return new() { Children = { icon, text } };
    }

    /// 等宽的若干列。
    public static Grid Columns(double spacing, params UIElement[] items)
    {
        var grid = new Grid();
        for (var i = 0; i < items.Length; i++)
        {
            if (i > 0) grid.ColumnDefinitions.Add(new() { Width = new(spacing) });
            grid.ColumnDefinitions.Add(new() { Width = new(1, GridUnitType.Star) });
            Grid.SetColumn(items[i], i * 2);
            grid.Children.Add(items[i]);
        }
        return grid;
    }

    public static Border Box(UIElement? child, Color fill, Thickness padding, double radius, Color? border = null, double line = 0.75) => new()
    {
        Child = child, Background = fill.Brush(), Padding = padding, CornerRadius = new(radius),
        BorderBrush = border?.Brush(), BorderThickness = new(border is null ? 0 : line),
    };

    public static Border Card(UIElement child, double padding = 12, Color? glow = null, Color? border = null)
    {
        var fill = glow is { } g
            ? Theme.Gradient(Blend(g, 0.09), Theme.CardFill, new(0, 0), new(0.5, 0.5)) : Theme.CardFill.Brush();
        return new()
        {
            Child = child, Padding = new(padding), CornerRadius = new(12), Background = fill, BorderThickness = new(1),
            BorderBrush = border?.Brush() ?? Theme.Vertical(Theme.BorderTop, Theme.BorderBottom),
        };
    }

    static Color Blend(Color c, double amount)
    {
        var b = Theme.CardFill;
        byte Mix(byte x, byte y) => (byte)(x * amount + y * (1 - amount));
        return Color.FromRgb(Mix(c.R, b.R), Mix(c.G, b.G), Mix(c.B, b.B));
    }

    static readonly ControlTemplate bare = (ControlTemplate)XamlReader.Parse("""
        <ControlTemplate xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml" TargetType="Button">
          <Grid x:Name="root" Background="Transparent"><ContentPresenter/></Grid>
          <ControlTemplate.Triggers>
            <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="root" Property="Opacity" Value="0.82"/></Trigger>
            <Trigger Property="IsPressed" Value="True"><Setter TargetName="root" Property="Opacity" Value="0.6"/></Trigger>
          </ControlTemplate.Triggers>
        </ControlTemplate>
        """);

    /// `name` 是悬停时的说明，也给读屏软件用。`slow`：说明只是重复上面的字，停一会儿才出现。
    public static Button Button(UIElement content, Action action, string? name = null, bool slow = false)
    {
        var button = new Button { Content = content, Template = bare, Cursor = Cursors.Hand, HorizontalContentAlignment = HorizontalAlignment.Stretch };
        HoverTips.Set(button, name, slow);
        if (name is not null) AutomationProperties.SetName(button, name);
        button.Click += (_, _) => action();
        return button;
    }

    public static Button RoundButton(string glyph, Action action, string name, bool on = false)
    {
        var icon = Icon(glyph, 11, on ? Theme.Cyan : Theme.TextSecondary);
        icon.HorizontalAlignment = HorizontalAlignment.Center;
        var box = Box(icon, on ? Theme.Fade(Theme.Cyan, 0.2) : Theme.Ink(0.045), new(0), 12, Theme.Hairline);
        (box.Width, box.Height) = (24, 24);
        return Button(box, action, name);
    }

    public static Border Segmented(IReadOnlyList<(string Title, string? Icon)> items, int selected, Action<int> select, double size = 11.5)
    {
        var cells = items.Select((item, i) =>
        {
            var on = i == selected;
            var color = on ? Theme.TextPrimary : Theme.TextSecondary;
            var label = H(5, item.Icon is null ? null : Icon(item.Icon, 11.5, color), Text(item.Title, size, color, on ? FontWeights.SemiBold : FontWeights.Medium));
            label.HorizontalAlignment = HorizontalAlignment.Center;
            return (UIElement)Button(Box(label, on ? Theme.CardElevated : Colors.Transparent, new(0, 4.5, 0, 4.5), 7, on ? Theme.Ink(0.14) : Colors.Transparent), () => select(i), item.Title, slow: true);
        }).ToArray();
        return Box(Columns(3, cells), Theme.Well(0.38), new(3), 9.5, Theme.Hairline);
    }

    public static Button Switch(string title, bool on, Action toggle)
    {
        var knob = new Border { Width = 12, Height = 12, CornerRadius = new(6), Background = Colors.White.Brush(), HorizontalAlignment = on ? HorizontalAlignment.Right : HorizontalAlignment.Left };
        var track = new Border { Width = 30, Height = 17, CornerRadius = new(8.5), Padding = new(2.5), Background = (on ? Theme.Emerald : Theme.Ink(0.18)).Brush(), Child = knob };
        var button = Button(track, toggle, title);
        AutomationProperties.SetItemStatus(button, I18n.t(on ? "win.on" : "win.off"));
        button.VerticalAlignment = VerticalAlignment.Center;
        return button;
    }

    public static FrameworkElement Badge(string brandId, double size)
    {
        var accent = Theme.Brand(brandId);
        FrameworkElement mark = Theme.Logo(brandId) is { } logo ? new Image { Source = logo, Width = size * 0.6, Height = size * 0.6 } : new TextBlock { Text = Theme.Letters(brandId), FontSize = size * 0.4, Foreground = accent.Brush(), FontWeight = FontWeights.Bold, FontFamily = Theme.Sans, VerticalAlignment = VerticalAlignment.Center };
        mark.HorizontalAlignment = HorizontalAlignment.Center;
        var box = Box(mark, Theme.Fade(accent, 0.13), new(0), size * 0.28, Theme.Fade(accent, 0.32));
        (box.Width, box.Height, box.VerticalAlignment) = (size, size, VerticalAlignment.Center);
        RenderOptions.SetBitmapScalingMode(box.Child, BitmapScalingMode.HighQuality);
        return box;
    }

    /// 应用的标志，面板左上角和“关于与更新”里共用。
    public static Border AppMark(double size)
    {
        var pulse = Icon(Icons.Pulse, size * 0.6, Theme.Cyan);
        pulse.HorizontalAlignment = HorizontalAlignment.Center;
        return new()
        {
            Width = size, Height = size, CornerRadius = new(size * 0.27), Child = pulse, BorderBrush = Theme.Fade(Theme.Cyan, 0.45).Brush(), BorderThickness = new(0.75), VerticalAlignment = VerticalAlignment.Center,
            Background = Theme.Gradient(Theme.Fade(Theme.Cyan, 0.28), Theme.Fade(Theme.Indigo, 0.22), new(0, 0), new(1, 1)),
        };
    }

    public static Border Tag(string text) => new()
    {
        Child = new TextBlock { Text = text, FontSize = Snap(8, 10), Foreground = Theme.TextSecondary.Brush(), FontWeight = FontWeights.Bold, FontFamily = Theme.Mono, TextTrimming = TextTrimming.CharacterEllipsis }, Padding = new(4, 0, 4, 0), CornerRadius = new(4),
        BorderBrush = Theme.Ink(0.15).Brush(), BorderThickness = new(0.75), VerticalAlignment = VerticalAlignment.Center,
    };

    public static System.Windows.Shapes.Ellipse Dot(Color color, double size = 5.5) => new() { Width = size, Height = size, Fill = color.Brush(), VerticalAlignment = VerticalAlignment.Center };

    /// 细滚动条浮在内容右边，不占宽度。
    static readonly ControlTemplate thinScroll = (ControlTemplate)XamlReader.Parse("""
        <ControlTemplate xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml" TargetType="ScrollViewer">
          <Grid>
            <ScrollContentPresenter x:Name="PART_ScrollContentPresenter"/>
            <ScrollBar x:Name="PART_VerticalScrollBar" HorizontalAlignment="Right" Width="8" MinWidth="0" Maximum="{TemplateBinding ScrollableHeight}" ViewportSize="{TemplateBinding ViewportHeight}"
                       Value="{Binding VerticalOffset, Mode=OneWay, RelativeSource={RelativeSource TemplatedParent}}" Visibility="{TemplateBinding ComputedVerticalScrollBarVisibility}">
              <ScrollBar.Template>
                <ControlTemplate TargetType="ScrollBar">
                  <Track x:Name="PART_Track" IsDirectionReversed="True">
                    <Track.Thumb><Thumb><Thumb.Template><ControlTemplate TargetType="Thumb"><Border Background="Transparent"><Border Margin="2" CornerRadius="2" Background="#808890A0"/></Border></ControlTemplate></Thumb.Template></Thumb></Track.Thumb>
                  </Track>
                </ControlTemplate>
              </ScrollBar.Template>
            </ScrollBar>
          </Grid>
        </ControlTemplate>
        """);

    public static ScrollViewer Scroll(UIElement content) => new()
    {
        Content = content, Template = thinScroll, VerticalScrollBarVisibility = ScrollBarVisibility.Auto, HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled, Focusable = false,
    };

    // MARK: 时间文字

    public static string? Until(DateTimeOffset? date, DateTimeOffset now, string style = "long")
    {
        if (date is not { } d || d <= now) return null;
        var minutes = (int)(d - now).TotalMinutes;
        int days = minutes / 1440, hours = minutes % 1440 / 60, rest = minutes % 60;
        return days > 0 ? I18n.t($"duration.{style}.daysHours", ("days", days), ("hours", hours))
            : hours > 0 ? I18n.t($"duration.{style}.hoursMinutes", ("hours", hours), ("minutes", rest))
            : I18n.t($"duration.{style}.minutes", ("minutes", Math.Max(1, rest)));
    }

    /// 还有多久重置或到期，两个都有时写先到的。`w` 要来自 `Readings`：不能用的写原因。
    public static string Reset(QuotaWindow w, DateTimeOffset now, string style = "long") => w.Limit switch
    {
        ReadingLimit.Reset => I18n.t("quota.reset.due"), ReadingLimit.Undated => I18n.t("quota.credit.expiryUnknown"), ReadingLimit.Expired or ReadingLimit.Unmeasured => Awaiting(w),
        _ when w.ExpiresAt is { } end && !(w.ResetsAt < end) => I18n.t("quota.credit.expiresIn", ("duration", Until(end, now, style) ?? "")),
        _ => Until(w.ResetsAt, now, style) is { } left ? I18n.t("quota.reset.in", ("duration", left)) : I18n.t("quota.reset.unknown"),
    };

    /// 写不出数的窗口，“—”旁边写什么。
    public static string Awaiting(QuotaWindow w) => I18n.t(w.Limit switch { ReadingLimit.Expired => "quota.credit.expired", ReadingLimit.Unmeasured => "statusBar.unavailable", _ => "statusBar.awaiting" });

    /// 卡片右上角和信息条用的短写法。
    public static string ShortAgo(DateTimeOffset date, DateTimeOffset now)
    {
        var minutes = Math.Max(1, (int)(now - date).TotalMinutes);
        return minutes < 60 ? I18n.t("quota.ago.minutes", ("minutes", minutes)) : minutes < 1440 ? I18n.t("quota.ago.hours", ("hours", minutes / 60)) : I18n.t("quota.ago.days", ("days", minutes / 1440));
    }

    public static string Ago(DateTimeOffset? date, DateTimeOffset now)
    {
        if (date is not { } d) return I18n.t("quota.updated.never");
        var s = (int)(now - d).TotalSeconds;
        return s < 60 ? I18n.t("quota.updated.now") : s < 3600 ? I18n.t("quota.updated.minutes", ("minutes", s / 60))
            : s < 86400 ? I18n.t("quota.updated.hours", ("hours", s / 3600)) : I18n.t("quota.updated.days", ("days", s / 86400));
    }
}

/// 同样的内容几种排法，用第一种横向放得下的；都放不下用最后一种。
sealed class FirstThatFits(params UIElement[] options) : Decorator
{
    protected override Size MeasureOverride(Size available)
    {
        foreach (var option in options)
        {
            Child = option;
            option.Measure(new(double.PositiveInfinity, available.Height));
            // 报出来的宽度按像素四舍五入过，真实的最多宽 0.5；不算上它，刚好放下的文字排版时会被省略。
            if (option.DesiredSize.Width + 0.5 <= available.Width) break;
        }
        return base.MeasureOverride(available);
    }
}
