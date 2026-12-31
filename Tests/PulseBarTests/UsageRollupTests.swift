import AppKit
import Foundation
import SwiftUI
import Testing
@testable import PulseBar

/// 不用合计、每次都从全部明细算的写法，拿来核对 `UsageRollup`。
extension UsageStore {
    /// 去重后的请求：同一请求取 token 最多的一份，相同时按日志名取第一份。
    func forEachEvent(since ts: Int64, until end: Int64 = .max, _ body: (String, UsageEvent) -> Void) throws {
        try db.query("""
        SELECT source, event_id, ts, session_id, project, model, service_tier,
               input, output, reasoning, cache_read, cache_write_5m, cache_write_1h, channel, generation_ms
        FROM (SELECT *, row_number() OVER (
                  PARTITION BY source, event_id
                  ORDER BY input + output + cache_read + cache_write_5m + cache_write_1h DESC, log_id) AS pick
              FROM usage_events)
        WHERE pick = 1 AND ts >= ? AND ts < ?
        """, [.int(ts), .int(end)]) { row in
            body(row.string(0)!, UsageEvent(
                id: row.string(1)!, ts: Int64(row.int(2)), sessionID: row.string(3)!, project: row.string(4),
                model: row.string(5), serviceTier: row.string(6),
                input: row.int(7), output: row.int(8), reasoning: row.optionalInt(9),
                cacheRead: row.int(10), cacheWrite5m: row.int(11), cacheWrite1h: row.int(12),
                channel: row.string(13), generationMs: row.optionalInt(14)
            ))
        }
    }
}

extension DeviceStore {
    func usageRows(_ body: (_ device: String, SyncUsageRow) -> Void) throws {
        try db.query("SELECT device, source, event_id, ts, model, input, output, cache_read, cache_write_5m, cache_write_1h, channel, generation_ms FROM usage") {
            body($0.string(0)!, SyncUsageRow(source: $0.string(1)!, event: UsageEvent(tokens: $0, first: 2, project: nil)))
        }
    }
}

private func + (a: UsageTotals, b: UsageTotals) -> UsageTotals {
    var sum = a
    sum += b
    return sum
}

struct UsageRollupTests {
    static let me = String(repeating: "b", count: 32), others = [String(repeating: "a", count: 32), String(repeating: "c", count: 32)]
    static let now = Date(milliseconds: 1_798_000_000_000)

    /// 本机的库，加上两台别的机器。
    final class Box {
        let home = FileManager.default.temporaryDirectory.appending(path: "pb-rollup-\(UUID().uuidString)")
        let usage: UsageStore
        let devices: DeviceStore
        let reader: UsageReader
        var database: URL { home.appending(path: "usage.sqlite") }

        init(sync: Bool = true) throws {
            usage = try UsageStore(url: home.appending(path: "usage.sqlite"))
            devices = try DeviceStore(url: sync ? home.appending(path: "devices.sqlite") : home.appending(path: "unused.sqlite"))
            reader = try UsageReader(databaseURL: home.appending(path: "usage.sqlite"), devicesURL: home.appending(path: "devices.sqlite"))
        }
        deinit { try? FileManager.default.removeItem(at: home) }

        func fleet(syncing: Bool = true, disabled: Set<String> = []) throws -> UsageFleet {
            let builtIn = UsageSource.builtIn(home: home)
            var fleet = UsageFleet(me: me, local: builtIn.filter { !disabled.contains($0.id) })
            guard syncing else { return fleet }
            fleet.isSyncing = true
            for device in try devices.devices() { fleet.add(device, builtIn: builtIn) }
            return fleet
        }
    }

    /// 从明细直接算：先定范围，再去重，最后分天。
    static func reference(_ box: Box, _ fleet: UsageFleet, _ scope: UsageMerge.Scope) throws -> [(member: SyncMember, event: UsageEvent)] {
        var items: [UsageMerge.Item] = []
        try box.usage.forEachEvent(since: 0) { id, event in
            guard let member = fleet.locals[id], scope.contains(member) else { return }
            let row = SyncUsageRow(source: member.ref, event: event)
            if !fleet.isSyncing || row.isValid { items.append(.init(member: member, kind: fleet.sources[member]!.kind, row: row)) }
        }
        if fleet.isSyncing {
            try box.devices.usageRows { device, row in
                let member = SyncMember(device: device, ref: row.source)
                if let source = fleet.sources[member], scope.contains(member) { items.append(.init(member: member, kind: source.kind, row: row)) }
            }
        }
        let copies = Dictionary(grouping: items.filter { $0.kind != nil }) { "\($0.kind!) \($0.row.id)" }
        return UsageMerge.deduplicated(items).map { item in
            // 留下的那份没写渠道、耗时的，用别的几份里写了的。
            var event = item.row.event
            for other in item.kind.flatMap({ copies["\($0) \(item.row.id)"] }) ?? [] {
                event.channel = event.channel ?? other.row.channel
                event.generationMs = event.generationMs ?? other.row.generationMs
            }
            return (item.member, event)
        }
    }

    /// 每条请求算在哪个项目里：本机有这条请求就按本机日志写的，没有就是别的电脑的。
    static func project(_ box: Box, _ fleet: UsageFleet, _ scope: UsageMerge.Scope) throws -> (SyncMember, UsageEvent) -> UsageProject {
        var mine: [SyncMember: [String: UsageProject]] = [:]
        try box.usage.forEachEvent(since: 0) { id, event in
            guard let member = fleet.locals[id], scope.contains(member), !fleet.isSyncing || SyncUsageRow(source: member.ref, event: event).isValid else { return }
            mine[member, default: [:]][event.id] = event.project.map(UsageProject.path) ?? .unknown
        }
        return { member, event in
            let source = member.device == fleet.me ? member : fleet.sources[member]!.kind.map { SyncMember(device: fleet.me, ref: $0) } ?? member
            return mine[source]?[event.id] ?? .remote
        }
    }

    static func same(_ a: UsageTotals, _ b: UsageTotals) -> Bool {
        abs(a.cost - b.cost) < 1e-9 && UsageTotals(input: a.input, output: a.output, cacheRead: a.cacheRead, cacheWrite: a.cacheWrite, unpricedTokens: a.unpricedTokens, timedOutput: a.timedOutput, generationMs: a.generationMs)
            == UsageTotals(input: b.input, output: b.output, cacheRead: b.cacheRead, cacheWrite: b.cacheWrite, unpricedTokens: b.unpricedTokens, timedOutput: b.timedOutput, generationMs: b.generationMs)
    }

    /// 合计、速率、任意时间段和各台占比，都和从明细算的一样。
    static func check(_ box: Box, _ fleet: UsageFleet, _ scope: UsageMerge.Scope, _ note: String) async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Kathmandu")!
        let summary = try await box.reader.summary(fleet, scope: scope, scannedAt: now, now: now, calendar: calendar)
        let all = try reference(box, fleet, scope)
        var pricer = UsagePricer(), cells: [UsageSummary.Key: UsageTotals] = [:], rates = UsageRates(asOf: now)
        for (member, event) in all where event.ts >= summary.days[0].milliseconds {
            let day = summary.days.lastIndex { $0.milliseconds <= event.ts }!, source = fleet.sources[member]!.display
            cells[.init(day: day, source: source, model: event.model, channel: fleet.channel(event.channel, of: member)), default: UsageTotals()] += pricer.totals(of: event)
            rates.add(event, source: source)
        }
        #expect(summary.cells.keys == cells.keys, "\(note)")
        for (key, totals) in cells { #expect(same(summary.cells[key] ?? UsageTotals(), totals), "\(note) \(key)") }
        #expect(summary.rates == rates, "\(note)")

        // 各项目加起来等于总计；只看一个项目时，正好是它的那些请求。
        let project = try project(box, fleet, scope), recent = all.filter { $0.event.ts >= summary.days[UsageSummary.dayCount - 30].milliseconds }
        for count in [1, 7, 30] {
            let rows = summary.projects(last: count)
            #expect(same(rows.reduce(into: UsageTotals()) { $0 += $1.totals }, summary.totals(last: count)), "\(note)")
            #expect(rows.map(\.totals.tokens) == rows.map(\.totals.tokens).sorted(by: >))
        }
        // 导出的每一行加起来，按模型、按项目都和界面上的一样。
        let names = Dictionary(uniqueKeysWithValues: fleet.devices.map { ($0, $0) })
        for (count, picked) in [(1, nil), (7, nil), (30, nil), (30, summary.projects(last: 30).last?.project)] as [(Int, UsageProject?)] {
            let shown = picked == nil ? summary : try await box.reader.summary(fleet, scope: scope, project: picked, scannedAt: nil, now: now, calendar: calendar)
            let exported = try await box.reader.export(fleet, scope: scope, project: picked, period: .recent(count == 1 ? .today : count == 7 ? .sevenDays : .thirtyDays), now: now, calendar: calendar, names: names)
            func byModel<S: Sequence<(String, UsageTotals)>>(_ rows: S) -> [String: UsageTotals] { Dictionary(rows) { $0 + $1 } }
            let a = byModel(exported.map { ("\($0.source) \($0.model ?? "")", $0.totals) }), b = byModel(shown.models(last: count).map { ("\($0.source.name) \($0.model ?? "")", $0.totals) })
            #expect(a.keys == b.keys && a.allSatisfy { same($0.value, b[$0.key]!) }, "\(note) \(count)")
            #expect(exported.allSatisfy { $0.totals.unpricedTokens == 0 || $0.totals.unpricedTokens == $0.totals.tokens && $0.totals.cost == 0 }) // 一行里不会有的有价格、有的没有
            #expect(exported.allSatisfy { $0.project?.contains("/") != true && ($0.device == fleet.me || $0.project == nil || scope != .device($0.device)) })
        }

        // 自选一段过去的日子：总数、模型、项目和导出都等于明细里首尾两天之间的，含首尾。
        let period = UsagePeriod.custom(CalendarDay(now.addingTimeInterval(-90 * 86400), calendar), CalendarDay(now.addingTimeInterval(-20 * 86400), calendar))
        let bounds = period.days(now: now, calendar: calendar), inside = all.filter { $0.event.ts >= bounds.starts[0].milliseconds && $0.event.ts < bounds.end!.milliseconds }
        let past = try await box.reader.summary(fleet, scope: scope, period: period, scannedAt: nil, now: now, calendar: calendar)
        for picked in [nil, past.projects(last: 71).last?.project] {
            let shown = try await box.reader.summary(fleet, scope: scope, project: picked, period: period, scannedAt: nil, now: now, calendar: calendar)
            let expected = inside.filter { picked == nil || project($0.member, $0.event) == picked }.reduce(into: UsageTotals()) { $0 += pricer.totals(of: $1.event) }
            let exported = try await box.reader.export(fleet, scope: scope, project: picked, period: period, now: now, calendar: calendar, names: names)
            #expect(shown.days.count == 71 && same(shown.totals(last: 71), expected), "\(note)")
            #expect(same(exported.reduce(into: UsageTotals()) { $0 += $1.totals }, expected), "\(note)")
            #expect(same(shown.groups(last: 71).reduce(into: UsageTotals()) { $0 += $1.totals }, expected), "\(note)")
            #expect(same(UsageBar.bars(shown.daily(last: 71), calendar: calendar).reduce(into: UsageTotals()) { $0 += $1.totals }, expected), "\(note)")
            #expect(shown.projectCells == past.projectCells && Set(exported.map(\.day)).isSubset(of: shown.days), "\(note)")
        }

        let expected = Dictionary(recent.map { (project($0.member, $0.event), pricer.totals(of: $0.event)) }) { $0 + $1 }.filter { $0.value.tokens > 0 }
        let rows = summary.projects(last: 30)
        #expect(Set(rows.map(\.project)) == Set(expected.keys), "\(note)")
        for row in rows { #expect(same(row.totals, expected[row.project] ?? UsageTotals()), "\(note) \(row.project)") }
        if let picked = rows.last?.project {
            let only = try await box.reader.summary(fleet, scope: scope, project: picked, scannedAt: now, now: now, calendar: calendar)
            #expect(same(only.totals(last: 30), expected[picked]!) && only.projectCells == summary.projectCells, "\(note)")
            var rates = UsageRates(asOf: now)
            for (member, event) in all where project(member, event) == picked { rates.add(event, source: fleet.sources[member]!.display) }
            #expect(only.rates == rates, "\(note)")
        }

        let edges = [now.milliseconds - 3_000_001, now.milliseconds - 900_000 * 3, now.milliseconds - 1_700_000, now.milliseconds - 5]
        let spans = zip(edges, edges.dropFirst()).map { $0..<$1 } + [edges[0]..<edges[3], 0..<edges[1], edges[2]..<Int64.max]
        let totals = try await box.reader.totals(of: spans.map { UsageStore.Span(range: $0) { model, channel in model != "b" && channel != .other } }, fleet, scope: scope)
        for (span, total) in zip(spans, totals) {
            let expected = all.filter { span.contains($0.event.ts) && $0.event.model != "b" && fleet.channel($0.event.channel, of: $0.member) != .other }.reduce(into: UsageTotals()) { $0 += pricer.totals(of: $1.event) }
            #expect(same(total, expected), "\(note) \(span)")
        }
        // 详情页的四个范围：几台机器上的同一请求只算一次，“全部”从最早的一条算起。
        let linked = try await box.reader.linked(fleet, scope: scope, summary: summary, sources: nil, providerID: "glm")
        let family = all.filter { $0.event.model == "glm-5.4" && pricer.totals(of: $0.event).tokens > 0 }
        let mine = family.filter { fleet.channel($0.event.channel, of: $0.member).belongs(to: "glm") }
        for (range, start) in [(LinkedUsage.Range.today, summary.days[125]), (.sevenDays, summary.days[119]), (.thirtyDays, summary.days[96]), (.all, .distantPast)] {
            let expected = mine.filter { $0.event.ts >= start.milliseconds }.reduce(into: UsageTotals()) { $0 += pricer.totals(of: $1.event) }, period = try #require(linked.periods[range])
            #expect(same(period.totals, expected), "\(note) \(range)")
            #expect(same(period.models.reduce(into: UsageTotals()) { $0 += $1.totals }, expected), "\(note) \(range)")
        }
        #expect(linked.since.map { calendar.startOfDay(for: $0) } == family.map(\.event.ts).min().map { calendar.startOfDay(for: Date(milliseconds: Int($0))) }, "\(note)")
        let shares = Dictionary(all.map { ($0.member.device, SyncUsageRow(source: "", event: $0.event).tokens) }, uniquingKeysWith: +).filter { $0.value > 0 }
        #expect(try await box.reader.shares(fleet, scope: scope, since: 0) { _, _ in true } == shares, "\(note)")
    }

    /// 随机地追加、整份重读、更正时间和模型、删来源、收到别的机器的数据、移除机器；每一步之后，合计都要和从明细重新算的一样。
    @Test(arguments: 0..<6) func matchesTheRawRequestsAfterEveryChange(seed: Int) async throws {
        var random = SeededRandom(seed: UInt64(seed))
        let box = try Box(), builtIn = UsageSource.builtIn(home: box.home), models = [nil, "claude-opus-5-6", "glm-5.4", "b"], custom = "0123456789abcdef"
        func event(_ id: Int) -> UsageEvent {
            UsageEvent(
                id: id == 0 ? String(repeating: "长", count: 201) : "\(id)", // 太长的不能同步
                ts: Self.now.milliseconds - (Bool.random(using: &random) ? Int64.random(in: -10...4_000_000, using: &random) : Int64.random(in: 0...20_000_000_000, using: &random)),
                sessionID: "s", project: [nil, "/a", "/b"].randomElement(using: &random)!, model: models.randomElement(using: &random)!,
                input: [1, 200_000, 300_000].randomElement(using: &random)!, output: .random(in: 0...2, using: &random), cacheRead: 0, cacheWrite5m: 0, cacheWrite1h: 0,
                // 没升级的电脑发来的没有这两项。
                channel: Bool.random(using: &random) ? nil : ["glm", "other", "openrouter.example"][id % 3], generationMs: Bool.random(using: &random) ? nil : 100 + id
            )
        }
        for step in 0..<60 {
            switch Int.random(in: 0..<10, using: &random) {
            case 0..<5:
                let source = builtIn.randomElement(using: &random)!, id = "log\(Int.random(in: 0..<3, using: &random))"
                let events = (0..<Int.random(in: 0...8, using: &random)).map { _ in event(.random(in: 0..<20, using: &random)) }
                let log = UsageLog(source: source, id: id, path: "/x", signature: FileSignature(encoded: "1:1:1")!)
                try box.usage.commit(LogReadResult(replacesAll: .random(using: &random), events: events, progress: LogProgress(path: "/x", parserVersion: 1)), for: log)
            case 5: try box.usage.delete(sourceID: builtIn.randomElement(using: &random)!.id)
            case 6: try box.devices.remove(Self.others.randomElement(using: &random)!)
            default:
                let device = Self.others.randomElement(using: &random)!
                _ = try box.devices.restore(device)
                var batch = SyncBatch(from: try box.devices.nextPull(from: device))
                batch.usage.replaces = Int.random(in: 0..<5, using: &random) == 0
                batch.stateHash = "h"
                // 有一台多一个自动发现的同类来源（WSL），另一台多一个自己添加的目录。
                batch.state = SyncState(scannedAt: 1, sources: [], usage: builtIn.map { .init(ref: $0.id, kind: $0.kind.rawValue, name: $0.name, brand: $0.brandID, enabled: true, builtIn: true, wsl: false, asOf: 1) }
                    + [.init(ref: custom, kind: "claude", name: "x", brand: "zai", enabled: true, builtIn: device == Self.others[0], wsl: true, asOf: 1)])
                batch.usage.changes = (0..<Int.random(in: 0...12, using: &random)).map { _ in
                    let source = (builtIn.map(\.id) + [custom]).randomElement(using: &random)!, id = Int.random(in: 1..<20, using: &random)
                    return Int.random(in: 0..<4, using: &random) == 0 ? .delete(SyncUsageKey(source: source, id: "\(id)")) : .put(SyncUsageRow(source: source, event: event(id)))
                }
                try box.devices.apply(batch, from: SyncHello(id: device, name: device, os: "macos", app: "1", now: 0), clockOffset: 0, address: nil, now: Self.now) { true }
            }
            // 有时隔几步才读一次，有时换个范围读。
            guard Int.random(in: 0..<3, using: &random) > 0 else { continue }
            let fleet = try box.fleet(disabled: Bool.random(using: &random) ? [] : ["codex"])
            let picked = Set(fleet.sources.keys.sorted().filter { _ in Bool.random(using: &random) })
            for scope in [UsageMerge.Scope.all, .device(Self.me), .device(Self.others[0]), .members(picked)] { try await Self.check(box, fleet, scope, "\(seed)/\(step) \(scope)") }
            if step % 7 == 0 { try await Self.check(box, box.fleet(syncing: false), .all, "\(seed)/\(step) 没有同步") }
        }
        // 重新建一遍，结果不变。
        try box.usage.db.execute("UPDATE usage_rollup SET version = 'old'")
        let fresh = try UsageReader(databaseURL: box.database, devicesURL: box.home.appending(path: "devices.sqlite")), fleet = try box.fleet()
        let before = try await box.reader.summary(fleet, scannedAt: nil, now: Self.now, calendar: .current).totals(last: 126)
        #expect(Self.same(try await fresh.summary(fleet, scannedAt: nil, now: Self.now, calendar: .current).totals(last: 126), before))
    }

    /// 从现有的库升级：`PB_SAMPLE_SUPPORT` 指向一个目录，里面是真实 `usage.sqlite`、`devices.sqlite` 的副本（会被改写）。
    @Test(.enabled(if: ProcessInfo.processInfo.environment["PB_SAMPLE_SUPPORT"] != nil)) func upgradesACopyOfRealDatabases() async throws {
        let home = URL(filePath: ProcessInfo.processInfo.environment["PB_SAMPLE_SUPPORT"]!), clock = ContinuousClock()
        let store = try UsageStore(url: home.appending(path: "usage.sqlite")), devices = try DeviceStore(url: home.appending(path: "devices.sqlite"))
        let builtIn = UsageSource.builtIn(home: home), now = Date()
        var fleet = UsageFleet(me: Self.me, local: builtIn)
        fleet.isSyncing = true
        for device in try devices.devices() { fleet.add(device, builtIn: builtIn) }
        let reader = try UsageReader(databaseURL: home.appending(path: "usage.sqlite"), devicesURL: home.appending(path: "devices.sqlite"))
        print("SAMPLE first", try await clock.measure { _ = try await reader.summary(fleet, scannedAt: now, now: now, calendar: .current) })
        print("SAMPLE again", try await clock.measure { _ = try await reader.summary(fleet, scannedAt: now, now: now, calendar: .current) })
        for scope in [UsageMerge.Scope.all, .device(Self.me)] {
            let summary = try await reader.summary(fleet, scope: scope, scannedAt: now, now: now, calendar: .current)
            var items: [UsageMerge.Item] = [], pricer = UsagePricer()
            try store.forEachEvent(since: 0) { id, event in
                if let member = fleet.locals[id] { items.append(.init(member: member, kind: fleet.sources[member]!.kind, row: SyncUsageRow(source: member.ref, event: event))) }
            }
            if scope == .all { try devices.usageRows { device, row in
                let member = SyncMember(device: device, ref: row.source)
                if let source = fleet.sources[member] { items.append(.init(member: member, kind: source.kind, row: row)) }
            } }
            let kept = UsageMerge.deduplicated(items.filter(\.row.isValid)).filter { $0.row.ts >= summary.days[0].milliseconds }
            let expected = kept.reduce(into: UsageTotals()) { $0 += pricer.totals(of: $1.row.event) }, actual = summary.totals(last: UsageSummary.dayCount)
            #expect(expected.tokens > 0 && actual.tokens == expected.tokens && actual.unpricedTokens == expected.unpricedTokens && abs(actual.cost - expected.cost) < 1e-6)
            print("SAMPLE \(scope == .all ? "all" : "local"): \(kept.count) requests, equal")
        }
    }

    /// 任何现行时区的零点、任何夏令时切换，都落在 UTC 的整刻钟上，所以按刻钟存的合计换了时区也能准确分天。
    @Test func everyMidnightIsOnAQuarter() {
        for identifier in TimeZone.knownTimeZoneIdentifiers {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: identifier)!
            for day in stride(from: 1_704_067_200, to: 1_861_920_000, by: 86_400) { // 2024 到 2028 年
                let midnight = calendar.startOfDay(for: Date(timeIntervalSince1970: Double(day)))
                if midnight.milliseconds % UsageRollup.quarter != 0 { Issue.record("\(identifier) \(midnight)"); break }
            }
        }
    }

    // MARK: - 项目

    @Test func projectNamesAreShortUntilTheyClash() {
        let names = UsageProject.names(["/Users/me/shop/web", "/Users/me/blog/web", "/Users/me/api", "/Users/me", "/", "/x/blog/web", "/web"], home: "/Users/me")
        #expect(names == ["/Users/me/shop/web": "shop/web", "/Users/me/blog/web": "me/blog/web", "/x/blog/web": "x/blog/web", "/Users/me/api": "api", "/Users/me": "~", "/": "/", "/web": "/web"])
        #expect(UsageProject.root(of: "/a/App/.claude/worktrees/fix/src") == "/a/App")
        #expect(UsageProject.root(of: "/a/App/src") == "/a/App/src")
        #expect(UsageProject.root(of: nil) == nil)
    }

    /// 只看一个项目时，额度详情里的 token、状态栏和面板顶部的今天都不受影响。
    @MainActor @Test func pickingAProjectChangesOnlyTheUsagePage() async throws {
        let suite = "pb-test-\(UUID().uuidString)", defaults = try #require(UserDefaults(suiteName: suite)), box = try Box(sync: false)
        defer { defaults.removePersistentDomain(forName: suite) }
        try add(box, [Date()], output: 5)
        try box.usage.db.run("INSERT INTO usage_events (source, log_id, event_id, ts, session_id, project, model, service_tier, input, output, reasoning, cache_read, cache_write_5m, cache_write_1h) VALUES ('agy','l','x',?,'s',NULL,'m',NULL,0,7,NULL,0,0,0)", [.int(Date().milliseconds)])
        let state = AppState(defaults: defaults, quotaStore: QuotaStore(defaults: defaults, directory: box.home), usageSources: UsageSourceConfig(), usageDatabaseURL: box.database)
        func wait(_ tokens: Int) async throws {
            for _ in 0..<500 where state.usage.totals(last: 1).tokens != tokens { try await Task.sleep(for: .milliseconds(10)) }
            #expect(state.usage.totals(last: 1).tokens == tokens)
            #expect(state.statusUsage.totals(last: 1).tokens == 12)
            #expect(state.usage.projects(last: 1).map(\.project) == [.unknown, .path("/p")])
        }
        state.timeZoneID = "UTC" // 触发第一次合计
        try await wait(12)
        state.usageProject = .path("/p")
        try await wait(5)
        state.usageProject = .unknown
        try await wait(7)
        state.usageScope = .device(state.sync.me)
        #expect(state.usageProject == nil)
        try await wait(12)
    }

    /// 设 `PB_RENDER_DIR` 时把带远端部分的项目卡片画成图，看各语种放不放得下。
    @MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["PB_RENDER_DIR"] != nil), arguments: Catalog.languages) func rendersProjects(language: String) throws {
        I18n.shared.preview(language)
        defer { I18n.shared.preview(nil) }
        let state = AppState.isolated(try #require(UserDefaults(suiteName: "pb-test-\(UUID().uuidString)")))
        state.usage = UsageSummary(days: UsageSummary.days(endingAt: Date(), calendar: .current), cells: [:], projectCells: [
            .init(day: 125, project: .path("/a/web")): UsageTotals(input: 123_400_000, cost: 1234), .init(day: 125, project: .remote): UsageTotals(input: 91_200_000, cost: 912, unpricedTokens: 5),
            .init(day: 125, project: .unknown): UsageTotals(input: 700_000, cost: 1),
        ])
        state.usagePeriod = .recent(.today)
        state.usageProject = .path("/a/web")
        let hosting = NSHostingView(rootView: UsageTabView(state: state).background(Theme.canvasTop).environment(\.colorScheme, .dark).frame(width: 408, height: 860))
        hosting.frame = NSRect(x: 0, y: 0, width: 408, height: 860)
        hosting.appearance = NSAppearance(named: .darkAqua)
        hosting.layoutSubtreeIfNeeded()
        let rep = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        try #require(rep.representation(using: .png, properties: [:])).write(to: URL(filePath: ProcessInfo.processInfo.environment["PB_RENDER_DIR"]!).appending(path: "projects-\(language).png"))
    }

    /// 同一对库有两个读取器：一个重算过合计，另一个也要跟着更正，不能拿旧的更正去扣新的合计。
    @Test func readersFollowEachOther() async throws {
        let box = try Box(), other = Self.others[0], calendar = calendar("UTC")
        let second = try UsageReader(databaseURL: box.database, devicesURL: box.home.appending(path: "devices.sqlite"))
        var batch = SyncBatch(from: SyncPull(state: nil, usage: .start, history: .start))
        batch.state = SyncState(scannedAt: 1, sources: [], usage: [.init(ref: "claude", kind: "claude", name: "Claude", brand: "claude", enabled: true, builtIn: true, wsl: false, asOf: 1)])
        try box.devices.apply(batch, from: SyncHello(id: other, name: "Test", os: "macos", app: "1", now: Self.now.milliseconds), clockOffset: 0, address: nil, now: Self.now) { true }
        let fleet = try box.fleet(), ts = Self.now.milliseconds - 1000
        try box.usage.db.execute("INSERT INTO usage_events (source, log_id, event_id, ts, session_id, project, model, service_tier, input, output, reasoning, cache_read, cache_write_5m, cache_write_1h) VALUES ('claude','a','same',\(ts),'s','/local','claude-opus-5-6',NULL,0,10,NULL,0,0,0)")
        try box.devices.db.execute("INSERT INTO usage (device, source, event_id, ts, model, input, output, cache_read, cache_write_5m, cache_write_1h) VALUES ('\(other)','claude','same',\(ts),'claude-opus-5-6',0,20,0,0,0)")
        func check(_ reader: UsageReader, _ tokens: Int) async throws {
            let summary = try await reader.summary(fleet, scannedAt: Self.now, now: Self.now, calendar: calendar)
            #expect(summary.totals(last: 1).tokens == tokens && summary.rates?.current.tokens == tokens)
            #expect(summary.projects(last: 1).map(\.project) == [.path("/local")] && summary.projects(last: 1).map(\.totals.tokens) == [tokens])
        }
        try await check(box.reader, 20)
        for output in [5, 30, 7] {
            try box.devices.db.execute("UPDATE usage SET output=\(output)")
            try await check(second, max(10, output))
            try await check(box.reader, max(10, output))
        }
    }

    /// 一个读取器读到一半，另一个重算了合计：读到的要么全是之前的，要么全是之后的，不会拿旧的更正去扣新的合计。
    @Test func readsOneSnapshotWhileOthersRecompute() async throws {
        let box = try Box(), other = Self.others[0], calendar = calendar("UTC"), reader = box.reader
        let second = try UsageReader(databaseURL: box.database, devicesURL: box.home.appending(path: "devices.sqlite"))
        var batch = SyncBatch(from: SyncPull(state: nil, usage: .start, history: .start))
        batch.state = SyncState(scannedAt: 1, sources: [], usage: [.init(ref: "claude", kind: "claude", name: "Claude", brand: "claude", enabled: true, builtIn: true, wsl: false, asOf: 1)])
        try box.devices.apply(batch, from: SyncHello(id: other, name: "Test", os: "macos", app: "1", now: Self.now.milliseconds), clockOffset: 0, address: nil, now: Self.now) { true }
        let fleet = try box.fleet(), ts = Self.now.milliseconds - 1000
        try box.usage.db.execute("INSERT INTO usage_events (source, log_id, event_id, ts, session_id, project, model, service_tier, input, output, reasoning, cache_read, cache_write_5m, cache_write_1h) VALUES ('claude','a','same',\(ts),'s','/local','claude-opus-5-6',NULL,0,10,NULL,0,0,0)")
        try box.devices.db.execute("INSERT INTO usage (device, source, event_id, ts, model, input, output, cache_read, cache_write_5m, cache_write_1h) VALUES ('\(other)','claude','same',\(ts),'claude-opus-5-6',0,20,0,0,0)")
        // 本机多一些不相干的历史，读两个库之间才有足够的间隔。
        try box.usage.db.execute("""
        WITH RECURSIVE seq(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM seq WHERE x < 20000)
        INSERT INTO usage_events SELECT 'claude','a','extra-' || x,\(ts) - 864000000 - (x % 600) * 900000,'s','/demo/' || (x / 600),'claude-opus-5-6',NULL,0,1,NULL,0,0,0,NULL,NULL FROM seq
        """)
        @Sendable func read() async throws -> [Int] {
            let summary = try await reader.summary(fleet, scannedAt: Self.now, now: Self.now, calendar: calendar)
            return [summary.totals(last: 1).tokens, summary.rates!.current.tokens] + summary.projects(last: 1).map(\.totals.tokens)
        }
        _ = try await read()
        for step in 0..<40 {
            #expect(try await read() == (step.isMultiple(of: 2) ? [20, 20, 20] : [10, 10, 10])) // 读过一遍，更正已经留着了
            async let racing = read()
            try await Task.sleep(for: .milliseconds(step / 2))
            try box.devices.db.execute("UPDATE usage SET output=\(step.isMultiple(of: 2) ? 5 : 20)")
            _ = try await second.status()
            let seen = try await racing
            #expect(seen == [10, 10, 10] || seen == [20, 20, 20])
        }
    }

    /// 日志里的空目录等于没写，升级前算好的也要改过来。
    @Test func emptyDirectoryIsUnknown() async throws {
        #expect(UsageProject.root(of: "") == nil)
        let box = try Box(sync: false), ts = Self.now.milliseconds - 1000
        try box.usage.db.execute("""
        INSERT INTO usage_events (source, log_id, event_id, ts, session_id, project, model, service_tier, input, output, reasoning, cache_read, cache_write_5m, cache_write_1h) VALUES ('claude','a','1',\(ts),'s','','claude-opus-5-6',NULL,0,10,NULL,0,0,0),('claude','a','2',\(ts),'s',NULL,'claude-opus-5-6',NULL,0,20,NULL,0,0,0)
        """)
        let summary = try await box.reader.summary(box.fleet(syncing: false), scannedAt: nil, now: Self.now, calendar: calendar("UTC"))
        #expect(summary.projects(last: 1).map(\.project) == [.unknown] && summary.projects(last: 1).map(\.totals.tokens) == [30])
    }

    // MARK: - 时区

    /// 速率图标当地的 0、6、12、18 点，偏移不是整 10 分钟的时区也有。
    @Test(arguments: ["UTC", "Asia/Kolkata", "Asia/Kathmandu", "Pacific/Chatham", "America/New_York"]) func rateAxisTimes(zone: String) throws {
        let calendar = calendar(zone)
        for hour in 0..<24 {
            let rates = UsageRates(asOf: Self.now + Double(hour) * 3600), times = rates.axisTimes(calendar)
            #expect((3...4).contains(times.count) && times == times.sorted())
            for time in times {
                let parts = calendar.dateComponents([.hour, .minute, .second], from: time)
                #expect(parts.hour! % 6 == 0 && parts.minute == 0 && parts.second == 0)
                #expect(time >= rates.buckets[4].start && time <= rates.buckets[139].start)
            }
        }
    }

    private func calendar(_ zone: String) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: zone)!
        return calendar
    }

    private func add(_ box: Box, _ times: [Date], output: Int = 1) throws {
        for (n, time) in times.enumerated() {
            try box.usage.db.run("INSERT INTO usage_events (source, log_id, event_id, ts, session_id, project, model, service_tier, input, output, reasoning, cache_read, cache_write_5m, cache_write_1h) VALUES ('claude','l',?,?,'s','/p','m',NULL,0,?,NULL,0,0,0)", [.text("\(n)-\(output)"), .int(time.milliseconds), .int(Int64(output))])
        }
    }

    /// 每半小时一条：换夏令时的那天有 23 或 25 小时，都算在当天。
    @Test(arguments: [("America/New_York", "2026-11-01", 50), ("America/New_York", "2026-03-08", 46), ("Australia/Lord_Howe", "2026-04-05", 49), ("Asia/Kathmandu", "2026-04-05", 48)])
    func daylightSavingDaysAreWhole(zone: String, day: String, requests: Int) async throws {
        let box = try Box(sync: false), calendar = calendar(zone)
        let start = try calendar.startOfDay(for: Date("\(day)T12:00:00Z", strategy: .iso8601)), end = calendar.date(byAdding: .day, value: 1, to: start)!
        try add(box, stride(from: start.timeIntervalSince1970 - 86_400, to: end.timeIntervalSince1970 + 86_400, by: 1800).map { Date(timeIntervalSince1970: $0) })
        let days = try await box.reader.summary(box.fleet(syncing: false), scannedAt: nil, now: end + 3600, calendar: calendar).daily(last: 2)
        #expect(days[0].date == start && days[0].totals.output == requests)
    }

    /// +5:45 的零点是 UTC 18:15：前一毫秒算昨天。
    @Test func daysAreExactInQuarterHourZones() async throws {
        let box = try Box(sync: false), midnight = try Date("2026-12-21T18:15:00Z", strategy: .iso8601)
        try add(box, [midnight.addingTimeInterval(-0.001)], output: 3)
        try add(box, [midnight], output: 4)
        func days(_ zone: String) async throws -> [Int] {
            try await box.reader.summary(box.fleet(syncing: false), scannedAt: nil, now: midnight + 60, calendar: calendar(zone)).daily(last: 2).map(\.totals.output)
        }
        #expect(try await days("Asia/Kathmandu") == [3, 4])
        #expect(try await days("Asia/Kolkata") == [0, 7])
        #expect(try await days("UTC") == [0, 7])
    }

    /// 换了“统计时区”，不用重新扫描，今天和每日变化马上按新的零点算；重启后还在。
    @MainActor @Test func theChosenZoneIsUsedAndRemembered() async throws {
        let suite = "pb-test-\(UUID().uuidString)", defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = AppState.isolated(defaults)
        #expect(state.timeZoneID == nil && state.calendar.timeZone == .current)
        for zone in ["Pacific/Kiritimati", "Pacific/Pago_Pago"] { // +14 和 −11，总有一个和系统的今天不同
            state.timeZoneID = zone
            for _ in 0..<500 where state.usage.context?.timeZone != zone { try await Task.sleep(for: .milliseconds(10)) }
            #expect(state.usage.context == DayContext(now: Date(), calendar: calendar(zone)) && state.statusUsage.context == state.usage.context)
            #expect(state.usage.days.last == calendar(zone).startOfDay(for: Date()))
        }
        #expect(AppState.isolated(defaults).timeZoneID == "Pacific/Pago_Pago")
        defaults.set("Mars/Olympus", forKey: "pb.timeZone")
        #expect(AppState.isolated(defaults).timeZoneID == nil)
        state.timeZoneID = nil
        #expect(defaults.string(forKey: "pb.timeZone") == nil)
    }
}
