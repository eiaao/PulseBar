import Foundation

/// OpenRouter：按量付费。账户余额只有管理 key（management key）能读，普通 key 只能读到这个 key 自己的限额。
/// 文档：https://openrouter.ai/docs/api/api-reference/credits/get-credits 、 /api-keys/get-current-key
struct OpenRouterProvider: QuotaProvider {
    let descriptor = ProviderDescriptor(
        id: "openrouter",
        name: "OpenRouter",
        brandID: "openrouter",
        kind: .balance,
        category: .modelAPI,
        summary: LocalizedMessage("provider.openrouter.summary"),
        access: .apiKey(fieldLabel: .verbatim("OpenRouter API key"), placeholder: "sk-or-v1-…",
                        helpURL: URL(string: "https://openrouter.ai/settings/management-keys")),
        regions: [],
        options: [],
        toolCandidates: [],
        apiHost: "openrouter.ai",
        keywords: []
    )

    func fetch(_ context: ProviderContext) async throws -> ProviderSnapshot {
        let key = try context.requireKey("OpenRouter")
        func get(_ path: String) async throws -> HTTPResult {
            try await HTTP.get(URL(string: "https://openrouter.ai/api/v1/\(path)")!, headers: ["Authorization": "Bearer \(key)", "Accept": "application/json"])
        }
        let hint = LocalizedMessage("provider.keyRejected", ["provider": "OpenRouter"])
        let credits = try await get("credits")
        var snapshot = credits.status == 403 // 不是管理 key
            ? try parseKey(HTTP.requireOK(await get("key"), authHint: hint), now: Date())
            : try parseCredits(HTTP.requireOK(credits, authHint: hint), now: Date())
        snapshot.accountKey = context.accountKey(key)
        return snapshot
    }

    struct Credits: Decodable {
        struct Content: Decodable {
            let total_credits, total_usage: Decimal
            /// 赠送的额度，单独一池；没有就不返回。
            let grant_credits, grant_usage: Decimal?
        }
        let data: Content
    }

    func parseCredits(_ data: Data, now: Date) throws -> ProviderSnapshot {
        let credits = try QuotaJSON.decode(Credits.self, from: data, what: LocalizedMessage("provider.payload.balance", ["provider": "OpenRouter"])).data
        var snapshot = ProviderSnapshot(fetchedAt: now)
        func add(_ kind: BalanceAmount.Kind, _ label: String, _ total: Decimal, _ used: Decimal) {
            snapshot.balances.append(Balance(label: LocalizedMessage(label), value: .verbatim(usd(total - used)),
                                             detail: LocalizedMessage("provider.openrouter.totalAndUsed", ["total": usd(total), "used": usd(used)])))
            snapshot.balanceAmounts = (snapshot.balanceAmounts ?? []) + [BalanceAmount(currency: "USD", kind: kind, value: NSDecimalNumber(decimal: total - used).doubleValue)]
        }
        add(.toppedUp, "provider.openrouter.balance", credits.total_credits, credits.total_usage)
        if let total = credits.grant_credits, let used = credits.grant_usage { add(.granted, "provider.openrouter.grants", total, used) }
        return snapshot
    }

    struct Key: Decodable {
        enum Reset: String, Decodable { case daily, weekly, monthly }
        struct Content: Decodable {
            let usage: Decimal
            /// 没设限额时，这两项都是 null。
            let limit, limit_remaining: Decimal?
            /// null 是不重置。
            let limit_reset: Reset?
        }
        let data: Content
    }

    /// 限额不是余额：不写进 `balanceAmounts`，免得当成账户余额去算每日花费。
    func parseKey(_ data: Data, now: Date) throws -> ProviderSnapshot {
        let key = try QuotaJSON.decode(Key.self, from: data, what: LocalizedMessage("provider.payload.quota", ["provider": "OpenRouter"])).data
        var snapshot = ProviderSnapshot(notes: [LocalizedMessage("provider.openrouter.keyOnly")], fetchedAt: now)
        let label = LocalizedMessage("provider.openrouter.keyLimit")
        if let limit = key.limit, let remaining = key.limit_remaining {
            let reset = key.limit_reset?.rawValue ?? "never"
            snapshot.balances = [Balance(label: label, value: .verbatim(usd(remaining)),
                                         detail: LocalizedMessage("provider.openrouter.keyLimit.\(reset)", ["limit": usd(limit)]))]
        } else {
            snapshot.balances = [Balance(label: label, value: LocalizedMessage("provider.openrouter.unlimited"),
                                         detail: LocalizedMessage("provider.openrouter.keyUsed", ["used": usd(key.usage)]))]
        }
        return snapshot
    }

    private func usd(_ value: Decimal) -> String { MoneyFormat.amount(value, currency: "USD") }
}
