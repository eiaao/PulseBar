import Foundation

/// 本机用量怎么归到额度来源：关联的用量来源 ∩ 属于这家（或这个额度池）的模型。各家的认法和依据见 docs/local-usage.md 第十八节。
enum UsageLink {
    /// 能从日志里认出用量的厂商。其余的只看额度或余额。
    static func isSupported(_ providerID: String) -> Bool { tools[providerID] != nil || family(providerID) != nil }

    /// 花的是工具自己的额度：在里面用哪家的模型都算这个订阅的，别的订阅不能再算。
    private static let tools: [String: UsageSource.Kind] = ["antigravity": .agy, "copilot": .copilot]

    /// 这家的模型属于哪个系列。Kimi Code 套餐和 Kimi 开放平台卖的是同一批模型，从日志分不出花的是哪个。
    private static func family(_ providerID: String) -> String? {
        switch providerID {
        case "claude", "codex", "glm", "kimi", "minimax", "deepseek", "xai", "mistral", "stepfun", "mimo", "sakana": providerID
        case "moonshot": "kimi"
        default: nil
        }
    }

    /// 两个订阅关联同一个用量来源时，会不会把同一批 token 算两次。
    static func overlaps(_ a: String, _ b: String) -> Bool { tools[a] != nil || tools[b] != nil || family(a) == family(b) }

    /// 没选过时的默认关联。读自家工具登录的，只算同一个目录里的日志；填 key 的没有自己的目录，哪个工具里都可能用到，
    /// 所以关联全部，再按模型挑，只除开花自己额度的工具。Kimi Code 登录的是套餐，不算开放平台的。
    private static func defaults(_ source: QuotaSource, _ usage: [UsageSource]) -> [String] {
        let own: UsageSource.Kind? = switch source.providerID {
        case "claude": .claude
        case "codex": .codex
        default: tools[source.providerID]
        }
        guard let own else {
            return usage.filter { !tools.values.contains($0.kind) && !($0.kind == .kimi && source.providerID == "moonshot") }.map(\.id)
        }
        let root = source.root ?? ProviderRegistry.provider(source.providerID)?.descriptor.defaultRoot
        return usage.filter { $0.kind == own && (root == nil || $0.root == root) }.map(\.id)
    }

    /// `source` 关联着 `usage`，别的订阅还能不能改选它：默认关联的可以让出来，用户选过的、工具自己的日志不行。
    static func isFixed(_ source: QuotaSource, _ usage: UsageSource) -> Bool { source.usageSourceIDs != nil || tools[source.providerID] == usage.kind }

    /// 每个额度来源实际关联的用量来源。会重复计算的两个订阅不能关联同一个，先到先得：
    /// 花自己额度的工具最先拿走自己的日志，然后是用户选过的，最后按添加顺序给默认值。
    static func resolve(_ sources: [QuotaSource], usage: [UsageSource]) -> [UUID: [String]] {
        let sources = sources.filter { isSupported($0.providerID) }, kinds = Dictionary(uniqueKeysWithValues: usage.map { ($0.id, $0.kind) })
        var result = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, [String]()) }), owners: [String: [String]] = [:]
        func link(_ source: QuotaSource, _ ids: [String]) {
            for id in ids where !owners[id, default: []].contains(where: { overlaps($0, source.providerID) }) {
                owners[id, default: []].append(source.providerID)
                result[source.id]!.append(id)
            }
        }
        for source in sources { if let own = tools[source.providerID] { link(source, (source.usageSourceIDs ?? defaults(source, usage)).filter { kinds[$0] == own }) } }
        for source in sources { if let picked = source.usageSourceIDs { link(source, picked) } }
        for source in sources where source.usageSourceIDs == nil { link(source, defaults(source, usage)) }
        return result
    }

    /// 每日变化里可以看的长周期窗口。5 小时窗口不记；GLM 的 MCP 是工具调用额度，不是模型用量。
    static func trendWindows(_ windows: [QuotaWindow], providerID: String) -> [QuotaWindow] {
        windows.filter { !QuotaHistoryStore.isShortWindow($0) && !(providerID == "glm" && $0.id == "mcp") }
    }

    /// 去掉转发工具在型号前面加的名字，转成小写：`anthropic/claude-opus-4.6`、`ccs-claude-zhipu--glm-5.3[1M]`。
    /// 归属和查价格都用它。归属只看开头，不用管后缀。
    static func baseName(_ model: String) -> Substring {
        let name = model.lowercased(), start = name.range(of: "--", options: .backwards)?.upperBound ?? name.startIndex
        return name[(name.lastIndex(of: "/").map { max(start, name.index(after: $0)) } ?? start)...]
    }

    /// `windowID` 为 nil 时看整个订阅。模型名未知的只有 Codex 和 Copilot 能确定归属。
    static func includes(model: String?, providerID: String, windowID: String?) -> Bool {
        let window = windowID?.lowercased() ?? ""
        // Copilot CLI 花的是高级请求（AI Credits）那份额度，不是聊天和代码补全的。
        if providerID == "copilot" { return window.isEmpty || window.hasPrefix("premium_interactions") }
        guard let model = model.map(baseName) else { return providerID == "codex" && codexPool(window) == nil }
        switch providerID {
        case "claude":
            // `model:opus` 这类窗口只管一个模型。
            return model.hasPrefix("claude-") && (!window.hasPrefix("model:") || model.contains(window.dropFirst("model:".count)))
        case "codex":
            // OpenCode 这类工具的日志里有别家的模型，不能都算进来。Codex 自己的还有 codex-auto-review、o3 这样的名字。
            return codexPool(window).map(model.contains) ?? (model.hasPrefix("gpt-") || model.hasPrefix("codex") || model.prefixMatch(of: #/o\d/#) != nil)
        case "antigravity":
            // 日志里没有模型名时用的是展示名，例如“Gemini 4 Neon”，所以不带连字符。
            if window.hasPrefix("3p") { return !model.hasPrefix("gemini") }
            if window.hasPrefix("gemini-argon") { return model.hasPrefix("gemini") && model.contains("argon") }
            return window.isEmpty || model.hasPrefix("gemini")
        case "glm":
            return model.hasPrefix("glm-") && window != "mcp" // MCP 额度按工具调用次数算，和 token 无关
        case "kimi", "moonshot":
            // Kimi Code 的模型名有 kimi-for-coding，也有 k3.1-pro；moonshot-v1 是开放平台的旧型号。
            return model.hasPrefix("kimi") || model.hasPrefix("moonshot-") || model.prefixMatch(of: #/k\d/#) != nil
        case "deepseek": return model.hasPrefix("deepseek-")
        case "xai": return model.hasPrefix("grok-")
        case "mistral":
            // Vibe Code 和 API 各有一份额度，从日志分不出花的是哪份，所以只算整个订阅的。
            return window.isEmpty && model.prefixMatch(of: #/(open-|labs-)?(mistral|mixtral|ministral|magistral|codestral|devstral|pixtral|voxtral)-/#) != nil
        case "stepfun": return model.prefixMatch(of: #/step-\d/#) != nil
        case "mimo": return model.hasPrefix("mimo-")
        case "sakana": return model.hasPrefix("fugu") || model.hasPrefix("sakana-")
        case "minimax":
            guard model.hasPrefix("minimax-") else { return false }
            // 窗口 ID 是“接口给的名字-weekly”。名字可能是具体模型、带星号的系列，或统称 general。
            let name = window.replacing(#/-(5h|weekly)$/#, with: "")
            if name.isEmpty || name == "general" { return true }
            if name.hasSuffix("*") { return model.hasPrefix(name.dropLast()) }
            return model == name || model.hasPrefix(name + "-") || model.hasPrefix(name + "[")
        default:
            return false
        }
    }

    /// Codex 主额度的窗口 ID 是 primary、secondary；附加额度是“名字-p”“名字-s”，名字对应模型名的一部分。
    private static func codexPool(_ window: String) -> String? {
        guard window.hasSuffix("-p") || window.hasSuffix("-s") else { return nil }
        return String(window.dropLast(2)).replacing(" ", with: "-")
    }
}
