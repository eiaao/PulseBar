import AppKit

/// 状态栏里可以显示的一项。
enum StatusBarKind: String, Codable, CaseIterable {
    case quota, tokens, tpm, rpm

    @MainActor var title: String {
        switch self {
        case .quota: return t("statusBar.quota")
        case .tokens: return t("statusBar.tokens")
        case .tpm: return "TPM"
        case .rpm: return "RPM"
        }
    }
}

struct StatusBarItem: Codable, Equatable, Identifiable {
    let kind: StatusBarKind
    var isOn = true
    var id: StatusBarKind { kind }

    static let standard = StatusBarKind.allCases.map { StatusBarItem(kind: $0) }

    /// 用户存下的顺序和开关；没存过、或者不是正好四项各一个时用默认。
    static func load(from defaults: UserDefaults) -> [StatusBarItem] {
        guard let data = defaults.data(forKey: key), let items = try? JSONDecoder().decode([StatusBarItem].self, from: data),
              items.count == StatusBarKind.allCases.count, Set(items.map(\.kind)).count == items.count
        else { return standard }
        return items
    }

    static func save(_ items: [StatusBarItem], to defaults: UserDefaults) {
        defaults.set(try! JSONEncoder().encode(items), forKey: key) // 只有枚举和布尔，不会编码失败
    }

    private static let key = "pb.statusBarItems"
}

/// 状态栏图像：额度是“环 + 百分比”，用量是“数值在上、名称在下”。
enum StatusStrip {
    enum Segment: Equatable {
        case quota(providerID: String, remaining: Double)
        case metric(value: String, name: String)
    }

    private static let height: CGFloat = 22
    private static let ringSize: CGFloat = 15
    private static let ringTextGap: CGFloat = 3.5

    @MainActor
    static func draw(_ segments: [Segment], onDark: Bool) -> NSImage {
        // logo 只能在主线程取，先备好；绘制可能发生在别处。
        let logos = segments.map { segment -> NSImage? in
            if case let .quota(id, _) = segment { return ProviderBrands.logoImage(for: id, onDark: onDark) }
            return nil
        }
        let widths = segments.map(width)
        let gaps = zip(segments, segments.dropFirst()).map(gap)
        let size = NSSize(width: widths.reduce(0, +) + gaps.reduce(0, +) + 4, height: height)

        let image = NSImage(size: size, flipped: false) { _ in
            // 绘制时的“当前外观”不可靠，按调用方给的背景深浅来画。
            NSAppearance(named: onDark ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance {
                let base: NSColor = onDark ? .white : .black
                var x: CGFloat = 2
                for (index, segment) in segments.enumerated() {
                    switch segment {
                    case let .quota(id, remaining):
                        drawQuota(brand: ProviderBrands.brand(for: id), logo: logos[index], remaining: remaining, base: base, x: x)
                    case let .metric(value, name):
                        let (value, name) = (metricValue(value, base), metricName(name, base))
                        value.draw(at: NSPoint(x: x + (widths[index] - value.size().width) / 2, y: 8.5))
                        name.draw(at: NSPoint(x: x + (widths[index] - name.size().width) / 2, y: 0.5))
                    }
                    x += widths[index] + (index < gaps.count ? gaps[index] : 0)
                }
            }
            return true
        }
        image.isTemplate = false
        return image
    }

    private static func gap(_ left: Segment, _ right: Segment) -> CGFloat {
        if case .metric = left, case .metric = right { return 7 }
        return 9
    }

    private static func width(_ segment: Segment) -> CGFloat {
        switch segment {
        case let .quota(_, remaining): return ringSize + ringTextGap + ceil(percent(remaining, .black).size().width)
        case let .metric(value, name): return ceil(max(metricValue(value, .black).size().width, metricName(name, .black).size().width))
        }
    }

    private static func percent(_ remaining: Double, _ color: NSColor) -> NSAttributedString {
        text(MetricFormat.percent(remaining), size: 11.5, .bold, color)
    }

    private static func metricValue(_ value: String, _ color: NSColor) -> NSAttributedString { text(value, size: 10.5, .bold, color) }
    private static func metricName(_ name: String, _ color: NSColor) -> NSAttributedString {
        text(name, size: 7.5, .medium, color.withAlphaComponent(0.65))
    }

    private static func text(_ string: String, size: CGFloat, _ weight: NSFont.Weight, _ color: NSColor) -> NSAttributedString {
        NSAttributedString(string: string, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight), .foregroundColor: color,
        ])
    }

    private static func drawQuota(brand: ProviderBrand, logo: NSImage?, remaining: Double, base: NSColor, x: CGFloat) {
        let ringRect = NSRect(x: x, y: (height - ringSize) / 2, width: ringSize, height: ringSize).insetBy(dx: 1, dy: 1)
        let center = NSPoint(x: ringRect.midX, y: ringRect.midY)
        let radius = ringRect.width / 2

        let track = NSBezierPath()
        track.appendArc(withCenter: center, radius: radius, startAngle: 0, endAngle: 360)
        track.lineWidth = 1.6
        base.withAlphaComponent(0.22).setStroke()
        track.stroke()

        // 从正上方顺时针画剩余额度
        if remaining > 0.5 {
            let arc = NSBezierPath()
            arc.appendArc(withCenter: center, radius: radius, startAngle: 90, endAngle: 90 - max(0.04, min(1, remaining / 100)) * 360, clockwise: true)
            arc.lineWidth = 1.8
            arc.lineCapStyle = .round
            (remaining <= 15 ? NSColor.systemRed : remaining <= 30 ? .systemOrange : brand.nsColor).setStroke()
            arc.stroke()
        }

        let logoSize: CGFloat = 9.5
        let logoRect = NSRect(x: center.x - logoSize / 2, y: center.y - logoSize / 2, width: logoSize, height: logoSize)
        if let logo {
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(roundedRect: logoRect, xRadius: 2.2, yRadius: 2.2).addClip()
            logo.draw(in: logoRect, from: .zero, operation: .sourceOver, fraction: 1)
            NSGraphicsContext.restoreGraphicsState()
        } else {
            let mono = text(String(brand.monogram.prefix(1)), size: 7.5, .bold, brand.nsColor)
            mono.draw(at: NSPoint(x: center.x - mono.size().width / 2, y: center.y - mono.size().height / 2))
        }

        let label = percent(remaining, remaining <= 15 ? .systemRed : base)
        label.draw(at: NSPoint(x: x + ringSize + ringTextGap, y: (height - label.size().height) / 2 - 0.5))
    }
}
