import Foundation

/// Ollama Cloud：官方余额接口。新套餐给每月美元额度，旧套餐给 session 和每周的剩余比例；另有单独购买的额度。
/// 文档：https://docs.ollama.com/api/balance 。每个用户每分钟最多 10 次，刷新间隔最短 1 分钟，不会超。
struct OllamaCloudProvider: QuotaProvider {
    let descriptor = ProviderDescriptor(
        id: "ollama",
        name: "Ollama Cloud",
        brandID: "ollama",
        kind: .subscription,
        category: .modelAPI,
        summary: LocalizedMessage("provider.ollama.summary"),
        access: .apiKey(fieldLabel: .verbatim("Ollama API key"), placeholder: "",
                        helpURL: URL(string: "https://ollama.com/settings/keys")),
        regions: [],
        options: [],
        toolCandidates: [],
        apiHost: "ollama.com",
        keywords: []
    )

    func fetch(_ context: ProviderContext) async throws -> ProviderSnapshot {
        let key = try context.requireKey("Ollama Cloud")
        let result = try await HTTP.get(URL(string: "https://ollama.com/api/balance")!, headers: [
            "Authorization": "Bearer \(key)",
            "Accept": "application/json",
        ])
        if result.status == 403 { throw ProviderError.vendor(LocalizedMessage("provider.ollama.suspended")) }
        var snapshot = try parse(HTTP.requireOK(result, authHint: LocalizedMessage("provider.keyRejected", ["provider": "Ollama Cloud"])), now: Date())
        snapshot.accountKey = context.accountKey(key)
        return snapshot
    }

    struct Response: Decodable {
        struct Credits: Decodable {
            struct Period: Decodable { let from, until: String }
            let balance_usd, allowance_usd: Decimal
            let period: Period
        }
        struct Legacy: Decodable {
            struct Limit: Decodable { let remaining_percent: Double; let resets_at: String }
            let session, weekly: Limit
        }
        enum Included: Decodable {
            case credits(Credits), legacy(Legacy)

            private enum CodingKeys: CodingKey { case session }

            init(from decoder: any Decoder) throws {
                self = try decoder.container(keyedBy: CodingKeys.self).contains(.session) ? .legacy(Legacy(from: decoder)) : .credits(Credits(from: decoder))
            }
        }
        struct Purchased: Decodable { let balance_usd: Decimal }
        let included: Included
        let purchased: Purchased
    }

    func parse(_ data: Data, now: Date) throws -> ProviderSnapshot {
        let response = try QuotaJSON.decode(Response.self, from: data, what: LocalizedMessage("provider.payload.balance", ["provider": "Ollama Cloud"]))
        var snapshot = ProviderSnapshot(fetchedAt: now)
        switch response.included {
        case let .credits(credits):
            let from = QuotaDates.iso(credits.period.from), until = QuotaDates.iso(credits.period.until)
            // 没有套餐额度的账号，额度是 0，不画环。
            if credits.allowance_usd > 0 {
                let left = NSDecimalNumber(decimal: credits.balance_usd / credits.allowance_usd).doubleValue
                snapshot.windows = [QuotaWindow(id: "monthly", label: LocalizedMessage("window.monthly"), usedPercent: (1 - left) * 100, resetsAt: until,
                                                duration: from.flatMap { until?.timeIntervalSince($0) })]
                snapshot.quotaBalances = [.init(kind: .included, unit: "USD", value: credits.balance_usd, resetsAt: until)]
                snapshot.balances.append(Balance(label: LocalizedMessage("provider.ollama.included"), value: .verbatim(usd(credits.balance_usd)),
                                                 detail: LocalizedMessage("provider.ollama.allowance", ["amount": usd(credits.allowance_usd)])))
            }
        case let .legacy(legacy):
            // 接口文档没写长度；官方定价页对旧套餐写的是：session 每 5 小时重置，每周额度每 7 天重置。
            snapshot.windows = [
                QuotaWindow(id: "5h", label: LocalizedMessage("window.fiveHour"), usedPercent: 100 - legacy.session.remaining_percent,
                            resetsAt: QuotaDates.iso(legacy.session.resets_at), duration: 5 * 3600),
                QuotaWindow(id: "weekly", label: LocalizedMessage("window.weekly"), usedPercent: 100 - legacy.weekly.remaining_percent,
                            resetsAt: QuotaDates.iso(legacy.weekly.resets_at), duration: 7 * 86400),
            ]
        }
        let purchased = response.purchased.balance_usd
        snapshot.balances.append(Balance(label: LocalizedMessage("provider.ollama.purchased"), value: .verbatim(usd(purchased)), detail: nil))
        snapshot.quotaBalances?.append(.init(kind: .toppedUp, unit: "USD", value: purchased))
        snapshot.balanceAmounts = [BalanceAmount(currency: "USD", kind: .toppedUp, value: purchased)]
        return snapshot
    }

    private func usd(_ value: Decimal) -> String { MoneyFormat.amount(value, currency: "USD") }
}
