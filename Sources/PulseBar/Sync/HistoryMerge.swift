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

    /// 晚于现在的先不显示：对方的时钟可能快几分钟。
    static func samples(_ sources: [Source], now: Date = .distantFuture) -> [String: [QuotaSample]] {
        var groups: [String: [(member: SyncMember, rows: [QuotaSample])]] = [:]
        for source in sources.sorted(by: { $0.member < $1.member }) {
            for (group, rows) in Dictionary(grouping: source.samples, by: group) { groups[group, default: []].append((source.member, rows)) }
        }
        return Dictionary(grouping: groups.values.flatMap { relay($0, now: now) }.sorted { $0.firstAt < $1.firstAt }, by: \.seriesID)
    }

    /// 每个百分比窗口一组；同一币种的余额合起来一组，充值和赠送要一起看。
    private static func group(_ sample: QuotaSample) -> String { sample.unit == QuotaReading.percentUnit ? sample.seriesID : "balance:\(sample.unit)" }

    /// 一段读数：从 `from` 到 `to` 每次读到的都是 `state`。余额分几项时一次读数有好几行，所以合并时只看它，不逐行看，
    /// 否则会拼出从没读到过的半份余额。
    private struct Span {
        let from: Date
        var to: Date
        let state: [QuotaSample]
    }

    /// 一个来源一直在看的时间段。
    private struct Stretch {
        let member: SyncMember
        var rows: [QuotaSample]
        var end: Date
        var start: Date { rows[0].firstAt }

        /// 把行还原成读数，行已按 `firstAt` 排好。行只在连续看到时才延长，所以相邻两个端点上在场的行相同，才说明中间也一样；
        /// 不同就是两次读数之间，那时没有读数。
        func spans() -> [Span] {
            var spans: [Span] = [], active: [QuotaSample] = [], next = 0
            for time in Set(rows.flatMap { [$0.firstAt, $0.lastAt] }).sorted() {
                active.removeAll { $0.lastAt < time }
                while next < rows.count, rows[next].firstAt <= time {
                    active.append(rows[next])
                    next += 1
                }
                if spans.last?.state == active { spans[spans.count - 1].to = time } else { spans.append(Span(from: time, to: time, state: active)) }
            }
            return spans
        }
    }

    private static func relay(_ sources: [(member: SyncMember, rows: [QuotaSample])], now: Date) -> [QuotaSample] {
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

        // `before`：已经用上的读数，跨过交接也留着。
        var result: [QuotaSample] = [], reached = Date.distantPast, before: [Span] = []
        while true {
            stretches.removeAll { $0.end <= reached }
            guard let index = stretches.indices.min(by: {
                let (a, b) = (stretches[$0], stretches[$1])
                return (max(a.start, reached), b.end, a.member) < (max(b.start, reached), a.end, b.member)
            }) else { return result }
            let next = stretches.remove(at: index), spans = next.spans()
            // 整段都是旧读数：当它没有。
            guard let first = spans.firstIndex(where: { $0.to > reached && !($0.to <= reached.addingTimeInterval(skew) && isStale($0, after: before)) }) else { continue }
            let used = spans[first]
            // 第一段没有上一段，`reached` 是最早的时刻，不能换算成毫秒。
            let from = before.isEmpty ? used.from : max(used.from, Date(milliseconds: Int(reached.milliseconds + 1)))
            if from <= now, let last = spans.last(where: { $0.from <= now }) {
                let to = min(last.to, now)
                for row in next.rows where row.lastAt >= from && row.firstAt <= to { result.append(row.clipped(from, to)) }
            }
            reached = next.end
            before += spans[first...]
        }
    }

    /// 时钟有误差，刚接手的几分钟里可能还在报上一段已经经过的旧读数：落在最近 5 分钟用过的读数的范围里，又不等于最后用的那个。
    private static func isStale(_ span: Span, after before: [Span]) -> Bool {
        guard let last = before.last, order(last.state, span.state) != 0 else { return false }
        let since = span.from.addingTimeInterval(-skew), recent = before.reversed().prefix { $0.to >= since }.map { order($0.state, span.state) }
        return recent.contains { $0 <= 0 } && recent.contains { $0 >= 0 }
    }

    /// 余额比各项之和；百分比先比周期，周期靠后的在后。只有一个有重置时间的，不知道是不是同一周期，比不出先后（NaN）。
    private static func order(_ a: [QuotaSample], _ b: [QuotaSample]) -> Double {
        guard a[0].unit == QuotaReading.percentUnit else { return a.reduce(0) { $0 + $1.value } - b.reduce(0) { $0 + $1.value } }
        guard (a[0].resetsAt == nil) == (b[0].resetsAt == nil) else { return .nan }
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

    /// 一个窗口的每一轮，从旧到新。`curve` 是这个窗口合并后的变化点；短窗口没有。
    /// 同一个窗口 ID 的时长可能变过（Codex 的主窗口从每周变成 5 小时），短周期和长周期各算各的。
    static func cycles(_ window: String, isShort: Bool, sources: [Source], curve: [QuotaSample]) -> [Cycle] {
        var result = isShort ? [] : replay(curve)
        var records: [(member: SyncMember, record: SyncCycle)] = []
        for source in sources {
            // 变化点从头盖住的记录，曲线已经算过了。短窗口不记变化点。
            let covered = isShort ? .max : source.samples.filter { $0.seriesID == window }.map(\.firstAt.milliseconds).min() ?? .max
            records += source.cycles.filter { $0.window == window && $0.first < covered && QuotaHistoryStore.isShortWindow(id: window, duration: $0.duration) == isShort }.map { (source.member, $0) }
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
            result[index].incomplete = result[index].closed && !isShort && cycle.total < 99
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

    fileprivate func clipped(_ from: Date, _ to: Date) -> QuotaSample {
        QuotaSample(seriesID: seriesID, unit: unit, firstAt: max(firstAt, from), lastAt: min(lastAt, to), value: value, resetsAt: resetsAt, duration: duration)
    }
}
