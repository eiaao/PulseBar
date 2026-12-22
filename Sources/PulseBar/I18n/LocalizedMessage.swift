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

    /// 0.1.0 存下的是中文原文：和厂商词条完全一样的还原成 key，其余照原文显示，下次刷新会换掉。
    private init(legacy text: String) {
        self = Self.legacyProviderKeys[text].map { LocalizedMessage($0) } ?? .verbatim(text)
    }

    /// 0.1.0 存下的窗口名称是拼好的中文，例如“Spark 3 小时”，还原成词条和参数。
    /// 只用在窗口名称上：报错里碰巧以“5 小时”结尾的原文不能动。
    ///
    /// 旧版 MiniMax 不看时长，短窗口一律存成“5 小时”；知道真实时长时按时长改过来，模型名不变。
    func restoringWindowName(duration: TimeInterval?) -> LocalizedMessage {
        let restored = parsingWindowName()
        guard restored.key == "window.fiveHour" || restored.key == "window.scoped.fiveHour",
              let duration, !WindowNaming.isFiveHours(duration) else { return restored }
        let name: LocalizedMessage? = switch restored.params["name"] {
        case let .text(text)?: .verbatim(text)
        case let .message(message)?: message
        case nil: nil
        }
        return WindowNaming.label(forDuration: duration, name: name)
    }

    private func parsingWindowName() -> LocalizedMessage {
        guard isVerbatim, case let .text(text)? = params["text"] else { return self }
        for (key, pieces, regex) in Self.legacyWindowNames {
            guard let match = text.wholeMatch(of: regex) else { continue }
            let names = pieces.compactMap { if case let .placeholder(name) = $0 { name } else { nil } }
            return LocalizedMessage(key: key, params: Dictionary(uniqueKeysWithValues: names.enumerated().map { index, name in
                let value = String(match.output[index + 1].substring!) // 每个占位符都是必选的分组
                return (name, Self.legacyPoolNames[value].map { .message(LocalizedMessage($0)) } ?? .text(value))
            }))
        }
        return self
    }

    /// 没有参数的厂商词条：中文原文 → key。
    private static let legacyProviderKeys: [String: String] = Dictionary(
        Catalog.bundled.tables[Catalog.source]!.filter { $0.key.hasPrefix("provider.") }.map { ($0.value, $0.key) },
        uniquingKeysWith: min
    )

    /// 接口没给名字时 0.1.0 填的池名。
    private static let legacyPoolNames = ["provider.codex.extraName", "provider.minimax.modelName"]
        .reduce(into: [String: String]()) { $0[Catalog.bundled.template($1, in: Catalog.source)] = $1 }

    /// 每条窗口词条对应的正则。没有参数的最先对，其次固定文字长的在前，“Claude 池 5 小时”才不会被当成名叫“Claude 池”的窗口。
    private static let legacyWindowNames: [(key: String, pieces: [Catalog.Piece], regex: Regex<AnyRegexOutput>)] = Catalog.bundled
        .tables[Catalog.source]!
        .filter { $0.key.hasPrefix("window.") && !$0.key.hasSuffix(".short") }
        .map { key, template in
            let pieces = Catalog.pieces(template)
            let fixed = pieces.reduce(0) { if case let .text(text) = $1 { $0 + text.count } else { $0 } }
            let pattern = pieces.map { piece in
                switch piece {
                case let .text(text): NSRegularExpression.escapedPattern(for: text)
                case .placeholder("name"): "(.+)"
                case .placeholder: "([0-9]+)"
                }
            }.joined()
            return (key, pieces, pieces.count == 1 ? Int.max : fixed, try! Regex(pattern)) // 词条是自己写的，转义后一定合法
        }
        .sorted { ($0.2, $1.0) > ($1.2, $0.0) }
        .map { ($0.0, $0.1, $0.3) }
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
