import Foundation

/// 按哪天、哪个时区分的天。两份数据的这个值相同，才能放在一起画。
struct DayContext: Hashable, Sendable {
    let today: Date
    let timeZone: String

    init(now: Date, calendar: Calendar) {
        today = calendar.startOfDay(for: now)
        timeZone = calendar.timeZone.identifier
    }
}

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

    /// 一次重置。
    struct Reset: Equatable, Sendable {
        /// 离线期间的重置，是恢复后的第一次读数。
        let at: Date
        /// 时刻由厂商给的重置时间推出；否则是读数时发现的，会晚一个刷新间隔。
        let isExact: Bool
        /// 有值时重置发生在离线期间，只知道在它和 `at` 之间。
        let offlineFrom: Date?

        /// 可能发生在从 `day` 零点开始的这一天。离线跨了几天的，每一天都算。
        func mayBe(on day: Date, _ calendar: Calendar) -> Bool {
            calendar.startOfDay(for: offlineFrom ?? at) <= day && day <= at
        }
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

    /// 额度涨 1 个百分点的那段时间。一次涨了几个的，几个点共用同一段时间，用量平分。
    struct GainedPoint: Equatable, Sendable {
        let start: Date
        let end: Date
        let sharedBy: Int
    }

    private(set) var points: [Point] = []
    private(set) var resets: [Reset] = []
    private(set) var days: [Day]
    /// 最近一次记录的值；余额是各部分之和。
    private(set) var latest: Double
    private(set) var forecast = Forecast.collecting
    private(set) var span: Span?
    /// 最近涨的 `PointEstimate.maxPoints` 个百分点，从旧到新，可以跨周期。
    private(set) var gainedPoints: [GainedPoint] = []
    /// 近 7 天平均每天花费；只有按量付费用。
    private(set) var dailySpend = 0.0
    /// 照这个速度余额还能用几天；没有花费时为 nil。欠费时余额是负的，算 0 天。
    var daysLeft: Double? { dailySpend > 0 ? max(0, latest / dailySpend) : nil }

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
        /// 重置画在哪里：新周期开始的时刻；用重置卡时是看到的那一刻。
        let resetAt: Date?
        /// 能确定这个新周期从何时开始，而且那之后的消耗都在 `increment` 里时才有值。
        let cycleStart: Date?
        let progress: QuotaCycleProgress
    }

    static func replay(_ samples: [QuotaSample]) -> [Step] {
        var steps: [Step] = []
        for sample in samples { steps.append(step(after: steps.last, sample)) }
        return steps
    }

    private static func step(after last: Step?, _ sample: QuotaSample) -> Step {
        let used = max(0, sample.value)
        let fresh = QuotaCycleProgress(used: used, resetsAt: sample.resetsAt, duration: sample.duration, at: sample.firstAt)
        guard let last else {
            return Step(sample: sample, previousAt: nil, kind: .baseline, increment: 0, resetAt: nil, cycleStart: nil, progress: fresh)
        }
        let previousAt = last.sample.lastAt
        var progress = last.progress
        if progress.contains(used: used, resetsAt: sample.resetsAt, duration: sample.duration, now: sample.firstAt) {
            progress.add(used: used, resetsAt: sample.resetsAt, duration: sample.duration)
            let isCard = progress.resetCardUses > last.progress.resetCardUses
            return Step(sample: sample, previousAt: previousAt, kind: isCard ? .resetCard : .sameCycle, increment: progress.total - last.progress.total,
                        resetAt: isCard ? sample.firstAt : nil, cycleStart: nil, progress: progress)
        }
        // 起点按新周期自己的重置时间倒推。旧周期的重置时间不能用：中间可能隔了好几个没看到的周期。
        let start = sample.resetsAt.flatMap { reset in sample.duration.map { reset.addingTimeInterval(-$0) } }
        return Step(sample: sample, previousAt: previousAt, kind: .newCycle, increment: fresh.total,
                    resetAt: min(max(start ?? sample.firstAt, previousAt), sample.firstAt),
                    // 比上次看到旧周期还早，说明倒推不准（例如厂商提前重置）。
                    cycleStart: start.flatMap { $0 >= previousAt && $0 <= sample.firstAt ? $0 : nil }, progress: fresh)
    }

    /// 新读数能不能并进最后一行；能就返回并好的那一行。
    /// 只在值没变、中间没断开，而且并完重放的结果和逐次记录一样时才并。厂商的重置时间会漂移：每次都在容差内，
    /// 但只留最后一个的话，一步就可能超出容差，被当成换了周期。
    static func merging(_ new: QuotaSample, into rows: [QuotaSample]) -> QuotaSample? {
        guard var merged = rows.last, merged.value == new.value, new.firstAt.timeIntervalSince(merged.lastAt) <= offlineGap else { return nil }
        let steps = replay(rows), last = steps[steps.count - 1]
        guard last.progress.contains(used: max(0, new.value), resetsAt: new.resetsAt, duration: new.duration, now: new.firstAt) else { return nil }
        var expected = last.progress
        expected.add(used: max(0, new.value), resetsAt: new.resetsAt, duration: new.duration)

        merged.lastAt = new.firstAt
        merged.resetsAt = new.resetsAt ?? merged.resetsAt
        merged.duration = new.duration ?? merged.duration
        let replayed = step(after: steps.dropLast().last, merged)
        // 周期起点差几秒也不行：“1%”按它截取 token，恰好落在边上的请求会被漏掉。
        guard replayed.kind == last.kind, replayed.increment == last.increment, replayed.progress == expected,
              replayed.resetAt == last.resetAt, replayed.cycleStart == last.cycleStart else { return nil }
        return merged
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
            if let reset = step.resetAt {
                if step.cycleStart == nil, let seen = step.previousAt, step.sample.firstAt.timeIntervalSince(seen) > offlineGap {
                    trend.resets.append(Reset(at: step.sample.firstAt, isExact: false, offlineFrom: seen))
                } else {
                    trend.resets.append(Reset(at: reset, isExact: step.cycleStart != nil, offlineFrom: nil))
                }
            }
            trend.addToDay(step.sample.firstAt, previousAt: step.previousAt, calendar: calendar, hasChange: step.increment > 0 || step.resetAt != nil) {
                $0.amount += step.increment
            }
        }
        trend.forecast = forecast(steps, now: now)
        if let usageAsOf {
            trend.span = span(steps, usageAsOf: usageAsOf)
            trend.gainedPoints = gainedPoints(steps, usageAsOf: usageAsOf)
        }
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

    /// 起点能确定时从周期开始算；不能确定时从第一次看到这个周期算起，那之前的消耗也不计。
    private static func span(_ steps: [Step], usageAsOf: Date) -> Span? {
        let first = steps.lastIndex { $0.kind == .newCycle } ?? 0
        let start = steps[first].cycleStart ?? steps[first].sample.firstAt
        let counted = steps[(steps[first].cycleStart == nil ? first + 1 : first)...]
        let end = min(steps.last!.sample.lastAt, usageAsOf)
        guard start < end else { return nil }
        return Span(start: start, end: end, gain: counted.filter { $0.sample.firstAt <= end }.reduce(0) { $0 + $1.increment })
    }

    /// 从刚涨到一个整数，到刚涨到下一个整数。额度一回落（换周期、用重置卡）就断开，从之后第一次涨重新算起：
    /// 回落的那次和之后第一次涨之间，不知道额度的小数部分是多少。
    private static func gainedPoints(_ steps: [Step], usageAsOf: Date) -> [GainedPoint] {
        var result: [GainedPoint] = [], last = Int(steps[0].sample.value), reachedAt: Date?
        for step in steps.dropFirst() where step.sample.firstAt <= usageAsOf {
            let value = Int(step.sample.value), at = step.sample.firstAt
            if step.kind != .sameCycle || value < last {
                reachedAt = nil
            } else if value > last {
                if let reachedAt { result += Array(repeating: GainedPoint(start: reachedAt, end: at, sharedBy: value - last), count: value - last) }
                reachedAt = at
            }
            last = value
        }
        return result.suffix(PointEstimate.maxPoints)
    }

    // MARK: - 余额

    /// 同一币种的余额，每个系列是其中一笔（充值、赠送或总额）。厂商有时给分项、有时只给总额，两种不能相加。
    /// 下降算花费，上升算充值：相邻两次形式相同时各笔分开算，互不抵消；形式变了就只能比总额。
    static func balance(_ series: [[QuotaSample]], now: Date, calendar: Calendar) -> QuotaTrend? {
        let times = Set(series.joined().flatMap { [$0.firstAt, $0.lastAt] }).sorted()
        guard let since = times.first else { return nil }
        var trend = QuotaTrend(days: days(endingAt: now, calendar: calendar).map { Day(date: $0) }, latest: 0)
        let left = trend.days[0].date
        var next = series.map { _ in 0 }, segment = 0
        var previous: (at: Date, rows: [Int: QuotaSample])?
        for at in times {
            // 这一刻看到的各笔。行只在连续看到时才合并，所以没覆盖到这一刻的就是当时没给。
            var rows: [Int: QuotaSample] = [:]
            for index in series.indices {
                while next[index] < series[index].count, series[index][next[index]].lastAt < at { next[index] += 1 }
                if next[index] < series[index].count, series[index][next[index]].firstAt <= at { rows[index] = series[index][next[index]] }
            }
            let total = rows.values.reduce(0) { $0 + $1.value }
            if let previous, rows != previous.rows {
                let before = previous.rows.values.reduce(0) { $0 + $1.value }
                let changes = rows.keys == previous.rows.keys ? rows.map { $1.value - previous.rows[$0]!.value } : [total - before]
                trend.addToDay(at, previousAt: previous.at, calendar: calendar, hasChange: changes.contains { $0 != 0 }) {
                    for change in changes { if change < 0 { $0.amount -= change } else { $0.topUp += change } }
                }
                if at.timeIntervalSince(previous.at) > offlineGap { segment += 1 }
            }
            if at >= left {
                // 跨过图左边界的那一段从边界画起。
                if let previous, previous.at < left, rows == previous.rows { trend.append(Point(at: left, value: total, segment: segment)) }
                if trend.points.last?.at != at { trend.append(Point(at: at, value: total, segment: segment)) }
            }
            trend.latest = total
            previous = (at, rows)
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
struct QuotaTrendData: Sendable {
    /// “1%”至少要涨满这么多个百分点才估算，太少误差大。
    static let minimumGain = 5.0

    struct Money: Equatable, Sendable {
        let currency: String
        let trend: QuotaTrend
    }

    /// 按哪天、哪个时区算的。界面的当前日期或时区已经变了时，这份数据不能用。
    let context: DayContext
    /// 图上的每一天（零点），从旧到新，最后一天是今天。
    let days: [Date]
    /// 每日用量，键是窗口 ID（整个订阅是空字符串），再按当天零点；没有本机日志的窗口不在里面。
    var usage: [String: [Date: UsageTotals]] = [:]
    /// 键是窗口 ID。
    var windows: [String: QuotaTrend] = [:]
    /// 1% 约等于多少用量，键是窗口 ID。Claude 按最近涨的 10 个点（`PointEstimate`），其他厂商按当前周期的累计。
    var perPoint: [String: UsageTotals] = [:]
    /// `perPoint` 是怎么估的、和之前相比怎样，键是窗口 ID。只有 Claude 有。
    var pointEstimates: [String: PointEstimate] = [:]
    /// 有余额的币种在前。
    var money: [Money] = []
    /// 5 小时窗口每一轮的用量，键是 `QuotaCycleRecord.id`。
    var rounds: [Int64: UsageTotals] = [:]
    /// 几台机器合并后的各期历史；只有本机时为 nil，直接查本机的库。
    var overview: QuotaHistoryStore.Overview?
    /// 近 30 天各台机器的 token 数，键是设备 ID；只有本机时为空。
    var shares: [String: Int] = [:]
    /// 今天、7 天、30 天、全部各用了多少；没有关联用量来源时为 nil。
    var linked: LinkedUsage?
    /// 用量比本机旧 30 分钟以上的机器。
    var waitingFor: [String] = []
    var error: LocalizedMessage?

    init(now: Date, calendar: Calendar) {
        context = DayContext(now: now, calendar: calendar)
        days = QuotaTrend.days(endingAt: now, calendar: calendar)
    }

    init(samples: [String: [QuotaSample]], now: Date, calendar: Calendar, usageAsOf: Date?) {
        self.init(now: now, calendar: calendar)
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
                           cost: cost / points, unpricedTokens: part(unpricedTokens), timedOutput: part(timedOutput), generationMs: part(generationMs))
    }
}
