import Foundation

/// 本机用量怎么归到额度来源：关联的用量来源 ∩ 属于这家（或这个额度池）的模型。各家的认法和依据见 docs/local-usage.md 第十八节。
enum UsageLink {
    /// 能从日志里认出用量的厂商。其余的只看额度或余额。
    static func isSupported(_ providerID: String) -> Bool { family(providerID) != nil }

    /// 花的是自己额度的工具：在里面用哪家的模型都算它自己的。
    private static let tools: [String: UsageSource.Kind] = ["antigravity": .agy, "copilot": .copilot]

    /// 算用量时属于哪个系列；同一系列的两个订阅关联同一个来源，同一批 token 会算两次。
    /// Kimi Code 套餐和 Kimi 开放平台卖的是同一批模型，除了 OpenCode，从日志分不出花的是哪个。
    static func family(_ providerID: String) -> String? {
        switch providerID {
        case "claude", "codex", "antigravity", "copilot", "glm", "kimi", "minimax", "deepseek", "xai", "mistral", "stepfun", "mimo", "sakana": providerID
        case "moonshot": "kimi"
        default: nil
        }
    }

    /// 这家的订阅能关联哪些用量来源：花自己额度的工具只能关联自己的日志，别家都不能关联它们的。
    static func linkable(_ providerID: String, _ usage: [UsageSource]) -> [UsageSource] {
        usage.filter { source in tools[providerID].map { $0 == source.kind } ?? !tools.values.contains(source.kind) }
    }

    /// 没选过时的默认关联。读自家工具登录的，只算同一个目录里的日志；其余的关联全部能关联的，再按模型挑：
    /// 填 key 的没有自己的目录，哪个工具里都可能用到。Kimi Code 登录的是套餐，不算开放平台的。
    private static func defaults(_ source: QuotaSource, _ linkable: [UsageSource]) -> [UsageSource] {
        if let root = source.root ?? ProviderRegistry.provider(source.providerID)?.descriptor.defaultRoot {
            return linkable.filter { $0.kind.rawValue == source.providerID && $0.root == root }
        }
        return linkable.filter { $0.kind != .kimi || source.providerID != "moonshot" }
    }

    /// 每个额度来源实际关联的用量来源。一个用量来源在同一系列里只归一个订阅：用户选过的优先，其次按添加顺序给默认值。
    static func resolve(_ sources: [QuotaSource], usage: [UsageSource]) -> [UUID: [String]] {
        var taken: [String: Set<String>] = [:], result: [UUID: [String]] = [:]
        for source in sources.filter({ $0.usageSourceIDs != nil }) + sources.filter({ $0.usageSourceIDs == nil }) {
            guard let family = family(source.providerID) else { continue }
            let linkable = linkable(source.providerID, usage)
            let wanted = source.usageSourceIDs.map { ids in linkable.filter { ids.contains($0.id) } } ?? defaults(source, linkable)
            result[source.id] = wanted.filter { usage in
                // OpenCode 写了渠道，同一系列的两家各算各的；用户明确选过时看不出渠道的也算，那就只能归一家。
                let owner = usage.kind == .opencode && source.usageSourceIDs == nil ? "channel:\(source.providerID)" : family
                return taken[family]?.contains(usage.id) != true && taken[owner, default: []].insert(usage.id).inserted
            }.map(\.id)
        }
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

    /// 模型是这家的，渠道也对得上。
    static func includes(model: String?, channel: UsageChannel, providerID: String, windowID: String?) -> Bool {
        channel.belongs(to: providerID) && includes(model: model, providerID: providerID, windowID: windowID)
    }

    /// 只看模型。`windowID` 为 nil 时看整个订阅。模型名未知的只有 Codex 和 Copilot 能确定归属。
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
