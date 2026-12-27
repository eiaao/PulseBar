import AppKit
import SwiftUI

/// 设置 → 关于与更新：版本、更新、给脚本用的数据。
struct AboutPane: View {
    @Bindable var state: AppState

    var body: some View {
        let updates = state.updates
        SettingsPage(title: t("settings.pane.about")) {
        } content: {
            SettingsGroup {
                HStack(spacing: 12) {
                    AppMark(size: 36)
                    SettingsRow(title: "PulseBar \(updates.current.text)", detail: updateDetail) {
                        HStack(spacing: 8) {
                            if updates.phase == .checking { ProgressView().controlSize(.small) }
                            if let version = updates.available {
                                Button(t("settings.update.notes")) { NSWorkspace.shared.open(AppUpdater.releasePage(version)) }.controlSize(.small).fixedSize()
                                UpdateButton(updates: updates)
                            } else {
                                Button(t("settings.update.check")) { updates.check() }.controlSize(.small).fixedSize().disabled(updates.phase != .idle)
                            }
                        }
                    }
                }
                if let failure = updates.checkFailure {
                    SettingsProblem(text: t("settings.update.failed", ["reason": failure])) {}
                }
                if let failure = updates.installFailure {
                    SettingsProblem(text: t("popover.updateFailed", ["reason": failure])) {}
                }
                SettingsRow(title: t("settings.update.automatic"), detail: t("settings.update.automaticDetail")) {
                    Toggle(t("settings.update.automatic"), isOn: Bindable(updates).isAutomatic).labelsHidden().toggleStyle(.switch).controlSize(.small)
                }
            }
            SettingsGroup(title: t("settings.statusFile.group")) {
                SettingsRow(title: t("settings.statusFile.title"), detail: t("settings.statusFile.detail")) {
                    HStack(spacing: 8) {
                        if state.writesStatusFile {
                            Button(t("settings.statusFile.reveal")) { NSWorkspace.shared.activateFileViewerSelecting([state.statusFileURL]) }.controlSize(.small).fixedSize()
                        }
                        Toggle(t("settings.statusFile.title"), isOn: $state.writesStatusFile).labelsHidden().toggleStyle(.switch).controlSize(.small)
                    }
                }
                if let problem = state.statusFileError {
                    SettingsProblem(text: t("settings.statusFile.failed", ["reason": problem])) {}
                }
            }
        }
    }

    /// 只有查成的那次才说得出是不是最新，时间一起写上。
    private var updateDetail: String {
        if let progress = state.updates.progressText { return progress }
        guard let checkedAt = state.updates.checkedAt else { return t("settings.update.never") }
        let time = "\(DateText.day(checkedAt, state.calendar)) \(DateText.time(checkedAt, state.calendar))"
        return if let version = state.updates.available {
            t("settings.update.available", ["version": version.text, "time": time])
        } else {
            t("settings.update.upToDate", ["time": time])
        }
    }
}
