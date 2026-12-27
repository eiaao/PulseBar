import Foundation

/// Sakana AI：短时段和每周两个额度，另有按量付费余额。
/// 接口没写进公开文档，格式取自官方开源的 SakanaCode：https://github.com/SakanaAI/SakanaCode 的 core/src/providers.rs
struct SakanaProvider: QuotaProvider {
    let descriptor = ProviderDescriptor(
        id: "sakana",
        name: "Sakana AI",
        brandID: "sakana",
        kind: .subscription,
        category: .modelAPI,
        summary: LocalizedMessage("provider.sakana.summary"),
        access: .apiKey(fieldLabel: .verbatim("Sakana AI API key"), placeholder: "",
                        helpURL: URL(string: "https://platform.sakana.ai")),
        regions: [],
        options: [],
        toolCandidates: [],
        apiHost: "api.sakana.ai",
        keywords: ["SakanaCode"]
    )

    func fetch(_ context: ProviderContext) async throws -> ProviderSnapshot {
        let key = try context.requireKey("Sakana AI")
        let result = try await HTTP.get(URL(string: "https://api.sakana.ai/v1/usage")!, headers: [
            "Authorization": "Bearer \(key)",
            "Accept": "application/json",
        ])
        var snapshot = try parse(HTTP.requireOK(result, authHint: LocalizedMessage("provider.keyRejected", ["provider": "Sakana AI"])), now: Date())
        snapshot.accountKey = context.accountKey(key)
        return snapshot
    }

    struct Response: Decodable {
        struct Limit: Decodable {
            let usage_percent: Double
            /// 这个周期还没用过时没有。
            let reset_at: String?
        }
        struct Wallet: Decodable { let available_amount_micro_usd: Double }
        /// 官方客户端只认下面 `parse` 里的几种。
        let billing_mode: String?
        let window_seconds: Double?
        let window_usage, weekly_usage: Limit?
        let pay_as_you_go: Wallet?
    }

    func parse(_ data: Data, now: Date) throws -> ProviderSnapshot {
        let response = try QuotaJSON.decode(Response.self, from: data, what: LocalizedMessage("provider.payload.usage", ["provider": "Sakana AI"]))
        var snapshot = ProviderSnapshot(fetchedAt: now)
        // 没有订阅的账号也会带着窗口的数据，不能当成额度。
        let hasSubscription: Bool
        switch response.billing_mode {
        case "subscription", "subscription_then_payasyougo": hasSubscription = true
        case "payasyougo": hasSubscription = false
        case let mode: throw ProviderError.vendor(mode.map { LocalizedMessage("provider.sakana.otherBilling", ["mode": $0]) } ?? LocalizedMessage("provider.sakana.noQuota"))
        }
        for (id, limit, duration) in [("window", response.window_usage, response.window_seconds), ("weekly", response.weekly_usage, 7 * 86400)] {
            guard hasSubscription, let limit else { continue }
            snapshot.windows.append(QuotaWindow(id: id, label: WindowNaming.label(forDuration: duration), usedPercent: limit.usage_percent,
                                                resetsAt: QuotaDates.iso(limit.reset_at), duration: duration))
        }
        if let wallet = response.pay_as_you_go {
            let dollars = wallet.available_amount_micro_usd / 1_000_000
            snapshot.balances = [Balance(label: LocalizedMessage("provider.sakana.payg"), value: .verbatim(MoneyFormat.amount(Decimal(dollars), currency: "USD")), detail: nil)]
            snapshot.balanceAmounts = [BalanceAmount(currency: "USD", kind: .toppedUp, value: dollars)]
        }
        if snapshot.windows.isEmpty, snapshot.balances.isEmpty { throw ProviderError.vendor(LocalizedMessage("provider.sakana.noQuota")) }
        return snapshot
    }
}
