import Foundation

struct UsageTotals: Equatable, Sendable {
    var input = 0
    var output = 0
    var cacheRead = 0
    var cacheWrite = 0
    /// 只含有价格的部分。
    var cost = 0.0
    var unpricedTokens = 0

    var tokens: Int { input + output + cacheRead + cacheWrite }

    enum PriceCoverage { case none, partial, full }

    /// 有多少用量能折算费用；没有用量时算 `full`。
    var priceCoverage: PriceCoverage {
        unpricedTokens == 0 ? .full : unpricedTokens == tokens ? .none : .partial
    }

    static func += (lhs: inout UsageTotals, rhs: UsageTotals) {
        lhs.input += rhs.input
        lhs.output += rhs.output
        lhs.cacheRead += rhs.cacheRead
        lhs.cacheWrite += rhs.cacheWrite
        lhs.cost += rhs.cost
        lhs.unpricedTokens += rhs.unpricedTokens
    }
}

/// 把请求换算成用量和费用，价格按模型名缓存。
struct UsagePricer {
    private var prices: [String: UsagePricing.Price?] = [:]

    mutating func totals(of event: UsageEvent) -> UsageTotals {
        var totals = UsageTotals(
            input: event.input, output: event.output, cacheRead: event.cacheRead, cacheWrite: event.cacheWrite5m + event.cacheWrite1h
        )
        if let model = event.model, prices[model] == nil { prices[model] = .some(UsagePricing.price(for: model)) }
        if let price = event.model.flatMap({ prices[$0] ?? nil }) { totals.cost = price.cost(of: event) } else { totals.unpricedTokens = totals.tokens }
        return totals
    }
}

struct UsageDay: Identifiable, Equatable, Sendable {
    let date: Date // 本地当天零点
    var totals = UsageTotals()
    var id: Date { date }
}

struct UsageModelRow: Identifiable, Equatable, Sendable {
    let source: UsageSource
    let model: String?
    var totals: UsageTotals
    var id: String { "\(source.id):\(model ?? "")" }
    @MainActor var title: String { model ?? t("usage.unknownModel") }
}

/// 一个来源的小计和它用过的全部模型。
struct UsageSourceGroup: Identifiable, Equatable, Sendable {
    let source: UsageSource
    let models: [UsageModelRow]
    let totals: UsageTotals
    var id: String { source.id }
}

/// 最近 18 周的用量，最后一天是今天。只含已打开的来源。
struct UsageSummary: Sendable {
    struct Key: Hashable, Sendable {
        let day: Int
        let source: UsageSource
        let model: String?
    }

    static let weekCount = 18
    static let dayCount = weekCount * 7
    static let empty = UsageSummary(days: [], cells: [:])

    /// 每天的本地零点，从旧到新。
    let days: [Date]
    let cells: [Key: UsageTotals]
    /// 本次启动还没扫描完一轮时为 nil。
    let rates: UsageRates?
    /// 按哪天、哪个时区分的天；还没统计过时为 nil。
    let context: DayContext?

    init(days: [Date], cells: [Key: UsageTotals], rates: UsageRates? = nil, context: DayContext? = nil) {
        self.context = context
        self.days = days
        self.cells = cells
        self.rates = rates
    }

    init(store: UsageStore, sources: [UsageSource], scannedAt: Date? = nil, now: Date, calendar: Calendar) throws {
        let today = calendar.startOfDay(for: now)
        let days = (0..<Self.dayCount).map { calendar.date(byAdding: .day, value: $0 - Self.dayCount + 1, to: today)! }
        let starts = days.map { Int64($0.timeIntervalSince1970 * 1000) }
        var cells: [Key: UsageTotals] = [:]
        var rates = scannedAt.map(UsageRates.init(asOf:))
        var pricer = UsagePricer()
        let sources = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0) })
        try store.forEachEvent(since: starts[0]) { sourceID, event in
            guard let source = sources[sourceID] else { return } // 已关闭的来源
            rates?.add(event, source: source)
            // 按每天真实的零点划分，夏令时切换日的 23 或 25 小时也正确；时钟回拨等造成的“未来”记录归今天。
            let day = starts.lastIndex { $0 <= event.ts }!
            cells[Key(day: day, source: source, model: event.model), default: UsageTotals()] += pricer.totals(of: event)
        }
        self.init(days: days, cells: cells, rates: rates, context: DayContext(now: now, calendar: calendar))
    }

    func daily(last count: Int) -> [UsageDay] {
        var result = days.map { UsageDay(date: $0) }
        for (key, totals) in cells { result[key.day].totals += totals }
        return Array(result.suffix(count))
    }

    /// 部分来源、部分模型的每日用量，键是当天零点；没有用量的日子不在里面。
    func daily(sources: Set<String>, calendar: Calendar, includes: (String?) -> Bool) -> [Date: UsageTotals] {
        var result: [Date: UsageTotals] = [:]
        for (key, totals) in cells where sources.contains(key.source.id) && includes(key.model) {
            result[calendar.startOfDay(for: days[key.day]), default: UsageTotals()] += totals
        }
        return result
    }

    /// 热力图：一列一周，从 `calendar` 的每周第一天排起；本周还没到的日子为 nil。
    func weeks(calendar: Calendar) -> [[UsageDay?]] {
        guard let today = days.last else { return [] }
        let daysIntoWeek = (calendar.component(.weekday, from: today) - calendar.firstWeekday + 7) % 7 + 1
        let shown: [UsageDay?] = daily(last: (Self.weekCount - 1) * 7 + daysIntoWeek) + Array(repeating: nil, count: 7 - daysIntoWeek)
        return stride(from: 0, to: shown.count, by: 7).map { Array(shown[$0..<$0 + 7]) }
    }

    func totals(last count: Int) -> UsageTotals {
        daily(last: count).reduce(into: UsageTotals()) { $0 += $1.totals }
    }

    /// 费用高的在前；未定价的按 token 排在后面。
    func models(last count: Int) -> [UsageModelRow] {
        var rows: [String: UsageModelRow] = [:]
        for (key, totals) in cells where key.day >= days.count - count {
            let row = UsageModelRow(source: key.source, model: key.model, totals: UsageTotals())
            rows[row.id, default: row].totals += totals
        }
        return rows.values.sorted { ($0.totals.cost, $0.totals.tokens, $1.id) > ($1.totals.cost, $1.totals.tokens, $0.id) }
    }

    /// 先分来源再分模型，两层都按 `models(last:)` 的规则排。
    func groups(last count: Int) -> [UsageSourceGroup] {
        Dictionary(grouping: models(last: count), by: \.source)
            .map { source, models in
                UsageSourceGroup(source: source, models: models, totals: models.reduce(into: UsageTotals()) { $0 += $1.totals })
            }
            .sorted { ($0.totals.cost, $0.totals.tokens, $1.id) > ($1.totals.cost, $1.totals.tokens, $0.id) }
    }
}

/// 查询用独立的连接，扫描时界面照样能读。
actor UsageReader {
    private let store: UsageStore

    init(databaseURL: URL = UsageStore.defaultURL) throws {
        store = try UsageStore(url: databaseURL)
    }

    func load(_ sources: [UsageSource], scannedAt: Date?, now: Date, calendar: Calendar) throws -> (UsageSummary, [String: UsageStore.SourceStatus]) {
        (try UsageSummary(store: store, sources: sources, scannedAt: scannedAt, now: now, calendar: calendar), try store.status())
    }

    func totals(of spans: [UsageStore.Span], sources: Set<String>) throws -> [UsageTotals] { try store.totals(of: spans, sources: sources) }
}
