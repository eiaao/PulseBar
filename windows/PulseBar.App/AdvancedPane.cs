using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Controls;
using static PulseBar.I18n;

namespace PulseBar;

/// 设置 → 高级：脚本数据导出、命令行工具与 AI Agent 使用说明。
sealed partial class SettingsWindow
{
    internal const string AgentGuide = """
        You can check local AI quota and balances via the PulseBar CLI (reads local status.json; no network or refresh):
        - Compact text (recommended for agents, one line per subscription): `pulsebar quota --text` or `pulsebar quota <provider> --text` (e.g. `claude`, `codex`, `deepseek`)
        - Structured JSON (schema v1, UTC): `pulsebar quota --json` or `pulsebar quota <provider> --json`
        - Key fields (`--text`): `left` (remaining %), `5h=` / `week=` / `day=` / `month=` (quota windows), `reset=` (time until reset), `expires=` (plan/balance expiry), `credits=` / `total=` / `topped_up=` / `granted=` (balances), `age=` (time since last read), `machine=` (`local`, paired machine ID, or `unknown` on legacy snapshots), `machine_alias=` (device name if set); cross-machine credits may also include `credits_age=`, `credits_machine=`, and `credits_machine_alias=`.
        - Status: omitted means ok; `partial` or `partial=<reason>` (incomplete data), `stale` (>20m old or past reset/expiry), `unknown` (unverified), `error` (last refresh failed). Missing amounts are not zero.
        - Exit codes: `0` ok, `1` degraded report (partial/stale/unknown/error), `2` invalid arguments, `3` status.json unavailable/disabled, `4` invalid/unsupported snapshot, `5` no matching provider.
        """;

    Page AdvancedPane()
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
        var guideDetail = Wrap(UI.Text(t("settings.agentGuide.detail"), 11, Theme.TextSecondary));
        var copyGuide = Controls.Push(t("settings.agentGuide.copy"), () => CopyAgentGuide(guideDetail));
        return new(TitleOf(SettingsPane.Advanced), t("settings.advanced.subtitle"),
        [
            Group(t("settings.statusFile.group"),
                UI.V(5, Row(t("settings.statusFile.title"), "",
                    UI.H(8, state.WritesStatusFile || state.StatusFileError != null ? Controls.Push(t("settings.statusFile.reveal"), state.RevealStatusFile) : null,
                        UI.Switch(t("settings.statusFile.title"), state.WritesStatusFile, () => state.WritesStatusFile = !state.WritesStatusFile))),
                    Wrap(UI.Text(t("settings.statusFile.detail"), 11, Theme.TextSecondary)),
                    Wrap(UI.Text(t(scope), 11, state.WritesStatusFile && !state.ExportsBalances ? Theme.Amber : Theme.TextSecondary))),
                state.StatusFileError is { } error ? Warning(error.Text) : null,
                UI.V(5, Row("pulsebar quota", t("win.cli.detail"), action),
                    Wrap(UI.Text(command.Executable, 11, Theme.TextSecondary, font: Theme.Number))),
                command.Problem is { } problem ? Warning(problem.Text) : null,
                UI.Between(UI.V(2, UI.Text(t("settings.agentGuide.title"), 13, Theme.TextPrimary), guideDetail), copyGuide, 16)),
        ]);
    }

    async void CopyAgentGuide(TextBlock detail)
    {
        try
        {
            Clipboard.SetText(AgentGuide);
            detail.Text = t("settings.about.copied");
        }
        catch (ExternalException) { detail.Text = t("settings.about.copyFailed"); }
        await Task.Delay(2000);
        detail.Text = t("settings.agentGuide.detail");
    }
}
