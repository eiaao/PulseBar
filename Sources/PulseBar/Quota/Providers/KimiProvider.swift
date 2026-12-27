import Foundation

/// Kimi For Coding：用户填 Kimi Code 的 API key，请求 `/coding/v1/usages`。
struct KimiProvider: QuotaProvider {
    let descriptor = ProviderDescriptor(
        id: "kimi",
        name: "Kimi",
        brandID: "kimi",
        kind: .subscription,
        category: .chinaPlan,
        summary: LocalizedMessage("provider.kimi.summary"),
        access: .apiKey(fieldLabel: .verbatim("Kimi Code API key"), placeholder: "sk-…",
                        helpURL: URL(string: "https://www.kimi.com/code/console")),
        regions: [
            RegionOption(id: "china", name: LocalizedMessage("provider.kimi.regionChina", ["host": "kimi.com"]), host: "api.kimi.com"),
            RegionOption(id: "international", name: LocalizedMessage("provider.regionInternational", ["host": "kimi.ai"]), host: "api.kimi.ai"),
        ],
        options: [],
        toolCandidates: [],
        keywords: ["Moonshot", "月之暗面"] // i18n:allow
    )

    /// 这三档按 limit 推断是每周套餐；其他套餐不确定周期，不编造窗口长度。
    private static let weeklyPlans: [Double: String] = [1024: "Andante", 2048: "Moderato", 7168: "Allegretto"]

    func fetch(_ context: ProviderContext) async throws -> ProviderSnapshot {
        let key = try context.requireKey("Kimi")
        let region = descriptor.region(context.source.regionID)!, host = region.host
        let result = try await HTTP.get(URL(string: "https://\(host)/coding/v1/usages")!, headers: [
            "Authorization": "Bearer \(key)",
            "Accept": "application/json",
        ])
        let data = try HTTP.requireOK(result, authHint: LocalizedMessage("provider.keyRejectedCheckRegion", ["provider": "Kimi"]))
        var snapshot = try parse(data, now: Date())
        snapshot.accountKey = context.accountKey(key, site: region.id)
        return snapshot
    }

    struct Response: Decodable {
        struct Detail: Decodable {
            let limit: FlexNumber?
            let used: FlexNumber?
            let remaining: FlexNumber?
            let resetTime: String?
        }
        struct Limit: Decodable {
            struct Window: Decodable { let duration: FlexNumber?; let timeUnit: String? }
            let window: Window?
            let detail: Detail?
        }
        let usage: Detail?
        let limits: [Limit]?
    }

    func parse(_ data: Data, now: Date) throws -> ProviderSnapshot {
        let response = try QuotaJSON.decode(Response.self, from: data, what: LocalizedMessage("provider.payload.usage", ["provider": "Kimi"]))
        var snapshot = ProviderSnapshot(fetchedAt: now)
        for limit in response.limits ?? [] {
            guard let detail = limit.detail, let used = usedPercent(detail) else { continue }
            let seconds = windowSeconds(limit.window)
            snapshot.windows.append(QuotaWindow(id: "limit-\(Int(seconds ?? 0))", label: WindowNaming.label(forDuration: seconds),
                                                usedPercent: used, resetsAt: QuotaDates.iso(detail.resetTime), duration: seconds))
        }
        if let plan = response.usage, let used = usedPercent(plan) {
            let weekly = plan.limit.flatMap { Self.weeklyPlans[$0.value] }
            snapshot.plan = weekly
            snapshot.windows.append(QuotaWindow(id: "plan", label: LocalizedMessage(weekly != nil ? "window.weekly" : "window.plan"), usedPercent: used,
                                                resetsAt: QuotaDates.iso(plan.resetTime), duration: weekly != nil ? 7 * 86400 : nil))
        }
        if snapshot.windows.isEmpty {
            throw ProviderError.responseChanged(LocalizedMessage("provider.kimi.noQuota"))
        }
        return snapshot
    }

    /// limit 为 0、或 used 和 remaining 都没有时，不算额度（不编造 100%）。
    private func usedPercent(_ d: Response.Detail) -> Double? {
        guard let limit = d.limit?.value, limit > 0 else { return nil }
        if let used = d.used?.value { return used / limit * 100 }
        if let remaining = d.remaining?.value { return (limit - remaining) / limit * 100 }
        return nil
    }

    private func windowSeconds(_ w: Response.Limit.Window?) -> TimeInterval? {
        guard let n = w?.duration?.value, n > 0 else { return nil }
        switch w?.timeUnit {
        case "TIME_UNIT_SECOND": return n
        case "TIME_UNIT_MINUTE": return n * 60
        case "TIME_UNIT_HOUR": return n * 3600
        case "TIME_UNIT_DAY": return n * 86400
        default: return nil
        }
    }
}
