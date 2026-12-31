using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using static PulseBar.I18n;

namespace PulseBar;

/// 用量页的日历按钮展开的一块：本月、上月，或者自选首尾两天，两天都算在内。
/// 日历画在页面里，不用系统的弹出日历：面板不抢焦点，弹出层会让它以为鼠标移开了。
sealed class PeriodPicker(AppState state, PopoverView view)
{
    public bool Open { get; set; }
    /// 正在选的是尾日。
    bool through;
    /// 日历翻到哪个月，存那个月 1 日。
    DateOnly month;

    static DateOnly Today => DateOnly.FromDateTime(Clock.Today);
    static DateOnly First(DateOnly day) => new(day.Year, day.Month, 1);
    static string Short(DateOnly day) => day.ToString("d", Culture);

    public FrameworkElement Build()
    {
        var period = state.WantedPeriod;
        var days = period?.At(DateTimeOffset.Now, Clock.Zone).Days;
        var (from, to) = days is null ? (default, default) : (DateOnly.FromDateTime(days[0]), DateOnly.FromDateTime(days[^1]));
        if (!Open)
        {
            var name = period!.Type switch { UsagePeriod.Kind.ThisMonth => t("usage.range.thisMonth"), UsagePeriod.Kind.LastMonth => t("usage.range.lastMonth"), _ => t("usage.range.custom") };
            var line = UI.Button(UI.H(6, UI.Text(name, 10.5, Theme.Cyan, FontWeights.SemiBold), UI.Text($"{Short(from)} – {Short(to)}", 10.5, Theme.TextSecondary, font: Theme.Number)), () => { Open = true; view.Render(); }, t("usage.range.more"));
            line.HorizontalAlignment = HorizontalAlignment.Left;
            return line;
        }
        void Pick(UsagePeriod to) { state.ShowPeriod(to); view.Render(); }
        var chips = UI.Segmented([(t("usage.range.thisMonth"), null), (t("usage.range.lastMonth"), null), (t("usage.range.custom"), null)], period is null ? -1 : (int)period.Type, i =>
        {
            if (i < 2) { Pick(i == 0 ? UsagePeriod.ThisMonth : UsagePeriod.LastMonth); return; }
            // 从正在看的那段开始改；看着快捷范围时从本月开始。
            var start = days ?? UsagePeriod.ThisMonth.At(DateTimeOffset.Now, Clock.Zone).Days;
            (through, month) = (false, First(DateOnly.FromDateTime(start[0])));
            Pick(UsagePeriod.Custom(DateOnly.FromDateTime(start[0]), DateOnly.FromDateTime(start[^1])));
        }, 10);
        if (period?.Type != UsagePeriod.Kind.Custom) return UI.Card(chips, 8);
        if (month == default) month = First(from);

        FrameworkElement Field(string label, DateOnly value, bool isThrough)
        {
            var on = through == isThrough;
            var box = UI.Box(UI.H(6, UI.Text(label, 10, Theme.TextMuted), UI.Text(Short(value), 11.5, Theme.TextPrimary, FontWeights.SemiBold, font: Theme.Number)), on ? Theme.Fade(Theme.Cyan, 0.14) : Theme.Ink(0.05), new(9, 4, 9, 5), 7, on ? Theme.Fade(Theme.Cyan, 0.5) : Theme.Hairline);
            return UI.Button(box, () => { (through, month) = (isThrough, First(value)); view.Render(); }, $"{label} {value.ToString("D", Culture)}", slow: true);
        }
        void Choose(DateOnly day)
        {
            // 首日选到尾日后面时从这一天重新开始；尾日选到首日前面就把两天换过来。
            var next = through ? day < from ? UsagePeriod.Custom(day, from) : UsagePeriod.Custom(from, day) : UsagePeriod.Custom(day, day > to ? day : to);
            through = !through;
            Pick(next);
        }
        return UI.Card(UI.V(8, chips, UI.Columns(8, Field(t("usage.range.from"), from, false), Field(t("usage.range.through"), to, true)), Turn(), Grid(from, to, Choose)), 8);
    }

    /// 翻月、翻年；按钮的说明就是要翻到的那个月。
    Grid Turn()
    {
        Button Go(string glyph, int months)
        {
            var target = month.AddMonths(months);
            // 翻年时超出头尾就停在头尾。
            if (target < First(UsagePeriod.Earliest)) target = First(UsagePeriod.Earliest);
            if (target > First(Today)) target = First(Today);
            var button = UI.RoundButton(glyph, () => { month = target; view.Render(); }, target.ToString("Y", Culture));
            button.IsEnabled = target != month;
            if (!button.IsEnabled) button.Opacity = 0.35;
            return button;
        }
        var title = UI.Text(month.ToString("Y", Culture), 11.5, Theme.TextPrimary, FontWeights.SemiBold);
        title.HorizontalAlignment = HorizontalAlignment.Center;
        var row = new Grid { ColumnDefinitions = { new() { Width = GridLength.Auto }, new(), new() { Width = GridLength.Auto } } };
        var (back, forward) = (UI.H(4, Go(Icons.Previous, -12), Go(Icons.Back, -1)), UI.H(4, Go(Icons.Right, 1), Go(Icons.Next, 12)));
        System.Windows.Controls.Grid.SetColumn(title, 1);
        System.Windows.Controls.Grid.SetColumn(forward, 2);
        foreach (var part in new UIElement[] { back, title, forward }) row.Children.Add(part);
        return row;
    }

    StackPanel Grid(DateOnly from, DateOnly to, Action<DateOnly> choose)
    {
        var format = Culture.DateTimeFormat;
        var first = System.Globalization.CultureInfo.CurrentCulture.DateTimeFormat.FirstDayOfWeek; // 和趋势图、热力图一样
        UIElement Head(int i)
        {
            var text = UI.Text(format.ShortestDayNames[((int)first + i) % 7], 9, Theme.TextMuted, FontWeights.SemiBold);
            text.HorizontalAlignment = HorizontalAlignment.Center;
            return text;
        }
        List<UIElement?> rows = [UI.Columns(2, [.. Enumerable.Range(0, 7).Select(Head)])];
        var start = month.AddDays(-(((int)month.DayOfWeek - (int)first + 7) % 7));
        for (var week = start; week < month.AddMonths(1); week = week.AddDays(7))
            rows.Add(UI.Columns(2, [.. Enumerable.Range(0, 7).Select(i => Day(week.AddDays(i)))]));
        return UI.V(2, [.. rows]);

        UIElement Day(DateOnly day)
        {
            if (day.Month != month.Month) return new Border { Height = 24 };
            var (end, inside, open) = (day == from || day == to, day >= from && day <= to, day >= UsagePeriod.Earliest && day <= Today);
            var text = UI.Text($"{day.Day}", 11, open ? Theme.TextPrimary : Theme.TextMuted, end ? FontWeights.Bold : FontWeights.Medium, font: Theme.Number);
            text.HorizontalAlignment = HorizontalAlignment.Center;
            var box = UI.Box(text, end ? Theme.Fade(Theme.Cyan, 0.34) : inside ? Theme.Fade(Theme.Cyan, 0.12) : Colors.Transparent, new(0), 6, day == Today ? Theme.Fade(Theme.Cyan, 0.5) : Colors.Transparent);
            box.Height = 24;
            var button = UI.Button(box, () => choose(day), day.ToString("D", Culture), slow: true);
            button.IsEnabled = open;
            if (!open) button.Opacity = 0.4;
            return button;
        }
    }
}
