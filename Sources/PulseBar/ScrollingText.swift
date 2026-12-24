import AppKit
import SwiftUI

/// 一行小字，放不下就自动来回滚动；系统开了“减弱动态效果”时改为截中间。
struct ScrollingText: View {
    let text: String
    let size: CGFloat
    let color: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // 这份文字只用来占位和定基线，滚动时由上面那层画。
        line.lineLimit(1).truncationMode(.middle)
            .opacity(reduceMotion ? 1 : 0)
            .overlay { if !reduceMotion { Scroller(text: text, line: AnyView(line.fixedSize().usesInterfaceTypesetting())) } }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(text)
    }

    private var line: some View { Text(text).font(.system(size: size)).foregroundStyle(color) }

    private struct Scroller: NSViewRepresentable {
        let text: String
        let line: AnyView

        func makeNSView(context: Context) -> ScrollingTextView { ScrollingTextView() }
        func updateNSView(_ view: ScrollingTextView, context: Context) {
            view.show(text, line)
        }
    }
}

/// 和 `ResetGlow` 一样用 Core Animation：由系统合成，不逐帧重画。
final class ScrollingTextView: NSView {
    static let hold = 1.5, speed = 22.0

    /// 和占位的那份用同一种方式画，宽度才完全一样。
    let label = NSHostingView(rootView: AnyView(EmptyView()))
    private var text = ""
    /// 正在滚动的距离；放得下时为 0。
    private(set) var distance: CGFloat = 0

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true
        label.wantsLayer = true
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// 点击和悬停都交给下面的卡片。
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(_ text: String, _ line: AnyView) {
        guard text != self.text else { return }
        self.text = text
        label.rootView = line
        needsLayout = true
    }

    /// 弹窗关掉再打开时从头滚。
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        distance = 0
        if window != nil { needsLayout = true }
    }

    override func layout() {
        super.layout()
        let size = label.fittingSize
        label.frame = CGRect(x: 0, y: ((bounds.height - size.height) / 2).rounded(), width: size.width, height: size.height)
        let overflow = (size.width - bounds.width).rounded(.up)
        let new = overflow > 1 ? overflow : 0
        guard new != distance || new == 0 else { return } // 只是重新布局，不打断滚动
        distance = new
        label.layer!.removeAnimation(forKey: "scroll")
        guard new > 0 else { return }

        // 停一会儿，滚到头，再停一会儿，滚回来。
        let move = Double(new) / Self.speed, total = 2 * (Self.hold + move)
        let scroll = CAKeyframeAnimation(keyPath: "transform.translation.x")
        scroll.values = [0, 0, -new, -new, 0]
        scroll.keyTimes = [0, Self.hold, Self.hold + move, 2 * Self.hold + move, total].map { NSNumber(value: $0 / total) }
        scroll.duration = total
        scroll.repeatCount = .infinity
        scroll.isRemovedOnCompletion = false
        scroll.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
        label.layer!.add(scroll, forKey: "scroll")
    }
}
