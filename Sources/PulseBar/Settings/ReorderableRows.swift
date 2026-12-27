import SwiftUI

/// 一张卡里可以拖动排序的几行，行高可以不同。拖过半行就换位，不用等松手。
struct ReorderableRows<Item: Identifiable, Row: View>: View where Item.ID: Sendable {
    typealias Drag = AnyGesture<DragGesture.Value>

    let items: [Item]
    /// 和上一行（-1）或下一行（1）换位。
    let move: (Item.ID, Int) -> Void
    /// 拖动手势由这一行自己决定加在哪里：整行，或者只是把手。
    @ViewBuilder let row: (Item, Drag) -> Row

    @State private var heights: [Item.ID: CGFloat] = [:]
    @State private var dragging: Item.ID?
    @State private var offset: CGFloat = 0
    /// 这次拖动已经越过的高度（向下为正）。减去它，手里的这行才不会跳。
    @State private var passed: CGFloat = 0

    var body: some View {
        VStack(spacing: 0) {
            ForEach(items) { item in
                let isDragging = dragging == item.id
                row(item, drag(item.id))
                    .frame(maxWidth: .infinity)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { heights[item.id] = $0 }
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(isDragging ? Theme.cardElevated : .clear)
                            .shadow(color: Theme.shadow(isDragging ? 0.4 : 0), radius: 6, y: 2)
                    )
                    .overlay(alignment: .top) {
                        if item.id != items.first?.id, !isDragging { Rectangle().fill(Theme.hairline).frame(height: 1).padding(.horizontal, 12) }
                    }
                    .offset(y: isDragging ? offset : 0)
                    .zIndex(isDragging ? 1 : 0)
            }
        }
        .instrumentCard(padding: 0, cornerRadius: 12)
    }

    private func drag(_ id: Item.ID) -> Drag {
        AnyGesture(
            DragGesture(minimumDistance: 3, coordinateSpace: .global)
                .onChanged { value in
                    if dragging != id { (dragging, passed) = (id, 0) }
                    // 一次移动可能越过几行，这期间 `items` 不会变，所以自己记着换过的次序。
                    var order = items.map(\.id)
                    while let step = step(id, value.translation.height - passed, in: order) {
                        withAnimation(.snappy(duration: 0.2)) { move(id, step.by) }
                        order.swapAt(step.from, step.from + step.by)
                        passed += step.height
                    }
                    offset = value.translation.height - passed
                }
                .onEnded { _ in
                    withAnimation(.snappy(duration: 0.2)) { (dragging, offset) = (nil, 0) }
                }
        )
    }

    /// 偏了 `distance` 以后该不该和旁边那行换位：越过它的一半才换。
    private func step(_ id: Item.ID, _ distance: CGFloat, in order: [Item.ID]) -> (from: Int, by: Int, height: CGFloat)? {
        let by = distance > 0 ? 1 : -1, from = order.firstIndex(of: id)!
        guard order.indices.contains(from + by), let height = heights[order[from + by]], abs(distance) > height / 2 else { return nil }
        return (from, by, height * CGFloat(by))
    }
}
