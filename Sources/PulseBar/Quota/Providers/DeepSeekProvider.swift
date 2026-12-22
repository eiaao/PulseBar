import Foundation

/// DeepSeek：按量付费，没有订阅窗口，只有余额。官方公开接口 `GET /user/balance`。
/// 文档：https://api-docs.deepseek.com/api/get-user-balance/
struct DeepSeekProvider: QuotaProvider {
    let descriptor = ProviderDescriptor(
        id: "deepseek",
        name: "DeepSeek",
        brandID: "deepseek",
        kind: .balance,
        summary: "账户余额（充值 / 赠送）",
        access: .apiKey(fieldLabel: "DeepSeek API key", placeholder: "sk-…",
                        helpURL: URL(string: "https://platform.deepseek.com/api_keys")),
        regions: [],
        options: [],
        toolCandidates: []
    )

    func fetch(_ context: ProviderContext) async throws -> ProviderSnapshot {
        let key = try context.requireKey("DeepSeek")
        let result = try await HTTP.get(URL(string: "https://api.deepseek.com/user/balance")!, headers: [
            "Authorization": "Bearer \(key)",
            "Accept": "application/json",
        ])
        let data = try HTTP.requireOK(result, authHint: "DeepSeek 拒绝了这个 API key：新建的 key 可能要过一会儿才生效")
        return try parse(data, now: context.now)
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
        let response = try QuotaJSON.decode(Response.self, from: data, what: "DeepSeek 余额")
        // 列表顺序不固定，空币种可能排第一：按币种代码排序后取第一个有钱的，都没钱就取第一个。
        let sorted = response.balance_infos.sorted { $0.currency < $1.currency }
        guard let pick = sorted.first(where: { (Decimal(string: $0.total_balance) ?? 0) > 0 }) ?? sorted.first else {
            throw ProviderError.responseChanged("DeepSeek 没有返回任何币种的余额")
        }
        guard let total = Decimal(string: pick.total_balance) else {
            throw ProviderError.responseChanged("DeepSeek 余额不是数字：\(pick.total_balance)")
        }
        let parts = [("充值", pick.topped_up_balance), ("赠送", pick.granted_balance)].compactMap { label, raw in
            raw.flatMap { Decimal(string: $0) }.map { "\(label) \(MoneyFormat.amount($0, currency: pick.currency))" }
        }
        var snapshot = ProviderSnapshot(fetchedAt: now)
        snapshot.balances = [Balance(label: "余额", value: MoneyFormat.amount(total, currency: pick.currency),
                                     detail: parts.isEmpty ? nil : parts.joined(separator: " · "))]
        if response.is_available == false {
            snapshot.notes.append("DeepSeek 显示账户当前不可用（余额不足或被暂停）")
        }
        return snapshot
    }
}
