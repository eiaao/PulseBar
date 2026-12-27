import Foundation

/// Claude API：整个组织本月的花费。官方接口没有余额，也没有上限。
/// 文档：https://platform.claude.com/docs/en/api/beta/organization/analytics/cost/list.md 、https://platform.claude.com/docs/en/manage-claude/usage-cost-analytics-api.md
struct ClaudeAPIProvider: QuotaProvider {
    let descriptor = ProviderDescriptor(
        id: "claudeapi",
        name: "Claude API",
        brandID: "claude",
        kind: .spending,
        category: .modelAPI,
        summary: LocalizedMessage("provider.claudeapi.summary"),
        access: .apiKey(fieldLabel: LocalizedMessage("provider.spending.keyLabel", ["provider": "Claude"]), placeholder: "sk-ant-admin…",
                        helpURL: URL(string: "https://platform.claude.com/settings/admin-keys")),
        regions: [],
        options: [],
        toolCandidates: [],
        apiHost: "api.anthropic.com",
        keyNote: LocalizedMessage("provider.claudeapi.keyNote"),
        keywords: ["Anthropic"],
        // 官方几个小时才更新一次。
        suggestedRefreshMinutes: 15
    )

    func fetch(_ context: ProviderContext) async throws -> ProviderSnapshot {
        let key = try context.requireKey("Claude API"), now = Date()
        var url = URL(string: "https://api.anthropic.com/v1/organizations/analytics/cost")!
        // 不写结束时间就是到现在；不分组、不分天，返回一行合计。
        url.append(queryItems: [URLQueryItem(name: "starting_at", value: QuotaDates.utcMonthStart(now).ISO8601Format())])
        let result = try await HTTP.get(url, headers: [
            "x-api-key": key,
            "anthropic-version": "2023-06-01",
            "anthropic-beta": "analytics-usage-cost-2026-08-24", // 文档写明测试期间必须带
            "Accept": "application/json",
        ])
        var snapshot = try parse(HTTP.requireOK(result, authHint: LocalizedMessage("provider.spending.keyRejected", ["provider": "Claude"])), month: now)
        snapshot.accountKey = context.accountKey(key)
        return snapshot
    }

    struct Response: Decodable {
        struct Row: Decodable {
            /// 单位是美分，带小数的字符串：`"41280.000000"` 是 $412.80。
            struct Cost: Decodable { let amount: FlexNumber }
            let cost: Cost
        }
        let data: [Row]
        /// 官方数据更新到什么时候；还没有本月的数据时是 null。
        let data_refreshed_at: String?
    }

    /// `month`：查的是哪个月，取发请求的时刻。
    func parse(_ data: Data, month: Date) throws -> ProviderSnapshot {
        let response = try QuotaJSON.decode(Response.self, from: data, what: LocalizedMessage("provider.payload.usage", ["provider": "Claude API"]))
        guard response.data_refreshed_at != nil else { throw ProviderError.vendor(LocalizedMessage("provider.claudeapi.notReady")) }
        let cents = response.data.reduce(0) { $0 + $1.cost.amount.value }
        return ProviderSnapshot(balances: [.spent(dollars: cents / 100, inUTCMonthOf: month)], notes: [LocalizedMessage("provider.claudeapi.delay")], fetchedAt: Date())
    }
}
