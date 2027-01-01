import Foundation

/// 阶跃星辰 Step Plan：官方用量接口，按月发放的套餐额度和另购的加油包各是一个额度桶，用完或到期就没有了，不会重置。
/// 文档：https://platform.stepfun.com/docs/zh/step-plan/usage.md 。只写了国内地址。
struct StepFunProvider: QuotaProvider {
    let descriptor = ProviderDescriptor(
        id: "stepfun",
        name: "StepFun",
        brandID: "stepfun",
        kind: .subscription,
        category: .chinaPlan,
        summary: LocalizedMessage("provider.stepfun.summary"),
        access: .apiKey(fieldLabel: .verbatim("Step API key"), placeholder: "",
                        helpURL: URL(string: "https://platform.stepfun.com/interface-key")),
        regions: [],
        options: [],
        toolCandidates: [],
        apiHost: "api.stepfun.com",
        keywords: ["阶跃星辰", "Step Plan"], // i18n:allow
        needsExpiry: { _ in true }
    )

    func fetch(_ context: ProviderContext) async throws -> ProviderSnapshot {
        let key = try context.requireKey("StepFun")
        let result = try await HTTP.get(URL(string: "https://api.stepfun.com/step_plan/v1/usage")!, headers: [
            "Authorization": "Bearer \(key)",
            "Accept": "application/json",
        ])
        var (snapshot, account) = try parse(HTTP.requireOK(result, authHint: LocalizedMessage("provider.keyRejected", ["provider": "StepFun"])), now: Date())
        snapshot.accountKey = context.accountKey(account)
        return snapshot
    }

    struct Response: Decodable {
        struct Account: Decodable { let id: String }
        struct Plan: Decodable {
            struct Subscription: Decodable { let expires_at_ms: Double }
            let name: String?
            let subscription: Subscription?
        }
        struct Quota: Decodable {
            /// 官方没写里面有什么，只看有没有。
            struct Window: Decodable {}
            struct Bucket: Decodable {
                let type: String
                /// 单位是 Credit，整数字符串。
                let total, remaining: FlexDecimal
                let used_percent: Double
                /// 不重置时是 null。
                let resets_at_ms: Double?
                let expires_at_ms: Double
            }
            let state: String
            let allowed: Bool?
            let reason: String?
            let windows: [Window]?
            let credit_buckets: [Bucket]?
        }
        let account: Account
        let plan: Plan
        let quota: Quota
    }

    func parse(_ data: Data, now: Date) throws -> (ProviderSnapshot, account: String) {
        let response = try QuotaJSON.decode(Response.self, from: data, what: LocalizedMessage("provider.payload.usage", ["provider": "StepFun"]))
        let quota = response.quota
        guard quota.state == "known" else { throw ProviderError.vendor(LocalizedMessage("provider.stepfun.unknownState", ["state": quota.state])) }
        // 官方先扣先到期的，也按这个顺序列。
        let buckets = (quota.credit_buckets ?? []).sorted { $0.expires_at_ms < $1.expires_at_ms }
        let hasWindows = quota.windows?.isEmpty == false
        if buckets.isEmpty { throw ProviderError.vendor(LocalizedMessage(hasWindows ? "provider.stepfun.windowsUnsupported" : "provider.stepfun.noPlan")) }

        var snapshot = ProviderSnapshot(plan: response.plan.name.map(Self.shortName), fetchedAt: now)
        snapshot.quotaBalances = []
        var seen: [String: Int] = [:]
        for bucket in buckets {
            // 加油包可以买几个，同类的从第二个起加序号。
            let number = seen[bucket.type, default: 0] + 1
            seen[bucket.type] = number
            let name = bucket.type == "subscription" ? LocalizedMessage("window.plan") : LocalizedMessage("provider.stepfun.otherBucket", ["type": bucket.type])
            let label = number == 1 ? name : LocalizedMessage("provider.stepfun.numbered", ["name": name, "number": number])
            let expiresAt = Date(timeIntervalSince1970: bucket.expires_at_ms / 1000)
            let reset = bucket.resets_at_ms.map { Date(timeIntervalSince1970: $0 / 1000) }
            snapshot.quotaBalances?.append(.init(kind: .total, unit: "credits", value: bucket.remaining.value, resetsAt: reset, expiresAt: expiresAt))
            snapshot.windows.append(QuotaWindow(id: number == 1 ? bucket.type : "\(bucket.type)-\(number)", label: label, usedPercent: bucket.used_percent,
                                                resetsAt: reset, duration: nil, expiresAt: expiresAt))
            snapshot.balances.append(Balance(label: label, value: .verbatim(Self.credits(bucket.remaining.value)),
                                             detail: LocalizedMessage("provider.stepfun.totalAndExpiry", ["total": Self.credits(bucket.total.value), "date": Self.beijing.string(from: expiresAt)])))
        }
        if quota.allowed == false { snapshot.notes.append(LocalizedMessage("provider.stepfun.blocked", ["reason": quota.reason ?? "—"])) }
        if hasWindows { snapshot.notes.append(LocalizedMessage("provider.stepfun.windowsUnsupported")) }
        // 季付、年付按月发额度：订阅比当月额度晚到期。
        if let end = response.plan.subscription?.expires_at_ms, !buckets.contains(where: { $0.type == "subscription" && $0.expires_at_ms == end }) {
            snapshot.notes.append(LocalizedMessage("provider.stepfun.subscriptionEnds", ["date": Self.beijing.string(from: Date(timeIntervalSince1970: end / 1000))]))
        }
        return (snapshot, response.account.id)
    }

    /// `Token-Plus-月付-官方原价` 太长，标签里只留付费方式之前的 `Token-Plus`。
    private static func shortName(_ name: String) -> String {
        let parts = name.split(separator: "-").prefix { $0.allSatisfy(\.isASCII) }
        return parts.isEmpty ? name : parts.joined(separator: "-")
    }

    /// 官方价格页用 M（百万）写 Credit。
    static func credits(_ value: Decimal) -> String {
        (value / 1_000_000).formatted(.number.precision(.fractionLength(0...2)).locale(Locale(identifier: "en_US"))) + "M"
    }

    /// 只有中国站，和控制台一样按北京时间写。
    private static let beijing: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()
}
