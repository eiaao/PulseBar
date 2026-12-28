import Foundation

/// 一个订阅关联到的用量，按详情页的四个范围各合计一份；切换范围时直接取，不再读库。
struct LinkedUsage: Sendable {
    enum Range: String, CaseIterable, Identifiable {
        case today, sevenDays, thirtyDays, all

        var id: String { rawValue }
        @MainActor var title: String { t("usage.range.\(rawValue)") }

        /// 汇总里的哪些天算在内；`all` 是全部。
        fileprivate func contains(day: Int, of count: Int) -> Bool {
            switch self {
            case .today: day >= count - UsageRange.today.dayCount
            case .sevenDays: day >= count - UsageRange.sevenDays.dayCount
            case .thirtyDays: day >= count - UsageRange.thirtyDays.dayCount
            case .all: true
            }
        }
    }

    struct Model: Identifiable, Sendable {
        let name: String?
        var totals: UsageTotals
        var id: String { name ?? "" }
        @MainActor var title: String { name ?? t("usage.unknownModel") }
    }

    struct Period: Sendable {
        var totals = UsageTotals()
        /// 和用量页一样，费用高的在前，未定价的按 token 排在后面。几个来源里的同一模型合成一行。
        var models: [Model] = []
        /// 用量来自哪些工具，token 多的在前。
        var sources: [String] = []
    }

    private(set) var periods: [Range: Period] = [:]
    /// 最早一条用量的时间；一条都没有时为 nil。
    let since: Date?

    /// `recent` 是“每日变化”用的那份汇总里属于这个订阅的部分，天数从 `days` 的第一天数起；`earlier` 是更早的。
    /// 今天、7 天、30 天只从前者合计，所以和每日图总是一致。
    init(days: [Date], recent: [UsageSummary.Key: UsageTotals], earlier: [UsageSummary.Key: UsageTotals], earliest: Date?) {
        since = earliest ?? recent.keys.map(\.day).min().map { days[$0] }
        for range in Range.allCases {
            var period = Period(), models: [String?: UsageTotals] = [:], sources: [UsageSource: Int] = [:]
            func add(_ key: UsageSummary.Key, _ totals: UsageTotals) {
                period.totals += totals
                models[key.model, default: UsageTotals()] += totals
                sources[key.source, default: 0] += totals.tokens
            }
            for (key, totals) in recent where range.contains(day: key.day, of: days.count) { add(key, totals) }
            if range == .all { for (key, totals) in earlier { add(key, totals) } }
            period.models = models.map { Model(name: $0, totals: $1) }.sorted { ($0.totals.cost, $0.totals.tokens, $1.id) > ($1.totals.cost, $1.totals.tokens, $0.id) }
            period.sources = sources.sorted { ($0.value, $1.key.name) > ($1.value, $0.key.name) }.map(\.key.name)
            periods[range] = period
        }
    }
}
