import Foundation

/// 本机用量怎么归到额度来源：关联的用量来源 ∩ 属于这家（或这个额度池）的模型。
enum UsageLink {
    /// 能从本机日志里认出模型的厂商。其余的只看额度或余额。
    static func isSupported(_ providerID: String) -> Bool { ["claude", "codex", "antigravity", "glm", "kimi", "minimax"].contains(providerID) }

    /// 没选过时的默认关联：同一个目录里的日志。填 key 的厂商没有目录，默认不关联。
    private static func defaults(_ source: QuotaSource, _ usage: [UsageSource]) -> [String] {
        let kind: UsageSource.Kind
        switch source.providerID {
        case "claude": kind = .claude
        case "codex": kind = .codex
        case "antigravity": kind = .agy
        default: return []
        }
        let root = source.root ?? ProviderRegistry.provider(source.providerID)?.descriptor.defaultRoot
        return usage.filter { $0.kind == kind && (root == nil || $0.root == root) }.map(\.id)
    }

    /// 每个额度来源实际关联的用量来源。同一厂商下一个用量来源只归一个订阅，否则同一批 token 会算两次：
    /// 用户选过的优先，其次按添加顺序给默认值。
    static func resolve(_ sources: [QuotaSource], usage: [UsageSource]) -> [UUID: [String]] {
        var taken: [String: Set<String>] = [:]
        var result: [UUID: [String]] = [:]
        for source in sources.filter({ $0.usageSourceIDs != nil }) + sources.filter({ $0.usageSourceIDs == nil }) where isSupported(source.providerID) {
            result[source.id] = (source.usageSourceIDs ?? defaults(source, usage)).filter { taken[source.providerID, default: []].insert($0).inserted }
        }
        return result
    }

    /// 每日变化里可以看的长周期窗口。5 小时窗口不记；GLM 的 MCP 是工具调用额度，不是模型用量。
    static func trendWindows(_ windows: [QuotaWindow], providerID: String) -> [QuotaWindow] {
        windows.filter { !QuotaHistoryStore.isShortWindow($0) && !(providerID == "glm" && $0.id == "mcp") }
    }

    /// `windowID` 为 nil 时看整个订阅。模型名未知的只有 Codex 能确定归属。
    static func includes(model: String?, providerID: String, windowID: String?) -> Bool {
        let window = windowID?.lowercased() ?? ""
        guard let model = model?.lowercased() else { return providerID == "codex" && codexPool(window) == nil }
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
        case "kimi":
            // Kimi Code 的模型名有 kimi-for-coding，也有 k3.1-pro。
            return model.hasPrefix("kimi") || model.prefixMatch(of: #/k\d/#) != nil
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
