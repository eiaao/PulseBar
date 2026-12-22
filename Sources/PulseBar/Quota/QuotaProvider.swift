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

    func requireKey(_ name: String) throws -> String {
        guard let key = secret?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else {
            throw ProviderError.notConfigured("还没有填写 \(name) 的 API key")
        }
        return key
    }
}

/// 一家订阅厂商。新增一家 = 写一个实现它的类型，再加进 `ProviderRegistry.all`。
protocol QuotaProvider: Sendable {
    var descriptor: ProviderDescriptor { get }
    func fetch(_ context: ProviderContext) async throws -> ProviderSnapshot
}

enum ProviderRegistry {
    static let all: [any QuotaProvider] = [
        ClaudeProvider(),
        CodexProvider(),
        AntigravityProvider(),
        GrokBotProvider(),
        KimiProvider(),
        GLMProvider(),
        MiniMaxProvider(),
        DeepSeekProvider(),
    ]

    static func provider(_ id: String) -> (any QuotaProvider)? {
        all.first { $0.descriptor.id == id }
    }
}

/// 按窗口长度给名字：Codex、Antigravity 的“主窗口”不一定是 5 小时。
enum WindowNaming {
    static func label(forDuration seconds: TimeInterval?) -> String {
        guard let seconds, seconds > 0 else { return "额度" }
        let hours = seconds / 3600
        if hours >= 24 * 27 { return "每月" }
        if hours >= 24 * 6 { return "每周" }
        if hours >= 23 { return "每日" }
        return "\(Int(hours.rounded())) 小时"
    }
}

enum MoneyFormat {
    static func amount(_ value: Decimal, currency: String?) -> String {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.minimumFractionDigits = 2
        f.maximumFractionDigits = 2
        let number = f.string(from: value as NSDecimalNumber) ?? "\(value)"
        switch currency?.uppercased() {
        case "CNY": return "¥\(number)"
        case "USD", nil: return "$\(number)"
        case let code?: return "\(number) \(code)"
        }
    }
}
