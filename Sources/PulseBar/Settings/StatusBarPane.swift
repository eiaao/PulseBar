import SwiftUI

/// 设置 → 状态栏：预览、显示哪些内容、额度圆环。
struct StatusBarPane: View {
    @Bindable var state: AppState
    let addSubscription: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        SettingsPage(title: t("settings.pane.statusBar"), subtitle: t("settings.statusBar.subtitle"), pinned: AnyView(menuBarPreview)) {
        } content: {
            StatusBarItemsEditor(state: state, addSubscription: addSubscription)
            if state.statusBarItems.contains(where: { $0.kind == .quota && $0.isOn }) {
                StatusBarPinsEditor(state: state)
                let slots = state.quotaSlots()
                SettingsGroup(title: t("settings.rings.group")) {
                    SettingsRow(title: t("settings.rings.count"), detail: t("settings.rings.countDetail")) {
                        picker($state.menuBarCount, options: Array(MenuBarWindow.sizes)) { "\($0)" }
                    }
                    if slots.rotating != nil || state.menuBarRotates {
                        SettingsRow(title: t("settings.rings.rotate"), detail: rotationDetail(slots)) {
                            Toggle(t("settings.rings.rotate"), isOn: $state.menuBarRotates).labelsHidden().toggleStyle(.switch).controlSize(.small)
                        }
                        if state.menuBarRotates {
                            SettingsRow(title: t("settings.rings.interval"), detail: t("settings.rings.intervalDetail")) {
                                picker($state.carouselIntervalSeconds, options: [4, 6, 10, 15]) { t("settings.rings.seconds", ["count": $0]) }
                            }
                        }
                    }
                }
            }
            if state.sync.isOn {
                SettingsGroup(title: t("settings.statusBar.computers")) {
                    SettingsRow(title: t("devices.statusBar"), detail: t("devices.statusBarDetail")) {
                        Toggle(t("devices.statusBar"), isOn: $state.statusBarLocalOnly).labelsHidden().toggleStyle(.switch).controlSize(.small)
                    }
                }
            }
        }
    }

    /// 和真实状态栏用同一个绘制函数，轮换也会跟着动；深浅跟着面板走，不跟真实状态栏。
    private var menuBarPreview: some View {
        HStack(spacing: 10) {
            Text(t("settings.preview.title")).font(.system(size: 11)).foregroundStyle(Theme.textMuted).lineLimit(1).fixedSize()
            Spacer(minLength: 0)
            let segments = state.statusStrip
            if segments.isEmpty {
                Text(t("settings.preview.empty")).font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                Image(systemName: "waveform.path.ecg").foregroundStyle(Theme.textPrimary)
            } else {
                // 固定的多了比这一行还宽，缩小着放。
                let strip = StatusStrip.draw(segments, onDark: colorScheme == .dark)
                Image(nsImage: strip).resizable().scaledToFit().frame(maxWidth: strip.size.width, maxHeight: strip.size.height)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 36)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Theme.well(0.4)))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 0.75))
    }

    private func rotationDetail(_ slots: (shown: [AppState.QuotaSlot], rotating: (total: Int, size: Int)?)) -> String {
        slots.rotating.map { t("settings.rings.rotateDetail", ["total": $0.total, "count": $0.size]) }
            ?? t("settings.rings.rotateNotNeeded", ["total": slots.shown.count])
    }

    private func picker(_ selection: Binding<Int>, options: [Int], label: @escaping (Int) -> String) -> some View {
        Picker("", selection: selection) {
            ForEach(options, id: \.self) { Text(label($0)).tag($0) }
        }
        .labelsHidden().pickerStyle(.segmented).fixedSize()
    }
}
