import AppKit
import SwiftUI

/// 鼠标移上去马上出现、移开马上消失的说明。
/// 系统的 `.help` 只在应用处于激活状态时弹出，而菜单栏弹窗开着时应用常常没有激活；SwiftUI 的悬停事件不受影响。
extension View {
    /// `isLabel`：这句话就是控件的名字（只有图标的按钮等），旁白当名字读；否则当补充说明读。
    func hoverTip(_ text: String, isLabel: Bool = false) -> some View { modifier(HoverTipSource(text: text, isLabel: isLabel)) }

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
    let isLabel: Bool
    @State private var isHovered = false

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle().inset(by: -4)) // 字很小，四周多留一点才好对准
            // 不用 onHover：弹窗关掉再打开时鼠标若还在原处，它不会再报一次移入。
            .onContinuousHover { phase in
                if case .active = phase { isHovered = true } else { isHovered = false }
            }
            // 鼠标还停在上面时弹窗就关了，不会有移出的事件；不清掉的话下次打开时气泡还在。
            .onReceive(NotificationCenter.default.publisher(for: NSPopover.didCloseNotification)) { _ in isHovered = false }
            .anchorPreference(key: HoverTip.Key.self, value: .bounds) { isHovered ? HoverTip(text: text, anchor: $0) : nil }
            .accessibilityLabel(text, isEnabled: isLabel)
            .accessibilityHint(text, isEnabled: !isLabel)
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

    /// 放在目标上方，免得被鼠标箭头盖住；上方放不下就放下方，都放不下就放宽敞的一边，省略末尾。四边都不超出这一层。
    struct Placement: Layout {
        static let margin: CGFloat = 8, gap: CGFloat = 5, maxWidth: CGFloat = 280
        let target: CGRect

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize { proposal.replacingUnspecifiedDimensions() }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            let width = min(Self.maxWidth, bounds.width - 2 * Self.margin)
            for bubble in subviews {
                let ideal = bubble.sizeThatFits(ProposedViewSize(width: width, height: nil))
                let frame = Self.frame(of: ideal, near: target, in: bounds.size)
                bubble.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + (frame.maxY <= target.minY ? frame.maxY : frame.minY)),
                             anchor: frame.maxY <= target.minY ? .bottomLeading : .topLeading, proposal: ProposedViewSize(width: width, height: frame.height))
            }
        }

        static func frame(of ideal: CGSize, near target: CGRect, in container: CGSize) -> CGRect {
            let above = target.minY - gap - margin, below = container.height - margin - target.maxY - gap
            let isAbove = ideal.height <= above || (ideal.height > below && above >= below)
            let height = min(ideal.height, isAbove ? above : below)
            return CGRect(x: max(margin, min(target.minX, container.width - margin - ideal.width)), y: isAbove ? target.minY - gap - height : target.maxY + gap,
                          width: ideal.width, height: height)
        }
    }
}
