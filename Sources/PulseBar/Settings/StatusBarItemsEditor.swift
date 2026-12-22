import SwiftUI

/// 状态栏显示哪几项、按什么顺序。拖动左侧把手排序，拖的过程中预览和真实状态栏就跟着变。
struct StatusBarItemsEditor: View {
    @Bindable var state: AppState
    let openQuota: () -> Void

    private static let rowHeight: CGFloat = 46
    @State private var dragging: StatusBarKind?
    @State private var dragOffset: CGFloat = 0
    /// 这次拖动已经换过的行数（向下为正）。
    @State private var movedRows = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(t("settings.items.title")).font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.textSecondary)
                Spacer()
                Text(t("settings.items.hint")).font(.system(size: 11)).foregroundStyle(Theme.textMuted)
            }
            VStack(spacing: 0) {
                ForEach($state.statusBarItems) { $item in
                    row($item)
                        .frame(height: Self.rowHeight)
                        .background(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(dragging == item.kind ? Theme.cardElevated : .clear)
                                .shadow(color: Theme.shadow(dragging == item.kind ? 0.4 : 0), radius: 6, y: 2)
                        )
                        .offset(y: dragging == item.kind ? dragOffset : 0)
                        .zIndex(dragging == item.kind ? 1 : 0)
                }
            }
            .instrumentCard(padding: 0, cornerRadius: 12)
        }
    }

    private func row(_ item: Binding<StatusBarItem>) -> some View {
        let kind = item.wrappedValue.kind
        return HStack(spacing: 10) {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Theme.textMuted)
                .frame(width: 22, height: Self.rowHeight)
                .contentShape(Rectangle())
                .gesture(reorder(kind))
                .pointerStyle(.grabIdle)
                .accessibilityLabel(t("settings.items.position", ["item": kind.title]))
                .accessibilityAdjustableAction { move(kind, by: $0 == .increment ? -1 : 1) }
            Text(kind.title).font(.system(size: 13)).foregroundStyle(Theme.textPrimary)
            Spacer(minLength: 0)
            if kind == .quota, state.menuBarEligibleEntries.isEmpty {
                Button(t("quota.addSource"), action: openQuota).controlSize(.small)
            } else {
                Text(currentValue(kind)).font(.system(size: 12, weight: .medium)).monospacedDigit().foregroundStyle(Theme.textSecondary)
            }
            Toggle(kind.title, isOn: item.isOn).labelsHidden().toggleStyle(.switch).controlSize(.small)
        }
        .opacity(item.wrappedValue.isOn || dragging == kind ? 1 : 0.6)
        .padding(.leading, 6)
        .padding(.trailing, 12)
        .contextMenu {
            Button(t("settings.items.moveUp")) { move(kind, by: -1) }
            Button(t("settings.items.moveDown")) { move(kind, by: 1) }
        }
    }

    private func currentValue(_ kind: StatusBarKind) -> String {
        if kind == .quota {
            let shown = min(state.menuBarCount, state.menuBarEligibleEntries.count)
            let rotates = state.menuBarRotates && state.menuBarEligibleEntries.count > shown
            return t(rotates ? "settings.items.shownRotating" : "settings.items.shown", ["count": shown])
        }
        return state.statusBarMetric(kind)
    }

    private func reorder(_ kind: StatusBarKind) -> some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .global)
            .onChanged { value in
                if dragging != kind {
                    dragging = kind
                    movedRows = 0
                }
                // 超过半行就换位；换位后减去已换的行数，手里的这行才不会跳。
                let target = Int((value.translation.height / Self.rowHeight).rounded())
                while movedRows != target {
                    let step = target > movedRows ? 1 : -1
                    guard move(kind, by: step) else { break }
                    movedRows += step
                }
                dragOffset = value.translation.height - CGFloat(movedRows) * Self.rowHeight
            }
            .onEnded { _ in
                withAnimation(.snappy(duration: 0.2)) {
                    dragging = nil
                    dragOffset = 0
                }
            }
    }

    /// 到头了返回 false。
    @discardableResult
    private func move(_ kind: StatusBarKind, by step: Int) -> Bool {
        let from = state.statusBarItems.firstIndex { $0.kind == kind }!
        guard state.statusBarItems.indices.contains(from + step) else { return false }
        withAnimation(.snappy(duration: 0.2)) { state.statusBarItems.swapAt(from, from + step) }
        return true
    }
}
