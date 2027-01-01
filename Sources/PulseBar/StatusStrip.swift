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

    @MainActor var detail: String? {
        switch self {
        case .tpm: return t("statusBar.tpmDetail")
        case .rpm: return t("statusBar.rpmDetail")
        case .quota, .tokens: return nil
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
        /// `remaining` 为 nil：待刷新，没有能写的数。`note` 写在百分比下面。`isCurrent` 为假时整个变淡，也不用告急的颜色。
        case quota(providerID: String, remaining: Double?, note: String? = nil, isCurrent: Bool = true)
        case metric(value: String, name: String)
    }

    private static let height: CGFloat = 22
    private static let ringSize: CGFloat = 15
    private static let ringTextGap: CGFloat = 3.5

    @MainActor
    static func draw(_ segments: [Segment], onDark: Bool) -> NSImage {
        // logo 只能在主线程取，先备好；绘制可能发生在别处。
        let logos = segments.map { segment -> NSImage? in
            if case let .quota(id, _, _, _) = segment { return ProviderBrands.logoImage(for: id, onDark: onDark) }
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
                    case let .quota(id, remaining, note, isCurrent):
                        drawQuota(brand: ProviderBrands.brand(for: id), logo: logos[index], remaining: remaining, note: note, isCurrent: isCurrent, base: base, x: x)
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
        case let .quota(_, remaining, note, _):
            guard let note else { return ringSize + ringTextGap + ceil(percent(remaining, .black).size().width) }
            return ringSize + ringTextGap + ceil(max(metricValue(percentText(remaining), .black).size().width, metricName(note, .black).size().width))
        case let .metric(value, name): return ceil(max(metricValue(value, .black).size().width, metricName(name, .black).size().width))
        }
    }

    private static func percentText(_ remaining: Double?) -> String { remaining.map(MetricFormat.percent) ?? "—" }
    private static func percent(_ remaining: Double?, _ color: NSColor) -> NSAttributedString {
        text(percentText(remaining), size: 11.5, .bold, color)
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

    private static func drawQuota(brand: ProviderBrand, logo: NSImage?, remaining: Double?, note: String?, isCurrent: Bool, base: NSColor, x: CGFloat) {
        let ringRect = NSRect(x: x, y: (height - ringSize) / 2, width: ringSize, height: ringSize).insetBy(dx: 1, dy: 1)
        let center = NSPoint(x: ringRect.midX, y: ringRect.midY)
        let radius = ringRect.width / 2

        let track = NSBezierPath()
        track.appendArc(withCenter: center, radius: radius, startAngle: 0, endAngle: 360)
        track.lineWidth = 1.6
        base.withAlphaComponent(0.22).setStroke()
        track.stroke()

        // 从正上方顺时针画剩余额度
        if let remaining, remaining > 0.5 {
            let arc = NSBezierPath()
            arc.appendArc(withCenter: center, radius: radius, startAngle: 90, endAngle: 90 - max(0.04, min(1, remaining / 100)) * 360, clockwise: true)
            arc.lineWidth = 1.8
            arc.lineCapStyle = .round
            (!isCurrent ? base.withAlphaComponent(0.45) : remaining <= 15 ? NSColor.systemRed : remaining <= 30 ? .systemOrange : brand.nsColor).setStroke()
            arc.stroke()
        }

        let logoSize: CGFloat = 9.5
        let logoRect = NSRect(x: center.x - logoSize / 2, y: center.y - logoSize / 2, width: logoSize, height: logoSize)
        if let logo {
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(roundedRect: logoRect, xRadius: 2.2, yRadius: 2.2).addClip()
            logo.draw(in: logoRect, from: .zero, operation: .sourceOver, fraction: isCurrent ? 1 : 0.55)
            NSGraphicsContext.restoreGraphicsState()
        } else {
            let mono = text(String(brand.monogram.prefix(1)), size: 7.5, .bold, brand.nsColor)
            mono.draw(at: NSPoint(x: center.x - mono.size().width / 2, y: center.y - mono.size().height / 2))
        }

        let color = !isCurrent ? base.withAlphaComponent(0.6) : remaining.map { $0 <= 15 } == true ? .systemRed : base, left = x + ringSize + ringTextGap
        guard let note else {
            let label = percent(remaining, color)
            label.draw(at: NSPoint(x: left, y: (height - label.size().height) / 2 - 0.5))
            return
        }
        metricValue(percentText(remaining), color).draw(at: NSPoint(x: left, y: 8.5))
        metricName(note, base).draw(at: NSPoint(x: left, y: 0.5))
    }
}

extension AppState.QuotaSlot {
    /// `pins`：全部固定的窗口，用来看两格写出来会不会一样。
    @MainActor func segment(at now: Date, among pins: [QuotaPin]) -> StatusStrip.Segment {
        let provider = pin?.provider ?? entry!.source.providerID // 没有固定的，来源一定在
        return .quota(providerID: ProviderRegistry.provider(provider)?.descriptor.brandID ?? provider, remaining: reading?.remaining,
                      note: note(at: now, among: pins), isCurrent: reading?.state == .current)
    }

    /// 固定的写明是哪个窗口；同一家有两个账号固定了同一种窗口时，再加上来源名。
    @MainActor private func note(at now: Date, among pins: [QuotaPin]) -> String? {
        var parts: [String] = []
        if let pin {
            if pins.contains(where: { $0.source != pin.source && $0.provider == pin.provider && $0.label.short == pin.label.short }) { parts.append(Self.short(name, among: pins.filter { $0.source != pin.source }.map(\.title))) }
            parts.append(pin.label.short.text)
        }
        switch reading?.state {
        case .current: break
        case .lastKnown: parts.append(QuotaFormat.shortAgo(reading!.readAt, now: now))
        case .awaiting: parts.append(reading!.window.overText(at: now))
        case nil: parts.append(t(problem == nil ? "statusBar.awaiting" : "statusBar.unavailable"))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// 状态栏里最多写 8 个字。开头和别的一样：有电脑名就写电脑名，没有就留头尾，编号在后面。
    private static func short(_ name: String, among others: [String]) -> String {
        func start(_ name: String) -> String { name.prefix(8).trimmingCharacters(in: CharacterSet(charactersIn: " ·")) }
        guard name.count > 8, others.contains(where: { start($0) == start(name) }) else { return start(name) }
        let parts = name.components(separatedBy: " · ")
        if parts.count > 1 { return short(parts.last!, among: others.map { $0.components(separatedBy: " · ").last! }) }
        return "\(name.prefix(4).trimmingCharacters(in: .whitespaces))…\(name.suffix(3).trimmingCharacters(in: .whitespaces))"
    }

    @MainActor var title: String {
        t("quota.tightestWindow", ["source": name, "window": pin?.label ?? reading!.window.label])
    }

    /// 哪个来源的哪个窗口，现在是多少，或者上次是多少。
    @MainActor func summary(at now: Date) -> String {
        guard let reading else { return t("statusBar.tip.none", ["name": title]) }
        let ago = QuotaFormat.shortAgo(reading.readAt, now: now), percent = Int(reading.window.remainingPercent.rounded())
        return switch reading.state {
        case .current: t("statusBar.tip.current", ["name": title, "percent": percent])
        case .lastKnown: t("statusBar.tip.lastKnown", ["name": title, "percent": percent, "ago": ago])
        case .awaiting:
            if reading.window.isExpired(at: now) { t("statusBar.tip.expired", ["name": title, "ago": ago]) }
            else if reading.window.measured == false { t("statusBar.tip.none", ["name": title]) }
            else { t("statusBar.tip.awaiting", ["name": title, "ago": ago]) }
        }
    }

    /// 不是现在的值时，原因是什么。
    @MainActor var reason: String? { reading?.state == .current ? nil : problem?.text ?? entry?.readingProblem?.text ?? (reading?.window.expiryUnknown == true ? t("quota.credit.expiryUnknown") : nil) }

    /// 旧的另起一行写没更新的原因。
    @MainActor func tip(at now: Date) -> String { [summary(at: now), reason.map { "    " + $0 }].compactMap(\.self).joined(separator: "\n") }
}
