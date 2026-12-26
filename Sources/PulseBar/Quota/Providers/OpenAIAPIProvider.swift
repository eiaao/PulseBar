import Foundation

/// OpenAI API：整个组织本月的花费。官方接口没有余额，也没有上限。
/// 文档：https://developers.openai.com/api/reference/resources/admin/subresources/organization/subresources/usage/methods/costs/index.md
struct OpenAIAPIProvider: QuotaProvider {
    let descriptor = ProviderDescriptor(
        id: "openaiapi",
        name: "OpenAI API",
        brandID: "codex",
        kind: .spending,
        summary: LocalizedMessage("provider.openaiapi.summary"),
        access: .apiKey(fieldLabel: LocalizedMessage("provider.spending.keyLabel", ["provider": "OpenAI"]), placeholder: "sk-admin-…",
                        helpURL: URL(string: "https://platform.openai.com/settings/organization/admin-keys")),
        regions: [],
        options: [],
        toolCandidates: [],
        apiHost: "api.openai.com",
        keyNote: LocalizedMessage("provider.openaiapi.keyNote"),
        keywords: [],
        // 花费按天汇总，不用查得太勤。
        suggestedRefreshMinutes: 15
    )

    func fetch(_ context: ProviderContext) async throws -> ProviderSnapshot {
        let key = try context.requireKey("OpenAI API"), now = Date()
        var pages: [Page] = [], cursor: String?
        repeat {
            var url = URL(string: "https://api.openai.com/v1/organization/costs")!
            url.append(queryItems: [
                URLQueryItem(name: "start_time", value: String(Int(QuotaDates.utcMonthStart(now).timeIntervalSince1970))),
                URLQueryItem(name: "bucket_width", value: "1d"), URLQueryItem(name: "limit", value: "31"),
            ] + (cursor.map { [URLQueryItem(name: "page", value: $0)] } ?? []))
            let result = try await HTTP.get(url, headers: ["Authorization": "Bearer \(key)", "Accept": "application/json"])
            pages.append(try parsePage(HTTP.requireOK(result, authHint: LocalizedMessage("provider.spending.keyRejected", ["provider": "OpenAI"]))))
            cursor = pages.last!.next_page
        } while cursor != nil
        var snapshot = snapshot(pages, now: Date())
        snapshot.accountKey = context.accountKey(key)
        return snapshot
    }

    struct Page: Decodable {
        struct Bucket: Decodable {
            struct Row: Decodable {
                /// 单位是美元，不是美分。
                struct Amount: Decodable { let value: FlexNumber }
                let amount: Amount
            }
            let results: [Row]
        }
        let data: [Bucket]
        /// 最后一页是 null。
        let next_page: String?
    }

    func parsePage(_ data: Data) throws -> Page {
        try QuotaJSON.decode(Page.self, from: data, what: LocalizedMessage("provider.payload.usage", ["provider": "OpenAI API"]))
    }

    func snapshot(_ pages: [Page], now: Date) -> ProviderSnapshot {
        let dollars = pages.flatMap(\.data).flatMap(\.results).reduce(0) { $0 + $1.amount.value.value }
        return ProviderSnapshot(balances: [.spentThisMonth(dollars: dollars)], fetchedAt: now)
    }
}

extension Balance {
    static func spentThisMonth(dollars: Double) -> Balance {
        Balance(label: LocalizedMessage("provider.spending.thisMonth"), value: .verbatim(MoneyFormat.amount(Decimal(dollars), currency: "USD")), detail: LocalizedMessage("provider.spending.utcMonth"))
    }
}
