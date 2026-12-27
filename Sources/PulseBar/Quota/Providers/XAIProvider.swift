import Foundation

/// xAI API：预付余额，用管理 key（management key）查，普通的推理 key 不行。
/// 文档：https://docs.x.ai/developers/rest-api-reference/management/billing 、 /management/auth
struct XAIProvider: QuotaProvider {
    let descriptor = ProviderDescriptor(
        id: "xai",
        name: "xAI API",
        brandID: "xai",
        kind: .balance,
        category: .modelAPI,
        summary: LocalizedMessage("provider.xai.summary"),
        access: .apiKey(fieldLabel: LocalizedMessage("provider.xai.keyLabel"), placeholder: "",
                        helpURL: URL(string: "https://docs.x.ai/developers/management-api-guide")),
        regions: [],
        options: [],
        toolCandidates: [],
        apiHost: "management-api.x.ai",
        keywords: ["Grok API"]
    )

    func fetch(_ context: ProviderContext) async throws -> ProviderSnapshot {
        let key = try context.requireKey("xAI")
        @Sendable func get(_ path: String) async throws -> Data {
            try HTTP.requireOK(await HTTP.get(URL(string: "https://management-api.x.ai/\(path)")!, headers: ["Authorization": "Bearer \(key)", "Accept": "application/json"]),
                               authHint: LocalizedMessage("provider.xai.keyRejected"))
        }
        let team = try parseTeam(await get("auth/management-keys/validation")), billing = "v1/billing/teams/\(team)"
        async let balance = get("\(billing)/prepaid/balance"), invoice = get("\(billing)/postpaid/invoice/preview")
        var snapshot = try parse(balance: await balance, invoice: await invoice, now: Date())
        snapshot.accountKey = context.accountKey(team)
        return snapshot
    }

    struct Key: Decodable { let scope: String; let scopeId: UUID }

    /// 管理 key 属于哪个团队；账单只能按团队查。
    func parseTeam(_ data: Data) throws -> String {
        let key = try QuotaJSON.decode(Key.self, from: data, what: LocalizedMessage("provider.payload.login", ["provider": "xAI"]))
        guard key.scope == "SCOPE_TEAM" else { throw ProviderError.vendor(LocalizedMessage("provider.xai.organizationKey")) }
        return key.scopeId.uuidString.lowercased()
    }

    /// 美分，写成字符串。
    struct Cents: Decodable { let val: FlexNumber }
    struct Prepaid: Decodable {
        /// 符号是反的：充值为负，花费为正，`-1000` 是还剩 $10。
        let total: Cents
    }
    struct Invoice: Decodable {
        struct Core: Decodable {
            /// 本月从预付余额里花掉、还没入账的，也是负数。
            let prepaidCreditsUsed: Cents
            /// 预付余额之外、月底另外付的，正数。
            let amountAfterVat: FlexNumber
        }
        let coreInvoice: Core
    }

    /// 花费月底才从 `total` 里扣，月中要减掉这个月已经花的。
    func parse(balance: Data, invoice: Data, now: Date) throws -> ProviderSnapshot {
        let what = LocalizedMessage("provider.payload.balance", ["provider": "xAI"])
        let booked = try -QuotaJSON.decode(Prepaid.self, from: balance, what: what).total.val.value
        let core = try QuotaJSON.decode(Invoice.self, from: invoice, what: what).coreInvoice
        let used = -core.prepaidCreditsUsed.val.value, left = booked - used, owed = core.amountAfterVat.value
        func usd(_ cents: Double) -> String { MoneyFormat.amount(Decimal(cents) / 100, currency: "USD") }
        var snapshot = ProviderSnapshot(fetchedAt: now, balanceAmounts: [BalanceAmount(currency: "USD", kind: .toppedUp, value: left / 100)])
        snapshot.balances = [Balance(label: LocalizedMessage("provider.xai.prepaid"), value: .verbatim(usd(left)),
                                     detail: LocalizedMessage("provider.xai.booked", ["booked": usd(booked), "used": usd(used)]))]
        if owed > 0 {
            snapshot.balances.append(Balance(label: LocalizedMessage("provider.xai.invoice"), value: .verbatim(usd(owed)), detail: LocalizedMessage("provider.xai.invoiceDetail")))
        }
        return snapshot
    }
}
