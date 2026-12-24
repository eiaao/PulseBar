import AppKit
import SwiftUI

enum SettingsPane: String, CaseIterable, Identifiable {
    case general, quota, usage, devices

    var id: String { rawValue }

    @MainActor var title: String { t("settings.pane.\(rawValue)") }

    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .quota: return "gauge.with.dots.needle.67percent"
        case .usage: return "chart.bar.xaxis"
        case .devices: return "laptopcomputer.and.arrow.down"
        }
    }
}

/// 配置窗口当前停在哪一页。窗口已经开着时，别处也能让它跳转。
@MainActor
@Observable
final class SettingsRouter {
    var pane = SettingsPane.general
    /// 非 nil：打开后直接编辑这个额度来源。
    var editingQuota: UUID?
}

/// 唯一的配置窗口。菜单栏弹窗一失去焦点就关，填 key、选文件夹都没法放在里面。
@MainActor
enum SettingsWindow {
    private static let router = SettingsRouter()
    private static var window: NSWindow?
    private static var state: AppState?
    private static var willShow: () -> Void = {}

    static func configure(state: AppState, willShow: @escaping () -> Void) {
        self.state = state
        self.willShow = willShow
    }

    static var isVisible: Bool { window?.isVisible ?? false }

    static func apply(_ mode: AppearanceMode) { window?.appearance = mode.appearance }

    static func updateTitle() { window?.title = t("settings.windowTitle") }

    /// 不指定 `pane` 时停在上次看的那页。
    static func show(_ pane: SettingsPane? = nil, editingQuota: UUID? = nil) {
        guard let state else { return }
        willShow()
        if let pane { router.pane = pane }
        router.editingQuota = editingQuota
        if window == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(state: state, router: router)))
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.appearance = state.appearanceMode.appearance
            w.setContentSize(NSSize(width: 740, height: 600))
            w.contentMinSize = NSSize(width: 680, height: 460)
            w.isReleasedWhenClosed = false
            w.center()
            w.setFrameAutosaveName("PulseBarSettings")
            window = w
            updateTitle()
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }
}

struct SettingsView: View {
    let state: AppState
    @Bindable var router: SettingsRouter

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Rectangle().fill(Theme.hairline).frame(width: 1)
            Group {
                switch router.pane {
                case .general: GeneralPane(state: state, openQuota: { router.pane = .quota })
                case .quota: QuotaSourcesPane(store: state.quotaStore, usage: state.usageSources, editing: $router.editingQuota)
                case .usage: UsageSourcesPane(state: state)
                case .devices: DevicesPane(state: state)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 680, minHeight: 460)
        .background(LinearGradient(colors: [Theme.canvasTop, Theme.canvasBottom], startPoint: .top, endPoint: .bottom))
        .ignoresSafeArea()
        .usesInterfaceTypesetting()
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(SettingsPane.allCases) { pane in
                let selected = router.pane == pane
                Button { router.pane = pane } label: {
                    HStack(spacing: 8) {
                        Image(systemName: pane.symbol)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(selected ? Theme.cyan : Theme.textSecondary)
                            .frame(width: 18)
                        Text(pane.title)
                            .font(.system(size: 13, weight: selected ? .semibold : .regular))
                            .foregroundStyle(selected ? Theme.textPrimary : Theme.textSecondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                        Spacer(minLength: 0)
                        let problems = problemCount(pane)
                        if problems > 0 {
                            Text("\(problems)")
                                .font(.system(size: 10, weight: .bold, design: .rounded))
                                .foregroundStyle(Theme.onAccent)
                                .frame(minWidth: 16, minHeight: 16)
                                .background(Capsule().fill(Theme.amber))
                                .accessibilityLabel(t("common.needsAttention", ["count": problems]))
                        }
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(selected ? Theme.cardElevated : .clear))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.top, 48) // 让开窗口左上角的按钮
        .frame(width: 188)
        // 窗口打开时系统会把焦点交给第一个按钮并画蓝框；选中项已有底色，这里不需要。
        .focusEffectDisabled()
        .background(Theme.well(0.22))
    }

    private func problemCount(_ pane: SettingsPane) -> Int {
        switch pane {
        case .general: return state.updates.available == nil ? 0 : 1
        case .quota: return state.quotaStore.entries.filter { $0.state.error != nil }.count
        case .usage: return state.usageSources.all().filter { state.usageProblem($0) != nil }.count
        case .devices: return state.sync.problem == nil ? 0 : 1
        }
    }
}

// MARK: - 各页共用

/// 一页：标题、一句说明、右上角操作，下面是可滚动的内容。
struct SettingsPage<Actions: View, Content: View>: View {
    let title: String
    let subtitle: String
    /// 固定在标题下面、不随内容滚走的部分。
    var pinned: AnyView?
    @ViewBuilder let actions: Actions
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Text(title).font(.system(size: 19, weight: .bold)).foregroundStyle(Theme.textPrimary)
                    Spacer(minLength: 0)
                    actions
                }
                Text(subtitle).font(.system(size: 11.5)).foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 24)
            .padding(.top, 24)
            .padding(.bottom, 14)
            if let pinned { pinned.padding(.horizontal, 24).padding(.bottom, 14) }
            ScrollView {
                VStack(alignment: .leading, spacing: 20) { content }
                    .padding(.horizontal, 24)
                    .padding(.bottom, 24)
            }
        }
    }
}

/// 带小标题的一组设置，行与行之间有分隔线。
struct SettingsGroup<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.textSecondary)
            VStack(spacing: 0) {
                Group(subviews: content) { rows in
                    ForEach(rows) { row in
                        if row.id != rows.first?.id { Rectangle().fill(Theme.hairline).frame(height: 1).padding(.horizontal, 12) }
                        row.padding(.horizontal, 12).padding(.vertical, 10)
                    }
                }
            }
            .instrumentCard(padding: 0, cornerRadius: 12)
        }
    }
}

/// 一项设置：左边名称和说明，右边控件。
struct SettingsRow<Control: View>: View {
    let title: String
    let detail: String
    @ViewBuilder let control: Control

    var body: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13)).foregroundStyle(Theme.textPrimary)
                Text(detail).font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            control
        }
    }
}

/// 某项设置没生效的原因，右边可以放一个去解决它的按钮。
struct SettingsProblem<Control: View>: View {
    let text: String
    @ViewBuilder let control: Control

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 11)).foregroundStyle(Theme.amber)
            Text(text).font(.system(size: 11)).foregroundStyle(Theme.textPrimary).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            control.controlSize(.small)
        }
    }
}

/// 来源行右侧的图标按钮。
struct RowIconButton: View {
    let symbol: String
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 11)).frame(width: 24, height: 24)
                .background(RoundedRectangle(cornerRadius: 6).fill(Theme.ink(0.05)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).foregroundStyle(Theme.textSecondary).help(help).accessibilityLabel(help)
    }
}
