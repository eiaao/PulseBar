import Foundation

struct ProviderContext: Sendable {
    let source: QuotaSource
    /// 用户填的 API key；读本机凭据的厂商为空。
    let secret: String?
    let now: Date
    /// 上一次成功的快照（用来在高频刷额度时沿用低频附加信息，如 Claude 重置卡）。
    var previousSnapshot: ProviderSnapshot? = nil
    /// 是否由用户手动触发刷新。
    var isManual: Bool = false
    /// 打开了和别的机器同步：要认出是不是同一个账号，重置卡没读到时留着上次的。
    var isSyncing: Bool = false

    /// 账号读不到时标识为空，不能用别的值代替，否则会把两个账号当成一个。
    func accountKey(_ account: String?, site: String = "") -> String? {
        account.flatMap { $0.isEmpty ? nil : SyncID.account(provider: source.providerID, site: site, account: $0) }
    }

    func requireKey(_ name: String) throws -> String {
        guard let key = secret?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else {
            throw ProviderError.notConfigured(LocalizedMessage("error.missingKey", ["provider": name]))
        }
        return key
    }
}

/// 一家订阅厂商。新增一家 = 写一个实现它的类型，再加进 `ProviderRegistry.all`。
protocol QuotaProvider: Sendable {
    var descriptor: ProviderDescriptor { get }
    func fetch(_ context: ProviderContext) async throws -> ProviderSnapshot
    /// 不联网就能读到的账号标识。刚打开同步时，补到以前的快照上。
    func localAccountKey(_ context: ProviderContext) -> String?
}

extension QuotaProvider {
    func localAccountKey(_ context: ProviderContext) -> String? { nil }
}

enum ProviderRegistry {
    /// 添加页每一类里按这个先后排。
    static let all: [any QuotaProvider] = [
        ClaudeProvider(),
        CodexProvider(),
        AntigravityProvider(),
        GrokBotProvider(),
        GrokCLIProvider(),
        CopilotProvider(),
        FactoryProvider(),
        OpenCodeGoProvider(),
        CommandCodeProvider(),
        QoderProvider(),
        MuseProvider(),
        KimiProvider(),
        GLMProvider(),
        MiniMaxProvider(),
        MiMoProvider(),
        ArkProvider(),
        StepFunProvider(),
        BailianProvider(),
        QwenCloudProvider(),
        OpenAIAPIProvider(),
        ClaudeAPIProvider(),
        MoonshotProvider(),
        DeepSeekProvider(),
        OpenRouterProvider(),
        OllamaCloudProvider(),
        MistralProvider(),
        XAIProvider(),
        SakanaProvider(),
    ]

    static func provider(_ id: String) -> (any QuotaProvider)? {
        all.first { $0.descriptor.id == id }
    }
}

/// 按窗口长度给名字：Codex、Antigravity 的“主窗口”不一定是 5 小时。
enum WindowNaming {
    /// 接口给的起止时间可能差几分钟，按四舍五入到小时算。
    static func isFiveHours(_ seconds: TimeInterval) -> Bool { (seconds / 3600).rounded() == 5 }

    /// `name`：不是主额度时，这个窗口属于哪个额度池。
    static func label(forDuration seconds: TimeInterval?, name: LocalizedMessage? = nil) -> LocalizedMessage {
        let hours = Int(((seconds ?? 0) / 3600).rounded())
        let period = switch (seconds ?? 0) / 3600 {
        case ...0: "generic"
        case (24 * 27)...: "monthly"
        case (24 * 6)...: "weekly"
        case 23...: "daily"
        case let value: isFiveHours(value * 3600) ? "fiveHour" : "hours"
        }
        guard let name else { return LocalizedMessage("window.\(period)", ["hours": hours]) }
        return LocalizedMessage("window.scoped.\(period)", ["hours": hours, "name": name])
    }
}

enum MoneyFormat {
    /// 不能折成钱的点数，最多两位小数。
    static func credits(_ value: Decimal) -> String {
        value.formatted(.number.precision(.fractionLength(0...2)).locale(Locale(identifier: "en_US")))
    }

    static func amount(_ value: Decimal, currency: String?) -> String {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.minimumFractionDigits = 2
        f.maximumFractionDigits = 2
        // 欠费时是负数，负号写在货币符号前面。
        let sign = value < 0 ? "-" : ""
        let number = f.string(from: abs(value) as NSDecimalNumber) ?? "\(abs(value))"
        switch currency?.uppercased() {
        case "CNY": return "\(sign)¥\(number)"
        case "USD", nil: return "\(sign)$\(number)"
        case let code?: return "\(sign)\(number) \(code)"
        }
    }
}
