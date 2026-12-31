import Foundation

/// Command Code：5 小时、每周两个窗口，每月套餐 Credits，另购和赠送的 Credits。
/// 接口没写进公开文档，格式取自官方 npm 包 command-code 1.100.3；规则见 https://commandcode.ai/docs/resources/usage-limits
struct CommandCodeProvider: QuotaProvider {
    let descriptor = ProviderDescriptor(
        id: "commandcode",
        name: "Command Code",
        brandID: "commandcode",
        kind: .subscription,
        category: .codingTool,
        summary: LocalizedMessage("provider.commandcode.summary"),
        access: .apiKey(fieldLabel: .verbatim("Command Code API key"), placeholder: "user_…",
                        helpURL: URL(string: "https://commandcode.ai/studio")),
        regions: [],
        options: [],
        toolCandidates: [],
        apiHost: "api.commandcode.ai",
        keywords: []
    )

    func fetch(_ context: ProviderContext) async throws -> ProviderSnapshot {
        let key = try context.requireKey("Command Code")
        @Sendable func get(_ path: String, org: String? = nil) async throws -> Data {
            var url = URL(string: "https://api.commandcode.ai/v1/\(path)")!
            if let org { url.append(queryItems: [URLQueryItem(name: "orgId", value: org)]) }
            return try HTTP.requireOK(await HTTP.get(url, headers: ["Authorization": "Bearer \(key)", "Accept": "application/json"]),
                                      authHint: LocalizedMessage("provider.keyRejected", ["provider": "Command Code"]))
        }
        // 团队账号要带上组织编号，否则查到的是个人的。官方客户端也是先问这个。
        let org = try QuotaJSON.decode(Identity.self, from: await get("whoami"), what: LocalizedMessage("provider.payload.login", ["provider": "Command Code"])).org?.id
        async let credits = get("billing/credits", org: org), subscription = get("billing/subscriptions", org: org)
        var snapshot = try parse(credits: await credits, subscription: await subscription, now: Date())
        snapshot.accountKey = context.accountKey(key)
        return snapshot
    }

    struct Identity: Decodable {
        struct Organization: Decodable { let id: String }
        let org: Organization?
    }
    struct Usage: Decodable {
        struct Credits: Decodable {
            /// 每月套餐里剩下的，不是用掉的。
            let monthlyCredits: Decimal
            /// 套餐每月给多少；官方客户端没用这一项，只有第三方样例里有。
            let monthlyCreditsGranted: Decimal?
            let purchasedCredits, freeCredits: Decimal?
        }
        struct Limits: Decodable {
            struct Window: Decodable { let used, cap: Double; let resetAt: FlexNumber? }
            /// 没有订阅、只按量付费时是 false。
            let limited: Bool?
            let fiveHour, weekly: Window?
        }
        let credits: Credits
        let windowLimits: Limits?
    }
    struct Subscription: Decodable {
        struct Content: Decodable { let status: String; let currentPeriodEnd: String? }
        let data: Content?
    }

    func parse(credits: Data, subscription: Data, now: Date) throws -> ProviderSnapshot {
        let what = LocalizedMessage("provider.payload.usage", ["provider": "Command Code"])
        let usage = try QuotaJSON.decode(Usage.self, from: credits, what: what), plan = try QuotaJSON.decode(Subscription.self, from: subscription, what: what).data
        var snapshot = ProviderSnapshot(fetchedAt: now)
        if let limits = usage.windowLimits, limits.limited != false {
            for (id, label, window, duration) in [("5h", "window.fiveHour", limits.fiveHour, 5 * 3600.0), ("weekly", "window.weekly", limits.weekly, 7 * 86400)] {
                guard let window, window.cap > 0 else { continue }
                snapshot.windows.append(QuotaWindow(id: id, label: LocalizedMessage(label), usedPercent: window.used / window.cap * 100,
                                                    resetsAt: QuotaDates.epochMillis(window.resetAt?.value), duration: duration))
            }
        }
        let left = usage.credits.monthlyCredits
        let reset = QuotaDates.iso(plan?.currentPeriodEnd)
        if let granted = usage.credits.monthlyCreditsGranted, granted > 0 {
            snapshot.windows.append(QuotaWindow(id: "monthly", label: LocalizedMessage("window.monthly"), usedPercent: NSDecimalNumber(decimal: (1 - left / granted) * 100).doubleValue,
                                                resetsAt: reset, duration: nil))
        }
        if plan != nil { snapshot.balances.append(Balance(label: LocalizedMessage("provider.commandcode.monthly"), value: .verbatim("\(MoneyFormat.credits(left)) Credits"), detail: nil)) }
        let (purchased, free) = (usage.credits.purchasedCredits ?? 0, usage.credits.freeCredits ?? 0)
        snapshot.balances.append(Balance(label: LocalizedMessage("provider.commandcode.purchased"), value: .verbatim(Self.usd(purchased)), detail: nil))
        if free > 0 { snapshot.balances.append(Balance(label: LocalizedMessage("provider.commandcode.free"), value: .verbatim(Self.usd(free)), detail: nil)) }
        snapshot.balanceAmounts = [BalanceAmount(currency: "USD", kind: .toppedUp, value: purchased), BalanceAmount(currency: "USD", kind: .granted, value: free)]
        // 原来的花费统计缺值按 0 记，给脚本的余额只能用确实读到的值。
        var balances: [QuotaBalance] = []
        if plan != nil { balances.append(.init(kind: .included, unit: "credits", value: left, resetsAt: reset)) }
        if let paid = usage.credits.purchasedCredits { balances.append(.init(kind: .toppedUp, unit: "USD", value: paid)) }
        if let gift = usage.credits.freeCredits { balances.append(.init(kind: .granted, unit: "USD", value: gift)) }
        snapshot.quotaBalances = balances
        return snapshot
    }

    /// 另购和赠送的，官方客户端的 `/usage` 写成美元。套餐里的不能这样写：1 Credit 折成多少用量，随模型变化。
    private static func usd(_ value: Decimal) -> String { MoneyFormat.amount(value, currency: "USD") }
}
