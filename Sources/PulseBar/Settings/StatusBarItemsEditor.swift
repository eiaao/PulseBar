import SwiftUI

/// 状态栏显示哪几项、按什么顺序。拖动左侧把手排序，拖的过程中预览和真实状态栏就跟着变。
struct StatusBarItemsEditor: View {
    @Bindable var state: AppState
    let addSubscription: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsHeading(title: t("settings.items.title"), note: t("settings.items.hint"))
            ReorderableRows(items: state.statusBarItems, move: move, row: row)
        }
    }

    private func row(_ item: StatusBarItem, _ drag: AnyGesture<DragGesture.Value>) -> some View {
        let kind = item.kind
        return HStack(spacing: 10) {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Theme.textMuted)
                .frame(width: 22, height: 46)
                .contentShape(Rectangle())
                .gesture(drag)
                .pointerStyle(.grabIdle)
                .accessibilityLabel(t("settings.items.position", ["item": kind.title]))
                .accessibilityAdjustableAction { move(kind, by: $0 == .increment ? -1 : 1) }
            VStack(alignment: .leading, spacing: 2) {
                Text(kind.title).font(.system(size: 13)).foregroundStyle(Theme.textPrimary)
                if let detail = kind.detail {
                    Text(detail).font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                }
            }
            Spacer(minLength: 0)
            if kind == .quota, state.menuBarEligibleEntries.isEmpty {
                Button(t("quotaSources.add"), action: addSubscription).controlSize(.small)
            } else {
                Text(currentValue(kind)).font(.system(size: 12, weight: .medium)).monospacedDigit().foregroundStyle(Theme.textSecondary)
            }
            Toggle(kind.title, isOn: Binding(get: { item.isOn }, set: { state.statusBarItems[index(kind)].isOn = $0 }))
                .labelsHidden().toggleStyle(.switch).controlSize(.small)
        }
        .opacity(item.isOn ? 1 : 0.6)
        .padding(.leading, 6)
        .padding(.trailing, 12)
        .contextMenu {
            Button(t("settings.items.moveUp")) { move(kind, by: -1) }
            Button(t("settings.items.moveDown")) { move(kind, by: 1) }
        }
    }

    private func currentValue(_ kind: StatusBarKind) -> String {
        if kind == .quota {
            let slots = state.quotaSlots()
            return t(state.menuBarRotates && slots.rotating != nil ? "settings.items.shownRotating" : "settings.items.shown", ["count": slots.shown.count])
        }
        return state.statusBarMetric(kind)
    }

    private func index(_ kind: StatusBarKind) -> Int { state.statusBarItems.firstIndex { $0.kind == kind }! }

    private func move(_ kind: StatusBarKind, by step: Int) {
        let from = index(kind)
        guard state.statusBarItems.indices.contains(from + step) else { return }
        withAnimation(.snappy(duration: 0.2)) { state.statusBarItems.swapAt(from, from + step) }
    }
}
