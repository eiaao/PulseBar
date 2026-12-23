import Foundation

/// 全部语种的词条。文件在 `Resources/i18n/`，规范见 docs/i18n.md。
struct Catalog: Sendable {
    /// 源语言：新词条先写在这里，其他语种缺词条时也用它。
    static let source = "zh-CN"
    /// 系统语言都不支持时用的语种。
    static let fallback = "en-US"
    /// 伪语言，由 en-US 在运行时生成，只用来检查漏翻和布局。
    static let pseudo = "qps-ploc"
    /// 正式语种，按设置页里的顺序。加语种：放一份 JSON，再在这里加一项。
    static let languages = ["zh-CN", "zh-TW", "en-US", "ja-JP", "ko-KR", "es-ES", "fr-FR", "de-DE", "pt-BR", "ru-RU", "it-IT"]

    static let bundled = Catalog(tables: Dictionary(uniqueKeysWithValues: languages.map { ($0, load($0)) }))

    private(set) var tables: [String: [String: String]]

    init(tables: [String: [String: String]]) {
        self.tables = tables
        self.tables[Self.pseudo] = tables[Self.fallback]?.mapValues(Self.pseudolocalize)
    }

    /// 缺词条时先用源语言，再不行显示 key 本身。
    func template(_ key: String, in language: String) -> String {
        tables[language]?[key] ?? tables[Self.source]?[key] ?? key
    }

    func contains(_ key: String) -> Bool { tables[Self.source]?[key] != nil }

    /// .app 里在 Contents/Resources/i18n；swift run 和 swift test 时在 SwiftPM 生成的资源包里。
    private static func load(_ language: String) -> [String: String] {
        let packaged = Bundle.main.resourceURL?.appending(path: "i18n")
        let directory = packaged.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
            ?? Bundle.module.resourceURL!.appending(path: "i18n")
        let file = directory.appending(path: "\(language).json")
        do {
            return try JSONDecoder().decode([String: String].self, from: Data(contentsOf: file))
        } catch {
            fatalError("PulseBar: cannot load \(file.path): \(error)") // 打包漏了资源，没有词条就没有界面
        }
    }

    // MARK: - 占位符

    enum Piece: Equatable {
        case text(String)
        case placeholder(String)
    }

    /// 把模板切成文字和 `{name}`。
    static func pieces(_ template: String) -> [Piece] {
        var pieces: [Piece] = []
        var rest = Substring(template)
        while let match = rest.firstMatch(of: #/\{(\w+)\}/#) {
            if match.range.lowerBound > rest.startIndex { pieces.append(.text(String(rest[..<match.range.lowerBound]))) }
            pieces.append(.placeholder(String(match.1)))
            rest = rest[match.range.upperBound...]
        }
        if !rest.isEmpty { pieces.append(.text(String(rest))) }
        return pieces
    }

    // MARK: - 伪语言

    private static let accents: [Character: Character] = Dictionary(uniqueKeysWithValues: zip(
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz",
        "ÅƁÇÐÉƑĜĤÎĴĶĻṀÑÖÞǪŔŠŢÛṼŴẊÝŽåƀçðéƒĝĥîĵķļṁñöþǫŕšţûṽŵẋýž"
    ))

    /// 字母换成带重音的，前后加方括号，总长多出约 35%；占位符和换行不动。
    /// 界面上没有重音的文字就是漏翻，看不到右括号就是被截断。
    static func pseudolocalize(_ template: String) -> String {
        let pieces = pieces(template)
        let count = pieces.reduce(0) { if case let .text(text) = $1 { $0 + text.count } else { $0 } }
        guard pieces.contains(where: { if case let .text(text) = $0 { text.contains(where: \.isLetter) } else { false } }) else { return template }
        let body = pieces.map { piece in
            switch piece {
            case let .text(text): String(text.map { accents[$0] ?? $0 })
            case let .placeholder(name): "{\(name)}"
            }
        }.joined()
        let extra = max(2, Int((Double(count) * 0.35).rounded()))
        return "[" + body + String(repeating: "~", count: extra - 2) + "]"
    }
}
