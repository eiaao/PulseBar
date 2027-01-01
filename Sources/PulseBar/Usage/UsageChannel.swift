import Foundation

/// 一条用量是经谁付的钱。只有 OpenCode 的日志写了供应商；同一个模型在它里面可以直连，也可以经转接平台。
/// 规则和依据见 docs/local-usage.md 第十八节，两端相同。
enum UsageChannel: Hashable, Sendable {
    /// 这个工具的日志不写渠道，照旧只看模型。
    case unrecorded
    /// 直连某家厂商，值是额度来源的厂商代号。
    case vendor(String)
    /// 转接平台，或者别的明确不是直连的渠道。
    case other
    /// 用户自己配置的供应商，或者以前没记下来的。不当成直连。
    case unknown
    /// 看不出渠道，但用户在订阅里明确选了这个用量来源。
    case assigned

    /// 能不能算进这家的订阅；模型是不是它家的另外判断。
    func belongs(to providerID: String) -> Bool {
        switch self {
        case .unrecorded, .assigned: true
        case let .vendor(id): id == providerID
        case .other, .unknown: false
        }
    }

    // MARK: 存进库里、同步出去的写法

    /// 明确不是直连的。具体是哪家平台不记。
    static let otherCode = "other"

    /// OpenCode 里的供应商编号 → 厂商代号或 `other`。编号是用户自己起的、不认识的返回 nil：里面可能有公司名或网址，原文不存、不外传。
    static func code(openCode provider: String?) -> String? { provider.flatMap { codes[$0] } }

    static func isVendor(_ code: String) -> Bool { vendors[code] != nil }

    /// 编号来自 models.dev（OpenCode 内置的供应商表），`claude-agent`、`kimi-for-coding` 来自 OpenCode 源码。
    private static let vendors: [String: [String]] = [
        "claude": ["anthropic", "claude-agent"],
        "codex": ["openai"],
        "glm": ["zai", "zai-coding-plan", "zhipuai", "zhipuai-coding-plan"],
        "kimi": ["kimi-for-coding", "kimi-code-plan-cn", "kimi-code-plan-global"],
        "moonshot": ["moonshotai", "moonshotai-cn"],
        "minimax": ["minimax", "minimax-cn", "minimax-coding-plan", "minimax-cn-coding-plan"],
        "deepseek": ["deepseek"],
        "xai": ["xai"],
        "mistral": ["mistral"],
        "stepfun": ["stepfun", "stepfun-ai", "stepfun-step-plan", "stepfun-ai-step-plan"],
        "mimo": ["xiaomi", "xiaomi-token-plan-cn", "xiaomi-token-plan-sgp", "xiaomi-token-plan-ams"],
        "sakana": ["sakana"],
    ]

    /// 卖别家模型的平台。没列到的算“待确认”，同样不计入直连，只是说明不同。
    private static let platforms = [
        "openrouter", "opencode", "opencode-go", "vercel", "github-copilot", "github-models", "gitlab", "poe", "kilo", "requesty", "helicone", "zenmux", "nano-gpt",
        "aihubmix", "302ai", "llmgateway", "fastrouter", "cline-pass", "commandcode", "synthetic", "venice", "chutes", "ollama-cloud", "huggingface", "nvidia",
        "cloudflare-ai-gateway", "cloudflare-workers-ai", "amazon-bedrock", "azure", "azure-cognitive-services", "google", "google-vertex", "google-vertex-anthropic",
        "groq", "cerebras", "sambanova", "togetherai", "fireworks-ai", "deepinfra", "baseten", "novita-ai", "nebius", "friendli", "databricks", "perplexity", "cohere",
        "alibaba", "alibaba-cn", "alibaba-coding-plan", "alibaba-coding-plan-cn", "alibaba-token-plan", "alibaba-token-plan-cn", "volcengine", "volcengine-coding-plan", "byteplus",
        "tencent-coding-plan", "tencent-token-plan", "tencent-token-plan-intl", "tencent-tokenhub", "siliconflow", "siliconflow-cn", "modelscope", "qiniu-ai", "huawei-maas", "bailing", "qihang-ai", "jiekou",
    ]

    private static let codes: [String: String] = Dictionary(uniqueKeysWithValues: vendors.flatMap { vendor, ids in ids.map { ($0, vendor) } } + platforms.map { ($0, otherCode) })
}

extension UsageEvent {
    /// 每毫秒输出的上限。比这还快就不是边生成边传，而是攒好了一次发过来的。OpenCode 自己算速度时也用每秒 3000。
    private static let fastest = 3.0

    /// 从收到第一个 token 到收完用了多久；日志没写、或者不可能是生成耗时的，都算没有。`output` 要先填好。
    mutating func setGeneration(_ milliseconds: Double?) {
        guard let milliseconds, milliseconds >= 1, output > 0, Double(output) / milliseconds <= Self.fastest else { return }
        generationMs = Int(milliseconds.rounded())
    }
}
