import AppKit
import SwiftUI

/// 设置 → 提醒：哪些额度快用完时发系统通知。
struct AlertsPane: View {
    @Bindable var alerts: QuotaAlerts
    @Environment(\.controlActiveState) private var controlActiveState

    var body: some View {
        SettingsPage(title: t("settings.pane.alerts"), subtitle: t("settings.alerts.subtitle")) {
        } content: {
            SettingsGroup(title: t("settings.alerts.when")) {
                SettingsRow(title: t("settings.alerts.title"), detail: t("settings.alerts.detail")) {
                    Toggle(t("settings.alerts.title"), isOn: $alerts.isOn).labelsHidden().toggleStyle(.switch).controlSize(.small)
                }
                SettingsRow(title: t("settings.alerts.fiveHour.title"), detail: t("settings.alerts.fiveHour.detail")) {
                    Toggle(t("settings.alerts.fiveHour.title"), isOn: $alerts.isFiveHourOn).labelsHidden().toggleStyle(.switch).controlSize(.small)
                }
                if alerts.isAnyOn, alerts.isDenied {
                    SettingsProblem(text: t("settings.alerts.denied")) {
                        Button(t("settings.openSystemSettings")) {
                            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!)
                        }
                    }
                } else if alerts.isAnyOn, let problem = alerts.problem {
                    SettingsProblem(text: problem.text) {}
                }
            }
        }
        // 从系统设置回来时重新看一眼：通知权限可能改过。
        .task(id: controlActiveState) { await alerts.updatePermission() }
    }
}
