import Foundation
import SQLite3
import Testing
@testable import PulseBar

private let week: TimeInterval = 7 * 86400

private func date(_ text: String) -> Date { try! Date(text, strategy: .iso8601) }

private func calendar(_ zone: String) -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: zone)!
    return calendar
}

private let utc = calendar("UTC")

/// 临时目录里的历史库，同时喂给周期表和变化点表。
private final class Box {
    let dir = FileManager.default.temporaryDirectory.appending(path: "pb-trend-\(UUID().uuidString)")
    let id = UUID()
    let cycles: QuotaHistoryStore
    let samples: QuotaSampleStore

    init() {
        cycles = QuotaHistoryStore(databaseURL: dir.appending(path: "quota-history.sqlite"))
        samples = QuotaSampleStore(databaseURL: cycles.dbURL)
    }

    deinit { try? FileManager.default.removeItem(at: dir) }

    func see(_ used: Double, at now: Date, resetsAt: Date?, id windowID: String = "weekly", duration: TimeInterval? = week) async throws {
        let window = QuotaWindow(id: windowID, label: LocalizedMessage("window.weekly"), usedPercent: used, resetsAt: resetsAt, duration: duration)
        cycles.recordImmediately(sourceID: id, providerID: "claude", windows: [window], now: now)
        var snapshot = ProviderSnapshot(fetchedAt: now)
        snapshot.windows = [window]
        try await samples.record(snapshot.readings, sourceID: id, at: now)
    }

    func rows(_ series: String = "weekly", now: Date) async throws -> [QuotaSample] { try await samples.load(id, now: now)[series] ?? [] }
}

private func amounts(_ trend: QuotaTrend?) -> [String: Double] {
    let format = Date.ISO8601FormatStyle(timeZone: .gmt).year().month().day()
    return Dictionary(uniqueKeysWithValues: (trend?.days ?? []).filter { $0.amount != 0 }.map {
        ($0.date.addingTimeInterval(12 * 3600).formatted(format), ($0.amount * 1000).rounded() / 1000)
    })
}

// MARK: - 记录

@Suite struct QuotaSampleTests {
    @Test func unchangedValueOnlyExtendsTheRow() async throws {
        let box = Box(), start = date("2026-12-14T00:00:00Z"), reset = start.addingTimeInterval(week)
        // 重置时间有几秒抖动，仍是同一周期。
        for minute in 0..<5 { try await box.see(12.345, at: start.addingTimeInterval(Double(minute) * 60), resetsAt: reset.addingTimeInterval(Double(minute))) }
        try await box.see(13, at: start.addingTimeInterval(300), resetsAt: reset)
        let rows = try await box.rows(now: start)
        #expect(rows.map(\.value) == [12.345, 13]) // 原值，不取整
        #expect(rows[0].firstAt == start)
        #expect(rows[0].lastAt == start.addingTimeInterval(240))
        #expect(rows[0].duration == week)
    }

    @Test func sameValueInNewCycleStartsANewRow() async throws {
        let box = Box(), reset = date("2026-12-14T00:00:00Z")
        try await box.see(20, at: reset.addingTimeInterval(-60), resetsAt: reset)
        try await box.see(20, at: reset.addingTimeInterval(60), resetsAt: reset.addingTimeInterval(week))
        #expect(try await box.rows(now: reset).count == 2)
    }

    @Test func shortWindowsAreNotSampled() async throws {
        let box = Box(), now = date("2026-12-14T00:00:00Z")
        try await box.see(20, at: now, resetsAt: nil, id: "5h", duration: 5 * 3600)
        #expect(try await box.samples.load(box.id, now: now).isEmpty)
    }

    @Test func removingASourceDeletesOnlyItsRows() async throws {
        let box = Box(), other = UUID(), now = date("2026-12-14T00:00:00Z")
        let reading = QuotaReading(seriesID: "weekly", unit: "percent", value: 1)
        try await box.samples.record([reading], sourceID: box.id, at: now)
        try await box.samples.record([reading], sourceID: other, at: now)
        try await box.samples.delete(box.id)
        #expect(try await box.samples.load(box.id, now: now).isEmpty)
        #expect(try await box.samples.load(other, now: now).count == 1)
    }

    /// 时钟往回拨很多时要报错，不能悄悄停止记录；校时的几秒不算。
    @Test func clockMovedBackIsReported() async throws {
        let box = Box(), now = date("2026-12-14T00:00:00Z")
        try await box.see(1, at: now, resetsAt: nil)
        try await box.see(2, at: now.addingTimeInterval(-5), resetsAt: nil)
        await #expect(throws: QuotaSampleError.self) { try await box.see(2, at: now.addingTimeInterval(-3600), resetsAt: nil) }
        #expect(try await box.rows(now: now).map(\.value) == [1])
    }

    @Test func failedWriteThrows() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "pb-trend-\(UUID().uuidString)")
        try Data("not a database, but long enough to be rejected as one".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let store = QuotaSampleStore(databaseURL: file)
        await #expect(throws: UsageError.self) {
            try await store.record([QuotaReading(seriesID: "weekly", unit: "percent", value: 1)], sourceID: UUID(), at: Date())
        }
    }

    /// 两张表在同一个文件里：另一个连接正在写时，周期记录要等它，不能丢。
    @Test func cycleTableWaitsForTheOtherWriter() async throws {
        let box = Box(), now = date("2026-12-14T00:00:00Z")
        try await box.see(1, at: now, resetsAt: nil)
        var other: OpaquePointer?
        #expect(sqlite3_open(box.cycles.dbURL.path, &other) == SQLITE_OK)
        defer { sqlite3_close(other) }
        #expect(sqlite3_exec(other, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK)
        let cycles = box.cycles, id = box.id
        let write = Task.detached {
            cycles.recordImmediately(sourceID: id, providerID: "claude",
                                     windows: [QuotaWindow(id: "other", label: LocalizedMessage("window.weekly"), usedPercent: 5, resetsAt: nil, duration: week)], now: now)
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(sqlite3_exec(other, "COMMIT", nil, nil, nil) == SQLITE_OK)
        await write.value
        #expect(box.cycles.records(sourceID: box.id, windowID: "other").count == 1)
    }

    @Test func deepSeekGivesEveryCurrencyAndPart() throws {
        let snapshot = try DeepSeekProvider().parse(Data(#"""
        {"balance_infos":[{"currency":"USD","total_balance":"12.50","granted_balance":"2.50","topped_up_balance":"10.00"},
                          {"currency":"CNY","total_balance":"3.00"}]}
        """#.utf8), now: Date())
        #expect(snapshot.readings.map(\.seriesID) == ["balance:CNY:total", "balance:USD:topped_up", "balance:USD:granted"])
        #expect(snapshot.readings.map(\.value) == [3, 10, 2.5])
        #expect(snapshot.readings.map(\.unit) == ["CNY", "USD", "USD"])
    }

    /// 旧版本写的缓存和来源列表里没有新字段。
    @Test func oldFilesStillDecode() throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let snapshot = try decoder.decode(ProviderSnapshot.self, from: Data(
            #"{"windows":[],"resetCredits":[],"balances":[],"notes":[],"fetchedAt":"2026-12-14T00:00:00Z"}"#.utf8))
        #expect(snapshot.readings.isEmpty)
        let source = try decoder.decode(QuotaSource.self, from: Data(
            #"{"id":"6B1B36E4-9C0D-4B0E-8B43-0C0B5C0E7E11","providerID":"claude","options":{},"addedAt":"2026-12-14T00:00:00Z"}"#.utf8))
        #expect(UsageLink.resolve([source])[source.id] == ["claude"])
    }
}

// MARK: - 推算

@Suite struct QuotaTrendTests {
    /// 验收 1：三周、每 10 分钟一次，含抖动和一张重置卡。各天之和等于 `quota_cycles` 的累计。
    @Test func dailySumsMatchTheCycleTable() async throws {
        let box = Box(), start = date("2026-11-30T09:00:00Z")
        try await box.see(0, at: start.addingTimeInterval(-600), resetsAt: start)
        var used = 0.0, now = start
        for tick in 0..<(3 * 7 * 24 * 6) {
            let cycle = tick / (7 * 24 * 6)
            now = start.addingTimeInterval(Double(tick) * 600 + 30)
            if tick % (7 * 24 * 6) == 0 { used = 0 }
            if tick == 1500 { used = 0 } // 重置卡
            used += Double((tick * 7919) % 13) / 100
            let jitter = tick % 17 == 0 ? -0.4 : 0
            try await box.see(max(0, used + jitter), at: now, resetsAt: start.addingTimeInterval(week * Double(cycle + 1) + Double(tick % 3)))
        }
        let trend = try #require(QuotaTrend.percent(try await box.rows(now: now), now: now, calendar: utc))
        let records = box.cycles.records(sourceID: box.id, windowID: "weekly")
        #expect(records.count == 4)
        #expect(records.map(\.resetCardUses).reduce(0, +) == 1)
        for record in records where record.totalUsedPercent > 0 {
            // 周期在 09:00 切换，按天分不开，用同一时刻切天的时区来对。
            let zoned = QuotaTrend.percent(try await box.rows(now: now), now: now, calendar: calendar("Etc/GMT+9"))!
            let sum = zoned.days.filter { $0.date >= record.startAt.addingTimeInterval(-3600) && $0.date < record.endAt.addingTimeInterval(-3600) }.reduce(0) { $0 + $1.amount }
            #expect(abs(sum - record.totalUsedPercent) <= 0.1)
        }
        #expect(abs(trend.days.reduce(0) { $0 + $1.amount } - records.reduce(0) { $0 + $1.totalUsedPercent }) <= 0.1)
    }

    /// 验收 3：换时区后每天的值变，总和不变。
    @Test func timeZoneMovesDaysButNotTheTotal() async throws {
        let box = Box(), start = date("2026-12-14T00:00:00Z"), reset = start.addingTimeInterval(week)
        for hour in 0..<72 { try await box.see(Double(hour), at: start.addingTimeInterval(Double(hour) * 1200 * 3), resetsAt: reset) }
        let now = start.addingTimeInterval(4 * 86400), rows = try await box.rows(now: now)
        let here = QuotaTrend.percent(rows, now: now, calendar: utc)!, there = QuotaTrend.percent(rows, now: now, calendar: calendar("Asia/Tokyo"))!
        #expect(here.days.map(\.amount).filter { $0 > 0 } != there.days.map(\.amount).filter { $0 > 0 })
        #expect(here.days.reduce(0) { $0 + $1.amount } == 71)
        #expect(there.days.reduce(0) { $0 + $1.amount } == 71)
    }

    @Test func newCycleCountsFromZeroAndBreaksTheLine() async throws {
        let box = Box(), reset = date("2026-12-16T12:00:00Z")
        try await box.see(50, at: reset.addingTimeInterval(-1200), resetsAt: reset)
        try await box.see(60, at: reset.addingTimeInterval(-600), resetsAt: reset)
        try await box.see(55, at: reset.addingTimeInterval(600), resetsAt: reset.addingTimeInterval(week)) // 只回落 5，靠重置时间认出来
        let trend = QuotaTrend.percent(try await box.rows(now: reset), now: reset.addingTimeInterval(700), calendar: utc)!
        #expect(amounts(trend) == ["2026-12-16": 10 + 55]) // 第一条记录的 50 不知道是哪天用的，不算
        #expect(trend.resets == [reset]) // 画在真正的重置时间，不是看到的那一刻
        #expect(Set(trend.points.map(\.segment)).count == 2)
    }

    @Test func resetCardKeepsWhatWasUsedBefore() async throws {
        let box = Box(), start = date("2026-12-16T00:00:00Z"), reset = start.addingTimeInterval(week)
        for (index, used) in [10.0, 80, 5, 25].enumerated() { try await box.see(used, at: start.addingTimeInterval(Double(index) * 600), resetsAt: reset) }
        let trend = QuotaTrend.percent(try await box.rows(now: start), now: start.addingTimeInterval(3000), calendar: utc)!
        #expect(amounts(trend) == ["2026-12-16": 70 + 5 + 20])
        #expect(trend.resets == [start.addingTimeInterval(1200)])
    }

    /// 抖动跨过零点，最后又停在低值：两天都不能因此变多或变少。
    @Test func smallDropsAreNoise() async throws {
        let box = Box(), start = date("2026-12-16T23:35:00Z"), reset = start.addingTimeInterval(week)
        for (index, used) in [40.0, 50, 42, 50, 51, 43].enumerated() { try await box.see(used, at: start.addingTimeInterval(Double(index) * 600), resetsAt: reset) }
        let trend = QuotaTrend.percent(try await box.rows(now: start), now: start.addingTimeInterval(3600), calendar: utc)!
        #expect(amounts(trend) == ["2026-12-16": 10, "2026-12-17": 1])
        #expect(trend.resets.isEmpty)
    }

    @Test func offlineAcrossMidnightIsMarkedOnTheDaySeen() async throws {
        let box = Box(), night = date("2026-12-16T22:00:00Z"), reset = night.addingTimeInterval(4 * 86400)
        try await box.see(10, at: night, resetsAt: reset)
        try await box.see(12, at: night.addingTimeInterval(3600), resetsAt: reset) // 隔了一小时，但没跨零点
        try await box.see(30, at: night.addingTimeInterval(12 * 3600), resetsAt: reset)
        try await box.see(31, at: night.addingTimeInterval(12 * 3600 + 600), resetsAt: reset)
        let trend = QuotaTrend.percent(try await box.rows(now: night), now: night.addingTimeInterval(13 * 3600), calendar: utc)!
        #expect(amounts(trend) == ["2026-12-16": 2, "2026-12-17": 19])
        #expect(trend.days.filter(\.includesOffline).map(\.date) == [date("2026-12-17T00:00:00Z")])
        #expect(trend.points.map(\.segment) == [0, 1, 2, 2]) // 没有数据的时段不连线
    }

    /// 刷新间隔内正好跨过零点不算离线。
    @Test func ordinaryRefreshAcrossMidnightIsNotOffline() async throws {
        let box = Box(), night = date("2026-12-16T23:55:00Z"), reset = night.addingTimeInterval(4 * 86400)
        try await box.see(10, at: night, resetsAt: reset)
        try await box.see(12, at: night.addingTimeInterval(900), resetsAt: reset)
        let trend = QuotaTrend.percent(try await box.rows(now: night), now: night.addingTimeInterval(1000), calendar: utc)!
        #expect(amounts(trend) == ["2026-12-17": 2])
        #expect(!trend.days.contains { $0.includesOffline })
    }

    /// 洛杉矶 2026-11-01 有 25 小时，按固定 24 小时切会把 23:30 归到第二天。
    @Test func daylightSavingDayHas25Hours() async throws {
        let box = Box(), zone = calendar("America/Los_Angeles"), reset = date("2026-11-05T00:00:00Z")
        try await box.see(1, at: date("2026-11-01T06:30:00Z"), resetsAt: reset)  // 10-31 23:30
        try await box.see(4, at: date("2026-11-01T07:30:00Z"), resetsAt: reset)  // 11-01 00:30
        try await box.see(9, at: date("2026-11-02T07:30:00Z"), resetsAt: reset)  // 11-01 23:30
        try await box.see(16, at: date("2026-11-02T08:30:00Z"), resetsAt: reset) // 11-02 00:30
        let now = date("2026-11-03T20:00:00Z")
        let trend = QuotaTrend.percent(try await box.rows(now: now), now: now, calendar: zone)!
        #expect(trend.days.suffix(4).map(\.amount) == [0, 8, 7, 0])
        #expect(trend.days.allSatisfy { zone.startOfDay(for: $0.date) == $0.date })
    }

    /// 曲线从图的左边界开始，而不是从图内第一次变化开始。
    @Test func lineStartsAtTheLeftEdge() async throws {
        let box = Box(), now = date("2026-12-22T12:00:00Z"), first = now.addingTimeInterval(-40 * 86400)
        try await box.see(20, at: first, resetsAt: nil, duration: nil)
        try await box.see(20, at: now.addingTimeInterval(-600), resetsAt: nil, duration: nil)
        try await box.see(21, at: now, resetsAt: nil, duration: nil)
        let trend = QuotaTrend.percent(try await box.rows(now: now), now: now, calendar: utc)!
        #expect(trend.points.first?.at == trend.days[0].date)
    }

    @Test func forecastFollowsThreeDayPace() async throws {
        func forecast(hours: Int, perHour: Double, from: Double = 0, resetIn: TimeInterval?) -> QuotaTrend.Forecast {
            let start = date("2026-12-14T00:00:00Z"), end = start.addingTimeInterval(Double(hours) * 3600)
            let rows = (0...hours).map {
                let at = start.addingTimeInterval(Double($0) * 3600)
                return QuotaSample(seriesID: "w", unit: "percent", firstAt: at, lastAt: at, value: from + Double($0) * perHour,
                                   resetsAt: resetIn.map(end.addingTimeInterval), duration: week)
            }
            return QuotaTrend.percent(rows, now: end, calendar: utc)!.forecast
        }
        let end = date("2026-12-16T00:00:00Z")
        #expect(forecast(hours: 5, perHour: 1, resetIn: 86400) == .collecting)
        #expect(forecast(hours: 48, perHour: 0.5, resetIn: 2 * 86400) == .atReset(48))
        #expect(forecast(hours: 48, perHour: 1, resetIn: 4 * 86400) == .runsOut(end.addingTimeInterval(52 * 3600)))
        #expect(forecast(hours: 48, perHour: 1, from: 52, resetIn: 86400) == .full)
        #expect(forecast(hours: 48, perHour: 1, resetIn: -60) == .stale)
        #expect(forecast(hours: 48, perHour: 0, resetIn: nil) == .idle)
    }

    /// “1%”只看当前周期，也不看还没统计到的 token。
    @Test func estimateSpanStaysInTheCurrentCycle() async throws {
        let box = Box(), reset = date("2026-12-16T12:00:00Z")
        try await box.see(50, at: reset.addingTimeInterval(-600), resetsAt: reset)
        for (minutes, used) in [(10.0, 2.0), (20, 6), (30, 9)] { try await box.see(used, at: reset.addingTimeInterval(minutes * 60), resetsAt: reset.addingTimeInterval(week)) }
        let rows = try await box.rows(now: reset)
        let span = QuotaTrend.percent(rows, now: reset.addingTimeInterval(2000), calendar: utc, usageAsOf: reset.addingTimeInterval(25 * 60))!.span
        #expect(span == QuotaTrend.Span(start: reset, end: reset.addingTimeInterval(25 * 60), gain: 6))
        #expect(QuotaTrend.percent(rows, now: reset, calendar: utc)!.span == nil)
    }

    // MARK: 余额

    @Test func topUpDoesNotCancelSpending() async throws {
        let box = Box(), start = date("2026-12-16T10:00:00Z")
        // (充值余额, 赠送余额)
        for (index, value) in [(10.0, 5.0), (8, 5), (58, 4), (55, 4)].enumerated() {
            try await box.samples.record([
                QuotaReading(seriesID: "balance:CNY:topped_up", unit: "CNY", value: value.0), QuotaReading(seriesID: "balance:CNY:granted", unit: "CNY", value: value.1),
            ], sourceID: box.id, at: start.addingTimeInterval(Double(index) * 600))
        }
        let now = start.addingTimeInterval(2 * 86400)
        let data = QuotaTrendData(samples: try await box.samples.load(box.id, now: now), now: now, calendar: utc, usageAsOf: nil)
        let trend = try #require(data.money.first?.trend)
        #expect(amounts(trend) == ["2026-12-16": 2 + 1 + 3])
        #expect(trend.days.map(\.topUp).reduce(0, +) == 50)
        #expect(trend.latest == 59)
        #expect(trend.points.first?.value == 15)
        #expect(trend.points.last?.value == 59)
        #expect(trend.dailySpend == 3) // 记录了两天
    }

    @Test func currencyWithMoneyComesFirst() async throws {
        let box = Box(), now = date("2026-12-16T10:00:00Z")
        try await box.samples.record([
            QuotaReading(seriesID: "balance:CNY:total", unit: "CNY", value: 0), QuotaReading(seriesID: "balance:USD:total", unit: "USD", value: 3),
        ], sourceID: box.id, at: now)
        let data = QuotaTrendData(samples: try await box.samples.load(box.id, now: now), now: now, calendar: utc, usageAsOf: nil)
        #expect(data.money.map(\.currency) == ["USD", "CNY"])
    }
}

// MARK: - 来源隔离

@Suite struct UsageLinkTests {
    private func source(_ provider: String, _ links: [String]? = nil) -> QuotaSource {
        QuotaSource(id: UUID(), providerID: provider, options: [:], usageSourceIDs: links, addedAt: Date())
    }

    @Test func oneUsageSourceBelongsToOneSubscriptionPerProvider() {
        let first = source("claude"), second = source("claude"), glm = source("glm", ["claude"]), balance = source("deepseek")
        #expect(UsageLink.resolve([first, second, glm, balance]) == [first.id: ["claude"], second.id: [], glm.id: ["claude"]])
        // 用户选过的优先于默认值，和添加顺序无关。
        let picked = source("claude", ["claude", "custom"])
        #expect(UsageLink.resolve([first, picked]) == [first.id: [], picked.id: ["claude", "custom"]])
    }

    @Test(arguments: [
        ("claude", "weekly", ["claude-opus-5-5"], ["glm-5.3", "gpt-6-sol"]),
        ("claude", "model:opus", ["claude-opus-5-5"], ["claude-sonnet-5-5"]),
        ("codex", "secondary", ["gpt-6-sol", "anything"], []),
        ("codex", "Spark-s", ["gpt-5.3-codex-spark"], ["gpt-5.3-codex"]),
        ("antigravity", "gemini-weekly", ["gemini-4-neon-h", "Gemini 4 Neon"], ["claude-opus-5-5", "gpt-oss-120b"]),
        ("antigravity", "3p-weekly", ["claude-opus-5-5", "gpt-oss-120b"], ["gemini-4-neon"]),
        ("antigravity", "gemini-argon-wtu-weekly", ["gemini-4-argon"], ["gemini-4-neon"]),
        ("glm", "weekly", ["glm-5.4", "GLM-4.6"], ["claude-opus-5-5"]),
        ("kimi", "plan", ["kimi-for-coding", "k3.1-pro"], ["claude-opus-5-5", "kling-1"]),
        ("minimax", "MiniMax-M3-weekly", ["MiniMax-M3", "MiniMax-M3[1m]"], ["MiniMax-M3.1-Flash", "MiniMax-M4"]),
        ("minimax", "MiniMax-M*-weekly", ["MiniMax-M3", "MiniMax-M4"], ["glm-5.4"]),
        ("minimax", "general-weekly", ["MiniMax-M4"], ["glm-5.4"]),
        ("minimax", "speech-hd-weekly", [], ["MiniMax-M4"]),
        ("deepseek", "", [], ["deepseek-chat"]),
    ]) func modelsPerWindow(provider: String, window: String, included: [String], excluded: [String]) {
        for model in included { #expect(UsageLink.includes(model: model, providerID: provider, windowID: window), "\(model)") }
        for model in excluded { #expect(!UsageLink.includes(model: model, providerID: provider, windowID: window), "\(model)") }
        #expect(UsageLink.includes(model: nil, providerID: provider, windowID: window) == (window == "secondary"))
    }

    /// 验收 2：`~/.claude` 里的 glm-* 不算进 Claude；按时间段合计去重、含头不含尾。
    @Test func tokensAreSplitByModelAndTime() async throws {
        let box = try UsageTests.Sandbox()
        try box.write(UsageTests.claudeLog,
            UsageTests.claude("a", at: "2026-12-20T10:00:00.000Z") + UsageTests.claude("b", at: "2026-12-20T12:00:00.000Z")
                + UsageTests.claude("g", at: "2026-12-20T10:30:00.000Z").replacing("claude-opus-5-5", with: "glm-5.3"))
        try box.write(".claude/projects/p/fork.jsonl", UsageTests.claude("a", session: "s2", at: "2026-12-20T10:00:00.000Z"))
        try await box.scan()
        let isClaude: @Sendable (String?) -> Bool = { UsageLink.includes(model: $0, providerID: "claude", windowID: "weekly") }
        let day = try box.summary().daily(sources: ["claude"], calendar: .current, includes: isClaude)
        #expect(day.values.map(\.tokens) == [137 * 2])
        #expect(try box.summary().daily(sources: ["claude"], calendar: .current) { UsageLink.includes(model: $0, providerID: "glm", windowID: nil) }.values.map(\.tokens) == [137])
        #expect(try box.summary().daily(sources: ["codex"], calendar: .current) { _ in true }.isEmpty)

        let ten = date("2026-12-20T10:00:00Z").milliseconds, noon = date("2026-12-20T12:00:00Z").milliseconds
        let totals = try UsageStore(url: box.database).totals(of: [
            UsageStore.Span(range: ten..<noon, includes: isClaude), UsageStore.Span(range: ten..<(noon + 1), includes: isClaude),
            UsageStore.Span(range: ten..<(noon + 1), includes: { _ in true }),
        ], sources: ["claude"])
        #expect(totals.map(\.tokens) == [137, 137 * 2, 137 * 3])
        #expect(totals[2].unpricedTokens == 0)
        #expect(totals[0].cost > 0)
    }
}
