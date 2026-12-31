import AppKit
import Foundation
import SQLite3
import SwiftUI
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
    let store: QuotaHistoryStore
    var database: URL { dir.appending(path: "quota-history.sqlite") }

    init(busyTimeout: Int32 = 5000) {
        store = QuotaHistoryStore(databaseURL: dir.appending(path: "quota-history.sqlite"), busyTimeout: busyTimeout)
    }

    deinit { try? FileManager.default.removeItem(at: dir) }

    func see(_ used: Double, at now: Date, resetsAt: Date?, id windowID: String = "weekly", duration: TimeInterval? = week) async throws {
        let window = QuotaWindow(id: windowID, label: LocalizedMessage("window.weekly"), usedPercent: used, resetsAt: resetsAt, duration: duration)
        var snapshot = ProviderSnapshot(fetchedAt: now)
        snapshot.windows = [window]
        try await store.record(sourceID: id, providerID: "claude", snapshot: snapshot, at: now)
    }

    /// `parts`：分项名 → 金额。
    func see(balance parts: [BalanceAmount.Kind: Double], currency: String = "CNY", at now: Date) async throws {
        var snapshot = ProviderSnapshot(fetchedAt: now)
        snapshot.balanceAmounts = parts.map { BalanceAmount(currency: currency, kind: $0, value: Decimal($1)) }
        try await store.record(sourceID: id, providerID: "deepseek", snapshot: snapshot, at: now)
    }

    func money(now: Date) async throws -> [QuotaTrendData.Money] {
        QuotaTrendData(samples: try await store.samples(id, now: now), now: now, calendar: utc, usageAsOf: nil).money
    }

    func rows(_ series: String = "weekly", now: Date) async throws -> [QuotaSample] { try await store.samples(id, now: now)[series] ?? [] }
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
        #expect(try await box.store.samples(box.id, now: now).isEmpty)
    }

    @Test func removingASourceDeletesOnlyItsRows() async throws {
        let box = Box(), other = UUID(), now = date("2026-12-14T00:00:00Z")
        try await box.see(1, at: now, resetsAt: nil)
        var snapshot = ProviderSnapshot(fetchedAt: now)
        snapshot.windows = [QuotaWindow(id: "weekly", label: LocalizedMessage("window.weekly"), usedPercent: 1, resetsAt: nil, duration: week)]
        try await box.store.record(sourceID: other, providerID: "claude", snapshot: snapshot, at: now)
        try await box.store.removeSource(box.id)
        #expect(try await box.store.samples(box.id, now: now).isEmpty)
        #expect(box.store.records(sourceID: box.id, windowID: "weekly").isEmpty)
        #expect(try await box.store.samples(other, now: now).count == 1)
        #expect(box.store.records(sourceID: other, windowID: "weekly").count == 1)
    }

    /// 时钟往回拨很多时要报错，不能悄悄停止记录。
    @Test func clockMovedBackIsReported() async throws {
        let box = Box(), now = date("2026-12-14T00:00:00Z")
        try await box.see(1, at: now, resetsAt: nil)
        await #expect(throws: QuotaSampleError.self) { try await box.see(2, at: now.addingTimeInterval(-3600), resetsAt: nil) }
        #expect(try await box.rows(now: now).map(\.value) == [1])
    }

    /// 小幅回拨：两张表要么都收，要么都不收。只有周期表收下的话，它会多算一次重置卡。
    @Test func smallClockStepIsRejectedByBothTables() async throws {
        let box = Box(), now = date("2026-12-14T00:00:00Z"), reset = now.addingTimeInterval(4 * 86400)
        try await box.see(60, at: now, resetsAt: reset)
        try await box.see(5, at: now.addingTimeInterval(-3), resetsAt: reset)
        try await box.see(61, at: now.addingTimeInterval(60), resetsAt: reset)
        #expect(try await box.rows(now: now).map(\.value) == [60, 61])
        let record = try #require(box.store.records(sourceID: box.id, windowID: "weekly").first)
        #expect((record.totalUsedPercent, record.resetCardUses, record.sampleCount) == (61, 0, 2))
    }

    @Test func failedWriteThrows() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "pb-trend-\(UUID().uuidString)")
        try Data("not a database, but long enough to be rejected as one".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let store = QuotaHistoryStore(databaseURL: file)
        var snapshot = ProviderSnapshot(fetchedAt: Date())
        snapshot.windows = [QuotaWindow(id: "weekly", label: LocalizedMessage("window.weekly"), usedPercent: 1, resetsAt: nil, duration: week)]
        await #expect(throws: UsageError.self) { try await store.record(sourceID: UUID(), providerID: "claude", snapshot: snapshot, at: Date()) }
    }

    /// 等锁超时：报错，两张表都不变；锁放开后下一次照常记。
    @Test func lockTimeoutLeavesBothTablesUntouched() async throws {
        let box = Box(busyTimeout: 50), now = date("2026-12-14T00:00:00Z"), reset = now.addingTimeInterval(4 * 86400)
        try await box.see(10, at: now, resetsAt: reset)
        var other: OpaquePointer?
        #expect(sqlite3_open(box.database.path, &other) == SQLITE_OK)
        defer { sqlite3_close(other) }
        #expect(sqlite3_exec(other, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK)
        await #expect(throws: UsageError.self) { try await box.see(20, at: now.addingTimeInterval(60), resetsAt: reset) }
        #expect(sqlite3_exec(other, "COMMIT", nil, nil, nil) == SQLITE_OK)
        #expect(try await box.rows(now: now).map(\.value) == [10])
        #expect(box.store.records(sourceID: box.id, windowID: "weekly").map(\.totalUsedPercent) == [10])
        try await box.see(30, at: now.addingTimeInterval(120), resetsAt: reset)
        #expect(try await box.rows(now: now).map(\.value) == [10, 30])
        #expect(box.store.records(sourceID: box.id, windowID: "weekly").map(\.totalUsedPercent) == [30])
    }

    /// 写到一半失败：先写的周期表也要撤销。
    @Test func failureInTheSecondTableUndoesTheFirst() async throws {
        let box = Box(), now = date("2026-12-14T00:00:00Z")
        try await box.see(10, at: now, resetsAt: nil)
        var other: OpaquePointer?
        #expect(sqlite3_open(box.database.path, &other) == SQLITE_OK)
        defer { sqlite3_close(other) }
        #expect(sqlite3_exec(other, "CREATE TRIGGER stop BEFORE INSERT ON quota_samples BEGIN SELECT RAISE(ABORT, 'stop'); END", nil, nil, nil) == SQLITE_OK)
        await #expect(throws: UsageError.self) { try await box.see(20, at: now.addingTimeInterval(60), resetsAt: nil) }
        #expect(box.store.records(sourceID: box.id, windowID: "weekly").map(\.totalUsedPercent) == [10])
    }

    /// 厂商的重置时间每次漂 4 小时：都在容差内，但只留最后一个就成了一步 8 小时，会误判换周。
    @Test func driftingResetTimeIsNotANewCycle() async throws {
        let box = Box(), start = date("2026-12-14T00:00:00Z"), reset = start.addingTimeInterval(4 * 86400)
        for (index, used) in [0.0, 40, 60, 60].enumerated() {
            try await box.see(used, at: start.addingTimeInterval(Double(index) * 600), resetsAt: reset.addingTimeInterval(Double(max(0, index - 1)) * 4 * 3600))
        }
        let trend = QuotaTrend.percent(try await box.rows(now: start), now: start.addingTimeInterval(3000), calendar: utc)!
        #expect(amounts(trend) == ["2026-12-14": 60])
        #expect(trend.resets.isEmpty)
    }

    /// 随机漂移、抖动、重置和断线：合并后重放的结果和逐次记录一致，也和周期表一致。
    @Test(arguments: 0..<8) func mergedRowsReplayLikeRawReadings(seed: Int) async throws {
        var state = UInt64(seed + 1) &* 0x9E37_79B9_7F4A_7C15
        func random(_ bound: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % UInt64(bound))
        }
        let box = Box()
        var now = date("2026-11-20T00:00:00Z"), used = 0.0, reset = now.addingTimeInterval(week), raw: [QuotaSample] = []
        for _ in 0..<400 {
            now += [120, 600, 1700, 1900, 40_000][random(12) < 10 ? random(3) : 3 + random(2)]
            if now >= reset { reset += week; used = 0 }
            if random(3) == 0 { used += Double(random(6)) }
            if random(60) == 0 { used = 0 }
            reset += Double(random(5) - 2) * (random(2) == 0 ? 3600 : 7) // 几小时的漂移和几秒的抖动都有
            let anchor = random(10) == 0 ? nil : reset
            try await box.see(used, at: now, resetsAt: anchor)
            raw.append(QuotaSample(seriesID: "weekly", unit: "percent", firstAt: now, lastAt: now, value: used, resetsAt: anchor, duration: week))
        }
        let merged = try await box.rows(now: now)
        #expect(merged.count < raw.count)
        let a = QuotaTrend.replay(raw), b = QuotaTrend.replay(merged)
        #expect(a.last?.progress == b.last?.progress)
        #expect(a.filter { $0.kind == .newCycle }.map(\.sample.firstAt) == b.filter { $0.kind == .newCycle }.map(\.sample.firstAt))
        #expect(a.filter { $0.kind == .resetCard }.map(\.sample.firstAt) == b.filter { $0.kind == .resetCard }.map(\.sample.firstAt))
        #expect(a.compactMap(\.resetAt) == b.compactMap(\.resetAt))
        #expect(a.compactMap(\.cycleStart) == b.compactMap(\.cycleStart))
        let whole = QuotaTrend.percent(raw, now: now, calendar: utc, usageAsOf: now)!, stored = QuotaTrend.percent(merged, now: now, calendar: utc, usageAsOf: now)!
        #expect((whole.days, whole.span, whole.resets) == (stored.days, stored.span, stored.resets))
        let cycles = box.store.records(sourceID: box.id, windowID: "weekly")
        #expect(cycles.count == a.filter { $0.kind == .newCycle }.count + 1)
        #expect(cycles.first { !$0.isClosed }?.totalUsedPercent == b.last?.progress.total)
    }

    /// 隔很久又看到同一个值：不知道中间发生过什么，曲线要断开。
    @Test func sameValueAfterAGapStartsANewRow() async throws {
        let box = Box(), start = date("2026-12-14T00:00:00Z"), reset = start.addingTimeInterval(4 * 86400)
        try await box.see(30, at: start, resetsAt: reset)
        try await box.see(30, at: start.addingTimeInterval(1800), resetsAt: reset)
        try await box.see(30, at: start.addingTimeInterval(1800 + 25 * 3600), resetsAt: reset)
        let rows = try await box.rows(now: start)
        #expect(rows.count == 2)
        let trend = QuotaTrend.percent(rows, now: start.addingTimeInterval(2 * 86400), calendar: utc)!
        #expect(trend.points.map(\.segment) == [0, 0, 1])
        #expect(amounts(trend).isEmpty)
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
        #expect(source.root == nil)
        #expect(UsageLink.resolve([source], usage: UsageSource.builtIn())[source.id] == ["claude"])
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
        let records = box.store.records(sourceID: box.id, windowID: "weekly")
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
        #expect(trend.resets.map(\.at) == [reset]) // 画在真正的重置时间，不是看到的那一刻
        #expect(Set(trend.points.map(\.segment)).count == 2)
    }

    @Test func resetCardKeepsWhatWasUsedBefore() async throws {
        let box = Box(), start = date("2026-12-16T00:00:00Z"), reset = start.addingTimeInterval(week)
        for (index, used) in [10.0, 80, 5, 25].enumerated() { try await box.see(used, at: start.addingTimeInterval(Double(index) * 600), resetsAt: reset) }
        let trend = QuotaTrend.percent(try await box.rows(now: start), now: start.addingTimeInterval(3000), calendar: utc)!
        #expect(amounts(trend) == ["2026-12-16": 70 + 5 + 20])
        #expect(trend.resets.map(\.at) == [start.addingTimeInterval(1200)])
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
        let now = date("2026-12-22T12:00:00Z")
        let rows = [(-40 * 86400.0, -600.0, 20.0), (0, 0, 21)].map { from, to, value in
            QuotaSample(seriesID: "weekly", unit: "percent", firstAt: now.addingTimeInterval(from), lastAt: now.addingTimeInterval(to), value: value)
        }
        let trend = QuotaTrend.percent(rows, now: now, calendar: utc)!
        #expect(trend.points.first?.at == trend.days[0].date)
        let balance = QuotaTrend.balance([rows], now: now, calendar: utc)!
        #expect(balance.points.map(\.at) == trend.points.map(\.at))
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

    /// 隔了好几周才恢复：重置画在当前周期的起点，“1%”不能把中间几周的 token 算进来。
    @Test func skippedCyclesStayOutOfTheCurrentOne() async throws {
        let box = Box(), firstReset = date("2026-11-25T12:00:00Z"), start = firstReset.addingTimeInterval(3 * week), seen = start.addingTimeInterval(86400)
        try await box.see(50, at: firstReset.addingTimeInterval(-86400), resetsAt: firstReset)
        try await box.see(20, at: seen, resetsAt: start.addingTimeInterval(week))
        try await box.see(26, at: seen.addingTimeInterval(600), resetsAt: start.addingTimeInterval(week))
        let rows = try await box.rows(now: seen), now = seen.addingTimeInterval(700)
        let trend = QuotaTrend.percent(rows, now: now, calendar: utc, usageAsOf: now)!
        #expect(trend.resets.map(\.at) == [start])
        #expect(trend.span == QuotaTrend.Span(start: start, end: seen.addingTimeInterval(600), gain: 26))
        #expect(amounts(trend) == ["2026-12-17": 26])
        #expect(trend.days.first { $0.amount > 0 }?.includesOffline == true)
    }

    /// 厂商没给窗口长度，不知道周期从何时开始：只用看到之后的那一段。
    @Test func unknownCycleStartUsesOnlyWhatWasSeen() async throws {
        let box = Box(), firstReset = date("2026-11-25T12:00:00Z"), seen = firstReset.addingTimeInterval(2 * week)
        try await box.see(50, at: firstReset.addingTimeInterval(-600), resetsAt: firstReset, duration: nil)
        try await box.see(20, at: seen, resetsAt: seen.addingTimeInterval(week), duration: nil)
        try await box.see(26, at: seen.addingTimeInterval(600), resetsAt: seen.addingTimeInterval(week), duration: nil)
        let now = seen.addingTimeInterval(700)
        let trend = QuotaTrend.percent(try await box.rows(now: now), now: now, calendar: utc, usageAsOf: now)!
        #expect(trend.resets.map(\.at) == [seen])
        #expect(trend.span == QuotaTrend.Span(start: seen, end: seen.addingTimeInterval(600), gain: 6))
    }

    // MARK: 余额

    @Test func topUpDoesNotCancelSpending() async throws {
        let box = Box(), start = date("2026-12-16T10:00:00Z")
        // (充值余额, 赠送余额)
        for (index, value) in [(10.0, 5.0), (8, 5), (58, 4), (55, 4)].enumerated() {
            try await box.see(balance: [.toppedUp: value.0, .granted: value.1], at: start.addingTimeInterval(Double(index) * 600))
        }
        let now = start.addingTimeInterval(2 * 86400)
        let trend = try #require(try await box.money(now: now).first?.trend)
        #expect(amounts(trend) == ["2026-12-16": 2 + 1 + 3])
        #expect(trend.days.map(\.topUp).reduce(0, +) == 50)
        #expect(trend.latest == 59)
        #expect(trend.points.first?.value == 15)
        #expect(trend.points.last?.value == 59)
        #expect(trend.dailySpend == 3) // 记录了两天
    }

    /// 欠费后余额是负的，剩余天数是 0，不是负数。
    @Test func debtLeavesNoDays() async throws {
        let box = Box(), start = date("2026-12-16T10:00:00Z")
        try await box.see(balance: [.toppedUp: 1], at: start)
        try await box.see(balance: [.toppedUp: -1], at: start.addingTimeInterval(600))
        let trend = try #require(try await box.money(now: start.addingTimeInterval(86400)).first?.trend)
        #expect(trend.latest == -1 && trend.dailySpend == 2)
        #expect(trend.daysLeft == 0)
    }

    @Test func currencyWithMoneyComesFirst() async throws {
        let box = Box(), now = date("2026-12-16T10:00:00Z")
        var snapshot = ProviderSnapshot(fetchedAt: now)
        snapshot.balanceAmounts = [BalanceAmount(currency: "CNY", kind: .total, value: 0), BalanceAmount(currency: "USD", kind: .total, value: 3)]
        try await box.store.record(sourceID: box.id, providerID: "deepseek", snapshot: snapshot, at: now)
        #expect(try await box.money(now: now).map(\.currency) == ["USD", "CNY"])
    }

    /// 接口有时给分项、有时只给总额：两种不能相加，换形式时比总额。
    @Test func switchingBetweenTotalAndPartsIsNotCountedTwice() async throws {
        let box = Box(), start = date("2026-12-16T10:00:00Z")
        let readings: [[BalanceAmount.Kind: Double]] = [[.toppedUp: 95, .granted: 5], [.total: 90], [.toppedUp: 75, .granted: 5], [.total: 70]]
        var levels: [Double] = []
        for (index, parts) in readings.enumerated() {
            let at = start.addingTimeInterval(Double(index) * 1500)
            try await box.see(balance: parts, at: at)
            levels.append(try #require(try await box.money(now: at).first?.trend.latest))
        }
        #expect(levels == [100, 90, 80, 70])
        let trend = try #require(try await box.money(now: start.addingTimeInterval(6000)).first?.trend)
        #expect(trend.points.map(\.value) == [100, 90, 80, 70])
        #expect(amounts(trend) == ["2026-12-16": 30])
        #expect(trend.days.allSatisfy { $0.topUp == 0 })
    }

    /// 换形式前后分项的值没变：不能并成一行，否则中间那次总额会和它叠在一起。
    @Test func partsBeforeAndAfterATotalStaySeparate() async throws {
        let box = Box(), start = date("2026-12-16T10:00:00Z")
        for (index, parts) in [[BalanceAmount.Kind.toppedUp: 50.0, .granted: 5], [.total: 55], [.toppedUp: 50, .granted: 5]].enumerated() {
            try await box.see(balance: parts, at: start.addingTimeInterval(Double(index) * 600))
        }
        let trend = try #require(try await box.money(now: start.addingTimeInterval(3000)).first?.trend)
        #expect(Set(trend.points.map(\.value)) == [55])
        #expect(amounts(trend).isEmpty)
    }
}

// MARK: - “1%”和之前相比

@Suite struct PointEstimateTests {
    /// 从旧到新：几个点，每个点的费用和 token。
    private func points(_ groups: (count: Int, cost: Double, tokens: Int)...) -> [UsageTotals] {
        groups.flatMap { Array(repeating: UsageTotals(cacheRead: $0.tokens, cost: $0.cost), count: $0.count) }
    }

    /// 40 个点共 $75、1.4 亿 token。最近每 1% $1.5，折合 1.5 × 140M / 75 = 2.8M；之前 $2，折合 3,733,333。
    /// 直接比 token 会得出少一半，其中一部分只是缓存读少了。
    @Test func lessIsMeasuredInCostNotTokens() throws {
        let estimate = try #require(PointEstimate(points((30, 2, 4_000_000), (10, 1.5, 2_000_000)))), comparison = try #require(estimate.comparison)
        #expect((estimate.perPoint.tokens, estimate.perPoint.cost) == (2_800_000, 1.5))
        #expect((comparison.direction, comparison.change) == (.less, -0.25))
        #expect((comparison.earlierPoints, comparison.earlierTokens) == (30, 3_733_333))
        #expect(comparison.dots == Array(repeating: 3_733_333, count: 6) + [2_800_000, 2_800_000])
    }

    @Test(arguments: [(1.2, PointEstimate.Direction.more), (1.16, .more), (1.14, .steady), (1, .steady), (0.86, .steady), (0.84, .less)])
    func fifteenPercentIsTheLine(cost: Double, direction: PointEstimate.Direction) throws {
        let estimate = try #require(PointEstimate(points((20, 1, 1_000_000), (10, cost, 1_000_000)))), comparison = try #require(estimate.comparison)
        #expect(comparison.direction == direction)
        #expect(abs(comparison.change - (cost - 1)) < 1e-9)
        #expect(comparison.earlierPoints == 20)
    }

    /// 大数字从 5 个点起显示，满 30 个点才比较；之前的部分取 20、25、30 个点，多出来的最旧几个不用。
    @Test func comparisonNeedsThirtyPoints() throws {
        #expect(PointEstimate(points((4, 1, 100))) == nil)
        #expect(PointEstimate(points((5, 1, 100)))?.perPoint.tokens == 100)
        let few = try #require(PointEstimate(points((19, 3, 300), (10, 1, 100))))
        #expect((few.perPoint.tokens, few.comparison) == (100, nil))
        #expect(PointEstimate(points((20, 3, 300), (10, 1, 100)))?.comparison?.earlierPoints == 20)
        let comparison = try #require(PointEstimate(points((4, 90, 100), (20, 3, 300), (10, 1, 100)))?.comparison)
        #expect((comparison.earlierPoints, comparison.earlierTokens, comparison.dots.count) == (20, 300, 6))
    }

    /// 说明里写实际用了几个点，刚开始记录时不到 10 个。
    @Test(arguments: [(5, 5), (9, 9), (10, 10), (40, 10)]) func noteSaysHowManyPointsWereUsed(count: Int, used: Int) throws {
        let estimate = try #require(PointEstimate(points((count, 1, 100))))
        #expect(QuotaTrendCard.estimateNote(estimate, isShared: false) == LocalizedMessage("trend.estimateNoteRecent", ["points": used]))
        #expect(QuotaTrendCard.estimateNote(estimate, isShared: true) == LocalizedMessage("trend.estimateNoteRecentShared", ["points": used]))
    }

    /// 有一个模型查不到价格：不比较，大数字用最近 10 个点直接平均。
    @Test func unpricedModelsAreNotCompared() throws {
        var usage = points((30, 2, 4_000_000), (10, 1, 1_000_000))
        usage[5].unpricedTokens = 10
        let estimate = try #require(PointEstimate(usage))
        #expect(estimate.comparison == nil)
        #expect(estimate.perPoint == UsageTotals(cacheRead: 1_000_000, cost: 1))
    }

    /// 之前或最近全在别处用，本机没有用量。
    @Test func usageElsewhereIsNotCompared() throws {
        let estimate = try #require(PointEstimate(points((30, 0, 0), (10, 1, 1_000_000))))
        #expect((estimate.perPoint.tokens, estimate.comparison) == (1_000_000, nil))
        #expect(PointEstimate(points((30, 1, 1_000_000), (10, 0, 0))) == nil)
    }

    /// 每个周期第一次涨只当起点；回落、换周期都断开；一次涨 2 个点的平分同一段时间；还没统计到的不算。
    @Test func gainedPointsStopAtEveryReset() {
        let start = Date(milliseconds: Int(Date().timeIntervalSince1970) * 1000), reset = start.addingTimeInterval(3 * 86400), next = reset.addingTimeInterval(week)
        let readings: [(Double, Date)] = [(10, reset), (11, reset), (12, reset), (14, reset), (0, reset), (1, reset), (2, reset), (5, next), (6, next), (7, next), (8, next)]
        let samples = readings.enumerated().map { index, reading in
            let at = start.addingTimeInterval(Double(index) * 600)
            return QuotaSample(seriesID: "weekly", unit: "percent", firstAt: at, lastAt: at.addingTimeInterval(300), value: reading.0, resetsAt: reading.1, duration: week)
        }
        let points = QuotaTrend.percent(samples, now: start.addingTimeInterval(7200), calendar: utc, usageAsOf: start.addingTimeInterval(9 * 600))!.gainedPoints
        func reading(_ at: Date) -> Int { Int(at.timeIntervalSince(start) / 600) }
        #expect(points.map { "\(reading($0.start))-\(reading($0.end))/\($0.sharedBy)" } == ["1-2/1", "2-3/2", "2-3/2", "5-6/1", "8-9/1"])
    }
}

// MARK: - 详情页取数

@MainActor @Suite struct TrendLoadingTests {
    private struct Fixture {
        let box: Box // 留住临时目录
        let state: AppState
        let entry: QuotaStore.Entry
    }

    private static func weekly(_ used: Double, resetsAt: Date) -> QuotaWindow {
        QuotaWindow(id: "weekly", label: LocalizedMessage("window.weekly"), usedPercent: used, resetsAt: resetsAt, duration: week)
    }

    /// 两次请求：2026-12-20 23:30 UTC 和 2026-12-21 00:30 UTC。
    private nonisolated static let twoRequests = UsageTests.claude("a", at: "2026-12-20T23:30:00.000Z") + UsageTests.claude("b", at: "2026-12-21T00:30:00.000Z")

    /// 一个额度来源加一个沙箱里的日志目录。扫描器和 `AppState` 用同一份配置：内置来源全关，只留沙箱那个，
    /// 不受外面 `usage-sources.json` 的影响，也不读真实日志。`earlier` 是之前几次刷新看到的窗口。
    private func fixture(
        provider: String = "claude", window: QuotaWindow? = nil, log: String = twoRequests, earlier: [(at: Date, window: QuotaWindow)] = [], at now: Date
    ) async throws -> Fixture {
        let box = Box(), sandbox = try UsageTests.Sandbox()
        try sandbox.write(".demo/projects/p/a.jsonl", provider == "codex" ? log.replacing("claude-opus-5-5", with: "gpt-6-sol") : log) // Codex 订阅只算自家的型号
        try sandbox.add(".demo")
        sandbox.config.disabled = ["claude", "codex", "agy", "copilot", "kimi", "opencode"]
        let usageSource = try #require(sandbox.config.custom.first)
        func defaults() throws -> UserDefaults { try #require(UserDefaults(suiteName: "pb-test-\(UUID().uuidString)")) }
        let quotaStore = QuotaStore(defaults: try defaults(), directory: box.dir, historyStore: box.store)
        let state = AppState(defaults: try defaults(), quotaStore: quotaStore, usageSources: sandbox.config, usageDatabaseURL: box.dir.appending(path: "usage.sqlite"))
        await state.refreshUsage()
        try #require(state.lastError == nil)

        for (at, window) in earlier + [(now, window ?? Self.weekly(30, resetsAt: now.addingTimeInterval(week / 2)))] {
            var snapshot = ProviderSnapshot(fetchedAt: at)
            snapshot.windows = [window]
            // 先确认写完，再当作已添加的来源；添加时同一时刻的那次会被跳过。
            try await box.store.record(sourceID: box.id, providerID: provider, snapshot: snapshot, at: at)
            guard at == now else { continue }
            try quotaStore.add(QuotaSource(id: box.id, providerID: provider, options: [:], usageSourceIDs: [usageSource.id], addedAt: now), secret: nil, snapshot: snapshot)
        }
        return Fixture(box: box, state: state, entry: try #require(quotaStore.entries.first))
    }

    /// 同一个值的重置时间漂了 30 秒：周期起点不能跟着动，否则 08:00 整的那次请求会被漏掉。
    @Test func driftingAnchorKeepsTheEstimate() async throws {
        let start = date("2026-12-21T08:00:00Z"), reset = start.addingTimeInterval(week)
        let before = (at: start.addingTimeInterval(-300), window: Self.weekly(90, resetsAt: start))
        let first = (at: start.addingTimeInterval(300), window: Self.weekly(60, resetsAt: reset))
        let log = UsageTests.claude("edge", output: 10_127, at: "2026-12-21T08:00:00.000Z") // 共 10,259 token
        func load(_ f: Fixture, _ now: Date) async throws -> (QuotaTrend.Span, UsageTotals) {
            await f.state.loadTrend(for: f.entry, now: now, calendar: utc)
            let data = try #require(f.state.trends[f.entry.id])
            #expect(data.error == nil)
            return (try #require(data.windows["weekly"]?.span), try #require(data.perPoint["weekly"]))
        }
        let single = try await load(fixture(provider: "codex", window: first.window, log: log, earlier: [before], at: first.at), first.at)
        let end = start.addingTimeInterval(600)
        let drifted = try await load(fixture(provider: "codex", window: Self.weekly(60, resetsAt: reset.addingTimeInterval(30)), log: log, earlier: [before, first], at: end), end)
        #expect(single.0 == QuotaTrend.Span(start: start, end: first.at, gain: 60))
        #expect(drifted.0 == QuotaTrend.Span(start: start, end: end, gain: 60))
        #expect(drifted.1 == single.1)
        #expect(single.1.tokens == 172) // 10,259 / 60，各项分别取整
    }

    /// 从日志和额度记录一路算到界面用的数。额度每 10 分钟涨 1%，每次涨之前正好有一次请求：
    /// 前 31 次写 100 token（$0.002238，共 232），后 10 次写 50（$0.001238，共 182），中间换过一次周期。
    @Test(arguments: ["claude", "codex"]) func recentPointsAreComparedForClaudeOnly(provider: String) async throws {
        let start = Date(milliseconds: Int(Date().timeIntervalSince1970) / 86400 * 86_400_000).addingTimeInterval(-2 * 86400), reset = start.addingTimeInterval(20 * 600)
        var log = "", readings: [(at: Date, window: QuotaWindow)] = []
        // 第一个周期 60…79，第二个 0…23；每个周期第一次涨只是起点，得 18 + 22 = 40 个点。
        for index in 0...43 {
            let at = start.addingTimeInterval(Double(index) * 600), used = index < 20 ? 60 + index : index - 20
            readings.append((at, Self.weekly(Double(used), resetsAt: index < 20 ? reset : reset.addingTimeInterval(week))))
            log += UsageTests.claude("r\(index)", output: index > 33 ? 50 : 100, at: at.addingTimeInterval(-60).formatted(.iso8601))
        }
        let last = readings.removeLast(), f = try await fixture(provider: provider, window: last.window, log: log, earlier: readings, at: last.at)
        await f.state.loadTrend(for: f.entry, now: last.at, calendar: utc)
        let data = try #require(f.state.trends[f.entry.id]), perPoint = try #require(data.perPoint["weekly"])
        #expect(data.error == nil)
        if provider == "claude" {
            #expect(data.windows["weekly"]?.gainedPoints.count == 40)
            // 40 个点共 30 × 232 + 10 × 182 = 8,780 token、30 × 2,238 + 10 × 1,238 = 79,520（百万分之一美元）。
            // 最近每 1%：8,780 / 79,520 × 1,238 = 136.7；之前：× 2,238 = 247.1。四项各自取整，差不超过 2。
            let comparison = try #require(data.pointEstimates["weekly"]?.comparison)
            #expect(abs(perPoint.tokens - 137) <= 2)
            #expect(abs(perPoint.cost - 0.001238) < 1e-9)
            #expect(abs(comparison.earlierTokens - 247) <= 2)
            #expect(abs(comparison.change + 0.4468) < 0.0001) // 1,238 / 2,238 − 1
            #expect((comparison.direction, comparison.earlierPoints, comparison.dots.count) == (.less, 30, 8))
        } else {
            // 当前周期从 0 涨到 23，期间 13 × 232 + 10 × 182 = 4,836。
            #expect(data.pointEstimates.isEmpty)
            #expect(abs(perPoint.tokens - (13 * 232 + 10 * 182) / 23) <= 2)
        }
    }

    /// 能比较时点“1%”那一格会展开；数据不足时没有下三角，点了也没有反应。
    @Test(arguments: [40, 29]) func comparisonOpensOnlyWithEnoughData(points: Int) throws {
        let now = Date(), state = AppState.isolated(try #require(UserDefaults(suiteName: "pb-test-\(UUID().uuidString)")))
        var snapshot = ProviderSnapshot(fetchedAt: now)
        snapshot.windows = [Self.weekly(30, resetsAt: now.addingTimeInterval(week / 2))]
        let entry = QuotaStore.Entry(source: QuotaSource(id: UUID(), providerID: "claude", options: [:], addedAt: now),
                                     provider: try #require(ProviderRegistry.provider("claude")), state: QuotaStore.SourceState(snapshot: snapshot), effectiveRefreshMinutes: 2)
        let sample = QuotaSample(seriesID: "weekly", unit: "percent", firstAt: now.addingTimeInterval(-40 * 3600), lastAt: now, value: 30, resetsAt: nil, duration: week)
        var data = QuotaTrendData(samples: ["weekly": [sample]], now: now, calendar: .current, usageAsOf: nil)
        let estimate = try #require(PointEstimate(Array(repeating: UsageTotals(input: 9_500_000, cost: 5), count: points)))
        data.usage["weekly"] = [data.days.last!: UsageTotals(input: 1_000_000, cost: 1)]
        (data.perPoint["weekly"], data.pointEstimates["weekly"]) = (estimate.perPoint, estimate)

        let size = NSSize(width: 408, height: 700)
        let hosting = NSHostingView(rootView: QuotaTrendCard(state: state, entry: entry, data: data, now: now).frame(width: size.width, height: size.height, alignment: .top)
            .transaction { $0.disablesAnimations = true })
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -20_000, y: -20_000), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.orderBack(nil)
        defer { window.close() }
        func image() throws -> Data {
            RunLoop.main.run(until: Date().addingTimeInterval(0.5))
            hosting.layoutSubtreeIfNeeded()
            let rep = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            return try #require(rep.representation(using: .png, properties: [:]))
        }
        func click() throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(try #require(NSEvent.mouseEvent(with: type, location: NSPoint(x: 204, y: size.height - 72), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                                 windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
            }
        }
        let closed = try image()
        try click()
        let clicked = try image()
        #expect((clicked != closed) == (points == 40))
        try click()
        #expect(try image() == closed)
    }

    /// 换时区、跨零点后，额度和用量都按新的零点分天，不等下一次扫描。
    @Test func usageIsRegroupedWhenTheDayOrZoneChanges() async throws {
        let now = date("2026-12-21T03:00:00Z"), f = try await fixture(at: now)
        func tokens(_ zone: String, _ now: Date) async throws -> [Date: Int] {
            await f.state.loadTrend(for: f.entry, now: now, calendar: calendar(zone))
            let data = try #require(f.state.trends[f.entry.id])
            #expect(data.error == nil)
            #expect(data.context == DayContext(now: now, calendar: calendar(zone)))
            #expect(f.state.usage.context == data.context)
            #expect(data.windows["weekly"]?.days.map(\.date) == data.days)
            return try #require(data.usage["weekly"]).mapValues(\.tokens)
        }
        #expect(try await tokens("UTC", now) == [date("2026-12-20T00:00:00Z"): 137, date("2026-12-21T00:00:00Z"): 137])
        #expect(try await tokens("Asia/Tokyo", now) == [date("2026-12-20T15:00:00Z"): 274])
        #expect(try await tokens("UTC", now.addingTimeInterval(86400)) == [date("2026-12-20T00:00:00Z"): 137, date("2026-12-21T00:00:00Z"): 137])
        #expect(f.state.usage.days.last == date("2026-12-22T00:00:00Z"))
    }

    /// 用量页只看某个项目时，额度详情里的 token 仍是全部项目的。
    @Test func pickingAProjectLeavesTheTrendAlone() async throws {
        let now = date("2026-12-21T03:00:00Z"), f = try await fixture(at: now)
        func tokens() async throws -> [Int] {
            await f.state.loadTrend(for: f.entry, now: now, calendar: utc)
            return try #require(f.state.trends[f.entry.id]?.usage["weekly"]).values.map(\.tokens)
        }
        #expect(try await tokens() == [137, 137])
        f.state.usageProject = .path("/elsewhere")
        for _ in 0..<500 where f.state.usage.totals(last: 126).tokens != 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(try await tokens() == [137, 137])
    }

    private func render(_ view: some View) -> Data? {
        let hosting = NSHostingView(rootView: view.frame(width: 408, height: 460))
        hosting.frame = NSRect(x: 0, y: 0, width: 408, height: 460)
        hosting.layoutSubtreeIfNeeded()
        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return nil }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        return rep.representation(using: .png, properties: [:])
    }

    /// 刚过零点、刚换时区时手上还是旧数据：显示加载中，不能崩溃，也不能把旧的一天当成今天。
    @Test(arguments: ["claude", "deepseek"]) func staleTrendIsNotDrawn(provider: String) throws {
        let now = Date(), state = AppState.isolated(try #require(UserDefaults(suiteName: "pb-test-\(UUID().uuidString)")))
        let isBalance = provider == "deepseek"
        var snapshot = ProviderSnapshot(fetchedAt: now)
        if !isBalance { snapshot.windows = [QuotaWindow(id: "weekly", label: LocalizedMessage("window.weekly"), usedPercent: 30, resetsAt: nil, duration: week)] }
        let entry = QuotaStore.Entry(source: QuotaSource(id: UUID(), providerID: provider, options: [:], addedAt: now),
                                     provider: try #require(ProviderRegistry.provider(provider)), state: QuotaStore.SourceState(snapshot: snapshot), effectiveRefreshMinutes: 2)
        let sample = QuotaSample(seriesID: isBalance ? "balance:CNY:total" : "weekly", unit: isBalance ? "CNY" : "percent",
                                 firstAt: now.addingTimeInterval(-40 * 3600), lastAt: now, value: 30, resetsAt: nil, duration: nil)
        func image(_ data: QuotaTrendData) throws -> Data { try #require(render(QuotaTrendCard(state: state, entry: entry, data: data, now: now))) }
        func data(_ now: Date, _ calendar: Calendar) -> QuotaTrendData {
            QuotaTrendData(samples: [sample.seriesID: [sample]], now: now, calendar: calendar, usageAsOf: nil)
        }
        let elsewhere = calendar(TimeZone.current.secondsFromGMT() == 9 * 3600 ? "Asia/Kolkata" : "Asia/Tokyo")
        let fresh = try image(data(now, .current))
        let yesterday = try image(data(now.addingTimeInterval(-86400), .current)), abroad = try image(data(now, elsewhere))
        #expect(yesterday == abroad) // 都是同一个加载状态
        #expect(fresh != yesterday)
    }

    /// GLM 只有 5 小时和 MCP 时只看 token：MCP 是工具调用额度，不能拿来估算。
    @Test func glmWithoutWeeklyQuotaShowsOnlyTokens() async throws {
        let now = date("2026-12-21T03:00:00Z")
        let mcp = QuotaWindow(id: "mcp", label: .verbatim("MCP"), usedPercent: 30, resetsAt: now.addingTimeInterval(week), duration: nil)
        let f = try await fixture(provider: "glm", window: mcp, log: Self.twoRequests.replacing("claude-opus-5-5", with: "glm-5.3"), at: now)
        await f.state.loadTrend(for: f.entry, now: now, calendar: utc)
        let data = try #require(f.state.trends[f.entry.id])
        #expect(data.usage.keys.sorted() == [""])
        #expect(UsageLink.trendWindows([mcp], providerID: "glm").isEmpty)
        let weekly = QuotaWindow(id: "weekly", label: LocalizedMessage("window.weekly"), usedPercent: 1, resetsAt: nil, duration: week)
        #expect(UsageLink.trendWindows([mcp, weekly], providerID: "glm").map(\.id) == ["weekly"])
        #expect(!UsageLink.includes(model: "glm-5.3", providerID: "glm", windowID: "mcp"))
    }

    /// 边界正好在零点：前一毫秒算前一天。四个范围和“每日变化”同几天加起来一样，“全部”连 18 周以前的也算，别家的模型都不算。
    @Test func rangesMatchTheDailyBars() async throws {
        let now = date("2026-12-21T03:00:00Z"), midnight = date("2026-12-21T00:00:00Z")
        func at(_ days: Int, _ offset: TimeInterval = 0) -> String {
            utc.date(byAdding: .day, value: -days, to: midnight)!.addingTimeInterval(offset).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        }
        // 每条的输出各不相同，合计对得上就说明算进去的正是这几条。
        let moments = [at(0), at(0, -0.001), at(6), at(6, -0.001), at(29), at(29, -0.001), at(125), at(125, -0.001), at(400)]
        let log = moments.enumerated().map { UsageTests.claude("r\($0)", output: 1 << $0, at: $1) }.joined()
            + UsageTests.claude("glm", output: 1 << 20, at: at(500)).replacing("claude-opus-5-5", with: "glm-5.3")
        let f = try await fixture(log: log, at: now)
        await f.state.loadTrend(for: f.entry, now: now, calendar: utc)
        let data = try #require(f.state.trends[f.entry.id]), linked = try #require(data.linked), daily = try #require(data.usage["weekly"])
        for (range, days, count) in [(LinkedUsage.Range.today, 1, 1), (.sevenDays, 7, 3), (.thirtyDays, 30, 5)] {
            let period = try #require(linked.periods[range]), bars = data.days.suffix(days).compactMap { daily[$0] }.reduce(into: UsageTotals()) { $0 += $1 }
            #expect(period.totals.output == 1 << count - 1, "\(range)")
            #expect(UsageRollupTests.same(period.totals, bars), "\(range)")
        }
        let all = try #require(linked.periods[.all])
        #expect(all.totals.output == 1 << 9 - 1)
        #expect(all.models.map(\.name) == ["claude-opus-5-5"] && all.sources == f.state.usageSources.custom.map(\.name))
        #expect(linked.since == utc.date(byAdding: .day, value: -400, to: midnight))
    }

    /// 没有额度可画、又没有用量的，“每日变化”不占位置；读取失败的要留着说明原因。
    @Test func trendWithNothingToShowIsHidden() throws {
        let now = Date(), claude = try #require(ProviderRegistry.provider("claude"))
        let entry = QuotaStore.Entry(source: QuotaSource(id: UUID(), providerID: "claude", options: [:], addedAt: now), provider: claude,
                                     state: QuotaStore.SourceState(snapshot: ProviderSnapshot(fetchedAt: now)), effectiveRefreshMinutes: 2)
        var data = QuotaTrendData(now: now, calendar: utc)
        #expect(QuotaTrendCard.isEmpty(entry, data))
        data.error = .verbatim("x")
        #expect(!QuotaTrendCard.isEmpty(entry, data))
    }

    /// 全部没有价格时不画 $0 的图，部分没有时注明。
    @Test func priceCoverageTellsUnpricedApart() async throws {
        let now = date("2026-12-21T03:00:00Z")
        let f = try await fixture(provider: "kimi", window: QuotaWindow(id: "plan", label: LocalizedMessage("window.weekly"), usedPercent: 1, resetsAt: nil, duration: week),
                                  log: Self.twoRequests.replacing("claude-opus-5-5", with: "kimi-for-coding"), at: now)
        await f.state.loadTrend(for: f.entry, now: now, calendar: utc)
        let unpriced = try #require(f.state.trends[f.entry.id]?.usage["plan"]).values.reduce(into: UsageTotals()) { $0 += $1 }
        #expect(unpriced.tokens == 274)
        #expect(unpriced.priceCoverage == .none)
        var mixed = unpriced
        mixed += UsageTotals(input: 10, cost: 1)
        #expect(mixed.priceCoverage == .partial)
        #expect(UsageTotals(input: 10, cost: 1).priceCoverage == .full)
        #expect(UsageTotals().priceCoverage == .full)
    }
}

// MARK: - 重置的分段底板

/// 语言是全局的：读完数据再切换，之后不能有 `await`，否则会和别的测试互相干扰。
@MainActor @Suite struct QuotaResetTests {
    private typealias Reset = QuotaTrend.Reset

    private func trend(_ box: Box, _ now: Date, _ calendar: Calendar = utc) async throws -> QuotaTrend {
        try #require(QuotaTrend.percent(try await box.rows(now: now), now: now, calendar: calendar))
    }

    /// 知道时刻的写时刻，在线时发现的带 ~，只有离线期间的不写时刻。
    @Test func resetTimes() async throws {
        let start = date("2026-12-25T19:00:00Z"), reset = date("2026-12-27T09:00:00Z"), box = Box()
        // 25 日 19:00 关机前 60%，26 日开机只剩 6%：用了重置卡，不知道是哪天几点。
        for (used, hours) in [(60.0, 0.0), (6, 15), (15, 16)] { try await box.see(used, at: start + hours * 3600, resetsAt: reset) }
        // 27 日重置时也没开机，但厂商给了重置时间；同一天晚上在线用了重置卡。第二天只是关机，没有重置。
        for (used, minutes) in [(3.0, 120.0), (40, 720), (41, 730), (1, 740), (5, 1440)] { try await box.see(used, at: reset + minutes * 60, resetsAt: reset + week) }
        let trend = try await trend(box, reset + 86400)
        defer { I18n.shared.preview(nil) }
        I18n.shared.preview("zh-CN")
        func texts(_ day: Int, _ calendar: Calendar = utc) -> String {
            QuotaTrendCard.resetTexts(trend.resets, on: calendar.date(from: DateComponents(year: 2026, month: 12, day: day))!, calendar).joined(separator: " · ")
        }
        #expect((24...28).map { texts($0) } == ["", "离线期间重置", "离线期间重置", "09:00 / ~21:20 重置", ""])
        // 换时区后日期和时刻一起变，晚上那次到了第二天。
        #expect((25...28).map { texts($0, calendar("Asia/Shanghai")) } == ["", "离线期间重置", "17:00 重置", "~05:20 重置"])
    }

    /// 厂商没给周期长度，在线时换了周期：不是离线，但时刻是估的。
    @Test func unknownCycleLengthIsAnEstimate() async throws {
        let reset = date("2026-12-27T09:00:00Z"), box = Box()
        try await box.see(50, at: reset - 300, resetsAt: reset, duration: nil)
        try await box.see(2, at: reset + 300, resetsAt: reset + 30 * 86400, duration: nil)
        #expect(try await trend(box, reset + 300).resets == [Reset(at: reset + 300, isExact: false, offlineFrom: nil)])
    }

    /// 离线正好到零点恢复：两天都可能；夏令时那天按当地日期算。
    @Test func offlineResetCoversEveryDay() {
        let berlin = calendar("Europe/Berlin")
        func days(_ from: String, _ to: String) -> [Int] {
            let reset = Reset(at: date(to), isExact: false, offlineFrom: date(from))
            return (23...28).filter { reset.mayBe(on: berlin.date(from: DateComponents(year: 2026, month: 10, day: $0))!, berlin) }
        }
        #expect(days("2026-10-24T21:30:00Z", "2026-10-25T23:00:00Z") == [24, 25, 26])
        #expect(days("2026-10-24T22:00:00Z", "2026-10-25T22:59:00Z") == [25])
    }

    /// 留空隙不能吞掉短周期。1 个单位是 1 秒。
    @Test func platesKeepShortCycles() {
        func show(_ resets: (Double, Double?)...) -> [[CGFloat]] {
            let zero = Date(timeIntervalSince1970: 0)
            let resets = resets.map { at, from in Reset(at: zero + at, isExact: true, offlineFrom: from.map { zero + $0 }) }
            return QuotaTrendCard.plates(resets, width: 100, gap: 4, position: { CGFloat($0.timeIntervalSince1970) }).map { [$0.start, $0.end] }
        }
        #expect(show() == [[0, 100]])
        #expect(show((40, nil)) == [[0, 36], [40, 100]])
        #expect(show((40, nil), (45, nil), (46, nil)) == [[0, 36], [40, 42], [45, 45.5], [46, 100]])
        #expect(show((99.5, nil)) == [[0, 95.5], [99.5, 100]])
        #expect(show((40, 20), (60, 59.5)) == [[0, 20], [40, 56], [60, 100]])
        #expect(show((40, -10)) == [[0, 0], [40, 100]])
    }

    // MARK: 画出来的样子

    /// 订阅详情页里的宽度，有两个窗口可选。`tokens` 是每天的用量。
    private func hosting(_ rows: [QuotaSample], now: Date, days: Int = 7, hovering: Date? = nil, tokens: Int = 8_000_000, cost: Double = 61.36) throws -> NSHostingView<AnyView> {
        let state = AppState.isolated(try #require(UserDefaults(suiteName: "pb-test-\(UUID().uuidString)"))), calendar = state.calendar
        var snapshot = ProviderSnapshot(fetchedAt: now)
        snapshot.windows = ["weekly", "model:opus"].map { QuotaWindow(id: $0, label: LocalizedMessage("window.weekly"), usedPercent: 30, resetsAt: now + 3 * 86400, duration: week) }
        let entry = QuotaStore.Entry(source: QuotaSource(id: UUID(), providerID: "claude", options: [:], addedAt: now), provider: try #require(ProviderRegistry.provider("claude")),
                                     state: QuotaStore.SourceState(snapshot: snapshot), effectiveRefreshMinutes: 2)
        var data = QuotaTrendData(samples: ["weekly": rows], now: now, calendar: calendar, usageAsOf: nil)
        data.usage["weekly"] = Dictionary(uniqueKeysWithValues: data.days.map { ($0, UsageTotals(input: tokens, cost: cost)) })
        let card = QuotaTrendCard(state: state, entry: entry, data: data, now: now, range: days == 7 ? .sevenDays : .thirtyDays, hoveredTime: hovering)
        let view = NSHostingView(rootView: AnyView(card.frame(width: 380).fixedSize().usesInterfaceTypesetting()))
        view.frame = NSRect(origin: .zero, size: view.fittingSize)
        view.layoutSubtreeIfNeeded()
        return view
    }

    private func bitmap(_ view: NSView) throws -> NSBitmapImageRep {
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }

    /// 系统时间往回调过午夜以后，历史里会有“明天”的重置：不能画到今天，图例也不显示。
    @Test(arguments: [7, 30]) func resetAfterTodayIsNotDrawn(days: Int) async throws {
        let midnight = Calendar.current.startOfDay(for: date("2026-12-29T12:00:00Z")), box = Box(), reset = midnight + 60
        try await box.see(50, at: reset - 3 * 3600, resetsAt: reset)
        try await box.see(60, at: reset - 300, resetsAt: reset)
        let before = try await box.rows(now: reset)
        try await box.see(1, at: reset + 60, resetsAt: reset + week)
        let after = try await box.rows(now: reset)
        // 图例占一行，有没有它看高度就知道。
        func height(_ rows: [QuotaSample], _ now: Date) throws -> CGFloat { try hosting(rows, now: now, days: days).fittingSize.height }
        #expect(try height(after, midnight - 60) == height(before, midnight - 60))
        #expect(try height(after, midnight + 300) > height(before, midnight + 300))
    }

    /// 一天重置几次、文字放不下时，重置和用量都要看得全，图不能跳动。
    @Test(arguments: Catalog.languages) func resetsDoNotHideUsage(language: String) async throws {
        let midnight = Calendar.current.startOfDay(for: date("2026-12-28T12:00:00Z")), now = midnight + 2 * 86400 + 16 * 3600
        /// 12 月 28 日：早上离线时重置一次，12:3x 换周期，17:4x 用重置卡。
        func rows(minute: Double) async throws -> [QuotaSample] {
            let box = Box(), reset = midnight + 12.5 * 3600 + minute * 60
            for (used, hours) in [(40.0, -12.0), (2, -5.25), (33, -0.1)] { try await box.see(used, at: reset + hours * 3600, resetsAt: reset) }
            for (used, hours) in [(5.0, 0.1), (35, 5.1), (1, 5.25)] { try await box.see(used, at: reset + hours * 3600, resetsAt: reset + week) }
            return try await box.rows(now: now)
        }
        let base = try await rows(minute: 0), later = try await rows(minute: 1), day = midnight + 3600
        defer { I18n.shared.preview(nil) }
        I18n.shared.preview(language)
        let idle = try hosting(base, now: now), hovered = try hosting(base, now: now, hovering: day)
        #expect(idle.fittingSize == hovered.fittingSize)
        let a = try bitmap(idle), b = try bitmap(hovered), scale = Double(a.pixelsWide) / 380
        /// 这几行像素里有没有不同的地方；`left` 以左只有刻度文字。
        func differ(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep, _ y: Range<Double>, width: Double) -> Bool {
            (Int(y.lowerBound * scale)..<Int(y.upperBound * scale)).contains {
                memcmp(a.bitmapData! + $0 * a.bytesPerRow, b.bitmapData! + $0 * b.bytesPerRow, Int(width * scale) * a.bitsPerPixel / 8) != 0
            }
        }
        // 说明那行在图的上方，下面的刻度文字一点不动。
        let caption = 104.0..<136.0, axis = 143.0..<Double(idle.fittingSize.height)
        #expect(differ(a, b, caption, width: 290))
        #expect(!differ(a, b, axis, width: 46))
        // 改掉一个数字，画面不变就说明那个数字没显示出来。
        #expect(try differ(b, bitmap(hosting(later, now: now, hovering: day)), caption, width: 290), "\(language) 看不到重置时刻")
        #expect(try differ(b, bitmap(hosting(base, now: now, hovering: day, cost: 61.38)), caption, width: 290), "\(language) 看不到费用")
        #expect(try differ(b, bitmap(hosting(base, now: now, hovering: day, tokens: 8_100_000)), caption, width: 290), "\(language) 看不到用量")
    }
}

// MARK: - 来源隔离

@Suite struct UsageLinkTests {
    private func source(_ provider: String, _ links: [String]? = nil, root: String? = nil) -> QuotaSource {
        QuotaSource(id: UUID(), providerID: provider, options: [:], root: root, usageSourceIDs: links, addedAt: Date())
    }

    private let builtIn = UsageSource.builtIn()

    /// 另选了目录的订阅，默认只关联那个目录里的日志，不会拿走默认目录的。
    @Test func defaultLinkFollowsTheLoginDirectory() {
        let work = UsageSource(id: "work", kind: .claude, name: "Work", brandID: "claude", root: "/work/.claude")
        let usage = builtIn + [work]
        let second = source("claude", root: "/work/.claude"), main = source("claude"), agy = source("antigravity"), codex = source("codex", root: "/work/.codex")
        #expect(UsageLink.resolve([second, main, agy, codex], usage: usage) == [second.id: ["work"], main.id: ["claude"], agy.id: ["agy"], codex.id: []])
    }

    @Test func oneUsageSourceBelongsToOneSubscriptionPerProvider() {
        let first = source("claude"), second = source("claude"), glm = source("glm", ["claude"]), other = source("openrouter")
        #expect(UsageLink.resolve([first, second, glm, other], usage: builtIn) == [first.id: ["claude"], second.id: [], glm.id: ["claude"]])
        // 用户选过的优先于默认值，和添加顺序无关。
        let picked = source("claude", ["claude", "custom"]), usage = builtIn + [UsageSource(id: "custom", kind: .claude, name: "Work", brandID: "claude", root: "/work/.claude")]
        #expect(UsageLink.resolve([first, picked], usage: usage) == [first.id: [], picked.id: ["claude", "custom"]])
    }

    /// 填 key 的没有自己的目录：默认看全部工具，但不看花自己额度的 Copilot CLI、Antigravity。同一系列的两个订阅仍然只归一个。
    @Test func keysFollowTheirModelsIntoEveryTool() {
        let shared = ["claude", "codex", "kimi", "opencode"]
        let glm = source("glm"), deepseek = source("deepseek"), copilot = source("copilot"), agy = source("antigravity"), kimi = source("kimi"), platform = source("moonshot")
        #expect(UsageLink.resolve([glm, deepseek, copilot, agy, kimi, platform], usage: builtIn)
            == [glm.id: shared, deepseek.id: shared, copilot.id: ["copilot"], agy.id: ["agy"], kimi.id: shared, platform.id: ["opencode"]])
        #expect(UsageLink.resolve([platform], usage: builtIn) == [platform.id: ["claude", "codex", "opencode"]]) // Kimi Code 登录的是套餐
        // 用户给第二个 GLM 选了 OpenCode，第一个的默认值让出来。
        let work = source("glm", ["opencode"])
        #expect(UsageLink.resolve([glm, work], usage: builtIn) == [glm.id: ["claude", "codex", "kimi"], work.id: ["opencode"]])
    }

    /// 花自己额度的工具，日志不能选给别家，它们的订阅也不能选别的工具；所以别的订阅添加、移除都不影响归属。
    @Test func toolsKeepTheirOwnLogs() {
        let everything = builtIn.map(\.id), others = ["claude", "codex", "kimi", "opencode"]
        let glm = source("glm"), codex = source("codex", ["opencode"]), copilot = source("copilot", ["copilot", "opencode"])
        #expect(UsageLink.resolve([glm, codex, copilot], usage: builtIn) == [glm.id: others, codex.id: ["opencode"], copilot.id: ["copilot"]])
        #expect(UsageLink.resolve([glm, copilot], usage: builtIn) == [glm.id: others, copilot.id: ["copilot"]])
        let all = source("codex", everything), agy = source("antigravity", everything)
        #expect(UsageLink.resolve([all, copilot, agy], usage: builtIn) == [all.id: others, copilot.id: ["copilot"], agy.id: ["agy"]])
        #expect(UsageLink.resolve([all], usage: builtIn) == [all.id: others])
    }

    /// 不管怎么选，任何一条用量最多算进一个订阅。
    @Test func noUsageCountsTwice() {
        let providers = ["claude", "codex", "antigravity", "copilot", "glm", "kimi", "moonshot", "minimax", "deepseek", "xai", "mistral", "stepfun", "mimo", "sakana"]
        let everything = builtIn.map(\.id)
        let models = ["claude-opus-4.6-1m", "gpt-6-sol", "gemini-4-neon", "ccs-claude-zhipu--glm-5.3[1M]", "k3.1-pro", "moonshot-v1-8k", "MiniMax-M4", "deepseek/deepseek-v4-pro",
                      "grok-4.7", "devstral-2512", "step-3.5-flash", "mimo-v2.5-pro", "fugu-ultra", "qwen4-max", nil]
        for picks in [[], ["claude"], ["glm", "claude", "antigravity"], providers] {
            let sources = (providers + providers.reversed()).map { source($0, picks.contains($0) ? everything : nil) }
            let links = UsageLink.resolve(sources, usage: builtIn)
            for usage in everything {
                for model in models {
                    for code in usage == "opencode" ? [nil, "kimi", "moonshot", "glm", UsageChannel.otherCode] : [nil] {
                        let owners = sources.filter { source in
                            var fleet = UsageFleet(me: "me", local: builtIn)
                            let member = fleet.locals[usage]!
                            if source.usageSourceIDs != nil { fleet.chosen = [member] }
                            return links[source.id]!.contains(usage) && UsageLink.includes(model: model, channel: fleet.channel(code, of: member), providerID: source.providerID, windowID: nil)
                        }
                        #expect(owners.count <= 1, "\(usage) \(model ?? "nil") \(code ?? "nil") \(owners.map(\.providerID))")
                    }
                }
            }
            // 花的是工具自己的额度，里面哪家的模型都算它的。
            #expect(sources.filter { links[$0.id]!.contains("copilot") }.map(\.providerID) == ["copilot"])
            #expect(sources.filter { links[$0.id]!.contains("agy") }.map(\.providerID) == ["antigravity"])
        }
    }

    /// 转发工具在型号前后加的名字不影响归属，前面那段里的别家名字也不算数。
    @Test(arguments: [
        ("glm", "ccs-claude-zhipu--glm-5.3[1M]"), ("deepseek", "ccs-claude-agw-dsv4--deepseek-v4.1-flash-1017-aliyun[1M]"), ("glm", "z-ai/glm-5.4"),
        ("kimi", "Kimi-K3.1-Pro-hs"), ("kimi", "moonshotai/kimi-k3.1-pro-aliyun"), ("claude", "anthropic/claude-opus-4.6"), ("xai", "x-ai/grok-4.7"),
        ("mistral", "labs-devstral-small-2512"), ("mistral", "mistral-large-4"), ("stepfun", "step-3.5-flash"), ("mimo", "xiaomi/mimo-v2.5-pro"), ("sakana", "fugu-ultra-v2.0"),
    ]) func prefixesAndSuffixesDoNotMatter(owner: String, model: String) {
        for provider in ["claude", "codex", "glm", "kimi", "minimax", "deepseek", "xai", "mistral", "stepfun", "mimo", "sakana"] {
            #expect(UsageLink.includes(model: model, providerID: provider, windowID: nil) == (provider == owner), "\(provider)")
        }
    }

    @Test(arguments: [
        ("claude", "weekly", ["claude-opus-5-5"], ["glm-5.3", "gpt-6-sol"]),
        ("claude", "model:opus", ["claude-opus-5-5"], ["claude-sonnet-5-5"]),
        ("codex", "secondary", ["gpt-6-sol", "codex-auto-review", "o3"], ["glm-5.4", "claude-opus-5-5"]),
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
        ("deepseek", "", ["deepseek-chat"], ["deep-thought"]),
        ("copilot", "chat-P1M", [], ["claude-opus-4.6"]),
        ("mistral", "api-week", [], ["mistral-large-4"]),
        ("openrouter", "", [], ["deepseek-chat"]),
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
        let isClaude: @Sendable (String?, UsageChannel) -> Bool = { UsageLink.includes(model: $0, channel: $1, providerID: "claude", windowID: "weekly") }
        let day = try await box.summary().daily(sources: ["claude"], calendar: .current, includes: isClaude)
        #expect(day.values.map(\.tokens) == [137 * 2])
        #expect(try await box.summary().daily(sources: ["claude"], calendar: .current) { UsageLink.includes(model: $0, channel: $1, providerID: "glm", windowID: nil) }.values.map(\.tokens) == [137])
        #expect(try await box.summary().daily(sources: ["codex"], calendar: .current) { _, _ in true }.isEmpty)

        let ten = date("2026-12-20T10:00:00Z").milliseconds, noon = date("2026-12-20T12:00:00Z").milliseconds
        let fleet = UsageFleet(me: "me", local: box.config.enabled(home: box.home))
        let totals = try await UsageReader(databaseURL: box.database, devicesURL: box.home.appending(path: "devices.sqlite")).totals(of: [
            UsageStore.Span(range: ten..<noon, includes: isClaude), UsageStore.Span(range: ten..<(noon + 1), includes: isClaude),
            UsageStore.Span(range: ten..<(noon + 1), includes: { _, _ in true }),
        ], fleet, scope: .members([SyncMember(device: "me", ref: "claude")]))
        #expect(totals.map(\.tokens) == [137, 137 * 2, 137 * 3])
        #expect(totals[2].unpricedTokens == 0)
        #expect(totals[0].cost > 0)
    }
}
