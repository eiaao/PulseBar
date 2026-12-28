import CryptoKit
import Foundation

/// 标准 API 价（美元 / 百万 token）。只用来折算，不是账单；不含 Codex priority、ultrafast 档位的加价。
/// 2026-12-21 按 Claude、OpenAI、Gemini、Z.ai 官方价格页录入；官方页已不列的旧型号取自 LiteLLM 公开价格表。
/// Kimi、MiniMax、DeepSeek 只收官方价格页上的，2026-12-25 录入；和 GLM 一样用国际站的美元价，不拿人民币价折算。
enum UsagePricing {
    struct Price {
        fileprivate let input, output, cacheRead, write5m, write1h: Double
        fileprivate var long: Long?
        /// 从这个时间起改用另一份价格。
        fileprivate var later: (from: Int64, price: [Double])?
        /// 高峰时段整次请求翻倍（DeepSeek）。
        fileprivate var doublesAtPeak = false
    }

    /// 单次请求的输入（含缓存）超过阈值时，整次请求加价。
    fileprivate struct Long {
        let threshold: Int
        let inputFactor, outputFactor: Double
    }

    private static func claude(_ input: Double, _ output: Double, read: Double, long: Long? = nil) -> Price {
        Price(input: input, output: output, cacheRead: read, write5m: input * 1.25, write1h: input * 2, long: long)
    }

    private static func gpt(_ input: Double, _ output: Double, read: Double) -> Price {
        Price(input: input, output: output, cacheRead: read, write5m: input * 1.25, write1h: input * 1.25,
              long: Long(threshold: 272_000, inputFactor: 2, outputFactor: 1.5))
    }

    private static func flat(_ input: Double, _ output: Double, read: Double, long: Long? = nil) -> Price {
        Price(input: input, output: output, cacheRead: read, write5m: 0, write1h: 0, long: long)
    }

    /// 缓存写 5 分钟档和输入同价，1 小时档翻倍；没有长上下文分档。
    private static func kimi(_ input: Double, _ output: Double, read: Double) -> Price {
        Price(input: input, output: output, cacheRead: read, write5m: input, write1h: input * 2)
    }

    private static func grok(_ input: Double, _ output: Double, read: Double) -> Price {
        flat(input, output, read: read, long: Long(threshold: 200_000, inputFactor: 2, outputFactor: 2))
    }

    /// 填平峰价。
    private static func deepseek(_ input: Double, _ output: Double, read: Double) -> Price {
        Price(input: input, output: output, cacheRead: read, write5m: 0, write1h: 0, doublesAtPeak: true)
    }

    private static func gemini(_ input: Double, _ output: Double, read: Double, long: Long? = nil, later: (from: Int64, price: [Double])? = nil) -> Price {
        Price(input: input, output: output, cacheRead: read, write5m: 0, write1h: 0, long: long, later: later)
    }

    private static let gemini200K = Long(threshold: 200_000, inputFactor: 2, outputFactor: 1.5)
    /// 促销价到 2026-12-31，之后恢复原价。
    private static let geminiFlash = gemini(0.75, 3.75, read: 0.075, later: (1_798_761_600_000, [1.5, 7.5, 0.15]))

    /// 按系列维护：一个系列里官方在售的通用型号都要列上，不只列用过的。
    private static let prices: [String: Price] = [
        // Claude
        "claude-fable-5-2": claude(8, 40, read: 0.2),
        "claude-fable-5-1": claude(10, 50, read: 0.25),
        "claude-fable-5": claude(10, 50, read: 1),
        "claude-mythos-5-2": claude(8, 40, read: 0.2),
        "claude-mythos-5-1": claude(10, 50, read: 0.25),
        "claude-mythos-5": claude(10, 50, read: 1),
        "claude-opus-5-6": claude(4, 20, read: 0.2),
        "claude-opus-5-5": claude(4, 20, read: 0.2),
        "claude-opus-5": claude(5, 25, read: 0.5),
        "claude-opus-4-8": claude(5, 25, read: 0.5),
        "claude-opus-4-7": claude(5, 25, read: 0.5),
        "claude-opus-4-6": claude(5, 25, read: 0.5),
        "claude-opus-4-5": claude(5, 25, read: 0.5),
        "claude-opus-4-1": claude(15, 75, read: 1.5),
        "claude-opus-4": claude(15, 75, read: 1.5),
        "claude-sonnet-5-6": claude(2, 10, read: 0.1),
        "claude-sonnet-5-5": claude(2, 10, read: 0.1),
        "claude-sonnet-5": claude(2, 10, read: 0.2),
        "claude-sonnet-4-6": claude(3, 15, read: 0.3),
        "claude-sonnet-4-5": claude(3, 15, read: 0.3),
        "claude-sonnet-4": claude(3, 15, read: 0.3),
        "claude-haiku-5-5": claude(0.1, 0.5, read: 0.01, long: Long(threshold: 100_000, inputFactor: 5, outputFactor: 5)),
        "claude-haiku-4-5": claude(1, 5, read: 0.1),

        // GPT。pro 没有缓存价，缓存读按输入价算。
        "gpt-6.3-astra": gpt(8, 40, read: 0.4),
        "gpt-6.2-astra": gpt(8, 40, read: 0.4),
        "gpt-6-astra": gpt(10, 50, read: 1),
        "gpt-6.2-sol": gpt(2, 10, read: 0.1),
        "gpt-6.1-sol": gpt(2, 10, read: 0.1),
        "gpt-6-sol": gpt(2, 10, read: 0.2),
        "gpt-6.1-terra": gpt(1, 5, read: 0.05),
        "gpt-6-luna": gpt(0.1, 0.5, read: 0.01),
        "gpt-5.6": gpt(5, 30, read: 0.5),
        "gpt-5.6-sol": gpt(5, 30, read: 0.5),
        "gpt-5.6-terra": gpt(2, 12, read: 0.2),
        "gpt-5.6-luna": gpt(0.2, 1.2, read: 0.02),
        "gpt-5.5": gpt(5, 30, read: 0.5),
        "gpt-5.5-pro": gpt(30, 180, read: 30),
        "gpt-5.4": gpt(2.5, 15, read: 0.25),
        "gpt-5.4-pro": gpt(30, 180, read: 30),
        "gpt-5.4-mini": flat(0.75, 4.5, read: 0.075),
        "gpt-5.4-nano": flat(0.2, 1.25, read: 0.02),
        "gpt-5.3-codex": flat(1.75, 14, read: 0.175),
        "gpt-5.2": flat(1.75, 14, read: 0.175),
        "gpt-5.2-codex": flat(1.75, 14, read: 0.175),
        "gpt-5.2-pro": flat(21, 168, read: 21),
        "gpt-5.1": flat(1.25, 10, read: 0.125),
        "gpt-5.1-codex": flat(1.25, 10, read: 0.125),
        "gpt-5.1-codex-max": flat(1.25, 10, read: 0.125),
        "gpt-5.1-codex-mini": flat(0.25, 2, read: 0.025),
        "gpt-5": flat(1.25, 10, read: 0.125),
        "gpt-5-codex": flat(1.25, 10, read: 0.125),
        "gpt-5-mini": flat(0.25, 2, read: 0.025),
        "gpt-5-nano": flat(0.05, 0.4, read: 0.005),
        "gpt-5-pro": flat(15, 120, read: 15),

        // Gemini
        "gemini-4-argon": gemini(4, 20, read: 0.2),
        // 促销价到 2026-11-30，之后恢复原价。
        "gemini-4-carbon": gemini(2, 10, read: 0.1, later: (1_796_083_200_000, [4, 20, 0.2])),
        "gemini-4-neon": gemini(3, 15, read: 0.15),
        "gemini-4-hydrogen": gemini(1.5, 7.5, read: 0.075),
        "gemini-helium": gemini(1.5, 7.5, read: 0.075),
        "gemini-3.8-flash": geminiFlash,
        "gemini-3.7-flash": geminiFlash,
        "gemini-3.6-flash": geminiFlash,
        "gemini-3.5-flash": gemini(1.5, 9, read: 0.15),
        "gemini-3.5-flash-lite": gemini(0.3, 2.5, read: 0.03),
        "gemini-3.1-pro-preview": gemini(2, 12, read: 0.2, long: gemini200K),
        "gemini-3.1-flash-lite": gemini(0.25, 1.5, read: 0.025),
        "gemini-3-flash-preview": gemini(0.5, 3, read: 0.05),
        "gemini-2.5-pro": gemini(1.25, 10, read: 0.125, long: gemini200K),
        "gemini-2.5-flash": gemini(0.3, 2.5, read: 0.03),
        "gemini-2.5-flash-lite": gemini(0.1, 0.4, read: 0.01),

        // GLM，docs.z.ai 美元价
        "glm-5.4": flat(1.4, 4.4, read: 0.26),
        "glm-5.3": flat(1.4, 4.4, read: 0.26),
        "glm-5.3-flash": flat(0.15, 0.5, read: 0.03),
        "glm-5.3-flashx": flat(0.37, 1.25, read: 0.075),
        "glm-5.2": flat(1.4, 4.4, read: 0.26),
        "glm-5.1": flat(1.4, 4.4, read: 0.26),
        "glm-5": flat(1, 3.2, read: 0.2),
        "glm-4.7": flat(0.6, 2.2, read: 0.11),
        "glm-4.7-flashx": flat(0.07, 0.4, read: 0.01),
        "glm-4.7-flash": flat(0, 0, read: 0),
        "glm-4.6": flat(0.6, 2.2, read: 0.11),
        "glm-4.6v": flat(0.3, 0.9, read: 0.05),
        "glm-4.6v-flashx": flat(0.04, 0.4, read: 0.004),
        "glm-4.6v-flash": flat(0, 0, read: 0),
        "glm-4.5": flat(0.6, 2.2, read: 0.11),
        "glm-4.5-x": flat(2.2, 8.9, read: 0.45),
        "glm-4.5-air": flat(0.2, 1.1, read: 0.03),
        "glm-4.5-airx": flat(1.1, 4.5, read: 0.22),
        "glm-4.5-flash": flat(0, 0, read: 0),
        "glm-4.5v": flat(0.6, 1.8, read: 0.11),

        // Kimi，https://platform.kimi.ai/docs/pricing/chat 。Kimi Code 里的型号 ID 写法不同，对应关系见
        // https://www.kimi.com/help/kimi-code/models ；其中 kimi-for-coding（K2.8 Preview）没有公开价，不列。
        "kimi-k3.2-flash": kimi(0.3, 1.2, read: 0.006),
        "kimi-k3.1-pro": kimi(2, 10, read: 0.2),
        "kimi-k3.1-pro-highspeed": kimi(4, 20, read: 0.2),
        "kimi-k3": kimi(3, 15, read: 0.3),
        "k3.1-pro": kimi(2, 10, read: 0.2),
        "k3.1-pro-highspeed": kimi(4, 20, read: 0.2),
        "k3": kimi(3, 15, read: 0.3),
        "k3-256k": kimi(3, 15, read: 0.3),
        "kimi-k2.7-code": flat(0.95, 4, read: 0.19),
        "kimi-k2.7-code-highspeed": flat(1.9, 8, read: 0.38),
        "kimi-for-coding-highspeed": flat(1.9, 8, read: 0.38),
        "kimi-k2.6": flat(0.95, 4, read: 0.16),

        // MiniMax，https://platform.minimax.io/docs/pricing/overview 。不含美国托管和 priority 的加价：日志里分不出来。
        "minimax-m4": flat(0.8, 3.1, read: 0.05),
        "minimax-m4-highspeed": flat(1.6, 6.2, read: 0.1),
        "minimax-m3.1-flash": flat(0.15, 0.6, read: 0.015),
        "minimax-m3": flat(0.3, 1.2, read: 0.06, long: Long(threshold: 512_000, inputFactor: 2, outputFactor: 2)),

        // DeepSeek，https://api-docs.deepseek.com/quick_start/pricing 。两个 v4-flash 旧名官方写明按 deepseek-flash 计费。
        "deepseek-flash": deepseek(0.15, 0.6, read: 0.003),
        "deepseek-v4-flash": deepseek(0.15, 0.6, read: 0.003),
        "deepseek-v4-flash-vision-exp": deepseek(0.15, 0.6, read: 0.003),
        "deepseek-v4-pro": deepseek(0.66, 1.98, read: 0.022),

        // Grok，https://docs.x.ai/developers/models 。
        "grok-4.7": grok(2, 6, read: 0.5),
        "grok-4.6": grok(2, 6, read: 0.5),
        "grok-4.5": grok(2, 6, read: 0.3),
        "grok-4.3": grok(1.25, 2.5, read: 0.2),
        "grok-4.20-0309-reasoning": grok(1.25, 2.5, read: 0.2),
        "grok-4.20-0309-non-reasoning": grok(1.25, 2.5, read: 0.2),
        "grok-4.20-multi-agent-0309": grok(1.25, 2.5, read: 0.2),
    ]

    /// 价格表的指纹：存好的费用是按哪份价格算的，见 `UsageRollup`。
    static let fingerprint = SHA256.hash(data: Data(prices.map { "\($0) \($1)" }.sorted().joined(separator: "\n").utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()

    /// 没有价格时返回 nil，界面显示“未定价”。
    static func price(for model: String) -> Price? { prices[baseName(model)] }

    /// 不分大小写（官方写 `MiniMax-M4`），去掉转发工具加的前缀、Claude Code 的 `[1m]`、日期后缀和 agy 的推理强度后缀：`claude-haiku-4-5-20251001`、`gemini-4-neon-h`。
    /// 转发工具会在末尾注明渠道，`-aliyun` 是阿里云，`-hs` 是火山引擎（高速版写作 `-highspeed`），是同一个型号：`kimi-k3.1-pro-aliyun`。
    /// Copilot 把 Claude 的版本号写成小数，长上下文版带 `-1m`：`claude-opus-4.6-1m`。
    private static func baseName(_ model: String) -> String {
        let name = String(UsageLink.baseName(model)).replacing("[1m]", with: "").replacing(#/-(aliyun|hs)$/#, with: "").replacing(#/-(1m(-internal)?|20\d{6}|(tiered-)?(low|medium|high|l|m|h))$/#, with: "")
        return name.hasPrefix("claude-") ? name.replacing(".", with: "-") : name
    }

    /// DeepSeek 的高峰：UTC 周一到周五 1–4 点、6–10 点。官方把中国法定节假日整天算平峰，这里没有节假日表，那几天的高峰时段会算高一倍。
    fileprivate static func isPeak(_ ts: Int64) -> Bool {
        let hours = ts / 3_600_000, weekday = (hours / 24 + 4) % 7 // 1970-01-01 是周四；0 是周日
        return (1...5).contains(weekday) && [1, 2, 3, 6, 7, 8, 9].contains(hours % 24)
    }
}

extension UsagePricing.Price {
    func cost(of event: UsageEvent) -> Double {
        var (input, output, read) = (input, output, cacheRead)
        if let later, event.ts >= later.from { (input, output, read) = (later.price[0], later.price[1], later.price[2]) }
        let prompt = event.input + event.cacheRead + event.cacheWrite5m + event.cacheWrite1h
        let long = long.flatMap { prompt > $0.threshold ? $0 : nil }
        let inputSide = Double(event.input) * input + Double(event.cacheRead) * read
            + Double(event.cacheWrite5m) * write5m + Double(event.cacheWrite1h) * write1h
        return (inputSide * (long?.inputFactor ?? 1) + Double(event.output) * output * (long?.outputFactor ?? 1)) / 1_000_000 * (doublesAtPeak && UsagePricing.isPeak(event.ts) ? 2 : 1)
    }
}
