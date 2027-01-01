import Foundation

struct UsageTotals: Equatable, Sendable {
    var input = 0
    var output = 0
    var cacheRead = 0
    var cacheWrite = 0
    /// 只含有价格的部分。
    var cost = 0.0
    var unpricedTokens = 0
    /// 知道生成耗时的那些请求：一共输出多少、用了多少毫秒。
    var timedOutput = 0
    var generationMs = 0

    var tokens: Int { input + output + cacheRead + cacheWrite }

    /// 发给模型的内容里，有多少是从缓存读的，0…1。没有缓存记录时为 nil：日志分不出“没命中”和“不支持缓存”。
    var cacheHitRate: Double? {
        cacheRead + cacheWrite > 0 ? Double(cacheRead) / Double(input + cacheRead + cacheWrite) : nil
    }

    /// 每秒输出多少 token：先各自合计再相除，不是各次速度的平均。没有一次写了生成耗时时为 nil。
    var outputSpeed: Double? { generationMs > 0 ? Double(timedOutput) / Double(generationMs) * 1000 : nil }

    enum PriceCoverage { case none, partial, full }

    /// 有多少用量能折算费用；没有用量时算 `full`。
    var priceCoverage: PriceCoverage {
        unpricedTokens == 0 ? .full : unpricedTokens == tokens ? .none : .partial
    }

    mutating func negate() {
        self = UsageTotals(input: -input, output: -output, cacheRead: -cacheRead, cacheWrite: -cacheWrite, cost: -cost, unpricedTokens: -unpricedTokens,
                           timedOutput: -timedOutput, generationMs: -generationMs)
    }

    static func += (lhs: inout UsageTotals, rhs: UsageTotals) {
        lhs.input += rhs.input
        lhs.output += rhs.output
        lhs.cacheRead += rhs.cacheRead
        lhs.cacheWrite += rhs.cacheWrite
        lhs.cost += rhs.cost
        lhs.unpricedTokens += rhs.unpricedTokens
        lhs.timedOutput += rhs.timedOutput
        lhs.generationMs += rhs.generationMs
    }
}

/// 把请求换算成用量和费用，价格按模型名缓存。
struct UsagePricer {
    private var prices: [String: UsagePricing.Price?] = [:]

    mutating func totals(of event: UsageEvent) -> UsageTotals {
        var totals = UsageTotals(
            input: event.input, output: event.output, cacheRead: event.cacheRead, cacheWrite: event.cacheWrite5m + event.cacheWrite1h
        )
        if let time = event.generationMs { (totals.timedOutput, totals.generationMs) = (event.output, time) }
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
        var channel = UsageChannel.unrecorded
    }

    struct ProjectKey: Hashable, Sendable {
        let day: Int
        let project: UsageProject
    }

    /// 按项目看的最长范围。
    static let projectDays = 30
    static let weekCount = 18
    static let dayCount = weekCount * 7
    static let empty = UsageSummary(days: [], cells: [:])

    /// 每天的本地零点，从旧到新。
    let days: [Date]
    /// 选了某个项目时，只含这个项目的。
    let cells: [Key: UsageTotals]
    /// 近 30 天每个项目的，总是含全部项目。
    let projectCells: [ProjectKey: UsageTotals]
    /// 本次启动还没扫描完一轮时为 nil。
    let rates: UsageRates?
    /// 按哪天、哪个时区分的天；还没统计过时为 nil。
    let context: DayContext?

    init(days: [Date], cells: [Key: UsageTotals], projectCells: [ProjectKey: UsageTotals] = [:], rates: UsageRates? = nil, context: DayContext? = nil) {
        self.context = context
        self.days = days
        self.cells = cells
        self.projectCells = projectCells
        self.rates = rates
    }

    /// 最近 18 周每天的零点，从旧到新，最后一天是今天。
    static func days(endingAt now: Date, calendar: Calendar) -> [Date] { QuotaTrend.days(endingAt: now, count: dayCount, calendar: calendar) }

    func daily(last count: Int) -> [UsageDay] {
        var result = days.map { UsageDay(date: $0) }
        for (key, totals) in cells { result[key.day].totals += totals }
        return Array(result.suffix(count))
    }

    /// 部分来源、部分模型和渠道的每日用量，键是当天零点；没有用量的日子不在里面。`sources` 为 nil 时算全部来源。
    func daily(sources: Set<String>? = nil, calendar: Calendar, includes: (String?, UsageChannel) -> Bool) -> [Date: UsageTotals] {
        var result: [Date: UsageTotals] = [:]
        for (key, totals) in cells where sources?.contains(key.source.id) != false && includes(key.model, key.channel) {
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

    /// 各个项目，token 多的在前。没有目录的也单独成行，加起来等于总计。
    func projects(last count: Int) -> [UsageProjectRow] {
        var totals: [UsageProject: UsageTotals] = [:]
        for (key, value) in projectCells where key.day >= days.count - count { totals[key.project, default: UsageTotals()] += value }
        // 名字按 30 天里的全部项目定，换时间范围时不会变。
        let names = UsageProject.names(Set(projectCells.keys.map(\.project)).compactMap(\.path))
        return totals.map { project, totals in
            UsageProjectRow(project: project, name: project.path.flatMap { names[$0] }, totals: totals)
        }.sorted { ($0.totals.tokens, $0.totals.cost, $1.name ?? "") > ($1.totals.tokens, $1.totals.cost, $0.name ?? "") }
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
