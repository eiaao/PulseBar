import AppKit
import SwiftUI

/// 鼠标移上去马上出现、移开马上消失的说明。
/// 系统的 `.help` 只在应用处于激活状态时弹出，而菜单栏弹窗开着时应用常常没有激活；`onHover` 不受影响。
extension View {
    func hoverTip(_ text: String) -> some View { modifier(HoverTipSource(text: text)) }

    /// 说明画在这一层上面，不会被里面的滚动区裁掉，也不挡点击。
    func showsHoverTips() -> some View {
        overlayPreferenceValue(HoverTip.Key.self) { tip in
            if let tip {
                GeometryReader { proxy in
                    HoverTip.Placement(target: proxy[tip.anchor]) { HoverTip.Bubble(text: tip.text) }
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
    }
}

private struct HoverTipSource: ViewModifier {
    let text: String
    @State private var isHovered = false

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle().inset(by: -4)) // 字很小，四周多留一点才好对准
            .onHover { isHovered = $0 }
            // 鼠标还停在上面时弹窗就关了，不会再有移出的事件；不清掉的话下次打开时气泡还在。
            .onReceive(NotificationCenter.default.publisher(for: NSPopover.didCloseNotification)) { _ in isHovered = false }
            .anchorPreference(key: HoverTip.Key.self, value: .bounds) { isHovered ? HoverTip(text: text, anchor: $0) : nil }
            .accessibilityHint(text)
    }
}

struct HoverTip: Equatable {
    let text: String
    let anchor: Anchor<CGRect>

    struct Key: PreferenceKey {
        static var defaultValue: HoverTip? { nil }
        static func reduce(value: inout HoverTip?, nextValue: () -> HoverTip?) { value = value ?? nextValue() }
    }

    struct Bubble: View {
        let text: String

        var body: some View {
            Text(text)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Theme.textPrimary)
                .lineSpacing(2)
                .padding(.horizontal, 9).padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Theme.cardElevated)
                    .shadow(color: Theme.shadow(0.5), radius: 6, y: 2))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Theme.ink(0.16), lineWidth: 0.75))
        }
    }

    /// 放在目标上方，免得被鼠标箭头盖住；上方放不下就放下方。左右不超出这一层，太长就换行。
    struct Placement: Layout {
        static let margin: CGFloat = 8, gap: CGFloat = 5, maxWidth: CGFloat = 280
        let target: CGRect

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize { proposal.replacingUnspecifiedDimensions() }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            let limit = ProposedViewSize(width: min(Self.maxWidth, bounds.width - 2 * Self.margin), height: nil)
            for bubble in subviews {
                let origin = Self.origin(of: bubble.sizeThatFits(limit), near: target, in: bounds.size)
                bubble.place(at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y), proposal: limit)
            }
        }

        static func origin(of size: CGSize, near target: CGRect, in container: CGSize) -> CGPoint {
            let above = target.minY - gap - size.height
            return CGPoint(x: max(margin, min(target.minX, container.width - margin - size.width)), y: above >= margin ? above : target.maxY + gap)
        }
    }
}
