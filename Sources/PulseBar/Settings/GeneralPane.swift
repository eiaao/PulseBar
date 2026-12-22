import SwiftUI

struct GeneralPane: View {
    @Bindable var state: AppState
    let openQuota: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        SettingsPage(title: "通用", subtitle: "改动立即生效。", pinned: AnyView(menuBarPreview)) {
        } content: {
            SettingsGroup(title: "外观") {
                SettingsRow(title: "面板外观", detail: "弹窗和配置窗口；状态栏的深浅由 macOS 按壁纸决定") {
                    Picker("面板外观", selection: $state.appearanceMode) {
                        ForEach(AppearanceMode.allCases) { Text($0.title).tag($0) }
                    }
                    .labelsHidden().pickerStyle(.segmented).fixedSize()
                }
            }
            StatusBarItemsEditor(state: state, openQuota: openQuota)
            if state.statusBarItems.contains(where: { $0.kind == .quota && $0.isOn }) {
                SettingsGroup(title: "额度图标") {
                    SettingsRow(title: "显示数量", detail: "剩余额度最少的排在前面") {
                        picker($state.menuBarCount, options: Array(MenuBarWindow.sizes)) { "\($0)" }
                    }
                    SettingsRow(title: "自动轮换", detail: rotationDetail) {
                        Toggle("自动轮换", isOn: $state.menuBarRotates).labelsHidden().toggleStyle(.switch).controlSize(.small)
                    }
                    if state.menuBarRotates {
                        SettingsRow(title: "轮换间隔", detail: "每隔多久换下一组") {
                            picker($state.carouselIntervalSeconds, options: [4, 6, 10, 15]) { "\($0) 秒" }
                        }
                    }
                }
            }
            SettingsGroup(title: "快捷键") {
                SettingsRow(title: "打开弹窗", detail: "在任何应用里都能用，再按一次关闭") { HotKeyRecorder(state: state) }
            }
            SettingsGroup(title: "刷新") {
                SettingsRow(title: "自动刷新间隔", detail: "额度和本机用量都按它刷新；额度来源可以单独设置") {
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
                        .accessibilityLabel("自动刷新间隔")
                        Text("\(state.refreshIntervalMinutes) 分钟")
                            .font(.system(size: 12, weight: .medium)).monospacedDigit()
                            .foregroundStyle(Theme.textPrimary)
                            .frame(width: 48, alignment: .trailing)
                    }
                }
            }
        }
    }

    /// 和真实状态栏用同一个绘制函数，轮换也会跟着动；深浅跟着面板走，不跟真实状态栏。
    private var menuBarPreview: some View {
        HStack(spacing: 10) {
            Text("状态栏预览").font(.system(size: 11)).foregroundStyle(Theme.textMuted)
            Spacer()
            let segments = state.statusStrip
            if segments.isEmpty {
                Text("没有可显示的内容，会显示默认图标").font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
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
            ? "共 \(total) 个来源，每次换 \(state.menuBarCount) 个"
            : "现有 \(total) 个来源，已全部显示，不需要轮换"
    }

    private func picker(_ selection: Binding<Int>, options: [Int], label: @escaping (Int) -> String) -> some View {
        Picker("", selection: selection) {
            ForEach(options, id: \.self) { Text(label($0)).tag($0) }
        }
        .labelsHidden().pickerStyle(.segmented).fixedSize()
    }
}
