import Foundation

/// Kimi 开放平台：按量付费的余额，和 Kimi Code 套餐（`KimiProvider`）是两种 key。官方公开接口 `GET /v1/users/me/balance`。
/// 文档：https://platform.kimi.com/docs/api/balance 、https://platform.kimi.ai/docs/api/balance
struct MoonshotProvider: QuotaProvider {
    let descriptor = ProviderDescriptor(
        id: "moonshot",
        name: "Kimi Open Platform",
        brandID: "moonshot",
        kind: .balance,
        summary: LocalizedMessage("provider.moonshot.summary"),
        access: .apiKey(fieldLabel: LocalizedMessage("provider.moonshot.keyLabel"), placeholder: "sk-…",
                        helpURL: URL(string: "https://platform.kimi.com/console/api-keys")),
        // 两个站的账号、key 和余额互不相通。
        regions: [
            RegionOption(id: "china", name: LocalizedMessage("provider.kimi.regionChina", ["host": "platform.kimi.com"]), host: "api.moonshot.cn"),
            RegionOption(id: "international", name: LocalizedMessage("provider.regionInternational", ["host": "platform.kimi.ai"]), host: "api.moonshot.ai"),
        ],
        options: [],
        toolCandidates: [],
        keywords: ["Moonshot", "月之暗面", "Kimi 开放平台"] // i18n:allow
    )

    func fetch(_ context: ProviderContext) async throws -> ProviderSnapshot {
        let key = try context.requireKey("Kimi Open Platform")
        let region = descriptor.region(context.source.regionID)!
        let result = try await HTTP.get(URL(string: "https://\(region.host)/v1/users/me/balance")!, headers: [
            "Authorization": "Bearer \(key)",
            "Accept": "application/json",
        ])
        let data = try HTTP.requireOK(result, authHint: LocalizedMessage("provider.moonshot.keyRejected"))
        var snapshot = try parse(data, regionID: region.id, now: Date())
        snapshot.accountKey = context.accountKey(key, site: region.id)
        return snapshot
    }

    struct Response: Decodable {
        /// 可用余额 = 现金 + 代金券。现金欠费时是负数，这时可用余额等于代金券。
        struct Wallet: Decodable { let available_balance, voucher_balance, cash_balance: Double }
        let code: Int
        let data: Wallet?
    }

    /// 返回里没有币种，按站点定。
    func parse(_ data: Data, regionID: String, now: Date) throws -> ProviderSnapshot {
        let response = try QuotaJSON.decode(Response.self, from: data, what: LocalizedMessage("provider.payload.balance", ["provider": "Kimi Open Platform"]))
        guard response.code == 0, let wallet = response.data else {
            throw ProviderError.vendor(LocalizedMessage("error.vendorReply", [
                "provider": "Kimi Open Platform", "reason": LocalizedMessage("provider.minimax.statusCode", ["code": response.code]),
            ]))
        }
        let currency = regionID == "china" ? "CNY" : "USD"
        func amount(_ value: Double) -> String { MoneyFormat.amount(Decimal(value), currency: currency) }
        return ProviderSnapshot(
            balances: [Balance(label: LocalizedMessage("provider.mimo.available"), value: .verbatim(amount(wallet.available_balance)),
                               detail: LocalizedMessage("provider.moonshot.cashAndVoucher", ["cash": amount(wallet.cash_balance), "voucher": amount(wallet.voucher_balance)]))],
            notes: wallet.available_balance > 0 ? [] : [LocalizedMessage("provider.moonshot.unavailable")],
            fetchedAt: now,
            balanceAmounts: [BalanceAmount(currency: currency, kind: .toppedUp, value: wallet.cash_balance),
                             BalanceAmount(currency: currency, kind: .granted, value: wallet.voucher_balance)]
        )
    }
}
