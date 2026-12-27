import Foundation

/// MiniMax M Plan：用户填 M Plan 专用 API key，请求 `/v1/token_plan/remains`。
/// 旧端点 coding_plan/remains 对新套餐的 key 全返回 0，不要用。
struct MiniMaxProvider: QuotaProvider {
    let descriptor = ProviderDescriptor(
        id: "minimax",
        name: "MiniMax",
        brandID: "minimax",
        kind: .subscription,
        category: .chinaPlan,
        summary: LocalizedMessage("provider.minimax.summary"),
        access: .apiKey(fieldLabel: LocalizedMessage("provider.minimax.keyLabel"), placeholder: "eyJ…",
                        helpURL: URL(string: "https://platform.minimaxi.com/user-center/payment/token-plan")),
        regions: [
            RegionOption(id: "china", name: LocalizedMessage("provider.regionChina", ["host": "minimaxi.com"]), host: "api.minimaxi.com"),
            RegionOption(id: "international", name: LocalizedMessage("provider.regionInternational", ["host": "minimax.io"]), host: "api.minimax.io"),
        ],
        options: [],
        toolCandidates: [],
        keywords: ["稀宇"] // i18n:allow
    )

    func fetch(_ context: ProviderContext) async throws -> ProviderSnapshot {
        let key = try context.requireKey("MiniMax")
        let region = descriptor.region(context.source.regionID)!, host = region.host
        let result = try await HTTP.get(URL(string: "https://\(host)/v1/token_plan/remains")!, headers: [
            "Authorization": "Bearer \(key)",
            "Accept": "application/json",
        ])
        let data = try HTTP.requireOK(result, authHint: LocalizedMessage("provider.minimax.keyRejected"))
        var snapshot = try parse(data, now: Date())
        snapshot.accountKey = context.accountKey(key, site: region.id)
        return snapshot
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
        let response = try QuotaJSON.decode(Response.self, from: data, what: LocalizedMessage("provider.payload.quota", ["provider": "MiniMax"]))
        if let code = response.base_resp?.status_code, code != 0 {
            throw ProviderError.vendor(LocalizedMessage("error.vendorReply", [
                "provider": "MiniMax",
                "reason": response.base_resp?.status_msg.map(LocalizedMessage.verbatim) ?? LocalizedMessage("provider.minimax.statusCode", ["code": code]),
            ]))
        }
        var snapshot = ProviderSnapshot(fetchedAt: now)
        for model in response.model_remains ?? [] {
            // 这个名字是窗口 id 的一部分，历史记录按它查，不能跟着语言变。
            let name = model.model_name ?? "模型" // i18n:allow
            let title = model.model_name.map(LocalizedMessage.verbatim) ?? LocalizedMessage("provider.minimax.modelName")
            let intervalEnd = QuotaDates.epochMillis(model.end_time?.value)
            let intervalLength = span(model.start_time, model.end_time) ?? 5 * 3600
            if let remaining = model.current_interval_remaining_percent?.value {
                snapshot.windows.append(QuotaWindow(id: "\(name)-5h", label: WindowNaming.label(forDuration: intervalLength, name: title), usedPercent: 100 - remaining,
                                                    resetsAt: intervalEnd, duration: intervalLength))
            } else if let total = model.current_interval_total_count?.value, total > 0,
                      let left = model.current_interval_usage_count?.value {
                // 旧版计数：名字叫 usage_count，实际是“剩余”次数。
                let clamped = min(max(left, 0), total)
                snapshot.windows.append(QuotaWindow(id: "\(name)-5h", label: WindowNaming.label(forDuration: intervalLength, name: title), usedPercent: (total - clamped) / total * 100,
                                                    resetsAt: intervalEnd, duration: intervalLength))
            }
            if let weekly = model.current_weekly_remaining_percent?.value {
                snapshot.windows.append(QuotaWindow(id: "\(name)-weekly", label: LocalizedMessage("window.scoped.weekly", ["name": title]), usedPercent: 100 - weekly,
                                                    resetsAt: QuotaDates.epochMillis(model.weekly_end_time?.value),
                                                    duration: span(model.weekly_start_time, model.weekly_end_time) ?? 7 * 86400))
            }
        }
        if snapshot.windows.isEmpty {
            throw ProviderError.responseChanged(LocalizedMessage("provider.minimax.noModels"))
        }
        return snapshot
    }

    private func span(_ start: FlexNumber?, _ end: FlexNumber?) -> TimeInterval? {
        guard let s = start?.value, let e = end?.value, e > s, s > 0 else { return nil }
        return (e - s) / 1000
    }
}
