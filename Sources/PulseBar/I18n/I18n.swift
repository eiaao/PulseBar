import AppKit
import Observation
import SwiftUI

/// 当前界面语言。界面在 body 里读它（通过 `t` 或 `LocalizedMessage.text`），切换后立即重画，不用重启。
@MainActor
@Observable
final class I18n {
    static let shared = I18n()
    nonisolated static let automatic = "auto"
    static let languageKey = "pb.language"

    /// 用户的选择：“auto”或语种代码。存字符串而不是枚举：旧版本读到新版本才有的语种时不会丢掉它。
    var language: String {
        didSet {
            defaults.set(language, forKey: Self.languageKey)
            previewed = nil
            update()
        }
    }

    /// 实际使用的语种。
    private(set) var current: String {
        didSet { onChange?() }
    }

    /// 选“跟随系统”时会用的语种。
    private(set) var systemLanguage: String

    /// 语言变了，通知不归 SwiftUI 管的部分（状态栏图像、窗口标题）。
    @ObservationIgnored var onChange: (() -> Void)?
    /// 只在这次运行里用的语种，优先于用户的选择。
    @ObservationIgnored private var previewed: String?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let preferredLanguages: () -> [String]

    init(
        defaults: UserDefaults = .standard, notifications: NotificationCenter = .default,
        preferredLanguages: @escaping () -> [String] = { Locale.preferredLanguages }
    ) {
        self.defaults = defaults
        self.preferredLanguages = preferredLanguages
        let saved = defaults.string(forKey: Self.languageKey) ?? Self.automatic
        // 伪语言只能用 `preview` 打开，存在设置里的不算数。
        let language = saved.caseInsensitiveCompare(Catalog.pseudo) == .orderedSame ? Self.automatic : saved
        let preferred = preferredLanguages()
        self.language = language
        systemLanguage = Self.resolve(Self.automatic, preferred: preferred)
        current = Self.resolve(language, preferred: preferred)
        // 用户可能在运行中改了系统语言。
        for name in [NSLocale.currentLocaleDidChangeNotification, NSApplication.didBecomeActiveNotification] {
            notifications.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.update() }
            }
        }
    }

    /// 只换这次运行的显示语言，不保存；nil 表示恢复用户的选择。截图用，也是唯一能打开伪语言的地方。
    func preview(_ language: String?) {
        previewed = language
        update()
    }

    /// 重新读系统语言，算出该用哪个语种。没变就不赋值，免得界面白画一遍。
    private func update() {
        let preferred = preferredLanguages()
        let system = Self.resolve(Self.automatic, preferred: preferred)
        if system != systemLanguage { systemLanguage = system }
        let wanted = previewed ?? Self.resolve(language, preferred: preferred)
        if wanted != current { current = wanted }
    }

    /// 日期、星期等按界面语言显示。
    var locale: Locale { Locale(identifier: current == Catalog.pseudo ? Catalog.fallback : current) }

    /// 语种用自己的语言写的名字。
    static func selfName(_ language: String) -> String { Catalog.bundled.template("language.name", in: language) }

    // MARK: - 选语种

    nonisolated static func resolve(_ language: String, preferred: [String]) -> String {
        let wanted = language == automatic ? preferred : [language]
        return wanted.lazy.compactMap { match($0) }.first ?? Catalog.fallback
    }

    /// 先对完整代码；中文再分简繁；其余只看语言（pt-PT 用 pt-BR）。都对不上为 nil。
    nonisolated static func match(_ tag: String) -> String? {
        if let exact = Catalog.languages.first(where: { $0.caseInsensitiveCompare(tag) == .orderedSame }) { return exact }
        // 用 Components 读标签里写了什么；Locale.Language 会自己推断文字，把 zh-GB 也当成繁体。
        let parts = Locale.Language.Components(identifier: tag)
        guard parts.languageCode == .chinese else {
            return Catalog.languages.first { Locale.Language.Components(identifier: $0).languageCode == parts.languageCode }
        }
        let isTraditional = parts.script.map { $0 == .hanTraditional } ?? ["TW", "HK", "MO"].contains(parts.region?.identifier)
        return isTraditional ? "zh-TW" : "zh-CN"
    }
}

extension View {
    /// 汉字和标点用界面语言的字形。不指定时跟着系统语言走：英文系统上繁中和日文会显示成简体的字形。
    @MainActor func usesInterfaceTypesetting() -> some View { typesettingLanguage(Locale.Language(identifier: I18n.shared.locale.identifier)) }
}

/// 当前语言的一条文字。
@MainActor
func t(_ key: String, _ params: [String: any LocalizedParam] = [:]) -> String { LocalizedMessage(key, params).text }
