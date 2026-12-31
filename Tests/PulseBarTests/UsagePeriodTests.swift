import Foundation
import Testing
@testable import PulseBar

/// 本月、上月和自选日期。两端共用 `Tests/Fixtures/usage/periods.json`，里面的时刻由 Python 的 zoneinfo 算出。
struct UsagePeriodTests {
    struct Sample: Decodable, CustomTestStringConvertible {
        struct Long: Decodable {
            let day: String, hours: Double
            init(from decoder: any Decoder) throws {
                var item = try decoder.unkeyedContainer()
                (day, hours) = try (item.decode(String.self), item.decode(Double.self))
            }
        }
        let name, now, timeZone, period, first, last: String
        let from, through: String?
        let days: Int
        let start: Int64
        let end: Int64?
        let longDays: [Long]
        var testDescription: String { name }
    }

    static let samples = try! JSONDecoder().decode([Sample].self, from: Data(contentsOf: URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../Fixtures/usage/periods.json")))

    static func day(_ text: String) -> CalendarDay {
        let parts = text.split(separator: "-").map { Int($0)! }
        return CalendarDay(year: parts[0], month: parts[1], day: parts[2])
    }

    static func calendar(_ zone: String, _ identifier: Calendar.Identifier = .gregorian) -> Calendar {
        var calendar = Calendar(identifier: identifier)
        calendar.timeZone = TimeZone(identifier: zone)!
        return calendar
    }

    /// 系统用佛历时也一样。
    @Test(arguments: samples, [Calendar.Identifier.gregorian, .buddhist]) func followsTheCalendar(_ sample: Sample, identifier: Calendar.Identifier) throws {
        let calendar = Self.calendar(sample.timeZone, identifier), now = try Date(sample.now, strategy: .iso8601)
        let period: UsagePeriod = switch sample.period {
        case "thisMonth": .thisMonth
        case "lastMonth": .lastMonth
        default: .custom(Self.day(sample.from!), Self.day(sample.through!))
        }
        let bounds = period.bounds(now: now, calendar: calendar), (starts, end) = period.days(now: now, calendar: calendar)
        #expect(bounds.first == Self.day(sample.first) && bounds.last == Self.day(sample.last))
        #expect(starts.count == sample.days && starts[0].milliseconds == sample.start && end?.milliseconds == sample.end)
        #expect(starts.map { CalendarDay($0, calendar) } == Array(Set(starts.map { CalendarDay($0, calendar) })).sorted()) // 一天不少，也不重复
        for long in sample.longDays {
            let index = try #require(starts.firstIndex { CalendarDay($0, calendar) == Self.day(long.day) }), next = index + 1 < starts.count ? starts[index + 1] : end!
            #expect(next.timeIntervalSince(starts[index]) == long.hours * 3600)
        }
    }

    /// 快捷范围和原来的分天一致。
    @Test func shortcutsMatchTheSummary() {
        let now = Date(milliseconds: 1_798_000_000_000)
        for zone in ["Asia/Shanghai", "America/New_York", "America/Santiago", "Asia/Kathmandu"] {
            let calendar = Self.calendar(zone), all = UsageSummary.days(endingAt: now, calendar: calendar)
            for range in UsageRange.allCases {
                let (starts, end) = UsagePeriod.recent(range).days(now: now, calendar: calendar)
                #expect(starts == Array(all.suffix(range.dayCount)) && end == nil)
            }
        }
    }

    /// 天数多了合并成周、月，不丢不重；头尾不满的也单独成柱。
    @Test func longPeriodsAreGrouped() {
        var calendar = Self.calendar("Asia/Shanghai")
        calendar.firstWeekday = 2
        func bars(_ first: String, _ last: String) -> [UsageBar] {
            let days = UsagePeriod.custom(Self.day(first), Self.day(last)).days(now: Date(milliseconds: 1_798_600_000_000), calendar: calendar).starts
            return UsageBar.bars(days.map { UsageDay(date: $0, totals: UsageTotals(input: 1)) }, calendar: calendar)
        }
        #expect(bars("2026-10-01", "2026-12-01").count == 62)
        let weeks = bars("2026-07-01", "2026-12-01") // 7 月 1 日是周三
        #expect(weeks.map(\.totals.input).prefix(2) == [5, 7] && weeks.map(\.totals.input).reduce(0, +) == 154 && weeks.last?.totals.input == 2)
        let months = bars("2025-01-15", "2026-12-15")
        #expect(months.count == 24 && months.first?.totals.input == 17 && months.last?.totals.input == 15)
    }

    // MARK: 界面用的状态

    /// 换时间、时区、项目后，显示和导出总是同一段；切回快捷范围马上就有。
    @MainActor @Test func thePageAndTheFileShowTheSameDays() async throws {
        let box = try UsageRollupTests.Box(), calendar = Self.calendar("UTC"), today = CalendarDay(Date(), calendar)
        let lastMonth = UsagePeriod.lastMonth.bounds(now: Date(), calendar: calendar)
        // 上月最后一天的 20 点和本月第一天的 1 点（UTC），另有一条很早以前的
        let last = lastMonth.last.noon(calendar).addingTimeInterval(8 * 3600), first = lastMonth.last.noon(calendar).addingTimeInterval(13 * 3600)
        for (id, date, project, model, output) in [("1", last, "/a", "claude-opus-5-6", 10), ("2", first, "/b", "claude-opus-5-6", 20), ("3", CalendarDay(year: 2024, month: 2, day: 29).noon(calendar), "/a", "unpriced", 40)] {
            try box.usage.db.execute("INSERT INTO usage_events VALUES ('claude','l','\(id)',\(date.milliseconds),'s','\(project)','\(model)',NULL,0,\(output),NULL,0,0,0,NULL,NULL)")
        }
        let defaults = try #require(UserDefaults(suiteName: "pb-test-\(UUID().uuidString)"))
        let state = AppState(defaults: defaults, quotaStore: QuotaStore(defaults: defaults, directory: box.home.appending(path: "quota")), usageSources: UsageSourceConfig(), usageDatabaseURL: box.database)
        func check(_ tokens: Int, _ note: String, name: String? = nil) async throws {
            for _ in 0..<300 where state.shownUsage.map({ $0.summary.totals(last: $0.days).tokens }) != tokens { try await Task.sleep(for: .milliseconds(10)) }
            let shown = try #require(state.shownUsage), file = try await state.usageCSV()
            #expect(shown.summary.totals(last: shown.days).tokens == tokens, "\(note)")
            let rows = String(decoding: file.data, as: UTF8.self).split(separator: "\r\n").dropFirst().map { $0.split(separator: ",", omittingEmptySubsequences: false) }
            #expect(rows.map { Int($0[6])! }.reduce(0, +) == tokens, "\(note)")
            if let name { #expect(file.name == "PulseBar-\(name).csv", "\(note)") }
        }
        state.timeZoneID = "UTC"
        state.usagePeriod = .lastMonth
        #expect(state.shownUsage == nil) // 还没算好时不拿别的时间的数字顶替
        try await check(10, "上月")
        state.usagePeriod = .thisMonth
        try await check(20, "本月")
        state.usagePeriod = .custom(lastMonth.last, today)
        try await check(30, "含首尾")
        state.usageProject = .path("/b")
        try await check(20, "只看一个项目")
        state.usageProject = nil
        state.usagePeriod = .custom(Self.day("2024-02-29"), Self.day("2024-02-29"))
        try await check(40, "18 周以前的闰日", name: "2024-02-29")
        #expect(state.shownUsage?.summary.totals(last: 1).priceCoverage == UsageTotals.PriceCoverage.none)
        // UTC 的 20 点在上海已经是第二天，也就是本月。
        state.timeZoneID = "Asia/Shanghai"
        state.usagePeriod = .lastMonth
        try await check(0, "换时区")
        state.usagePeriod = .recent(.today)
        #expect(state.shownUsage?.days == 1)
    }
}
