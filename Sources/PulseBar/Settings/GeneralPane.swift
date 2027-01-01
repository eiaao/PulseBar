import ServiceManagement
import SwiftUI

/// 设置 → 通用：语言、外观、时区、启动、快捷键、刷新间隔。
struct GeneralPane: View {
    @Bindable var state: AppState
    @Environment(\.controlActiveState) private var controlActiveState

    var body: some View {
        let login = state.loginItem
        SettingsPage(title: t("settings.pane.general"), subtitle: t("settings.general.subtitle")) {
        } content: {
            SettingsGroup(title: t("settings.general.display")) {
                SettingsRow(title: t("settings.language.title")) { languagePicker }
                SettingsRow(title: t("settings.appearance.title"), detail: t("settings.appearance.detail")) {
                    Picker(t("settings.appearance.title"), selection: $state.appearanceMode) {
                        ForEach(AppearanceMode.allCases) { Text($0.title).tag($0) }
                    }
                    .labelsHidden().pickerStyle(.segmented).fixedSize()
                }
                SettingsRow(title: t("settings.timeZone.title"), detail: t("settings.timeZone.detail")) { TimeZonePicker(state: state) }
            }
            SettingsGroup(title: t("settings.general.usage")) {
                SettingsRow(title: t("settings.login.title"), detail: t("settings.login.detail")) {
                    Toggle(t("settings.login.title"), isOn: Binding(get: { login.isOn }, set: { login.set($0) })).labelsHidden().toggleStyle(.switch).controlSize(.small)
                }
                if login.needsApproval {
                    SettingsProblem(text: t("settings.login.needsApproval")) {
                        Button(t("settings.openSystemSettings")) { SMAppService.openSystemSettingsLoginItems() }
                    }
                } else if let problem = login.problem {
                    SettingsProblem(text: t("settings.login.failed", ["reason": problem])) {}
                }
                SettingsRow(title: t("settings.hotKey.title"), detail: t("settings.hotKey.detail")) { HotKeyRecorder(state: state) }
                SettingsRow(title: t("settings.refresh.interval"), detail: t("settings.refresh.perSubscription")) {
                    HStack(spacing: 8) {
                        Slider(
                            value: Binding(
                                get: { Double(state.refreshIntervalMinutes) },
                                set: { value in
                                    // 每次赋值都会触发一轮刷新，拖动时只在整分钟变了才赋。
                                    let minutes = Int(value.rounded())
                                    if minutes != state.refreshIntervalMinutes { state.refreshIntervalMinutes = minutes }
                                }
                            ),
                            in: Double(QuotaSource.refreshMinutesRange.lowerBound)...Double(QuotaSource.refreshMinutesRange.upperBound)
                        )
                        .tint(Theme.cyan)
                        .frame(width: 130)
                        .accessibilityLabel(t("settings.refresh.interval"))
                        Text(t("common.minutes", ["count": state.refreshIntervalMinutes]))
                            .font(.system(size: 12, weight: .medium)).monospacedDigit()
                            .foregroundStyle(Theme.textPrimary)
                            .frame(width: 48, alignment: .trailing)
                    }
                }
            }
        }
        // 从系统设置回来时重新看一眼：登录项可能改过。
        .task(id: controlActiveState) { login.refresh() }
    }

    private var languagePicker: some View {
        @Bindable var i18n = I18n.shared
        return Picker(t("settings.language.title"), selection: $i18n.language) {
            Text(t("settings.language.automatic", ["language": I18n.selfName(i18n.systemLanguage)])).tag(I18n.automatic)
            Divider()
            ForEach(Catalog.languages, id: \.self) { Text(I18n.selfName($0)).tag($0) }
            // 新版本存下的语种这一版没有，照代码列出来，不然下拉框是空的。
            if i18n.language != I18n.automatic, !Catalog.languages.contains(i18n.language) { Text(i18n.language).tag(i18n.language) }
        }
        .labelsHidden().pickerStyle(.menu).fixedSize()
    }
}

/// 常用城市放前面，全部四百多个 IANA 时区收进次级菜单。
private struct TimeZonePicker: View {
    @Bindable var state: AppState

    private static let common = [
        "Asia/Shanghai", "Asia/Tokyo", "Asia/Seoul", "Asia/Singapore",
        "America/Los_Angeles", "America/New_York",
        "Europe/London", "Europe/Berlin", "Europe/Paris",
        "Australia/Sydney",
    ]
    private static let regions = Dictionary(grouping: TimeZone.knownTimeZoneIdentifiers.filter { $0.contains("/") }) { String($0.prefix { $0 != "/" }) }
        .map { (name: $0.key, zones: $0.value.sorted()) }.sorted { $0.name < $1.name }

    var body: some View {
        Menu {
            item(nil, title: system)
            item("UTC", title: "UTC")
            Divider()
            Section(t("settings.timeZone.common")) {
                ForEach(Self.common, id: \.self) { zone in
                    item(zone, title: Self.commonTitle(zone))
                }
            }
            Divider()
            Menu(t("settings.timeZone.allRegions")) {
                ForEach(Self.regions, id: \.name) { region in
                    Menu(region.name) {
                        ForEach(region.zones, id: \.self) { zone in
                            item(zone, title: "\(zone.dropFirst(region.name.count + 1).replacing("_", with: " ")) · \(Self.offset(zone))")
                        }
                    }
                }
            }
        } label: {
            Text(state.timeZoneID.map(Self.selectedTitle) ?? system)
        }
        .fixedSize()
        .accessibilityLabel(t("settings.timeZone.title"))
    }

    private var system: String { t("settings.timeZone.automatic", ["zone": Self.selectedTitle(TimeZone.current.identifier)]) }

    private func item(_ zone: String?, title: String) -> some View {
        Toggle(title, isOn: Binding(get: { state.timeZoneID == zone }, set: { _ in state.timeZoneID = zone }))
    }

    @MainActor
    private static func commonTitle(_ zone: String) -> String {
        let city = zone.split(separator: "/").last.map { String($0).replacing("_", with: " ") } ?? zone
        if let localized = TimeZone(identifier: zone)?.localizedName(for: .shortGeneric, locale: I18n.shared.locale), !localized.isEmpty {
            return "\(city) (\(localized)) · \(offset(zone))"
        }
        return "\(city) · \(offset(zone))"
    }

    @MainActor
    private static func selectedTitle(_ zone: String) -> String {
        if zone == "UTC" { return "UTC" }
        if common.contains(zone) { return commonTitle(zone) }
        return "\(zone.replacing("_", with: " ")) · \(offset(zone))"
    }

    /// 现在和 UTC 差多少，例如 `UTC+5:45`。
    private static func offset(_ zone: String) -> String {
        let minutes = (TimeZone(identifier: zone)?.secondsFromGMT() ?? 0) / 60
        return String(format: "UTC%@%d", minutes < 0 ? "−" : "+", abs(minutes) / 60) + (minutes % 60 == 0 ? "" : String(format: ":%02d", abs(minutes) % 60))
    }
}
