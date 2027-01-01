using System.Text.RegularExpressions;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using static PulseBar.I18n;

namespace PulseBar;

/// 详情页“用量”：这个订阅的模型在关联的工具里一共用了多少，按范围合计。每天的在下面的“每日变化”里。
static partial class LinkedUsageCard
{
    const int ModelRows = 6;

    /// 没有用量、也没什么要说明的时为空。
    public static Border? Build(AppState state, PopoverView view, QuotaEntry entry, QuotaDetails data)
    {
        var accent = Theme.Brand(entry.Source.BrandId);
        var title = UI.H(6, UI.Text("Σ", 12, accent, FontWeights.Bold), UI.Text(t("popover.tab.usage"), 11.5, Theme.TextPrimary, FontWeights.Bold));
        // 只有没算进来的时，也要写明它们为什么没算。
        if (data.Linked is not { } linked || linked.Since is null && linked.Periods[LinkedUsage.Range.All] is { Other: 0, Unknown: 0 })
        {
            // 订阅可以关联用量来源，但还没有关联。余额类的本来就不一定有本机用量，不提示。
            if (!entry.IsMoney && !entry.IsRemote && UsageLink.Supported(entry.Source.Provider) && state.LinkedUsage(entry).Count == 0)
                return UI.Card(UI.V(10, title, UI.Button(UI.Lead(5, UI.Icon(Icons.Link, 10, Theme.TextSecondary), Sheets.Wrap(t("trend.linkHint"), 9.5, Theme.TextSecondary, FontWeights.Medium)),
                    () => view.OpenSettings(SettingsTarget.EditSubscription(entry.Source.Id)), t("trend.linkHint"))));
            // 一条都没有，但还有电脑的没收到：不写 0，只说明原因。
            return data.WaitingFor.Count > 0 ? UI.Card(UI.V(10, title, Waiting(data))) : null;
        }

        var ranges = Enum.GetValues<LinkedUsage.Range>();
        var bar = UI.Segmented([.. ranges.Select(r => (t("usage.range." + char.ToLowerInvariant($"{r}"[0]) + $"{r}"[1..]), (string?)null))], Array.IndexOf(ranges, view.UsageRange), i => { view.UsageRange = ranges[i]; view.Render(); }, 10);
        bar.Width = 224;
        var period = linked.Periods[view.UsageRange];
        var totals = period.Totals;
        return UI.Card(UI.V(10, UI.Between(title, bar),
            UI.V(4, UI.Columns(12, Headline(t("usage.totalTokens"), Metric.Tokens(totals.Tokens), Theme.Cyan), Headline(t("usage.estimatedValue"), Metric.Cost(totals), Theme.Emerald)),
                Note(totals.Unpriced > 0 ? t("usage.priceNoteUnpriced", ("tokens", Metric.Tokens(totals.Unpriced))) : t("usage.priceNote"))),
            UI.Columns(6, UsageView.Tile(t("usage.input"), totals.Input), UsageView.Tile(t("usage.output"), totals.Output), UsageView.Tile(t("usage.cacheRead"), totals.CacheRead), UsageView.Tile(t("usage.cacheWrite"), totals.CacheWrite)),
            UsageView.Efficiency(totals),
            period.Models.Count > 0 ? Models(view, period.Models, accent) : null,
            Notes(period.Sources.Count > 0 ? Note(t("usage.linked.from", ("sources", string.Join(t("common.listSeparator"), period.Sources)))) : null,
                view.UsageRange == LinkedUsage.Range.All && linked.Since is { } since ? Note(t("usage.linked.since", ("date", Date(since)))) : null,
                period.Assigned > 0 ? Note(t("usage.linked.assigned", ("tokens", Metric.Tokens(period.Assigned)))) : null,
                period.Unknown > 0 ? Note(t("usage.linked.unknownChannel", ("tokens", Metric.Tokens(period.Unknown)))) : null,
                period.Other > 0 ? Note(t("usage.linked.otherChannels", ("tokens", Metric.Tokens(period.Other)))) : null,
                data.WaitingFor.Count > 0 ? Waiting(data) : null)));
    }

    static StackPanel? Notes(params UIElement?[] notes) => notes.All(n => n is null) ? null : UI.V(3, notes);
    static TextBlock Note(string text) => Sheets.Wrap(text, 9, Theme.TextMuted);
    static TextBlock Waiting(QuotaDetails data) => Sheets.Wrap(t("quota.waitingFor", ("devices", string.Join(t("common.listSeparator"), data.WaitingFor))), 9, Theme.Amber);

    static StackPanel Headline(string title, string value, Color tint) => UI.V(1, UI.Lead(5, UI.Dot(tint), UI.Text(title, 9, Theme.TextSecondary, FontWeights.Bold, mono: true)),
        UI.Text(value, 22, Theme.TextPrimary, FontWeights.Bold, font: Theme.Number));

    static StackPanel Models(PopoverView view, List<LinkedUsage.Model> models, Color accent)
    {
        var most = Math.Max(0.0001, models[0].Totals.Cost);
        var all = view.Choices.AllModels;
        List<UIElement?> rows = [.. models.Take(all ? models.Count : ModelRows).Select(m => UsageView.RankRow(UI.Text(m.Title, 10.5, Theme.TextPrimary, FontWeights.SemiBold, mono: true), m.Totals, m.Totals.Cost / most, accent))];
        if (models.Count > ModelRows)
        {
            var text = all ? t("usage.projects.showLess") : t("usage.projects.showAll", ("count", models.Count));
            var more = UI.Button(UI.Text(text, 10, Theme.TextSecondary, FontWeights.Medium), () => { view.Choices.AllModels = !all; view.Render(); }, text, slow: true);
            (more.HorizontalAlignment, more.Margin) = (HorizontalAlignment.Center, new(0, 4, 0, 0));
            rows.Add(more);
        }
        return UI.V(4, [.. rows]);
    }

    /// 按界面语言写年月日，不带星期。
    static string Date(DateTime day) => day.ToString(Weekday().Replace(Culture.DateTimeFormat.LongDatePattern, ""), Culture);

    [GeneratedRegex(@",?\s*dddd,?\s*")] private static partial Regex Weekday();
}
