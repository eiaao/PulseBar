import Foundation

/// Snapshot provider IDs are untrusted. Use only these names in the terminal.
enum Service: String, Encodable, CaseIterable {
    case antigravity, ark, bailian, claude, claudeapi, codex, commandcode, copilot
    case deepseek, factory, glm, grokbot, grokcli, kimi, mimo, minimax, mistral
    case moonshot, muse, ollama, openaiapi, opencodego, openrouter, qoder, qwencloud
    case sakana, stepfun, xai, other

    var name: String {
        switch self {
        case .ark: "Volcengine Ark"
        case .bailian: "Aliyun Bailian"
        case .claudeapi: "Claude API"
        case .commandcode: "Command Code"
        case .copilot: "GitHub Copilot"
        case .deepseek: "DeepSeek"
        case .factory: "Factory Droid"
        case .glm: "GLM"
        case .grokbot: "Grok Build / Grok Bot"
        case .grokcli: "Grok CLI"
        case .mimo: "Xiaomi MiMo"
        case .minimax: "MiniMax"
        case .moonshot: "Kimi Open Platform"
        case .muse: "Muse Code"
        case .ollama: "Ollama Cloud"
        case .openaiapi: "OpenAI API"
        case .opencodego: "OpenCode Go"
        case .openrouter: "OpenRouter"
        case .qwencloud: "Qwen Cloud"
        case .sakana: "Sakana AI"
        case .stepfun: "StepFun"
        case .xai: "xAI API"
        default: rawValue.capitalized
        }
    }

    // Return only built-in labels. MiniMax's "-5h" identifies the interval slot,
    // which can actually be a day. Its duration comes from the exported period.
    func windowTitle(id: String, period: String, number: Int, pools: inout [Substring: Int]) -> String {
        switch self {
        case .antigravity:
            switch id {
            case "gemini-5h", "gemini-weekly": return "Gemini \(period)"
            case "3p-5h", "3p-weekly": return "Claude pool \(period)"
            case "gemini-argon-wtu-weekly": return "Argon \(period)"
            default: return "W\(number) \(period)"
            }
        case .minimax:
            guard let suffix = ["-5h", "-weekly"].first(where: id.hasSuffix) else { return "W\(number) \(period)" }
            let key = id.dropLast(suffix.count)
            switch key {
            case "", "模型": return "W\(number) \(period)" // i18n:allow MiniMaxProvider's missing-name ID
            case "MiniMax-M2.5": return "M2.5 \(period)"
            case "MiniMax-M3": return "M3 \(period)"
            case "MiniMax-M4": return "M4 \(period)"
            case "general": return "General \(period)"
            default:
                let index = pools[key] ?? pools.count + 1
                pools[key] = index
                return "Pool\(index) \(period)"
            }
        default: return period
        }
    }

    func fields(for amount: QuotaReport.Balance, grouped: Bool = false) -> (label: String, value: String) {
        if self == .codex, amount.kind == .total, amount.unit == .credits {
            guard let value = amount.value else { return ("credits", amount.status.rawValue) }
            let number = value.formatted(.number.grouping(grouped ? .automatic : .never)
                .precision(.fractionLength(0...2)).rounded(rule: .toNearestOrAwayFromZero).locale(Locale(identifier: "en_US")))
            return ("credits", value > 0 && number == "0" ? "<0.01" : number)
        }
        let value = amount.value?.description ?? amount.status.rawValue
        let label = amount.kind == .total && self != .deepseek ? "balance" : amount.kind.rawValue
        return (label, "\(value) \(amount.unit.rawValue)")
    }
}
