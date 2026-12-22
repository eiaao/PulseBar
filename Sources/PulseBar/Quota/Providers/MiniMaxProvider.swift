import Foundation

/// MiniMax M Plan：用户填 M Plan 专用 API key，请求 `/v1/token_plan/remains`。
/// 旧端点 coding_plan/remains 对新套餐的 key 全返回 0，不要用。
struct MiniMaxProvider: QuotaProvider {
    let descriptor = ProviderDescriptor(
        id: "minimax",
        name: "MiniMax",
        brandID: "minimax",
        kind: .subscription,
        summary: "每个模型的 5 小时与每周额度",
        access: .apiKey(fieldLabel: "M Plan API key（不是按量付费的 key）", placeholder: "eyJ…",
                        helpURL: URL(string: "https://platform.minimaxi.com/user-center/payment/token-plan")),
        regions: [
            RegionOption(id: "china", name: "国内站 minimaxi.com", host: "api.minimaxi.com"),
            RegionOption(id: "international", name: "国际站 minimax.io", host: "api.minimax.io"),
        ],
        options: [],
        toolCandidates: []
    )

    func fetch(_ context: ProviderContext) async throws -> ProviderSnapshot {
        let key = try context.requireKey("MiniMax")
        let host = descriptor.region(context.source.regionID)!.host
        let result = try await HTTP.get(URL(string: "https://\(host)/v1/token_plan/remains")!, headers: [
            "Authorization": "Bearer \(key)",
            "Accept": "application/json",
        ])
        let data = try HTTP.requireOK(result, authHint: "MiniMax 拒绝了这个 API key：确认用的是 M Plan 的 key，站点是否选对")
        return try parse(data, now: context.now)
    }

    struct Response: Decodable {
        struct Base: Decodable { let status_code: Int?; let status_msg: String? }
        struct Model: Decodable {
            let model_name: String?
            let current_interval_total_count: FlexNumber?
            let current_interval_usage_count: FlexNumber?
            let current_interval_remaining_percent: FlexNumber?
            let current_weekly_remaining_percent: FlexNumber?
            let start_time: FlexNumber?
            let end_time: FlexNumber?
            let weekly_start_time: FlexNumber?
            let weekly_end_time: FlexNumber?
        }
        let base_resp: Base?
        let model_remains: [Model]?
    }

    func parse(_ data: Data, now: Date) throws -> ProviderSnapshot {
        let response = try QuotaJSON.decode(Response.self, from: data, what: "MiniMax 额度")
        if let code = response.base_resp?.status_code, code != 0 {
            throw ProviderError.vendor("MiniMax 返回错误：\(response.base_resp?.status_msg ?? "代码 \(code)")")
        }
        var snapshot = ProviderSnapshot(fetchedAt: now)
        for model in response.model_remains ?? [] {
            let name = model.model_name ?? "模型"
            let intervalEnd = QuotaDates.epochMillis(model.end_time?.value)
            let intervalLength = span(model.start_time, model.end_time) ?? 5 * 3600
            if let remaining = model.current_interval_remaining_percent?.value {
                snapshot.windows.append(QuotaWindow(id: "\(name)-5h", label: "\(name) 5 小时", usedPercent: 100 - remaining,
                                                    resetsAt: intervalEnd, duration: intervalLength))
            } else if let total = model.current_interval_total_count?.value, total > 0,
                      let left = model.current_interval_usage_count?.value {
                // 旧版计数：名字叫 usage_count，实际是“剩余”次数。
                let clamped = min(max(left, 0), total)
                snapshot.windows.append(QuotaWindow(id: "\(name)-5h", label: "\(name) 5 小时", usedPercent: (total - clamped) / total * 100,
                                                    resetsAt: intervalEnd, duration: intervalLength))
            }
            if let weekly = model.current_weekly_remaining_percent?.value {
                snapshot.windows.append(QuotaWindow(id: "\(name)-weekly", label: "\(name) 每周", usedPercent: 100 - weekly,
                                                    resetsAt: QuotaDates.epochMillis(model.weekly_end_time?.value),
                                                    duration: span(model.weekly_start_time, model.weekly_end_time) ?? 7 * 86400))
            }
        }
        if snapshot.windows.isEmpty {
            throw ProviderError.responseChanged("MiniMax 没有返回任何模型的额度")
        }
        return snapshot
    }

    private func span(_ start: FlexNumber?, _ end: FlexNumber?) -> TimeInterval? {
        guard let s = start?.value, let e = end?.value, e > s, s > 0 else { return nil }
        return (e - s) / 1000
    }
}
