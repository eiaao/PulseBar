import Foundation

/// DeepSeek：按量付费，没有订阅窗口，只有余额。官方公开接口 `GET /user/balance`。
/// 文档：https://api-docs.deepseek.com/api/get-user-balance/
struct DeepSeekProvider: QuotaProvider {
    let descriptor = ProviderDescriptor(
        id: "deepseek",
        name: "DeepSeek",
        brandID: "deepseek",
        kind: .balance,
        category: .modelAPI,
        summary: LocalizedMessage("provider.deepseek.summary"),
        access: .apiKey(fieldLabel: .verbatim("DeepSeek API key"), placeholder: "sk-…",
                        helpURL: URL(string: "https://platform.deepseek.com/api_keys")),
        regions: [],
        options: [],
        toolCandidates: [],
        apiHost: "api.deepseek.com",
        keywords: ["深度求索"] // i18n:allow
    )

    func fetch(_ context: ProviderContext) async throws -> ProviderSnapshot {
        let key = try context.requireKey("DeepSeek")
        let result = try await HTTP.get(URL(string: "https://api.deepseek.com/user/balance")!, headers: [
            "Authorization": "Bearer \(key)",
            "Accept": "application/json",
        ])
        let data = try HTTP.requireOK(result, authHint: LocalizedMessage("provider.deepseek.keyRejected"))
        var snapshot = try parse(data, now: Date())
        snapshot.accountKey = context.accountKey(key)
        return snapshot
    }

    struct Response: Decodable {
        struct Info: Decodable {
            let currency: String
            let total_balance: String
            let granted_balance: String?
            let topped_up_balance: String?
        }
        let is_available: Bool?
        let balance_infos: [Info]
    }

    func parse(_ data: Data, now: Date) throws -> ProviderSnapshot {
        let response = try QuotaJSON.decode(Response.self, from: data, what: LocalizedMessage("provider.payload.balance", ["provider": "DeepSeek"]))
        func number(_ raw: String) throws -> Decimal {
            guard let value = FlexDecimal.parse(raw) else {
                throw ProviderError.responseChanged(LocalizedMessage("provider.deepseek.notNumber", ["value": raw]))
            }
            return value
        }
        // 列表顺序不固定，空币种可能排第一。选第一个有钱的，都没钱就取第一个。
        let sorted = try response.balance_infos.map { info in
            (currency: info.currency, total: try number(info.total_balance),
             toppedUp: try info.topped_up_balance.map(number), granted: try info.granted_balance.map(number))
        }.sorted { $0.currency < $1.currency }
        guard let pick = sorted.first(where: { $0.total > 0 }) ?? sorted.first else {
            throw ProviderError.responseChanged(LocalizedMessage("provider.deepseek.noBalance"))
        }
        func amount(_ value: Decimal?) -> String? { value.map { MoneyFormat.amount($0, currency: pick.currency) } }
        let detail: LocalizedMessage? = switch (amount(pick.toppedUp), amount(pick.granted)) {
        case let (toppedUp?, granted?): LocalizedMessage("provider.deepseek.toppedUpAndGranted", ["toppedUp": toppedUp, "granted": granted])
        case let (toppedUp?, nil): LocalizedMessage("provider.deepseek.toppedUp", ["amount": toppedUp])
        case let (nil, granted?): LocalizedMessage("provider.deepseek.granted", ["amount": granted])
        case (nil, nil): nil
        }
        var snapshot = ProviderSnapshot(fetchedAt: now)
        snapshot.balances = [Balance(label: LocalizedMessage("provider.deepseek.balance"),
                                     value: .verbatim(MoneyFormat.amount(pick.total, currency: pick.currency)), detail: detail)]
        // 导出保留每种货币的原始总额和已知分项。总额不能再和分项一起计入花费。
        snapshot.quotaBalances = sorted.flatMap { info -> [QuotaBalance] in
            var amounts = [QuotaBalance(kind: .total, unit: info.currency, value: info.total)]
            if let paid = info.toppedUp { amounts.append(.init(kind: .toppedUp, unit: info.currency, value: paid)) }
            if let grant = info.granted { amounts.append(.init(kind: .granted, unit: info.currency, value: grant)) }
            return amounts
        }
        // 充值和赠送分开记；接口没拆开时只记总额。
        snapshot.balanceAmounts = sorted.flatMap { info -> [BalanceAmount] in
            guard let toppedUp = info.toppedUp, let granted = info.granted else {
                return [.init(currency: info.currency, kind: .total, value: info.total)]
            }
            return [.init(currency: info.currency, kind: .toppedUp, value: toppedUp), .init(currency: info.currency, kind: .granted, value: granted)]
        }
        if response.is_available == false {
            snapshot.notes.append(LocalizedMessage("provider.deepseek.unavailable"))
        }
        return snapshot
    }
}
