import AppKit
import SwiftUI

// MARK: - 颜色

enum Theme {
    // 每个颜色都有浅、深两个值，按所在窗口的外观自动取。
    static let canvasTop = pair(light: 0xF6F7F9, dark: 0x101217)
    static let canvasBottom = pair(light: 0xEEF0F4, dark: 0x0C0D11)
    static let cardFill = pair(light: 0xFFFFFF, dark: 0x171A21)
    static let cardElevated = pair(light: 0xFFFFFF, dark: 0x1D212A)
    static let subtleFill = ink(0.045)

    static let borderTop = pair(light: NSColor(white: 0, alpha: 0.09), dark: NSColor(white: 1, alpha: 0.13))
    static let borderBottom = pair(light: NSColor(white: 0, alpha: 0.13), dark: NSColor(white: 1, alpha: 0.035))
    static let hairline = pair(light: NSColor(white: 0, alpha: 0.10), dark: NSColor(white: 1, alpha: 0.075))

    static let textPrimary = pair(light: 0x171A21, dark: 0xF1F4F9)
    static let textSecondary = pair(light: 0x4C5566, dark: 0x949EB1)
    static let textMuted = pair(light: 0x5F697B, dark: 0x656F82)

    // 浅色版压暗到能当文字用；色相和深色版一致。
    static let cyan = pair(light: 0x006C9E, dark: 0x38C7F5)
    static let emerald = pair(light: 0x00734A, dark: 0x29D494)
    static let amber = pair(light: 0x8F5200, dark: 0xFAAE33)
    static let orange = pair(light: 0xB0440F, dark: 0xEC835A)
    static let coral = pair(light: 0xC42434, dark: 0xF75C66)
    static let indigo = pair(light: 0x5447D9, dark: 0x7A70FA)

    /// 实心强调色上的文字。
    static let onAccent = pair(light: NSColor.white, dark: NSColor(white: 0, alpha: 0.8))

    /// 和背景相反的颜色：深色里是白，浅色里是黑。用来画淡淡的底、边框和刻度。
    static func ink(_ opacity: Double = 1) -> Color {
        pair(light: NSColor(white: 0, alpha: opacity), dark: NSColor(white: 1, alpha: opacity))
    }

    /// 凹下去的底色。`dark` 是深色里黑色的浓度，浅色里淡得多。
    static func well(_ dark: Double) -> Color {
        pair(light: NSColor(white: 0, alpha: dark * 0.17), dark: NSColor(white: 0, alpha: dark))
    }

    /// 阴影，浅色里更淡。
    static func shadow(_ dark: Double) -> Color {
        pair(light: NSColor(white: 0, alpha: dark * 0.35), dark: NSColor(white: 0, alpha: dark))
    }

    static func pair(light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { $0.isDark ? dark : light })
    }

    private static func pair(light: UInt32, dark: UInt32) -> Color { pair(light: NSColor(hex: light), dark: NSColor(hex: dark)) }

    static var cardBorderGradient: LinearGradient {
        LinearGradient(
            colors: [borderTop, borderBottom],
            startPoint: .top,
            endPoint: .bottom
        )
    }
}

private extension NSColor {
    convenience init(hex: UInt32) {
        self.init(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}

// MARK: - 卡片底和边框

struct InstrumentCardModifier: ViewModifier {
    var accentGlow: Color? = nil
    var padding: CGFloat = 12
    var cornerRadius: CGFloat = 12

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .background(
                ZStack {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(Theme.cardFill)
                    if let accentGlow {
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [accentGlow.opacity(0.09), .clear],
                                    startPoint: .topLeading,
                                    endPoint: .center
                                )
                            )
                    }
                }
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(Theme.cardBorderGradient, lineWidth: 1)
            )
    }
}

extension View {
    func instrumentCard(accentGlow: Color? = nil, padding: CGFloat = 12, cornerRadius: CGFloat = 12) -> some View {
        modifier(InstrumentCardModifier(accentGlow: accentGlow, padding: padding, cornerRadius: cornerRadius))
    }
}

// MARK: - 数值变化的动态效果

/// 数字变化时逐位滚动，变大向上、变小向下。
struct RollingText: View {
    let text: String
    let value: Double

    init(_ text: String, value: Double) {
        self.text = text
        self.value = value
    }

    init(_ text: String, value: Int) { self.init(text, value: Double(value)) }

    /// 厂商直接给的余额文字，例如“¥8.79”：滚动方向按其中的数字判断。
    init(balance text: String) { self.init(text, value: Double(text.filter { $0.isASCII && ($0.isNumber || $0 == ".") }) ?? 0) }

    var body: some View {
        Text(text)
            .contentTransition(.numericText(value: value))
            .dataAnimation(value: text)
    }
}

private struct DataAnimation<Value: Equatable>: ViewModifier {
    let value: Value
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.animation(reduceMotion ? nil : .snappy(duration: 0.5), value: value)
    }
}

extension View {
    /// 数据变化时平滑过渡；系统开了“减弱动态效果”就直接切换。
    func dataAnimation(value: some Equatable) -> some View { modifier(DataAnimation(value: value)) }
}

// MARK: - 分段切换条

struct GeekSegmentedBar<Item: Identifiable & Hashable>: View {
    let items: [Item]
    @Binding var selection: Item
    let title: (Item) -> String
    var icon: ((Item) -> String?)? = nil
    @Namespace private var namespace

    var body: some View {
        HStack(spacing: 3) {
            ForEach(items) { item in
                let isSelected = item == selection
                Button {
                    withAnimation(.spring(response: 0.26, dampingFraction: 0.82)) {
                        selection = item
                    }
                } label: {
                    HStack(spacing: 5) {
                        if let iconName = icon?(item) {
                            Image(systemName: iconName)
                                .font(.system(size: 10.5, weight: isSelected ? .semibold : .medium))
                        }
                        Text(title(item))
                            .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }
                    .foregroundStyle(isSelected ? Theme.textPrimary : Theme.textSecondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5.5)
                    .background {
                        if isSelected {
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(Theme.cardElevated)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .strokeBorder(Theme.ink(0.14), lineWidth: 0.75)
                                )
                                .shadow(color: Theme.shadow(0.35), radius: 3, y: 1)
                                .matchedGeometryEffect(id: "segActive", in: namespace)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(
            RoundedRectangle(cornerRadius: 9.5, style: .continuous)
                .fill(Theme.well(0.38))
                .overlay(
                    RoundedRectangle(cornerRadius: 9.5, style: .continuous)
                        .strokeBorder(Theme.hairline, lineWidth: 0.75)
                )
        )
    }
}

// MARK: - 各家的品牌色和 logo

struct ProviderBrand {
    /// 深色里用原色；浅色里压暗，否则在白底上看不清。
    let nsColor: NSColor
    let logoFile: String?
    let monogram: String
    var accent: Color { Color(nsColor: nsColor) }

    init(red: CGFloat, green: CGFloat, blue: CGFloat, logoFile: String?, monogram: String) {
        let dark = NSColor(calibratedRed: red, green: green, blue: blue, alpha: 1)
        let light = NSColor(calibratedRed: red * 0.7, green: green * 0.7, blue: blue * 0.7, alpha: 1)
        nsColor = NSColor(name: nil) { $0.isDark ? dark : light }
        self.logoFile = logoFile
        self.monogram = monogram
    }
}

enum ProviderBrands {
    private static let table: [String: ProviderBrand] = [
        "claude": ProviderBrand(
            red: 0.88, green: 0.50, blue: 0.36,
            logoFile: "claude.png", monogram: "C"
        ),
        "codex": ProviderBrand(
            red: 0.16, green: 0.82, blue: 0.62,
            logoFile: "codex-knot.png", monogram: "O"
        ),
        "antigravity": ProviderBrand(
            red: 0.33, green: 0.62, blue: 1.00,
            logoFile: "antigravity.png", monogram: "A"
        ),
        "deepseek": ProviderBrand(
            red: 0.34, green: 0.52, blue: 1.00,
            logoFile: "deepseek.png", monogram: "D"
        ),
        "kimi": ProviderBrand(
            red: 0.18, green: 0.84, blue: 0.78,
            logoFile: "kimi-dark.png", monogram: "K"
        ),
        "moonshot": ProviderBrand(
            red: 0.45, green: 0.58, blue: 0.98,
            logoFile: "moonshot.png", monogram: "Ms"
        ),
        "minimax": ProviderBrand(
            red: 0.98, green: 0.34, blue: 0.46,
            logoFile: "minimax.png", monogram: "M"
        ),
        "cursor": ProviderBrand(
            red: 0.30, green: 0.78, blue: 0.98,
            logoFile: "cursor.png", monogram: "Cu"
        ),
        "zai": ProviderBrand(
            red: 0.25, green: 0.72, blue: 0.98,
            logoFile: "zai.png", monogram: "Z"
        ),
        "opencode": ProviderBrand(
            red: 0.98, green: 0.70, blue: 0.40,
            logoFile: "opencode.png", monogram: "OC"
        ),
        "openrouter": ProviderBrand(
            red: 0.58, green: 0.54, blue: 1.00,
            logoFile: "openrouter.png", monogram: "OR"
        ),
        "mimo": ProviderBrand(
            red: 1.00, green: 0.48, blue: 0.16,
            logoFile: "mimo.png", monogram: "Mi"
        ),
        "ollama": ProviderBrand(
            red: 0.72, green: 0.76, blue: 0.82,
            logoFile: "ollama.png", monogram: "Ol"
        ),
        "volcengine": ProviderBrand(
            red: 0.16, green: 0.62, blue: 1.00,
            logoFile: "volcengine.png", monogram: "V"
        ),
        "copilot": ProviderBrand(
            red: 0.62, green: 0.50, blue: 0.98,
            logoFile: "copilot.png", monogram: "Co"
        ),
        "stepfun": ProviderBrand(
            red: 0.22, green: 0.56, blue: 1.00,
            logoFile: "stepfun.png", monogram: "S"
        ),
        // 官方图标没有给使用许可，用字母代替；没有图标，所以不在下面的 `ids` 里。
        "factory": ProviderBrand(
            red: 0.93, green: 0.45, blue: 0.20,
            logoFile: nil, monogram: "F"
        ),
        "mistral": ProviderBrand(
            red: 1.00, green: 0.48, blue: 0.18,
            logoFile: "mistral.png", monogram: "Mi"
        ),
        "xai": ProviderBrand(
            red: 0.62, green: 0.68, blue: 0.78,
            logoFile: "xai.png", monogram: "x"
        ),
        "sakana": ProviderBrand(
            red: 0.93, green: 0.30, blue: 0.22,
            logoFile: "sakana.png", monogram: "Sa"
        ),
        "commandcode": ProviderBrand(
            red: 0.55, green: 0.80, blue: 0.45,
            logoFile: "commandcode.png", monogram: "CC"
        ),
        "bailian": ProviderBrand(
            red: 0.38, green: 0.36, blue: 0.93,
            logoFile: "bailian.png", monogram: "BL"
        ),
        "qwen": ProviderBrand(
            red: 0.38, green: 0.36, blue: 0.93,
            logoFile: "qwen.png", monogram: "QW"
        ),
        "grok": ProviderBrand(
            red: 0.45, green: 0.47, blue: 0.52,
            logoFile: "grok.png", monogram: "Gk"
        ),
        "qoder": ProviderBrand(
            red: 0.12, green: 0.66, blue: 0.42,
            logoFile: "qoder.png", monogram: "Qo"
        ),
        "muse": ProviderBrand(
            red: 0.10, green: 0.46, blue: 0.98,
            logoFile: "muse.png", monogram: "Mu"
        ),
    ]

    /// 可供选择的图标，按显示顺序。
    static let ids = ["claude", "codex", "antigravity", "zai", "kimi", "moonshot", "minimax", "deepseek", "cursor", "opencode", "openrouter", "mimo", "ollama", "volcengine", "stepfun", "copilot", "mistral", "xai", "sakana", "commandcode", "bailian", "qwen", "grok", "qoder", "muse"]

    private static let logoDirectory: URL = {
        #if DEBUG
        // 用 swift run 或跑测试时没有打包资源，直接读源码目录。
        URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../Resources/logos")
        #else
        Bundle.main.bundleURL.appending(path: "Contents/Resources/logos")
        #endif
    }()

    @MainActor private static var logoCache: [String: NSImage] = [:]

    static func brand(for id: String) -> ProviderBrand {
        if let found = table[id.lowercased()] { return found }
        return ProviderBrand(
            red: 0.22, green: 0.78, blue: 0.96,
            logoFile: nil,
            monogram: String(id.prefix(2)).uppercased()
        )
    }

    /// `onDark`：放在深色还是浅色背景上。黑白单色的 logo 会换成看得见的那种，彩色的不变。
    @MainActor
    static func logoImage(for id: String, onDark: Bool) -> NSImage? {
        let key = "\(id.lowercased()):\(onDark)"
        if let cached = logoCache[key] { return cached }
        guard let file = brand(for: id).logoFile else { return nil }

        guard let raw = NSImage(contentsOf: logoDirectory.appending(path: file)) else { return nil }
        let image = adaptMonochrome(raw, onDark: onDark)
        logoCache[key] = image
        return image
    }

    /// 黑色标放到深底、白色标放到浅底时，把其中的黑白灰反过来；标里的彩色部分（例如 Kimi 的蓝点）保留。
    private static func adaptMonochrome(_ image: NSImage, onDark: Bool) -> NSImage {
        guard let source = image.representations.first, let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: source.pixelsWide, pixelsHigh: source.pixelsHigh, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 32
        ), let data = rep.bitmapData else { return image }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(x: 0, y: 0, width: rep.pixelsWide, height: rep.pixelsHigh))
        NSGraphicsContext.restoreGraphicsState()

        // 像素是预乘透明度的 RGBA。
        let pixels = (0..<rep.pixelsHigh).flatMap { y in (0..<rep.pixelsWide).map { data + y * rep.bytesPerRow + $0 * 4 } }
        func gray(_ p: UnsafeMutablePointer<UInt8>) -> (level: Double, saturation: Double) {
            let alpha = max(1, Double(p[3])), rgb = (0..<3).map { Double(p[$0]) / alpha }
            return (rgb.reduce(0, +) / 3, rgb.max()! - rgb.min()!)
        }
        let opaque = pixels.filter { $0[3] > 64 }.map(gray)
        guard !opaque.isEmpty else { return image }
        let level = opaque.map(\.level).reduce(0, +) / Double(opaque.count)
        let saturation = opaque.map(\.saturation).reduce(0, +) / Double(opaque.count)
        guard saturation < 0.18, onDark ? level < 0.26 : level > 0.74 else { return image }

        for p in pixels where gray(p).saturation < 0.25 {
            for channel in 0..<3 { p[channel] = p[3] - min(p[3], p[channel]) }
        }
        let result = NSImage(size: image.size)
        result.addRepresentation(rep)
        return result
    }
}

// MARK: - logo 徽标，可带剩余额度环

struct ProviderLogoBadge: View {
    let providerID: String
    var size: CGFloat = 28
    var remainingPercent: Double? = nil
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let brand = ProviderBrands.brand(for: providerID)
        ZStack {
            if let remainingPercent {
                Circle()
                    .stroke(
                        remainingPercent <= 0.5 ? Theme.coral.opacity(0.32) : Theme.ink(0.09),
                        lineWidth: 2.5
                    )
                if remainingPercent > 0.5 {
                    Circle()
                        .trim(from: 0, to: CGFloat(max(0.03, min(1.0, remainingPercent / 100.0))))
                        .stroke(
                            ringColor(remaining: remainingPercent, defaultColor: brand.accent),
                            style: StrokeStyle(lineWidth: 2.5, lineCap: .round)
                        )
                        .rotationEffect(.degrees(-90))
                }

                logoCore(brand: brand, innerSize: size * 0.56)
            } else {
                RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                    .fill(brand.accent.opacity(0.13))
                    .overlay(
                        RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                            .strokeBorder(brand.accent.opacity(0.32), lineWidth: 0.75)
                    )
                logoCore(brand: brand, innerSize: size * 0.60)
            }
        }
        .frame(width: size, height: size)
    }

    @ViewBuilder
    private func logoCore(brand: ProviderBrand, innerSize: CGFloat) -> some View {
        if let nsImage = ProviderBrands.logoImage(for: providerID, onDark: colorScheme == .dark) {
            Image(nsImage: nsImage)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(width: innerSize, height: innerSize)
                .clipShape(RoundedRectangle(cornerRadius: innerSize * 0.22, style: .continuous))
        } else {
            Text(brand.monogram)
                .font(.system(size: innerSize * 0.58, weight: .bold, design: .rounded))
                .foregroundStyle(brand.accent)
        }
    }

    private func ringColor(remaining: Double, defaultColor: Color) -> Color {
        if remaining <= 15 { return Theme.coral }
        if remaining <= 30 { return Theme.amber }
        return defaultColor
    }
}
