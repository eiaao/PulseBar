import Foundation

/// 一句还没定语种的话：词条 key 加参数。状态和错误都存它，显示时才翻译，所以切换语言后旧的内容也跟着变。
struct LocalizedMessage: Hashable, Sendable {
    enum Param: Hashable, Sendable {
        case text(String)
        case message(LocalizedMessage)
    }

    let key: String
    let params: [String: Param]

    init(_ key: String, _ params: [String: any LocalizedParam] = [:]) {
        self.key = key
        self.params = params.mapValues(\.localizedParam)
    }

    init(key: String, params: [String: Param]) {
        self.key = key
        self.params = params
    }

    private static let verbatimKey = "common.verbatim"

    /// 不翻译的文字：专有名词、金额、系统或厂商返回的原文。
    static func verbatim(_ text: String) -> LocalizedMessage { LocalizedMessage(verbatimKey, ["text": text]) }

    var isVerbatim: Bool { key == Self.verbatimKey }

    /// 自家的错误取结构化的内容，系统错误取原文。
    init(_ error: any Error) {
        self = (error as? any LocalizedMessageError)?.message ?? .verbatim(error.localizedDescription)
    }

    /// 参数里的 `count` 为 1、又有 `<key>.one` 词条时用单数的那条。
    func text(in language: String, catalog: Catalog = .bundled) -> String {
        let isOne = params["count"] == .text("1") && catalog.contains(key + ".one")
        return Catalog.pieces(catalog.template(isOne ? key + ".one" : key, in: language)).map { piece in
            switch piece {
            case let .text(text): return text
            case let .placeholder(name):
                switch params[name] {
                case let .text(text)?: return text
                case let .message(message)?: return message.text(in: language, catalog: catalog)
                case nil: return "{\(name)}"
                }
            }
        }.joined()
    }

    /// 当前语言的文字。在 SwiftUI 的 body 里读，切换语言时会自动刷新。
    @MainActor var text: String { text(in: I18n.shared.current) }
}

/// 能直接填进占位符的值。
protocol LocalizedParam {
    var localizedParam: LocalizedMessage.Param { get }
}

extension String: LocalizedParam { var localizedParam: LocalizedMessage.Param { .text(self) } }
extension Int: LocalizedParam { var localizedParam: LocalizedMessage.Param { .text(String(self)) } }
extension LocalizedMessage: LocalizedParam { var localizedParam: Param { .message(self) } }

/// 自家的错误类型：给出结构化的内容，而不是某一种语言的文字。
protocol LocalizedMessageError: Error {
    var message: LocalizedMessage { get }
}

// MARK: - 存取

extension LocalizedMessage: Codable {
    private enum CodingKeys: String, CodingKey { case key, params }

    init(from decoder: any Decoder) throws {
        if let text = try? decoder.singleValueContainer().decode(String.self) {
            self.init(legacy: text)
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(key: container.decode(String.self, forKey: .key), params: container.decode([String: Param].self, forKey: .params))
    }

    /// 存进数据库文本列的形式。键的顺序固定，相同的内容得到相同的文字。
    var encoded: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try! encoder.encode(self), as: UTF8.self) // 只有字符串，不会编码失败
    }

    init(encoded: String) {
        // 旧版本存的是中文原文，不是 JSON。
        self = (try? JSONDecoder().decode(LocalizedMessage.self, from: Data(encoded.utf8))) ?? LocalizedMessage(legacy: encoded)
    }

    /// 0.1.0 存下的是中文原文：能对上窗口名称或厂商词条的还原成 key，其余照原文显示，下次刷新会换掉。
    private init(legacy text: String) {
        if let key = Self.legacyKeys[text] {
            self.init(key)
        } else if let (key, suffix) = Self.legacyNamedWindows.first(where: { text.hasSuffix($0.suffix) && text != $0.suffix }) {
            self.init(key, ["name": String(text.dropLast(suffix.count))])
        } else {
            self = .verbatim(text)
        }
    }

    /// 没有参数的词条：中文原文 → key。
    private static let legacyKeys: [String: String] = Dictionary(
        Catalog.bundled.tables[Catalog.source]!
            .filter { ($0.key.hasPrefix("window.") && !$0.key.hasSuffix(".short")) || $0.key.hasPrefix("provider.") }
            .map { ($0.value, $0.key) },
        uniquingKeysWith: min
    )

    /// “{name} 5 小时”这类窗口。后缀长的在前，“Claude 池 5 小时”才不会被当成名叫“Claude 池”的窗口。
    private static let legacyNamedWindows: [(key: String, suffix: String)] = Catalog.bundled.tables[Catalog.source]!
        .compactMap { key, template in
            let pieces = Catalog.pieces(template)
            guard key.hasPrefix("window."), !key.hasSuffix(".short"), pieces.count == 2, pieces[0] == .placeholder("name"),
                  case let .text(suffix) = pieces[1] else { return nil }
            return (key, suffix)
        }
        .sorted { ($0.suffix.count, $1.key) > ($1.suffix.count, $0.key) }
}

extension LocalizedMessage.Param: Codable {
    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let text = try? container.decode(String.self) { self = .text(text) } else { self = .message(try container.decode(LocalizedMessage.self)) }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .text(text): try container.encode(text)
        case let .message(message): try container.encode(message)
        }
    }
}
