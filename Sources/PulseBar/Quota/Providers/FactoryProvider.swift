import Foundation

/// Factory Droid：官方用量接口，标准模型和 Droid Core 两组额度，各有 5 小时、7 天、30 天三个窗口。
/// 文档：https://docs.factory.com/api-reference/organization.md 的 `GET /api/billing/limits`；窗口规则见 https://docs.factory.com/pricing/individuals.md
struct FactoryProvider: QuotaProvider {
    let descriptor = ProviderDescriptor(
        id: "factory",
        name: "Factory Droid",
        brandID: "factory",
        kind: .subscription,
        category: .codingTool,
        summary: LocalizedMessage("provider.factory.summary"),
        access: .apiKey(fieldLabel: .verbatim("Factory API key"), placeholder: "fk-…",
                        helpURL: URL(string: "https://app.factory.ai/settings/api-keys")),
        regions: [],
        options: [],
        toolCandidates: [],
        apiHost: "api.factory.ai",
        keywords: ["Factory AI", "Droid Core"]
    )

    func fetch(_ context: ProviderContext) async throws -> ProviderSnapshot {
        let key = try context.requireKey("Factory Droid")
        let result = try await HTTP.get(URL(string: "https://api.factory.ai/api/billing/limits")!, headers: [
            "Authorization": "Bearer \(key)",
            "Accept": "application/json",
        ])
        var snapshot = try parse(HTTP.requireOK(result, authHint: LocalizedMessage("provider.keyRejected", ["provider": "Factory Droid"])), now: Date())
        snapshot.accountKey = context.accountKey(key)
        return snapshot
    }

    struct Response: Decodable {
        struct Window: Decodable {
            let usedPercent: Double
            /// 窗口从第一次使用才开始算，没开始时是 null。
            let windowEnd: String?
            /// 套餐不限量时才有。
            let unlimited: Bool?
        }
        struct Pool: Decodable { let fiveHour, weekly, monthly: Window }
        struct Limits: Decodable { let standard, core: Pool }
        let hasActiveSubscription: Bool
        /// 有生效的付费套餐才有。
        let limits: Limits?
        /// 只有组织的管理员能看到。
        let extraUsageBalanceCents: Int?
    }

    func parse(_ data: Data, now: Date) throws -> ProviderSnapshot {
        let response = try QuotaJSON.decode(Response.self, from: data, what: LocalizedMessage("provider.payload.usage", ["provider": "Factory Droid"]))
        guard let limits = response.limits else {
            throw ProviderError.vendor(LocalizedMessage(response.hasActiveSubscription ? "provider.factory.noLimits" : "provider.factory.noPlan"))
        }
        var snapshot = ProviderSnapshot(fetchedAt: now)
        let pools: [(id: String, name: LocalizedMessage, pool: Response.Pool)] = [
            ("standard", LocalizedMessage("provider.factory.standardPool"), limits.standard),
            ("core", .verbatim("Droid Core"), limits.core),
        ]
        for (id, name, pool) in pools {
            for (period, window, duration) in [("5h", pool.fiveHour, 5 * 3600.0), ("weekly", pool.weekly, 7 * 86400), ("monthly", pool.monthly, 30 * 86400)] {
                let label = WindowNaming.label(forDuration: duration, name: name)
                if window.unlimited == true {
                    snapshot.balances.append(Balance(label: label, value: LocalizedMessage("provider.codex.creditsUnlimited"), detail: nil))
                } else {
                    snapshot.windows.append(QuotaWindow(id: "\(id)-\(period)", label: label, usedPercent: window.usedPercent,
                                                        resetsAt: QuotaDates.iso(window.windowEnd), duration: duration))
                }
            }
        }
        if let cents = response.extraUsageBalanceCents {
            let dollars = Decimal(cents) / 100
            snapshot.balances.append(Balance(label: LocalizedMessage("provider.factory.extraUsage"), value: .verbatim(MoneyFormat.amount(dollars, currency: "USD")), detail: nil))
            snapshot.balanceAmounts = [BalanceAmount(currency: "USD", kind: .toppedUp, value: Double(cents) / 100)]
        }
        return snapshot
    }
}
