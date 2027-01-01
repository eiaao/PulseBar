using System.Windows;
using System.Windows.Controls;
using static PulseBar.I18n;

namespace PulseBar;

/// 设置 → 本机用量：有记录的在前，没找到日志的折叠成一行。
sealed partial class SettingsWindow
{
    bool showsEmptyTools;

    Page UsagePane()
    {
        List<UIElement?> groups = [];
        if (state.Error is { } error) groups.Add(Warning(error.Text));
        var empty = state.EmptyUsage;
        var found = state.BuiltInUsage().Except(empty).ToList();
        if (found.Count > 0) groups.Add(Group(t("usageSources.withRecords"), [.. found.Select(UsageRow)]));
        if (state.CustomUsage.Count > 0) groups.Add(Group(t("usageSources.custom"), [.. state.CustomUsage.Select(UsageRow)]));
        if (empty.Count > 0) groups.Add(Group(null, [EmptyTools(empty), .. showsEmptyTools ? empty.Select(UsageRow) : []]));
        if (state.CustomUsage.Count == 0)
            groups.Add(Card(UI.V(4, UI.Text(t("usageSources.customHintTitle"), 12.5, Theme.TextPrimary, FontWeights.Medium), Wrap(UI.Text(t("usageSources.customHintDetail"), 11, Theme.TextSecondary))), 12));
        var rescan = Controls.Push(state.Scan is not { } scan ? t("usageSources.rescan") : scan.Total > 0 ? t("usageSources.scanningProgress", ("done", scan.Done), ("total", scan.Total)) : t("usageSources.scanning"), () => _ = state.RefreshUsage(reread: true));
        HoverTips.Set(rescan, t("usageSources.rescanHint"));
        rescan.IsEnabled = state.Scan is null;
        return new(TitleOf(SettingsPane.LocalUsage), t("usageSources.subtitle"), groups, Actions: UI.H(8, rescan, Controls.Push(t("usageSources.addFolder"), () => UsageEditor.Open(this, state, null), primary: true)));
    }

    Button EmptyTools(List<UsageSource> tools)
    {
        var title = t("usageSources.empty.title", ("count", tools.Count));
        return UI.Button(Row(title, t("usageSources.empty.detail", ("tools", string.Join(t("common.listSeparator"), tools.Select(s => s.Name)))), UI.Icon(showsEmptyTools ? Icons.Up : Icons.Down, 10, Theme.TextSecondary)),
            () => { showsEmptyTools = !showsEmptyTools; Render(); }, title, slow: true);
    }

    FrameworkElement UsageRow(UsageSource s)
    {
        var on = state.IsOn(s);
        List<string> parts = on ? [] : [t("usageSources.off")];
        var known = state.UsageStatus.TryGetValue(s.Id, out var status);
        if (known)
        {
            parts.Add(t("usageSources.logs", ("count", status!.Logs)));
            if (status.Latest is { } at) parts.Add(t("usageSources.latest", ("date", at.Wall().ToString("MM'/'dd HH:mm"))));
        }
        else if (on) parts.Add(t(state.Scan is not null ? "usageSources.reading" : "usageSources.noLogs"));
        var problem = state.Problem(s);
        var control = UI.H(8, s.Custom ? More((t("usageSources.editHint"), () => UsageEditor.Open(this, state, s)),
            (t("common.remove"), () => Sheets.Confirm(this, t("usageSources.removeTitle", ("source", s.Name)), t("usageSources.removeDetail", ("path", s.Root)), t("common.remove"), () => state.RemoveUsage(s)))) : null, UI.Switch(s.Name, on, () => state.Toggle(s)));
        UIElement? note = problem is not null ? Warning(problem.Text)
            : on && status is { BadLines: > 0 } ? Wrap(UI.Text(t("usageSources.badLines", ("count", status.BadLines)), 11, Theme.TextMuted)) : null;
        var row = Source(s.BrandId, s.Name, s.Custom ? s.Root : null, UI.V(1, known || problem is null ? UI.Text(string.Join(" · ", parts), 11, Theme.TextSecondary) : null, note), control, mono: true);
        HoverTips.Set(row, s.Root);
        if (!on) row.Opacity = 0.65;
        return row;
    }
}
