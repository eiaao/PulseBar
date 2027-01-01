using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using static PulseBar.I18n;

namespace PulseBar;

/// 设置 → 通用、提醒、关于与更新。
sealed partial class SettingsWindow
{
    // MARK: 通用

    Page GeneralPane()
    {
        var login = state.Login;
        string?[] languages = [null, .. Languages];
        return new(TitleOf(SettingsPane.General), t("settings.general.subtitle"),
        [
            Group(t("settings.general.display"),
                Row(t("settings.language.title"), "",
                    Controls.Menu([.. languages.Select(l => l is null ? t("settings.language.automatic", ("language", SelfName(SystemLanguage))) : SelfName(l))], Math.Max(0, Array.IndexOf(languages, state.Language)), i => state.Language = languages[i], t("settings.language.title"))),
                Row(t("settings.appearance.title"), t("win.appearance.detail"),
                    Pick([t("appearance.system"), t("appearance.light"), t("appearance.dark")], state.Appearance switch { Appearance.System => 0, Appearance.Light => 1, _ => 2 }, 66,
                        i => state.Appearance = new[] { Appearance.System, Appearance.Light, Appearance.Dark }[i])),
                Row(t("win.size.title"), t("win.size.detail"), Pick([t("win.size.small"), t("win.size.normal"), t("win.size.large")], (int)state.PanelSize, 62, i => state.PanelSize = (PanelSize)i)),
                Row(t("settings.timeZone.title"), t("settings.timeZone.detail"), Controls.TimeZones(state.TimeZoneId, id => state.TimeZoneId = id, t("settings.timeZone.title")))),
            Group(t("settings.general.usage"),
                Row(t("settings.login.title"), t("settings.login.detail"), UI.Switch(t("settings.login.title"), login.Status == LoginStatus.On, () => { login.Set(login.Status != LoginStatus.On); Render(); })),
                login.Status == LoginStatus.Blocked ? Trouble(t("settings.login.needsApproval"), "ms-settings:startupapps") : login.Problem is { } refused ? Warning(t("settings.login.failed", ("reason", refused.Text))) : null,
                Row(t("settings.hotKey.title"), t("settings.hotKey.detail"), HotKeyRecorder()),
                Row(t("settings.refresh.interval"), t("settings.refresh.perSubscription"), Controls.Minutes(state.RefreshMinutes, m => state.RefreshMinutes = m!.Value, t("settings.refresh.interval")))),
        ]);
    }

    // MARK: 提醒

    /// 哪些额度快用完时发系统通知。
    Page AlertsPane()
    {
        var alerts = state.Alerts;
        FrameworkElement Alert(string key, QuotaAlerts.Period period) => Row(t(key + ".title"), t(key + ".detail"), UI.Switch(t(key + ".title"), alerts.IsOn(period), () => _ = alerts.Set(period, !alerts.IsOn(period))));
        return new(TitleOf(SettingsPane.Alerts), t("settings.alerts.subtitle"),
        [
            Group(t("settings.alerts.when"), Alert("settings.alerts", QuotaAlerts.Period.Weekly), Alert("settings.alerts.fiveHour", QuotaAlerts.Period.FiveHour),
                !alerts.IsAnyOn ? null : alerts.IsDenied ? Trouble(t("settings.alerts.denied"), "ms-settings:notifications") : alerts.Problem is { } problem ? Warning(problem.Text) : null),
        ]);
    }

    // MARK: 关于与更新

    Page AboutPane()
    {
        var updates = state.Updates;
        var site = I18n.Language.StartsWith("zh", StringComparison.Ordinal) ? "https://pulsebar.top/zh/" : "https://pulsebar.top/";
        const string repository = "https://github.com/eiaao/PulseBar";
        var (notes, action) = updates.Available is { } version
            ? (Controls.Push(t("settings.update.notes"), () => state.Open(AppUpdater.ReleasePage(version))), Controls.Update(updates))
            : (AboutLink(t("settings.about.currentNotes"), AppUpdater.ReleasePage(updates.Current)), CheckButton(updates));
        notes.HorizontalAlignment = HorizontalAlignment.Right;
        var actions = UI.H(8, notes, action);
        var versionRow = Row("PulseBar " + updates.Current.Text, UpdateDetail(updates), actions);
        // 给版本号留 100 点，长译文的两个按钮放不下时上下排。
        actions.Measure(new(double.PositiveInfinity, double.PositiveInfinity));
        var inlineWidth = actions.DesiredSize.Width + 16 + 100;
        versionRow.SizeChanged += (_, e) =>
        {
            var stack = e.NewSize.Width < inlineWidth;
            actions.Orientation = stack ? Orientation.Vertical : Orientation.Horizontal;
            action.Margin = stack ? new(0, 6, 0, 0) : new(8, 0, 0, 0);
        };

        var detail = Wrap(UI.Text(t("settings.about.feedbackDetail"), 11, Theme.TextSecondary));
        var copy = Controls.Push(t("settings.about.copy"), () => CopyVersion(detail));
        var star = t("settings.about.star");
        var label = UI.Text($"★  {star}  ↗", 13, Color.FromRgb(48, 33, 8), FontWeights.SemiBold);
        var support = UI.Button(UI.Box(label, Color.FromRgb(255, 230, 163), new(14, 8, 14, 8), 8), () => state.Open(repository), star, slow: true);

        return new(TitleOf(SettingsPane.About), null,
        [
            Group(null,
                UI.Lead(12, UI.AppMark(36), versionRow),
                updates.CheckFailure is { } missed ? Warning(t("settings.update.failed", ("reason", missed.Text))) : null,
                updates.InstallFailure is { } failure ? Warning(t("popover.updateFailed", ("reason", failure.Text))) : null,
                Row(t("settings.update.automatic"), t("settings.update.automaticDetail"), UI.Switch(t("settings.update.automatic"), updates.IsAutomatic, () => _ = updates.SetAutomatic(!updates.IsAutomatic)))),
            ScriptSettings(),
            Group(t("settings.about.project"),
                AboutLinks(AboutLink(t("settings.about.website"), site, Icons.Globe),
                    AboutLink("X · @aming_ai", "https://x.com/aming_ai"),
                    AboutLink(t("settings.about.source"), repository, Icons.Link)),
                UI.Between(Wrap(UI.Text(t("settings.about.like"), 13, Theme.TextPrimary)), support, 16)),
            Group(t("settings.about.help"),
                AboutLinks(AboutLink(t("settings.about.guide"), site + "tools/#providers", Icons.File),
                    AboutLink(t("settings.about.faq"), site + "faq/", Icons.Question),
                    AboutLink(t("settings.about.privacy"), site + "privacy/", Icons.Key)),
                UI.Between(UI.V(2, Wrap(UI.Text(t("settings.about.feedback"), 13, Theme.TextPrimary)), detail),
                    UI.H(10, copy, AboutLink(t("settings.about.issues"), repository + "/issues")), 16)),
        ]);
    }

    StackPanel ScriptSettings()
    {
        var command = state.Command;
        var registered = command.Registered;
        var action = Controls.Push(t(registered ? "win.cli.remove" : "win.cli.install"), () =>
        {
            command.Set(!registered);
            Render();
        });
        action.IsEnabled = command.Available;
        var scope = state.WritesStatusFile && !state.ExportsBalances ? "settings.statusFile.legacy" : "settings.statusFile.quota";
        return Group(t("settings.statusFile.group"),
            UI.V(5, Row(t("settings.statusFile.title"), "",
                UI.H(8, state.WritesStatusFile || state.StatusFileError != null ? Controls.Push(t("settings.statusFile.reveal"), state.RevealStatusFile) : null,
                    UI.Switch(t("settings.statusFile.title"), state.WritesStatusFile, () => state.WritesStatusFile = !state.WritesStatusFile))),
                Wrap(UI.Text(t("settings.statusFile.detail"), 11, Theme.TextSecondary)),
                Wrap(UI.Text(t(scope), 11, state.WritesStatusFile && !state.ExportsBalances ? Theme.Amber : Theme.TextSecondary))),
            state.StatusFileError is { } error ? Warning(error.Text) : null,
            UI.V(5, Row("pulsebar quota", t("win.cli.detail"), action),
                Wrap(UI.Text(command.Executable, 11, Theme.TextSecondary, font: Theme.Number))),
            command.Problem is { } problem ? Warning(problem.Text) : null);
    }

    Button AboutLink(string title, string url, string? icon = null)
    {
        FrameworkElement label = Wrap(UI.Text(title + " ↗", 12, Theme.Cyan, FontWeights.Medium));
        if (icon is not null) label = UI.Lead(5, UI.Icon(icon, 12, Theme.Cyan), label);
        var button = UI.Button(label, () => state.Open(url), title, slow: true);
        button.VerticalAlignment = VerticalAlignment.Center;
        return button;
    }

    static Grid AboutLinks(Button left, Button middle, Button right)
    {
        middle.HorizontalAlignment = HorizontalAlignment.Center;
        var links = UI.Columns(10, left, middle, right);
        links.ColumnDefinitions[0].Width = links.ColumnDefinitions[^1].Width = GridLength.Auto;
        return links;
    }

    async void CopyVersion(TextBlock detail)
    {
        try
        {
            Clipboard.SetText($"PulseBar {state.Updates.Current.Text} · Windows {Environment.OSVersion.Version} · {RuntimeInformation.OSArchitecture}");
            detail.Text = t("settings.about.copied");
        }
        catch (ExternalException) { detail.Text = t("settings.about.copyFailed"); }
        await Task.Delay(2000);
        detail.Text = t("settings.about.feedbackDetail");
    }

    /// 要到系统设置里才能改的问题，给一个直接过去的按钮。
    FrameworkElement Trouble(string text, string settings) => UI.Between(Warning(text), Controls.Push(t("settings.openSystemSettings"), () => state.Open(settings)), 16);

    /// 只有查成的那次才说得出是不是最新，时间一起写上。
    static string UpdateDetail(AppUpdater updates)
    {
        if (updates.ProgressText is { } progress) return progress;
        if (updates.CheckedAt is not { } at) return t("settings.update.never");
        var time = at.Wall().ToString("MM'/'dd HH':'mm");
        return updates.Available is { } version ? t("settings.update.available", ("version", version.Text), ("time", time)) : t("settings.update.upToDate", ("time", time));
    }

    Button CheckButton(AppUpdater updates)
    {
        var button = Controls.Push(t("settings.update.check"), () => _ = updates.Check(DateTimeOffset.Now));
        button.IsEnabled = updates.Phase == UpdatePhase.Idle;
        return button;
    }

    // MARK: 快捷键

    /// 点一下开始录制，按下新的组合就生效；Esc 取消。
    FrameworkElement HotKeyRecorder()
    {
        var label = UI.Text(recording ? t("hotkey.recording") : state.HotKey?.Title ?? t("hotkey.set"), 12, recording ? Theme.Cyan : Theme.TextPrimary, FontWeights.Medium);
        (label.HorizontalAlignment, label.MinWidth, label.TextAlignment) = (HorizontalAlignment.Center, 92, TextAlignment.Center);
        var button = UI.Button(UI.Box(label, Theme.Ink(0.07), new(8, 4, 8, 5), 6, recording ? Theme.Cyan : Theme.Hairline, 1), () => { if (recording) StopRecording(); else StartRecording(); }, t(recording ? "hotkey.cancelHint" : "hotkey.recordHint"));
        AutomationProperties.SetName(button, t("hotkey.accessibilityLabel"));
        var row = UI.H(6, button, !recording && state.HotKey is not null ? UI.RoundButton(Icons.Close, () => { hotKeyHint = HotKeyCenter.Current?.Set(null); Render(); }, t("hotkey.clear")) : null);
        row.HorizontalAlignment = HorizontalAlignment.Right;
        if ((hotKeyHint ?? HotKeyCenter.Current?.Error) is not { } hint) return row;
        var note = Warning(hint.Text);
        (note.MaxWidth, note.TextAlignment) = (260, TextAlignment.Right);
        return UI.V(4, row, note);
    }

    void StartRecording()
    {
        (recording, hotKeyHint) = (true, null);
        HotKeyCenter.Current?.Pause();
        Render();
        Focus();
    }

    /// 取消录制，恢复原来的快捷键。
    void StopRecording()
    {
        if (!recording) return;
        recording = false;
        HotKeyCenter.Current?.Resume();
        Render();
    }

    void Record(KeyEventArgs e)
    {
        e.Handled = true;
        var key = e.Key == Key.System ? e.SystemKey : e.Key == Key.ImeProcessed ? e.ImeProcessedKey : e.Key;
        if (key == Key.Escape && Keyboard.Modifiers == ModifierKeys.None) { StopRecording(); return; }
        if (key is Key.LeftCtrl or Key.RightCtrl or Key.LeftAlt or Key.RightAlt or Key.LeftShift or Key.RightShift or Key.LWin or Key.RWin or Key.None) return; // 还没按到真正的键
        var pressed = Keyboard.Modifiers;
        if (Keyboard.IsKeyDown(Key.LWin) || Keyboard.IsKeyDown(Key.RWin)) pressed |= ModifierKeys.Windows;
        if (HotKey.Recorded(key, pressed) is not { } hotKey) { hotKeyHint = Msg.Of("hotkey.error.needsModifier"); Render(); return; }
        recording = false;
        hotKeyHint = HotKeyCenter.Current?.Set(hotKey);
        Render();
    }
}
