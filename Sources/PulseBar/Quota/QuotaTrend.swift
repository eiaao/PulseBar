import Foundation

/// 由原始变化点推算出的连续曲线和每日数值。分天用传入的 `Calendar`，换时区重算即可。
struct QuotaTrend: Equatable, Sendable {
    /// 相邻两次记录隔得比这久，曲线断开；又跨过零点的，当天标“含离线期间”。
    static let offlineGap: TimeInterval = 30 * 60
    static let dayCount = 30

    struct Point: Equatable, Identifiable, Sendable {
        let at: Date
        let value: Double
        /// 同一段内连线，不同段之间断开。
        let segment: Int
        var id: Date { at }
    }

    struct Day: Equatable, Identifiable, Sendable {
        /// 当地零点。
        let date: Date
        /// 额度增量（百分点）或花费。
        var amount = 0.0
        /// 余额增加；只有按量付费用。
        var topUp = 0.0
        var includesOffline = false
        var id: Date { date }
    }

    enum Forecast: Equatable, Sendable {
        /// 记录还不够久。
        case collecting
        /// 重置时间已过，还没刷新到新周期。
        case stale
        case full
        case runsOut(Date)
        case atReset(Double)
        /// 没在用，也不知道何时重置。
        case idle
    }

    /// 当前周期里额度和 token 都有记录的那段时间，以及期间额度涨了多少。
    struct Span: Equatable, Sendable {
        let start: Date
        let end: Date
        let gain: Double
    }

    private(set) var points: [Point] = []
    private(set) var resets: [Date] = []
    private(set) var days: [Day]
    /// 最近一次记录的值；余额是各部分之和。
    private(set) var latest: Double
    private(set) var forecast = Forecast.collecting
    private(set) var span: Span?
    /// 近 7 天平均每天花费；只有按量付费用。
    private(set) var dailySpend: Double?

    /// 最近 `count` 天的零点，从旧到新，最后一天是今天。
    static func days(endingAt now: Date, count: Int = dayCount, calendar: Calendar) -> [Date] {
        let today = calendar.startOfDay(for: now)
        return (0..<count).map { calendar.startOfDay(for: calendar.date(byAdding: .day, value: $0 - count + 1, to: today)!) }
    }

    // MARK: - 逐条重放

    struct Step {
        enum Kind: Equatable {
            /// 第一条记录：之前用掉的不知道是哪天的，不算进任何一天。
            case baseline
            case sameCycle, resetCard, newCycle
        }

        let sample: QuotaSample
        let previousAt: Date?
        let kind: Kind
        /// 这条记录带来的消耗；换周期后从 0 算起。
        let increment: Double
        /// 重置发生的时刻：自然重置取旧周期的重置时间，重置卡取看到的那一刻。
        let resetAt: Date?
        let progress: QuotaCycleProgress
    }

    static func replay(_ samples: [QuotaSample]) -> [Step] {
        var steps: [Step] = []
        for sample in samples {
            let used = max(0, sample.value)
            let fresh = QuotaCycleProgress(used: used, resetsAt: sample.resetsAt, duration: sample.duration, at: sample.firstAt)
            guard let last = steps.last else {
                steps.append(Step(sample: sample, previousAt: nil, kind: .baseline, increment: 0, resetAt: nil, progress: fresh))
                continue
            }
            let previousAt = last.sample.lastAt
            var progress = last.progress
            if progress.contains(used: used, resetsAt: sample.resetsAt, duration: sample.duration, now: sample.firstAt) {
                progress.add(used: used, resetsAt: sample.resetsAt, duration: sample.duration)
                let isCard = progress.resetCardUses > last.progress.resetCardUses
                steps.append(Step(sample: sample, previousAt: previousAt, kind: isCard ? .resetCard : .sameCycle,
                                  increment: progress.total - last.progress.total, resetAt: isCard ? sample.firstAt : nil, progress: progress))
            } else {
                let due = last.progress.resetsAt ?? sample.firstAt
                steps.append(Step(sample: sample, previousAt: previousAt, kind: .newCycle, increment: fresh.total,
                                  resetAt: min(max(due, previousAt), sample.firstAt), progress: fresh))
            }
        }
        return steps
    }

    // MARK: - 额度

    /// `usageAsOf`：本机用量统计到什么时候，之后的 token 还没入库。
    static func percent(_ samples: [QuotaSample], now: Date, calendar: Calendar, usageAsOf: Date? = nil) -> QuotaTrend? {
        let steps = replay(samples)
        guard let last = steps.last else { return nil }
        var trend = QuotaTrend(days: days(endingAt: now, calendar: calendar).map { Day(date: $0) }, latest: last.sample.value)
        var segment = 0
        for step in steps {
            if step.resetAt != nil || step.previousAt.map({ step.sample.firstAt.timeIntervalSince($0) > offlineGap }) == true { segment += 1 }
            trend.add(step.sample, value: step.sample.value, segment: segment)
            if let reset = step.resetAt { trend.resets.append(reset) }
            trend.addToDay(step.sample.firstAt, previousAt: step.previousAt, calendar: calendar, hasChange: step.increment > 0 || step.resetAt != nil) {
                $0.amount += step.increment
            }
        }
        trend.forecast = forecast(steps, now: now)
        trend.span = usageAsOf.flatMap { span(steps, usageAsOf: $0) }
        return trend
    }

    /// 按近 3 天的速度推算；记录满 6 小时才给。
    private static func forecast(_ steps: [Step], now: Date) -> Forecast {
        let last = steps.last!, used = last.sample.value, asOf = last.sample.lastAt, reset = last.progress.resetsAt
        if let reset, reset <= now { return .stale }
        if used >= 100 { return .full }
        let since = max(asOf.addingTimeInterval(-3 * 86400), steps[0].sample.firstAt)
        let elapsed = asOf.timeIntervalSince(since)
        guard elapsed >= 6 * 3600 else { return .collecting }
        let rate = steps.filter { $0.sample.firstAt > since }.reduce(0) { $0 + $1.increment } / elapsed
        if rate > 0 {
            let full = asOf.addingTimeInterval((100 - used) / rate)
            if reset.map({ full < $0 }) ?? true { return .runsOut(full) }
        }
        return reset.map { .atReset(used + rate * $0.timeIntervalSince(asOf)) } ?? .idle
    }

    private static func span(_ steps: [Step], usageAsOf: Date) -> Span? {
        let first = steps.lastIndex { $0.kind == .newCycle } ?? 0
        let start = steps[first].resetAt ?? steps[first].sample.firstAt
        let end = min(steps.last!.sample.lastAt, usageAsOf)
        guard start < end else { return nil }
        return Span(start: start, end: end, gain: steps[first...].filter { $0.sample.firstAt <= end }.reduce(0) { $0 + $1.increment })
    }

    // MARK: - 余额

    /// 同一币种的几笔余额（充值、赠送）：下降算花费，上升算充值，各笔分开算，互不抵消。
    static func balance(_ series: [[QuotaSample]], now: Date, calendar: Calendar) -> QuotaTrend? {
        let series = series.filter { !$0.isEmpty }
        guard let since = series.map({ $0[0].firstAt }).min() else { return nil }
        var trend = QuotaTrend(days: days(endingAt: now, calendar: calendar).map { Day(date: $0) },
                               latest: series.reduce(0) { $0 + $1.last!.value })
        for samples in series {
            for (previous, sample) in zip(samples, samples.dropFirst()) {
                let change = sample.value - previous.value
                trend.addToDay(sample.firstAt, previousAt: previous.lastAt, calendar: calendar, hasChange: true) {
                    if change < 0 { $0.amount -= change } else { $0.topUp += change }
                }
            }
        }

        // 各笔是同一次刷新记下的，所以把所有时刻排在一起，就是总额变化过的全部时刻。
        var rows = series.map { _ in 0 }, segment = 0, previousAt: Date?
        for at in Set(series.joined().flatMap { [max($0.firstAt, trend.days[0].date), max($0.lastAt, trend.days[0].date)] }).sorted() {
            var changed = false
            for index in series.indices {
                while rows[index] + 1 < series[index].count, series[index][rows[index] + 1].firstAt <= at {
                    rows[index] += 1
                    changed = true
                }
            }
            if changed, let previousAt, at.timeIntervalSince(previousAt) > offlineGap { segment += 1 }
            let total = zip(series, rows).reduce(0) { $1.0[$1.1].firstAt <= at ? $0 + $1.0[$1.1].value : $0 }
            trend.append(Point(at: at, value: total, segment: segment))
            previousAt = at
        }

        let week = trend.days.suffix(7)
        let elapsed = now.timeIntervalSince(max(week.first!.date, since)) / 86400
        trend.dailySpend = week.reduce(0) { $0 + $1.amount } / max(1, elapsed)
        return trend
    }

    // MARK: -

    private init(days: [Day], latest: Double) {
        self.days = days
        self.latest = latest
    }

    private mutating func addToDay(_ at: Date, previousAt: Date?, calendar: Calendar, hasChange: Bool, _ change: (inout Day) -> Void) {
        guard let index = days.lastIndex(where: { $0.date <= at }) else { return } // 比图上最早一天还早
        change(&days[index])
        if hasChange, let previousAt, at.timeIntervalSince(previousAt) > Self.offlineGap, !calendar.isDate(previousAt, inSameDayAs: at) {
            days[index].includesOffline = true
        }
    }

    private mutating func add(_ sample: QuotaSample, value: Double, segment: Int) {
        guard sample.lastAt >= days[0].date else { return }
        append(Point(at: max(sample.firstAt, days[0].date), value: value, segment: segment))
        if sample.lastAt > max(sample.firstAt, days[0].date) { append(Point(at: sample.lastAt, value: value, segment: segment)) }
    }

    /// 每次刷新都变的来源一个月有几万个点。同一段里 20 分钟内只留首尾，图上看不出差别。
    private mutating func append(_ point: Point) {
        if points.count >= 2, points[points.count - 2].segment == point.segment, points[points.count - 1].segment == point.segment,
           point.at.timeIntervalSince(points[points.count - 2].at) < 20 * 60 {
            points[points.count - 1] = point
        } else {
            points.append(point)
        }
    }
}

// MARK: - 详情页要的全部数据

/// 一个额度来源的每日变化，在后台算好，界面直接用。
struct QuotaTrendData: Equatable, Sendable {
    /// “1%”至少要涨满这么多个百分点才估算，太少误差大。
    static let minimumGain = 5.0

    struct Money: Equatable, Sendable {
        let currency: String
        let trend: QuotaTrend
    }

    /// 键是窗口 ID。
    var windows: [String: QuotaTrend] = [:]
    /// 当前周期里 1% 约等于多少用量：键是窗口 ID。
    var perPoint: [String: UsageTotals] = [:]
    /// 有余额的币种在前。
    var money: [Money] = []
    /// 5 小时窗口每一轮的用量，键是 `QuotaCycleRecord.id`。
    var rounds: [Int64: UsageTotals] = [:]
    var error: LocalizedMessage?

    init() {}

    init(samples: [String: [QuotaSample]], now: Date, calendar: Calendar, usageAsOf: Date?) {
        for (id, rows) in samples where rows[0].unit == QuotaReading.percentUnit {
            windows[id] = QuotaTrend.percent(rows, now: now, calendar: calendar, usageAsOf: usageAsOf)
        }
        let balances = samples.values.filter { $0[0].unit != QuotaReading.percentUnit }
        money = Dictionary(grouping: balances, by: { $0[0].unit })
            .compactMap { currency, series in QuotaTrend.balance(series, now: now, calendar: calendar).map { Money(currency: currency, trend: $0) } }
            .sorted { ($1.trend.latest > 0 ? 1 : 0, $0.currency) < ($0.trend.latest > 0 ? 1 : 0, $1.currency) }
    }
}

extension UsageTotals {
    /// 折算到 1%。
    func divided(by points: Double) -> UsageTotals {
        func part(_ value: Int) -> Int { Int((Double(value) / points).rounded()) }
        return UsageTotals(input: part(input), output: part(output), cacheRead: part(cacheRead), cacheWrite: part(cacheWrite),
                           cost: cost / points, unpricedTokens: part(unpricedTokens))
    }
}
