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
        // 列表顺序不固定，空币种可能排第一：按币种代码排序后取第一个有钱的，都没钱就取第一个。
        let sorted = response.balance_infos.sorted { $0.currency < $1.currency }
        guard let pick = sorted.first(where: { (Decimal(string: $0.total_balance) ?? 0) > 0 }) ?? sorted.first else {
            throw ProviderError.responseChanged(LocalizedMessage("provider.deepseek.noBalance"))
        }
        func number(_ raw: String) throws -> Decimal {
            guard let value = Decimal(string: raw) else {
                throw ProviderError.responseChanged(LocalizedMessage("provider.deepseek.notNumber", ["value": raw]))
            }
            return value
        }
        func amount(_ raw: String?) throws -> String? { try raw.map { MoneyFormat.amount(try number($0), currency: pick.currency) } }
        let detail: LocalizedMessage? = switch (try amount(pick.topped_up_balance), try amount(pick.granted_balance)) {
        case let (toppedUp?, granted?): LocalizedMessage("provider.deepseek.toppedUpAndGranted", ["toppedUp": toppedUp, "granted": granted])
        case let (toppedUp?, nil): LocalizedMessage("provider.deepseek.toppedUp", ["amount": toppedUp])
        case let (nil, granted?): LocalizedMessage("provider.deepseek.granted", ["amount": granted])
        case (nil, nil): nil
        }
        var snapshot = ProviderSnapshot(fetchedAt: now)
        snapshot.balances = [Balance(label: LocalizedMessage("provider.deepseek.balance"),
                                     value: .verbatim(MoneyFormat.amount(try number(pick.total_balance), currency: pick.currency)), detail: detail)]
        // 充值和赠送分开记；接口没拆开时只记总额。
        snapshot.balanceAmounts = try sorted.flatMap { info -> [BalanceAmount] in
            func entry(_ kind: BalanceAmount.Kind, _ raw: String) throws -> BalanceAmount {
                BalanceAmount(currency: info.currency, kind: kind, value: NSDecimalNumber(decimal: try number(raw)).doubleValue)
            }
            guard let toppedUp = info.topped_up_balance, let granted = info.granted_balance else { return [try entry(.total, info.total_balance)] }
            return [try entry(.toppedUp, toppedUp), try entry(.granted, granted)]
        }
        if response.is_available == false {
            snapshot.notes.append(LocalizedMessage("provider.deepseek.unavailable"))
        }
        return snapshot
    }
}
