import AppKit
import SwiftUI

struct PopoverRootView: View {
    @Bindable var state: AppState
    /// 只给截图用：直接打开某个来源的详情页。
    var quotaSelection: UUID?

    private var ambientAccent: Color {
        if let first = state.menuBarEligibleEntries.first {
            return ProviderBrands.brand(for: first.descriptor.brandID).accent
        }
        return Theme.cyan
    }

    var body: some View {
        ZStack {
            // 背景：渐变底色加顶部微光
            LinearGradient(
                colors: [Theme.canvasTop, Theme.canvasBottom],
                startPoint: .top,
                endPoint: .bottom
            )
            RadialGradient(
                colors: [ambientAccent.opacity(0.14), .clear],
                center: .topLeading,
                startRadius: 10,
                endRadius: 260
            )
            .allowsHitTesting(false)

            VStack(spacing: 0) {
                headerSection

                Rectangle()
                    .fill(Theme.hairline)
                    .frame(height: 1)

                if let error = state.lastError {
                    errorBanner(error)
                }

                Group {
                    switch state.selectedTab {
                    case .quotas:
                        QuotasTabView(state: state, selectedID: quotaSelection)
                    case .usage:
                        UsageTabView(state: state)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                Rectangle()
                    .fill(Theme.hairline)
                    .frame(height: 1)

                if let version = state.updates.available { updateBar(version) }
                footerBar
            }
        }
        .frame(width: 408, height: 560)
        .showsHoverTips()
        // 面板打开时系统会把焦点交给第一个可聚焦的控件并画蓝框；整个面板统一关掉，而不是逐个按钮关。
        .focusEffectDisabled()
        .usesInterfaceTypesetting()
    }

    private var headerSection: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                // 标志和运行状态点
                HStack(spacing: 6) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [Theme.cyan.opacity(0.28), Theme.indigo.opacity(0.22)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(Theme.cyan.opacity(0.45), lineWidth: 0.75)
                            )
                        Image(systemName: "waveform.path.ecg")
                            .font(.system(size: 10.5, weight: .bold))
                            .foregroundStyle(Theme.cyan)
                    }
                    .frame(width: 22, height: 22)

                    Text("PULSEBAR")
                        .font(.system(size: 12, weight: .heavy, design: .monospaced))
                        .tracking(1.4)
                        .foregroundStyle(Theme.textPrimary)

                    Circle()
                        .fill(state.isRefreshing ? Theme.amber : Theme.emerald)
                        .frame(width: 5.5, height: 5.5)
                        .shadow(color: (state.isRefreshing ? Theme.amber : Theme.emerald).opacity(0.7), radius: 3)
                }

                Spacer()

                // 今日折算费用
                HStack(spacing: 4) {
                    Text(t("popover.today"))
                        .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(Theme.textMuted)
                    let today = state.statusUsage.totals(last: 1)
                    RollingText(MetricFormat.cost(today), value: today.cost)
                        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(Theme.emerald)
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 3.5)
                .background(
                    Capsule()
                        .fill(Theme.emerald.opacity(0.10))
                        .overlay(Capsule().strokeBorder(Theme.emerald.opacity(0.26), lineWidth: 0.75))
                )

                // 刷新按钮
                Button {
                    Task { await state.refreshAll(force: true) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Theme.textSecondary)
                        .rotationEffect(.degrees(state.isRefreshing ? 360 : 0))
                        .animation(
                            state.isRefreshing ? .linear(duration: 0.85).repeatForever(autoreverses: false) : .default,
                            value: state.isRefreshing
                        )
                        .frame(width: 24, height: 24)
                        .background(
                            Circle()
                                .fill(Theme.subtleFill)
                                .overlay(Circle().strokeBorder(Theme.hairline, lineWidth: 0.75))
                        )
                }
                .buttonStyle(.plain)
                .disabled(state.isRefreshing)
                .hoverTip(t("popover.refresh"), isLabel: true)

                Button { SettingsWindow.show() } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.textSecondary)
                        .frame(width: 24, height: 24)
                        .background(
                            Circle()
                                .fill(Theme.subtleFill)
                                .overlay(Circle().strokeBorder(Theme.hairline, lineWidth: 0.75))
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel(t("popover.settings"))
                .hoverTip(t("popover.settingsHint"))
            }

            GeekSegmentedBar(
                items: AppTab.allCases,
                selection: $state.selectedTab,
                title: \.title,
                icon: { tab in
                    switch tab {
                    case .quotas: return "gauge.with.dots.needle.67percent"
                    case .usage: return "chart.bar.xaxis"
                    }
                }
            )
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 10)
    }

    private func errorBanner(_ error: LocalizedMessage) -> some View {
        HStack(spacing: 7) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10.5))
                .foregroundStyle(Theme.amber)
            Text(error.text)
                .font(.system(size: 10.5))
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(2)
            Spacer()
            Button {
                state.lastError = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(Theme.textMuted)
            }
            .buttonStyle(.plain)
            .hoverTip(t("popover.dismissError"), isLabel: true)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(Theme.amber.opacity(0.09))
    }

    /// 有新版本时多出来的一行：点了才下载、安装并重启。
    private func updateBar(_ version: AppVersion) -> some View {
        let updates = state.updates
        return HStack(spacing: 7) {
            Image(systemName: updates.installFailure == nil ? "arrow.down.circle" : "exclamationmark.triangle.fill")
                .font(.system(size: 10.5))
                .foregroundStyle(updates.installFailure == nil ? Theme.cyan : Theme.amber)
            Text(updates.progressText ?? updates.installFailure.map { t("popover.updateFailed", ["reason": $0]) } ?? t("popover.update", ["version": version.text]))
                .font(.system(size: 10.5))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            UpdateButton(updates: updates)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(Theme.cyan.opacity(0.09))
    }

    private var footerBar: some View {
        HStack(spacing: 8) {
            let activeCount = state.entries.count
            HStack(spacing: 5) {
                Text(t("popover.active", ["count": activeCount]))
                    .foregroundStyle(Theme.textSecondary)
                Text("·")
                    .foregroundStyle(Theme.textMuted)
                if let updated = state.lastUpdated {
                    Text(t("popover.synced", ["time": DateText.timeWithSeconds(updated, state.calendar)]))
                        .foregroundStyle(Theme.textMuted)
                } else {
                    Text("PULSEBAR")
                        .foregroundStyle(Theme.textMuted)
                }
            }
            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))

            Spacer()

            Button {
                // 配置窗口里开着编辑框时，系统默认会拒绝退出。
                for window in NSApp.windows { window.preventsApplicationTerminationWhenModal = false }
                NSApp.terminate(nil)
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "power")
                        .font(.system(size: 9, weight: .bold))
                    Text(t("popover.quit"))
                        .font(.system(size: 10, weight: .medium))
                }
                .foregroundStyle(Theme.textSecondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    Capsule()
                        .fill(Theme.subtleFill)
                        .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.75))
                )
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }
}
