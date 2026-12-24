import SwiftUI

struct GeneralPane: View {
    @Bindable var state: AppState
    let openQuota: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.controlActiveState) private var controlActiveState

    var body: some View {
        SettingsPage(title: t("settings.pane.general"), subtitle: t("settings.general.subtitle"), pinned: AnyView(menuBarPreview)) {
        } content: {
            SettingsGroup(title: t("settings.language.group")) {
                SettingsRow(title: t("settings.language.title"), detail: t("settings.language.detail")) { languagePicker }
            }
            SettingsGroup(title: t("settings.timeZone.group")) {
                SettingsRow(title: t("settings.timeZone.title"), detail: t("settings.timeZone.detail")) { TimeZonePicker(state: state) }
            }
            SettingsGroup(title: t("settings.appearance.group")) {
                SettingsRow(title: t("settings.appearance.title"), detail: t("settings.appearance.detail")) {
                    Picker(t("settings.appearance.title"), selection: $state.appearanceMode) {
                        ForEach(AppearanceMode.allCases) { Text($0.title).tag($0) }
                    }
                    .labelsHidden().pickerStyle(.segmented).fixedSize()
                }
            }
            StatusBarItemsEditor(state: state, openQuota: openQuota)
            if state.sync.isOn {
                SettingsGroup(title: t("settings.pane.devices")) {
                    SettingsRow(title: t("devices.statusBar"), detail: t("devices.statusBarDetail")) {
                        Toggle(t("devices.statusBar"), isOn: $state.statusBarLocalOnly).labelsHidden().toggleStyle(.switch).controlSize(.small)
                    }
                }
            }
            if state.statusBarItems.contains(where: { $0.kind == .quota && $0.isOn }) {
                SettingsGroup(title: t("settings.rings.group")) {
                    SettingsRow(title: t("settings.rings.count"), detail: t("settings.rings.countDetail")) {
                        picker($state.menuBarCount, options: Array(MenuBarWindow.sizes)) { "\($0)" }
                    }
                    SettingsRow(title: t("settings.rings.rotate"), detail: rotationDetail) {
                        Toggle(t("settings.rings.rotate"), isOn: $state.menuBarRotates).labelsHidden().toggleStyle(.switch).controlSize(.small)
                    }
                    if state.menuBarRotates {
                        SettingsRow(title: t("settings.rings.interval"), detail: t("settings.rings.intervalDetail")) {
                            picker($state.carouselIntervalSeconds, options: [4, 6, 10, 15]) { t("settings.rings.seconds", ["count": $0]) }
                        }
                    }
                }
            }
            SettingsGroup(title: t("settings.alerts.group")) {
                SettingsRow(title: t("settings.alerts.title"), detail: t("settings.alerts.detail")) {
                    Toggle(t("settings.alerts.title"), isOn: Bindable(state.alerts).isOn).labelsHidden().toggleStyle(.switch).controlSize(.small)
                }
                if state.alerts.isOn, state.alerts.isDenied {
                    SettingsProblem(text: t("settings.alerts.denied")) {
                        Button(t("settings.openSystemSettings")) {
                            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!)
                        }
                    }
                } else if state.alerts.isOn, let problem = state.alerts.problem {
                    SettingsProblem(text: t("settings.alerts.failed", ["reason": problem])) {}
                }
            }
            .task(id: controlActiveState) { await state.alerts.updatePermission() } // 从系统设置回来时重新看一眼
            SettingsGroup(title: t("settings.hotKey.group")) {
                SettingsRow(title: t("settings.hotKey.title"), detail: t("settings.hotKey.detail")) { HotKeyRecorder(state: state) }
            }
            SettingsGroup(title: t("settings.refresh.group")) {
                SettingsRow(title: t("settings.refresh.interval"), detail: t("settings.refresh.detail")) {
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

    /// 和真实状态栏用同一个绘制函数，轮换也会跟着动；深浅跟着面板走，不跟真实状态栏。
    private var menuBarPreview: some View {
        HStack(spacing: 10) {
            Text(t("settings.preview.title")).font(.system(size: 11)).foregroundStyle(Theme.textMuted)
            Spacer()
            let segments = state.statusStrip
            if segments.isEmpty {
                Text(t("settings.preview.empty")).font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                Image(systemName: "waveform.path.ecg").foregroundStyle(Theme.textPrimary)
            } else {
                Image(nsImage: StatusStrip.draw(segments, onDark: colorScheme == .dark))
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 36)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Theme.well(0.4)))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 0.75))
    }

    private var rotationDetail: String {
        let total = state.menuBarEligibleEntries.count
        return total > state.menuBarCount
            ? t("settings.rings.rotateDetail", ["total": total, "count": state.menuBarCount])
            : t("settings.rings.rotateNotNeeded", ["total": total])
    }

    private func picker(_ selection: Binding<Int>, options: [Int], label: @escaping (Int) -> String) -> some View {
        Picker("", selection: selection) {
            ForEach(options, id: \.self) { Text(label($0)).tag($0) }
        }
        .labelsHidden().pickerStyle(.segmented).fixedSize()
    }
}

/// 四百多个时区按大洲分成子菜单。名称是 IANA 的，不翻译。
private struct TimeZonePicker: View {
    @Bindable var state: AppState

    private static let regions = Dictionary(grouping: TimeZone.knownTimeZoneIdentifiers.filter { $0.contains("/") }) { String($0.prefix { $0 != "/" }) }
        .map { (name: $0.key, zones: $0.value.sorted()) }.sorted { $0.name < $1.name }

    var body: some View {
        Menu {
            item(nil, title: system)
            item("UTC", title: "UTC")
            Divider()
            ForEach(Self.regions, id: \.name) { region in
                Menu(region.name) {
                    ForEach(region.zones, id: \.self) { zone in
                        item(zone, title: "\(zone.dropFirst(region.name.count + 1).replacing("_", with: " ")) · \(Self.offset(zone))")
                    }
                }
            }
        } label: {
            Text(state.timeZoneID.map { $0 == "UTC" ? "UTC" : "\($0.replacing("_", with: " ")) · \(Self.offset($0))" } ?? system)
        }
        .fixedSize()
        .accessibilityLabel(t("settings.timeZone.title"))
    }

    private var system: String { t("settings.timeZone.automatic", ["zone": TimeZone.current.identifier]) }

    private func item(_ zone: String?, title: String) -> some View {
        Toggle(title, isOn: Binding(get: { state.timeZoneID == zone }, set: { _ in state.timeZoneID = zone }))
    }

    /// 现在和 UTC 差多少，例如 `UTC+5:45`。
    private static func offset(_ zone: String) -> String {
        let minutes = (TimeZone(identifier: zone)?.secondsFromGMT() ?? 0) / 60
        return String(format: "UTC%@%d", minutes < 0 ? "−" : "+", abs(minutes) / 60) + (minutes % 60 == 0 ? "" : String(format: ":%02d", abs(minutes) % 60))
    }
}
