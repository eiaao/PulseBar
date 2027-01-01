import AppKit
import SwiftUI

enum SettingsPane: String, CaseIterable, Identifiable {
    case subscriptions, localUsage, devices
    case general, statusBar, alerts, advanced, about

    var id: String { rawValue }

    /// 左侧的两组。
    static let data = [subscriptions, localUsage, devices], preferences = [general, statusBar, alerts, advanced, about]

    @MainActor var title: String { t("settings.pane.\(rawValue)") }

    var symbol: String {
        switch self {
        case .subscriptions: return "gauge.with.dots.needle.67percent"
        case .localUsage: return "chart.bar.xaxis"
        case .devices: return "laptopcomputer.and.arrow.down"
        case .general: return "gearshape"
        case .statusBar: return "menubar.rectangle"
        case .alerts: return "bell"
        case .advanced: return "terminal"
        case .about: return "info.circle"
        }
    }
}

/// 别处点进配置窗口时要去哪里。
enum SettingsDestination: Equatable {
    /// 上次看的那页。
    case lastPane
    case pane(SettingsPane)
    case addSubscription
    /// 订阅页，并打开这个订阅的编辑窗口。
    case editSubscription(UUID)
}

/// 配置窗口当前停在哪一页。窗口已经开着时，别处也能让它跳转。
@MainActor
@Observable
final class SettingsRouter {
    /// 在左侧点“订阅”也会从添加页回到列表。
    var pane = SettingsPane.subscriptions { didSet { isAddingSubscription = false } }
    /// 订阅页里打开了添加页。
    var isAddingSubscription = false
    /// 非 nil：打开后直接编辑这个额度来源。
    var editingQuota: UUID?

    func open(_ destination: SettingsDestination) {
        editingQuota = nil
        switch destination {
        case .lastPane: break
        case let .pane(pane): self.pane = pane
        case .addSubscription:
            pane = .subscriptions
            isAddingSubscription = true
        case let .editSubscription(id):
            pane = .subscriptions
            editingQuota = id
        }
    }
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

    static func show(_ destination: SettingsDestination = .lastPane) {
        guard let state else { return }
        willShow()
        router.open(destination)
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
                case .subscriptions where router.isAddingSubscription:
                    AddSubscriptionPane(store: state.quotaStore, usage: state.usageSources) { router.isAddingSubscription = false }
                case .subscriptions:
                    SubscriptionsPane(store: state.quotaStore, usage: state.usageSources, names: Dictionary(uniqueKeysWithValues: state.entries.map { ($0.id, $0.name) }), editing: $router.editingQuota) { router.isAddingSubscription = true }
                case .localUsage: UsageSourcesPane(state: state)
                case .devices: DevicesPane(state: state)
                case .general: GeneralPane(state: state)
                case .statusBar: StatusBarPane(state: state) { router.open(.addSubscription) }
                case .alerts: AlertsPane(alerts: state.alerts)
                case .advanced: AdvancedPane(state: state)
                case .about: AboutPane(state: state)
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
            section(t("settings.section.data"), SettingsPane.data)
            section(t("settings.section.preferences"), SettingsPane.preferences).padding(.top, 14)
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.top, 48) // 让开窗口左上角的按钮
        .frame(width: 188)
        // 窗口打开时系统会把焦点交给第一个按钮并画蓝框；选中项已有底色，这里不需要。
        .focusEffectDisabled()
        .background(Theme.well(0.22))
    }

    private func section(_ title: String, _ panes: [SettingsPane]) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.system(size: 10.5, weight: .medium)).foregroundStyle(Theme.textMuted).padding(.horizontal, 9).padding(.bottom, 1)
            ForEach(panes) { item($0) }
        }
    }

    private func item(_ pane: SettingsPane) -> some View {
        let selected = router.pane == pane, problems = state.settingsProblems(pane)
        return Button { router.pane = pane } label: {
            HStack(spacing: 8) {
                Image(systemName: pane.symbol)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(selected ? Theme.cyan : Theme.textSecondary)
                    .frame(width: 18)
                Text(pane.title)
                    .font(.system(size: 13, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? Theme.textPrimary : Theme.textSecondary)
                    .lineLimit(pane == .about ? 2 : 1)
                    .minimumScaleFactor(0.7)
                Spacer(minLength: 0)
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
}

extension AppState {
    /// 这一页有几件事要处理，标在左侧。
    func settingsProblems(_ pane: SettingsPane) -> Int {
        switch pane {
        case .subscriptions: quotaStore.entries.count { $0.state.error != nil }
        case .localUsage: usageSources.all().count { usageProblem($0) != nil }
        case .devices: sync.problem == nil ? 0 : 1
        case .advanced: statusFileError == nil ? 0 : 1
        case .about: updates.available == nil ? 0 : 1
        case .statusBar: statusBarItems.contains { $0.kind == .quota && $0.isOn } ? pinnedSlots().count { $0.problem != nil } : 0
        case .alerts, .general: 0
        }
    }
}

// MARK: - 各页共用

/// 一页：标题、一句说明、右上角操作，下面是可滚动的内容。
struct SettingsPage<Actions: View, Content: View>: View {
    let title: String
    var subtitle: String?
    /// 从别的页进来的，标题左边有返回。
    var back: (label: String, action: () -> Void)?
    /// 固定在标题下面、不随内容滚走的部分。
    var pinned: AnyView?
    @ViewBuilder let actions: Actions
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    if let back { RowIconButton(symbol: "chevron.left", help: back.label, action: back.action) }
                    Text(title).font(.system(size: 19, weight: .bold)).foregroundStyle(Theme.textPrimary)
                    Spacer(minLength: 0)
                    actions
                }
                if let subtitle {
                    Text(subtitle).font(.system(size: 11.5)).foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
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

/// 一组的小标题，右边可以补一句说明。
struct SettingsHeading: View {
    let title: String
    var note: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.textSecondary)
            Spacer(minLength: 0)
            if let note { Text(note).font(.system(size: 11)).foregroundStyle(Theme.textMuted).multilineTextAlignment(.trailing) }
        }
    }
}

/// 带小标题的一组设置，行与行之间有分隔线。
struct SettingsGroup<Content: View>: View {
    var title: String?
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title { SettingsHeading(title: title) }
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

/// 一项设置：左边名称和说明，右边控件。控件太宽、说明会被挤成一长条时，控件换到下面。
struct SettingsRow<Control: View>: View {
    let title: String
    var detail: String?
    @ViewBuilder let control: Control

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 16) {
                texts.frame(minWidth: 170, idealWidth: 170, maxWidth: .infinity, alignment: .leading)
                control
            }
            VStack(alignment: .leading, spacing: 8) {
                texts
                control
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var texts: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: 13)).foregroundStyle(Theme.textPrimary)
            if let detail {
                Text(detail).font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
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

/// 来源行右侧的“•••”：不常用的操作都收在里面。
struct RowMenu<Items: View>: View {
    @ViewBuilder let items: Items

    var body: some View {
        Menu { items } label: {
            Image(systemName: "ellipsis").font(.system(size: 12, weight: .semibold)).frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .foregroundStyle(Theme.textSecondary).help(t("common.more")).accessibilityLabel(t("common.more"))
    }
}
