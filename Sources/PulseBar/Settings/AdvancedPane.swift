import AppKit
import SwiftUI

/// 设置 → 高级：脚本数据导出、命令行工具与 AI Agent 使用说明。
struct AdvancedPane: View {
    @Bindable var state: AppState
    @State private var copiedGuide: Bool?

    static let agentGuide = """
    You can check local AI quota and balances via the PulseBar CLI (reads local status.json; no network or refresh):
    - Compact text (recommended for agents, one line per subscription): `pulsebar quota --text` or `pulsebar quota <provider> --text` (e.g. `claude`, `codex`, `deepseek`)
    - Structured JSON (schema v1, UTC): `pulsebar quota --json` or `pulsebar quota <provider> --json`
    - Key fields (`--text`): `left` (remaining %), `5h=` / `week=` / `day=` / `month=` (quota windows), `reset=` (time until reset), `expires=` (plan/balance expiry), `credits=` / `total=` / `topped_up=` / `granted=` (balances), `age=` (time since last read), `machine=` (`local`, paired machine ID, or `unknown` on legacy snapshots), `machine_alias=` (device name if set); cross-machine credits may also include `credits_age=`, `credits_machine=`, and `credits_machine_alias=`.
    - Status: omitted means ok; `partial` or `partial=<reason>` (incomplete data), `stale` (>20m old or past reset/expiry), `unknown` (unverified), `error` (last refresh failed). Missing amounts are not zero.
    - Exit codes: `0` ok, `1` degraded report (partial/stale/unknown/error), `2` invalid arguments, `3` status.json unavailable/disabled, `4` invalid/unsupported snapshot, `5` no matching provider.
    """

    var body: some View {
        SettingsPage(title: t("settings.pane.advanced"), subtitle: t("settings.advanced.subtitle")) {
        } content: {
            SettingsGroup(title: t("settings.statusFile.group")) {
                SettingsRow(title: t("settings.statusFile.title"), detail: statusDetail) {
                    HStack(spacing: 8) {
                        if state.writesStatusFile || state.statusFileError != nil {
                            Button(t("settings.statusFile.reveal")) { NSWorkspace.shared.activateFileViewerSelecting([state.statusFileURL]) }.controlSize(.small).fixedSize()
                        }
                        Toggle(t("settings.statusFile.title"), isOn: $state.writesStatusFile).labelsHidden().toggleStyle(.switch).controlSize(.small)
                    }
                }
                if let problem = state.statusFileError {
                    SettingsProblem(text: problem.text) {}
                }
                CLISettingsRow()
                SettingsRow(title: t("settings.agentGuide.title"), detail: guideDetail) {
                    Button(t("settings.agentGuide.copy")) { copyAgentGuide() }.controlSize(.small).fixedSize()
                }
                .task(id: copiedGuide) {
                    guard copiedGuide != nil else { return }
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                    copiedGuide = nil
                }
            }
        }
    }

    private var statusDetail: String {
        let balances = state.writesStatusFile && !state.includesStatusBalances
            ? t("settings.statusFile.legacy") : t("settings.statusFile.quota")
        return t("settings.statusFile.detail") + "\n" + balances
    }

    private var guideDetail: String {
        guard let copiedGuide else { return t("settings.agentGuide.detail") }
        return copiedGuide ? t("settings.about.copied") : t("settings.about.copyFailed")
    }

    private func copyAgentGuide() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        copiedGuide = pasteboard.setString(Self.agentGuide, forType: .string)
    }
}

private struct CLISettingsRow: View {
    @Environment(\.controlActiveState) private var controlActiveState
    private let command = CLIRegistration()
    @State private var state = CLIRegistration().state
    @State private var failed = false

    var body: some View {
        SettingsRow(title: "pulsebar quota", detail: t("settings.cli.detail")) {
            Button(state == .installed ? t("settings.cli.remove") : t("settings.cli.install")) {
                do {
                    if state == .installed { try command.remove() }
                    else { try command.install() }
                    failed = false
                } catch {
                    failed = true
                }
                state = command.state
            }
            .controlSize(.small).fixedSize()
            .disabled(state == .conflict || state == .unavailable)
        }
        .task(id: controlActiveState) { state = command.state }
        if state == .conflict {
            SettingsProblem(text: t("settings.cli.conflict")) {}
        } else if failed || state == .unavailable {
            SettingsProblem(text: t("settings.cli.failed")) {}
        }
    }
}
