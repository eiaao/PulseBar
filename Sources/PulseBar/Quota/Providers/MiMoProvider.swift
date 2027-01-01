import Foundation

/// 小米 MiMo：`tp-`、`ttp-` 开头的 key 查 Token Plan 套餐额度，其余的（`sk-`）查按量付费余额。
/// 文档：https://mimo.mi.com/docs/en-US/api/asset/credits-get 、 /balance-get
struct MiMoProvider: QuotaProvider {
    let descriptor = ProviderDescriptor(
        id: "mimo",
        name: "Xiaomi MiMo",
        brandID: "mimo",
        kind: .subscription,
        category: .chinaPlan,
        summary: LocalizedMessage("provider.mimo.summary"),
        access: .apiKey(fieldLabel: LocalizedMessage("provider.mimo.keyLabel"), placeholder: "tp-… / sk-…",
                        helpURL: URL(string: "https://mimo.mi.com/platform/console/plan-manage")),
        regions: [
            RegionOption(id: "china", name: LocalizedMessage("provider.regionChina", ["host": "token-plan-cn"]), host: "token-plan-cn.xiaomimimo.com"),
            RegionOption(id: "singapore", name: LocalizedMessage("provider.mimo.regionSingapore", ["host": "token-plan-sgp"]), host: "token-plan-sgp.xiaomimimo.com"),
            RegionOption(id: "europe", name: LocalizedMessage("provider.mimo.regionEurope", ["host": "token-plan-ams"]), host: "token-plan-ams.xiaomimimo.com"),
        ],
        options: [],
        toolCandidates: [],
        // 套餐 key 发到所选站点，按量付费的 key 发到 api.xiaomimimo.com：写两者共同的域名。
        apiHost: "xiaomimimo.com",
        keywords: ["小米"], // i18n:allow
        marksMeasured: true
    )

    func fetch(_ context: ProviderContext) async throws -> ProviderSnapshot {
        let key = try context.requireKey("Xiaomi MiMo")
        let headers = ["Authorization": "Bearer \(key)", "Accept": "application/json"]
        var snapshot: ProviderSnapshot
        if key.hasPrefix("tp-") || key.hasPrefix("ttp-") {
            let region = descriptor.region(context.source.regionID)!
            let result = try await HTTP.get(URL(string: "https://\(region.host)/v1/platform/token_plan")!, headers: headers)
            snapshot = try parsePlan(HTTP.requireOK(result, authHint: LocalizedMessage("provider.keyRejectedCheckRegion", ["provider": "Xiaomi MiMo"])), now: Date())
            snapshot.accountKey = context.accountKey(key, site: region.id)
        } else {
            let result = try await HTTP.get(URL(string: "https://api.xiaomimimo.com/v1/platform/balance")!, headers: headers)
            snapshot = try parseBalance(HTTP.requireOK(result, authHint: LocalizedMessage("provider.keyRejected", ["provider": "Xiaomi MiMo"])), now: Date())
            snapshot.accountKey = context.accountKey(key)
        }
        return snapshot
    }

    struct Plan: Decodable {
        struct Period: Decodable { let start_at, end_at: String }
        struct Quota: Decodable { let total_credits, used_credits: Double; let remaining_credits: Decimal? }
        let plan_code: String
        let period: Period
        let quota: Quota
        let auto_renew: Bool
    }

    func parsePlan(_ data: Data, now: Date) throws -> ProviderSnapshot {
        let what = LocalizedMessage("provider.payload.quota", ["provider": "Xiaomi MiMo"])
        let plan = try QuotaJSON.decode(Plan.self, from: data, what: what)
        guard let start = Self.utc.date(from: plan.period.start_at), let end = Self.utc.date(from: plan.period.end_at) else {
            throw ProviderError.responseChanged(LocalizedMessage("error.payload", ["what": what, "problem": LocalizedMessage("error.decode.corrupted", ["field": "period"])]))
        }
        let total = plan.quota.total_credits
        let credits = plan.quota.remaining_credits.map { [QuotaBalance(kind: .included, unit: "credits", value: $0, resetsAt: end)] }
        return ProviderSnapshot(plan: plan.plan_code.capitalized, windows: [
            QuotaWindow(id: "plan", label: LocalizedMessage("window.plan"), usedPercent: total > 0 ? plan.quota.used_credits / total * 100 : 100,
                        resetsAt: end, duration: end.timeIntervalSince(start), measured: total > 0),
        ], notes: plan.auto_renew ? [] : [LocalizedMessage("provider.mimo.noAutoRenew")], fetchedAt: now, quotaBalances: credits)
    }

    /// 文档写明是 UTC。
    private static let utc: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    struct Wallet: Decodable {
        /// 金额是两位小数的字符串。
        struct Info: Decodable { let currency: String; let cash_balance, gift_balance, frozen_balance, credit_available, total_available: FlexDecimal }
        let is_available: Bool
        let balance_infos: [Info]
    }

    func parseBalance(_ data: Data, now: Date) throws -> ProviderSnapshot {
        let wallet = try QuotaJSON.decode(Wallet.self, from: data, what: LocalizedMessage("provider.payload.balance", ["provider": "Xiaomi MiMo"]))
        var snapshot = ProviderSnapshot(fetchedAt: now, balanceAmounts: [], quotaBalances: [])
        for info in wallet.balance_infos {
            func amount(_ number: FlexDecimal) -> String { MoneyFormat.amount(number.value, currency: info.currency) }
            // 官方的总额加回了冻结部分，能用的要减掉它。
            let available = info.total_available.value - info.frozen_balance.value
            snapshot.quotaBalances?.append(.init(kind: .total, unit: info.currency, value: available))
            snapshot.balances.append(Balance(label: LocalizedMessage("provider.mimo.available"), value: .verbatim(MoneyFormat.amount(available, currency: info.currency)),
                                             detail: LocalizedMessage("provider.mimo.cashAndGift", ["cash": amount(info.cash_balance), "gift": amount(info.gift_balance)])))
            // 授信和现金记在一起：只花授信额度也算花费。冻结不算花费，所以这里不减。
            snapshot.balanceAmounts! += [BalanceAmount(currency: info.currency, kind: .toppedUp, value: info.cash_balance.value + info.credit_available.value),
                                         BalanceAmount(currency: info.currency, kind: .granted, value: info.gift_balance.value)]
            // 可用余额还受这两项影响，不写明就和上面两笔对不上。
            if info.credit_available.value > 0 { snapshot.notes.append(LocalizedMessage("provider.mimo.credit", ["amount": amount(info.credit_available)])) }
            if info.frozen_balance.value > 0 { snapshot.notes.append(LocalizedMessage("provider.mimo.frozen", ["amount": amount(info.frozen_balance)])) }
        }
        if !wallet.is_available { snapshot.notes.append(LocalizedMessage("provider.mimo.unavailable")) }
        return snapshot
    }
}
