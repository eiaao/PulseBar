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

    func fields(for amount: QuotaReport.Balance) -> (label: String, value: String) {
        let value = amount.value?.description ?? amount.status.rawValue
        if self == .codex, amount.kind == .total, amount.unit == .credits {
            return ("credits", value)
        }
        let label = amount.kind == .total && self != .deepseek ? "balance" : amount.kind.rawValue
        return (label, "\(value) \(amount.unit.rawValue)")
    }
}
