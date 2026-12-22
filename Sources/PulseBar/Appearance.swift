import AppKit

/// 面板和配置窗口的外观。真实状态栏的深浅由 macOS 按壁纸决定，不受它影响。
enum AppearanceMode: String, CaseIterable, Identifiable {
    case system, light, dark

    var id: String { rawValue }

    @MainActor var title: String { t("appearance.\(rawValue)") }

    /// nil 表示不指定，窗口自己跟随系统。
    var appearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

extension NSAppearance {
    var isDark: Bool { bestMatch(from: [.darkAqua, .aqua]) == .darkAqua }
}
