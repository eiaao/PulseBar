import Foundation

/// 几台机器的额度历史合并，见协议第七节“历史”。
///
/// 它们看的是同一份额度，各自看到的先后次序都是对的，交错在一起才会因为时钟误差排反。
/// 所以是接力：一段时间只用一个来源的记录，它停了才换另一个接上。
enum HistoryMerge {
    /// 相邻两行隔得比这久，就当这个来源停了：最长的刷新间隔加一分钟。
    private static let hold: TimeInterval = 16 * 60
    private static let skew: TimeInterval = 5 * 60

    struct Source {
        let member: SyncMember
        var samples: [QuotaSample] = []
        var cycles: [SyncCycle] = []
    }

    // MARK: - 变化点

    static func samples(_ sources: [Source]) -> [String: [QuotaSample]] {
        var groups: [String: [(member: SyncMember, rows: [QuotaSample])]] = [:]
        for source in sources.sorted(by: { $0.member < $1.member }) {
            for (group, rows) in Dictionary(grouping: source.samples, by: group) { groups[group, default: []].append((source.member, rows)) }
        }
        return Dictionary(grouping: groups.values.flatMap { $0.count == 1 ? $0[0].rows : relay($0) }.sorted { $0.firstAt < $1.firstAt }, by: \.seriesID)
    }

    /// 每个百分比窗口一组；同一币种的余额合起来一组，充值和赠送要一起看。
    private static func group(_ sample: QuotaSample) -> String { sample.unit == QuotaReading.percentUnit ? sample.seriesID : "balance:\(sample.unit)" }

    /// 一个来源一直在看的时间段。
    private struct Stretch {
        let member: SyncMember
        var rows: [QuotaSample]
        var end: Date
        var start: Date { rows[0].firstAt }
    }

    private static func relay(_ sources: [(member: SyncMember, rows: [QuotaSample])]) -> [QuotaSample] {
        var stretches: [Stretch] = []
        for (member, rows) in sources {
            var current: Stretch?
            for row in rows.sorted(by: { ($0.firstAt, $0.seriesID) < ($1.firstAt, $1.seriesID) }) {
                if var stretch = current, row.firstAt.timeIntervalSince(stretch.end) <= hold {
                    stretch.rows.append(row)
                    stretch.end = max(stretch.end, row.lastAt)
                    current = stretch
                } else {
                    if let current { stretches.append(current) }
                    current = Stretch(member: member, rows: [row], end: row.lastAt)
                }
            }
            if let current { stretches.append(current) }
        }

        var result: [QuotaSample] = [], reached = Date.distantPast, before: [QuotaSample] = []
        while let next = stretches.filter({ $0.end > reached })
            .min(by: { (max($0.start, reached), $1.end, $0.member) < (max($1.start, reached), $0.end, $1.member) }) {
            if let start = takeover(next.rows, after: before, until: reached) {
                for row in next.rows where row.lastAt >= start { result.append(row.starting(at: max(row.firstAt, start))) }
            }
            reached = next.end
            before = next.rows
        }
        return result
    }

    /// 从什么时候开始用接手的来源。行只在连续看到时才延长，所以两个相邻的端点上在场的行相同，才说明这期间读到的都一样；
    /// 不同就是两次读数之间，那时有的系列还没有行，不能从中间接手。
    private static func takeover(_ rows: [QuotaSample], after before: [QuotaSample], until reached: Date) -> Date? {
        guard !before.isEmpty else { return rows[0].firstAt }
        let times = Set(rows.flatMap { [$0.firstAt, $0.lastAt] }).sorted()
        var index = times.firstIndex { $0 > reached }!
        if index > 0, state(rows, at: times[index - 1]) == state(rows, at: times[index]) { index -= 1 }
        while index < times.count {
            let from = times[index], state = state(rows, at: from)
            while index + 1 < times.count, Self.state(rows, at: times[index + 1]) == state { index += 1 }
            // 时钟有误差，刚接手的几分钟里可能还在报上一段已经经过的旧读数，跳过它们。
            if times[index] > reached.addingTimeInterval(skew) || !isStale(state, at: from, after: before, until: reached) {
                return max(from, Date(milliseconds: Int(reached.milliseconds + 1)))
            }
            index += 1
        }
        return nil
    }

    /// 落在上一段最近 5 分钟经历过的范围里，又不等于它最后的读数。
    private static func isStale(_ now: [QuotaSample], at time: Date, after before: [QuotaSample], until reached: Date) -> Bool {
        guard order(now, state(before, at: reached)) != 0 else { return false }
        let since = time.addingTimeInterval(-skew)
        let recent = Set(before.flatMap { [max($0.firstAt, since), $0.lastAt] }).filter { $0 >= since }.map { state(before, at: $0) }.filter { !$0.isEmpty }
            .map { order($0, now) }
        return recent.contains { $0 <= 0 } && recent.contains { $0 >= 0 }
    }

    private static func state(_ rows: [QuotaSample], at time: Date) -> [QuotaSample] { rows.filter { $0.firstAt <= time && $0.lastAt >= time } }

    /// 余额比各项之和；百分比先比周期，周期靠后的在后。
    private static func order(_ a: [QuotaSample], _ b: [QuotaSample]) -> Double {
        guard a[0].unit == QuotaReading.percentUnit else { return a.reduce(0) { $0 + $1.value } - b.reduce(0) { $0 + $1.value } }
        if let x = a[0].resetsAt, let y = b[0].resetsAt, abs(x.timeIntervalSince(y)) > QuotaCycleProgress.anchorTolerance(for: a[0].duration) { return x.timeIntervalSince(y) }
        return a[0].value - b[0].value
    }

    // MARK: - 周期

    struct Cycle: Equatable {
        var label: LocalizedMessage?
        var resetsAt: Date?
        var duration: TimeInterval?
        var first: Date
        var last: Date
        /// 最近一次读到的百分比；只有曲线给得出。
        var used: Double?
        var total: Double
        var peak: Double
        var resets: Int
        var closed = false
        var incomplete = false
        /// 统计 token 用的时间段，各轮互不重叠。
        var tokens = Date.distantPast..<Date.distantPast
        fileprivate var members = Set<SyncMember>()

        fileprivate var start: Date {
            if let resetsAt, let duration, duration > 0 { resetsAt.addingTimeInterval(-duration) } else { first }
        }
        fileprivate var finish: Date { resetsAt ?? last }

        static func == (a: Cycle, b: Cycle) -> Bool {
            (a.resetsAt, a.duration, a.first, a.last) == (b.resetsAt, b.duration, b.first, b.last)
                && (a.total, a.peak, a.resets, a.closed, a.incomplete) == (b.total, b.peak, b.resets, b.closed, b.incomplete) && a.tokens == b.tokens
        }
    }

    /// 一个窗口的每一轮，从旧到新。`curve` 是这个窗口合并后的变化点；5 小时窗口没有。
    static func cycles(_ window: String, sources: [Source], curve: [QuotaSample]) -> [Cycle] {
        var result = replay(curve)
        var records: [(member: SyncMember, record: SyncCycle)] = []
        for source in sources {
            // 变化点从头盖住的记录，曲线已经算过了。
            let covered = source.samples.filter { $0.seriesID == window }.map(\.firstAt.milliseconds).min() ?? .max
            records += source.cycles.filter { $0.window == window && $0.first < covered }.map { (source.member, $0) }
        }
        for (member, record) in records.sorted(by: { ($0.record.first, $0.member, $0.record.id) < ($1.record.first, $1.member, $1.record.id) }) {
            let new = Cycle(record, member: member)
            guard let index = result.lastIndex(where: { !$0.members.contains(member) && isSame($0, new) }) else {
                result.append(new)
                continue
            }
            var cycle = result[index]
            // 几台看的是同一份额度，取最大的，不能相加。
            cycle.resetsAt = [cycle.resetsAt, new.resetsAt].compactMap { $0 }.max()
            cycle.duration = cycle.duration ?? new.duration
            cycle.label = new.label ?? cycle.label
            (cycle.first, cycle.last) = (min(cycle.first, new.first), max(cycle.last, new.last))
            (cycle.total, cycle.peak, cycle.resets) = (max(cycle.total, new.total), max(cycle.peak, new.peak), max(cycle.resets, new.resets))
            cycle.closed = cycle.closed || new.closed
            cycle.members.insert(member)
            result[index] = cycle
        }
        result.sort { ($0.finish, $0.first) < ($1.finish, $1.first) }

        var reached = Date.distantPast
        for index in result.indices {
            let cycle = result[index], start = max(cycle.start, reached)
            result[index].tokens = start..<max(start, cycle.finish)
            reached = max(reached, cycle.finish)
            result[index].closed = cycle.closed || index < result.count - 1
            result[index].incomplete = result[index].closed && !QuotaHistoryStore.isShortWindow(id: window, duration: cycle.duration) && cycle.total < 99
                && (cycle.resetsAt.map { $0.timeIntervalSince(cycle.last) > QuotaHistoryStore.incompleteTailThreshold } ?? false)
        }
        return result
    }

    private static func isSame(_ a: Cycle, _ b: Cycle) -> Bool {
        switch (a.resetsAt, b.resetsAt) {
        case let (x?, y?): abs(x.timeIntervalSince(y)) <= QuotaCycleProgress.anchorTolerance(for: [a.duration, b.duration].compactMap { $0 }.min())
        case let (end?, nil): b.first >= a.start && b.first < end
        case let (nil, end?): a.first >= b.start && a.first < end
        case (nil, nil): a.first <= b.last && b.first <= a.last
        }
    }

    /// 用单机的周期规则重放曲线。
    private static func replay(_ curve: [QuotaSample]) -> [Cycle] {
        var result: [Cycle] = []
        for step in QuotaTrend.replay(curve) {
            let progress = step.progress, used = max(0, step.sample.value)
            if step.kind == .baseline || step.kind == .newCycle {
                result.append(Cycle(first: step.sample.firstAt, last: step.sample.lastAt, total: 0, peak: used, resets: 0))
            }
            let index = result.count - 1
            (result[index].resetsAt, result[index].duration) = (progress.resetsAt, progress.duration)
            (result[index].last, result[index].used, result[index].total) = (step.sample.lastAt, used, progress.total)
            (result[index].peak, result[index].resets) = (max(result[index].peak, used), progress.resetCardUses)
        }
        return result
    }
}

extension HistoryMerge.Cycle {
    fileprivate init(_ record: SyncCycle, member: SyncMember) {
        func date(_ time: Int64) -> Date { Date(milliseconds: Int(time)) }
        self.init(label: record.label, resetsAt: record.resetsAt.map(date), duration: record.duration, first: date(record.first), last: date(record.last),
                  total: record.total, peak: record.peak, resets: record.resets, closed: record.closed)
        members = [member]
    }
}

extension QuotaSample {
    init(_ s: SyncSample) {
        func date(_ time: Int64) -> Date { Date(milliseconds: Int(time)) }
        self.init(seriesID: s.series, unit: s.unit, firstAt: date(s.first), lastAt: date(s.last), value: s.value, resetsAt: s.resetsAt.map(date), duration: s.duration)
    }

    fileprivate func starting(at time: Date) -> QuotaSample {
        QuotaSample(seriesID: seriesID, unit: unit, firstAt: time, lastAt: lastAt, value: value, resetsAt: resetsAt, duration: duration)
    }
}
