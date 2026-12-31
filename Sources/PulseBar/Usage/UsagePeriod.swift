import Foundation

/// 日历上的一天，不带时区：换了统计时区，选的还是这一天。
struct CalendarDay: Hashable, Comparable, Sendable {
    let year, month, day: Int

    init(year: Int, month: Int, day: Int) { (self.year, self.month, self.day) = (year, month, day) }

    /// `date` 在 `calendar` 的时区里是哪天。
    init(_ date: Date, _ calendar: Calendar) {
        let parts = Self.gregorian(calendar).dateComponents([.year, .month, .day], from: date)
        self.init(year: parts.year!, month: parts.month!, day: parts.day!)
    }

    /// 当天正午。有的地方夏令时从零点开始，那天没有零点，正午总是有的。
    func noon(_ calendar: Calendar) -> Date { Self.gregorian(calendar).date(from: DateComponents(year: year, month: month, day: day, hour: 12))! }

    static func < (a: Self, b: Self) -> Bool { (a.year, a.month, a.day) < (b.year, b.month, b.day) }

    /// 系统用佛历、伊斯兰历时，月份和日期仍按公历。
    static func gregorian(_ calendar: Calendar) -> Calendar {
        var result = Calendar(identifier: .gregorian)
        result.timeZone = calendar.timeZone
        return result
    }
}

/// 用量页看哪段时间。规则见 docs/local-usage.md 第二十节，两端相同。
enum UsagePeriod: Hashable, Identifiable, Sendable {
    /// 到今天为止的几天。
    case recent(UsageRange)
    case thisMonth, lastMonth
    /// 首尾两天都算在内。
    case custom(CalendarDay, CalendarDay)

    static let shortcuts = UsageRange.allCases.map(Self.recent)
    /// 可以选到多早：再早还没有这些工具。
    static let earliest = CalendarDay(year: 2020, month: 1, day: 1)

    var id: Self { self }

    /// 第一天和最后一天。最后一天不超过今天。
    func bounds(now: Date, calendar: Calendar) -> (first: CalendarDay, last: CalendarDay) {
        let today = CalendarDay(now, calendar)
        switch self {
        case let .recent(range):
            return (CalendarDay(calendar.date(byAdding: .day, value: 1 - range.dayCount, to: today.noon(calendar))!, calendar), today)
        case .thisMonth:
            return (CalendarDay(year: today.year, month: today.month, day: 1), today)
        case .lastMonth:
            let first = CalendarDay(year: today.year, month: today.month, day: 1)
            let last = CalendarDay(CalendarDay.gregorian(calendar).date(byAdding: .day, value: -1, to: first.noon(calendar))!, calendar)
            return (CalendarDay(year: last.year, month: last.month, day: 1), last)
        case let .custom(first, last):
            return (min(first, last, today), min(max(first, last), today)) // 换到更西的时区，选的那天可能还没到
        }
    }

    /// 每天的零点，从旧到新；和 `end`（最后一天的下一个零点）。最后一天是今天时没有 `end`：时钟回拨留下的“未来”记录归今天。
    func days(now: Date, calendar: Calendar) -> (starts: [Date], end: Date?) {
        let (first, last) = bounds(now: now, calendar: calendar), gregorian = CalendarDay.gregorian(calendar)
        let noon = first.noon(calendar), count = gregorian.dateComponents([.day], from: noon, to: last.noon(calendar)).day! + 1
        let starts = (0...count).map { gregorian.startOfDay(for: gregorian.date(byAdding: .day, value: $0, to: noon)!) }
        return (Array(starts.dropLast()), last == CalendarDay(now, calendar) ? nil : starts.last)
    }
}

/// 趋势图的一根柱子。
struct UsageBar: Identifiable, Equatable, Sendable {
    enum Unit: String { case day, week, month }

    /// 里面第一天的零点。
    let start: Date
    var totals = UsageTotals()
    var id: Date { start }

    /// 天数多了按周、按月合并，柱子才看得清。首尾两根可能不满一周、一月。
    static func unit(days: Int) -> Unit { days <= 62 ? .day : days <= 400 ? .week : .month }

    static func bars(_ days: [UsageDay], calendar: Calendar) -> [UsageBar] {
        let unit = unit(days: days.count)
        var gregorian = CalendarDay.gregorian(calendar)
        gregorian.firstWeekday = calendar.firstWeekday
        return days.reduce(into: []) { bars, day in
            let isFirst = switch unit {
            case .day: true
            case .week: gregorian.component(.weekday, from: day.date) == gregorian.firstWeekday
            case .month: gregorian.component(.day, from: day.date) == 1
            }
            if isFirst || bars.isEmpty { bars.append(UsageBar(start: day.date)) }
            bars[bars.count - 1].totals += day.totals
        }
    }
}
