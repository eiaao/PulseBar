using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Media;
using static PulseBar.I18n;

namespace PulseBar;

/// “1% ≈ Token”能和之前比较时的样子：`Tile` 是带标记的那一格，点一下展开或收起下面的 `Panel`。
/// 只改这两处，不重搭整页：键盘焦点留在原处，可以接着按。
sealed class PointComparison
{
    public Button Tile { get; }
    public FrameworkElement Panel { get; }

    public PointComparison(PointEstimate.Comparison comparison, UsageTotals perPoint, DetailChoices choices)
    {
        var tint = comparison.Direction switch { PointChange.Less => Theme.Amber, PointChange.More => Theme.Emerald, _ => Theme.TextPrimary };
        var steady = comparison.Direction == PointChange.Steady;
        var change = steady ? t("trend.change.steady") : $"{(comparison.Change < 0 ? "↓" : "↑")} {Metric.Percent(Math.Abs(comparison.Change) * 100)}";
        FrameworkElement badge = steady ? UI.Text(change, 9.5, Theme.TextMuted, FontWeights.Medium)
            : UI.Box(UI.Text(change, 9.5, tint, FontWeights.Bold), Theme.Ink(0.07), new(4, 0, 4, 1), 5);
        badge.VerticalAlignment = VerticalAlignment.Center;
        var arrow = UI.Icon(Icons.Down, 7.5, Theme.TextSecondary);
        var box = Controls.Kpi(t("trend.perPoint"), Metric.Tokens(perPoint.Tokens), Metric.Cost(perPoint), Theme.Cyan, arrow, badge);
        Panel = Card(comparison, perPoint.Tokens, tint);
        void Update()
        {
            Panel.Visibility = choices.Comparison ? Visibility.Visible : Visibility.Collapsed;
            ((TextBlock)arrow).Text = choices.Comparison ? Icons.Up : Icons.Down;
            box.BorderBrush = (choices.Comparison ? Theme.Ink(0.3) : Theme.Hairline).Brush();
        }
        Tile = UI.Button(box, () => { choices.Comparison = !choices.Comparison; Update(); });
        AutomationProperties.SetName(Tile, $"{t("trend.perPoint")} {Metric.Tokens(perPoint.Tokens)}, {change}, {Metric.Cost(perPoint)}");
        Update();
    }

    static FrameworkElement Card(PointEstimate.Comparison comparison, long recent, Color tint)
    {
        var key = comparison.Direction switch { PointChange.Less => "less", PointChange.More => "more", _ => "same" };
        var headline = Sheets.Wrap(t("trend.change." + key, ("before", Metric.Tokens(comparison.EarlierTokens)), ("recent", Metric.Tokens(recent))), 10.5, Theme.TextPrimary);
        headline.FontWeight = FontWeights.SemiBold;
        var how = Sheets.Wrap(t("trend.change.how"), 9, Theme.TextMuted);
        var elsewhere = comparison.Direction == PointChange.Steady ? null : Sheets.Wrap(t("trend.change.elsewhere"), 9, Theme.TextMuted);
        var card = UI.Box(UI.V(7, headline, new PointChart(comparison, recent, tint).View(), UI.V(2, how, elsewhere)), Theme.CardFill, new(10, 9, 10, 9), 8.5, Theme.Ink(0.3));
        // 指向上面那一格的小尖角，底边盖住边框。
        var pointer = new System.Windows.Shapes.Path
        {
            Data = Geometry.Parse("M0,5.5 L5.5,0 L11,5.5"), Fill = Theme.CardFill.Brush(), Stroke = Theme.Ink(0.3).Brush(), StrokeThickness = 0.75,
            HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Top, Margin = new(0, -4.75, 0, 0),
        };
        return new Grid { Children = { card, pointer } };
    }
}

/// 展开后的小图。点之间不连线，免得把起伏看成趋势；纵轴从 0 开始。
sealed class PointChart(PointEstimate.Comparison comparison, long recent, Color tint) : Drawn
{
    const double Baseline = 90, Top = 8, Left = 14, Gap = 14;
    const int RecentDots = PointEstimate.RecentPoints / PointEstimate.DotPoints;
    readonly long[] dots = comparison.Dots;
    int Earlier => dots.Length - RecentDots;

    /// 每个点所在的一列都能指着看数值。
    public FrameworkElement View()
    {
        Height = 122;
        var grid = new Grid { Children = { this } };
        void Column(double width, GridUnitType unit) => grid.ColumnDefinitions.Add(new() { Width = new(width, unit) });
        Column(Left, GridUnitType.Pixel);
        for (var i = 0; i < dots.Length; i++)
        {
            if (i == Earlier) Column(Gap, GridUnitType.Pixel);
            Column(1, GridUnitType.Star);
            var area = HoverTips.Set(new Border { Background = Brushes.Transparent, Height = Baseline - 8, Margin = new(4, 4, 4, 0), VerticalAlignment = VerticalAlignment.Top }, $"1% ≈ {Metric.Tokens(dots[i])}");
            Grid.SetColumn(area, grid.ColumnDefinitions.Count - 1);
            grid.Children.Add(area);
        }
        Grid.SetColumnSpan(this, grid.ColumnDefinitions.Count);
        return grid;
    }

    protected override void OnRender(DrawingContext dc)
    {
        double before = comparison.EarlierTokens, step = (ActualWidth - Left - Gap) / dots.Length;
        var limit = Math.Max(Math.Max(dots.Max(), recent), before * (1 + PointEstimate.Threshold));
        double X(int i) => Left + step * (i + 0.5) + (i >= Earlier ? Gap : 0);
        double Y(double tokens) => Baseline - (Baseline - Top) * tokens / limit;
        double left = X(0) - step / 2 + 3, split = X(Earlier - 1) + step / 2 - 3, resume = X(Earlier) - step / 2 + 3, right = X(dots.Length - 1) + step / 2 - 3;

        dc.DrawRectangle(Theme.Ink(0.08).Brush(), null, new(new Point(left, Y(before * (1 + PointEstimate.Threshold))), new Point(right, Y(before * (1 - PointEstimate.Threshold)))));
        dc.DrawLine(new(Theme.Ink(0.25).Brush(), 1), new(Left, Baseline), new(ActualWidth, Baseline));
        Label(dc, "0", 9, Theme.TextMuted, new(5, Baseline), TextAlignment.Center);
        for (var i = 0; i < dots.Length; i++) dc.DrawEllipse(Theme.Fade(i < Earlier ? Theme.TextMuted : tint, 0.6).Brush(), null, new(X(i), Y(dots[i])), 3.5, 3.5);
        dc.DrawLine(new(Theme.TextSecondary.Brush(), 2), new(left, Y(before)), new(split, Y(before)));
        dc.DrawLine(new(Theme.TextSecondary.Brush(), 1) { DashStyle = new([2, 3], 0) }, new(split, Y(before)), new(right, Y(before)));
        dc.DrawLine(new(tint.Brush(), 2.5), new(resume, Y(recent)), new(right, Y(recent)));

        // 数字和名称都在基线下面：平均线可能落在绘图区的任何高度。
        void Average(double center, long tokens, string name)
        {
            Label(dc, Metric.Tokens(tokens), 12, Theme.TextPrimary, new(center, Baseline + 12), TextAlignment.Center, weight: FontWeights.Bold);
            Label(dc, name, 9, Theme.TextMuted, new(center, Height - 6), TextAlignment.Center, mono: false);
        }
        Average((left + split) / 2, comparison.EarlierTokens, t("trend.change.before", ("points", comparison.EarlierPoints)));
        Average((resume + right) / 2, recent, t("trend.change.recent", ("points", PointEstimate.RecentPoints)));
    }
}
