import AppKit
import SwiftUI

/// 重置卡上流动的光：缓慢横移的彩光、定时斜扫过的高光、沿边框转的亮边。
/// 用 Core Animation：动画由系统合成，程序不逐帧重画；窗口关掉后也不再绘制。
struct ResetGlow: NSViewRepresentable {
    let cornerRadius: CGFloat
    var highlighted = false
    /// 边框一圈的颜色，首尾要一致才接得上。
    let border: [NSColor]
    /// 错开几处的节奏，不会同时闪。
    let delay: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeNSView(context: Context) -> ResetGlowView {
        ResetGlowView(cornerRadius: cornerRadius, border: border, delay: delay)
    }

    func updateNSView(_ view: ResetGlowView, context: Context) {
        view.moves = !reduceMotion
        view.highlighted = highlighted
    }
}

final class ResetGlowView: NSView {
    var highlighted = false { didSet { applyBrightness() } }
    var moves = true { didSet { if moves != oldValue { needsLayout = true } } }

    private let delay: Double
    /// 裁剪放在自己的图层上：视图自带的图层会被 AppKit 改掉裁剪设置。
    private let card = CALayer()
    private let flow = CAGradientLayer()
    private let sheen = CAGradientLayer()
    private let ring = CALayer()
    private let ringColors = CAGradientLayer()
    private let ringMask = CAShapeLayer()

    init(cornerRadius: CGFloat, border: [NSColor], delay: Double) {
        self.delay = delay
        super.init(frame: .zero)
        wantsLayer = true
        card.cornerRadius = cornerRadius
        card.cornerCurve = .continuous
        card.masksToBounds = true
        layer!.addSublayer(card)

        // 颜色排两遍，移动正好一遍的宽度时首尾相接，看不出循环。
        let colors: [NSColor] = [.systemPink, .systemPurple, .systemBlue, .systemCyan, .systemMint]
        flow.colors = (colors + colors + [colors[0]]).map(\.cgColor)
        flow.startPoint = CGPoint(x: 0, y: 0.5)
        flow.endPoint = CGPoint(x: 1, y: 0.5)

        sheen.colors = [0, 1, 0].map { NSColor(white: 1, alpha: $0).cgColor }
        sheen.startPoint = CGPoint(x: 0, y: 0.5)
        sheen.endPoint = CGPoint(x: 1, y: 0.5)
        sheen.transform = CATransform3DMakeRotation(-.pi / 8, 0, 0, 1)

        ringColors.type = .conic
        ringColors.colors = border.map(\.cgColor)
        ringColors.startPoint = CGPoint(x: 0.5, y: 0.5)
        ringColors.endPoint = CGPoint(x: 1, y: 0.5)
        ringMask.fillColor = nil
        ringMask.strokeColor = .black
        ringMask.lineWidth = 1.25
        ring.mask = ringMask
        ring.addSublayer(ringColors)

        for sublayer in [flow, sheen, ring] { card.addSublayer(sublayer) }
        applyBrightness()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// 只是装饰，点击和悬停都交给下面的卡片。
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { needsLayout = true }
    }

    override func layout() {
        super.layout()
        let size = bounds.size
        guard size.width > 0, size.height > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        card.frame = bounds
        flow.frame = CGRect(x: -size.width * 2, y: 0, width: size.width * 4, height: size.height)
        let sheenWidth = min(46, size.width * 0.3)
        let outside = sheenWidth / 2 + size.height
        sheen.bounds = CGRect(x: 0, y: 0, width: sheenWidth, height: size.height * 2)
        sheen.position = CGPoint(x: -outside, y: size.height / 2)
        ring.frame = bounds
        let side = hypot(size.width, size.height)
        ringColors.bounds = CGRect(x: 0, y: 0, width: side, height: side)
        ringColors.position = CGPoint(x: size.width / 2, y: size.height / 2)
        let radius = card.cornerRadius - 0.6
        ringMask.path = CGPath(roundedRect: bounds.insetBy(dx: 0.6, dy: 0.6), cornerWidth: radius, cornerHeight: radius, transform: nil)

        for sublayer in [flow, sheen, ringColors] { sublayer.removeAllAnimations() }
        guard moves else { return }

        let slide = CABasicAnimation(keyPath: "position.x")
        slide.fromValue = 0
        slide.toValue = size.width * 2
        run(slide, on: flow, duration: 9)

        // 每 5 秒扫一次，扫过用 1.6 秒，其余时间停在外面。
        let sweep = CAKeyframeAnimation(keyPath: "position.x")
        sweep.values = [-outside, size.width + outside, size.width + outside]
        sweep.keyTimes = [0, 0.32, 1]
        run(sweep, on: sheen, duration: 5)

        let turn = CABasicAnimation(keyPath: "transform.rotation.z")
        turn.fromValue = 0
        turn.toValue = -2 * Double.pi
        run(turn, on: ringColors, duration: 6)
    }

    private func run(_ animation: CAAnimation, on layer: CALayer, duration: Double) {
        animation.duration = duration
        animation.repeatCount = .infinity
        animation.timeOffset = delay.truncatingRemainder(dividingBy: duration)
        animation.isRemovedOnCompletion = false
        // 慢动作，30 帧足够；高刷新率屏幕上不必跑满。
        animation.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
        layer.add(animation, forKey: "glow")
    }

    private func applyBrightness() {
        flow.opacity = highlighted ? 0.42 : 0.26
        sheen.opacity = highlighted ? 0.5 : 0.34
    }
}
