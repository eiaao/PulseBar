import Foundation
import Testing
@testable import PulseBar

/// 大数据量下的耗时和内存，平时跳过。要用 Release 构建，每种规模单独起一个进程，内存峰值才准：
///
///     swift build --build-tests -c release -Xswiftc -enable-testing
///     PB_BENCH_DIR=/tmp/pb-bench PB_BENCH_ROWS=1000000 PB_BENCH_SYNC=0 swift test --skip-build -c release -Xswiftc -enable-testing --filter UsageBenchmark
///
/// `PB_BENCH_SYNC=1` 时，三分之一的请求来自另一台机器，其中 1% 两台都有。
@Suite(.enabled(if: ProcessInfo.processInfo.environment["PB_BENCH_ROWS"] != nil))
struct UsageBenchmark {
    static let now = Date(milliseconds: 1_798_000_000_000)
    static let me = String(repeating: "a", count: 32), other = String(repeating: "b", count: 32)

    /// 40 次请求一段会话，隔 45 秒一次，散在近 126 天里；300 个项目（`PB_BENCH_PROJECTS` 可以改）、8 个模型，2% 的请求在另一份日志里还有一份。
    /// 每个“一刻钟、来源、模型、项目”约 13 次请求，和真实的库相同。
    static func fill(_ home: URL, rows: Int, sync: Bool) throws {
        let store = try UsageStore(url: home.appending(path: "usage.sqlite"))
        let models = ["claude-opus-5-6", "claude-sonnet-5-6", "claude-haiku-5-5", "gpt-6.2-sol", "gpt-6-astra", "gemini-4-neon-h", "glm-5.4", "some-unpriced-model"]
        let local = sync ? rows * 2 / 3 : rows, projects = Int(ProcessInfo.processInfo.environment["PB_BENCH_PROJECTS"] ?? "300")!
        func numbers(_ from: Int, _ count: Int) -> String {
            """
            WITH RECURSIVE n(i) AS (SELECT \(from) UNION ALL SELECT i + 1 FROM n WHERE i < \(from + count - 1)),
            e AS (SELECT i, i / 40 AS s, (i / 40 * 2654435761) % 4294967296 AS h FROM n),
            m(k, name) AS (VALUES \(models.enumerated().map { "(\($0), '\($1)')" }.joined(separator: ", "))),
            f AS (SELECT i, s, h, \(now.milliseconds) - 1800000 - (h % 1088000) * 10000 + (i % 40) * 45000 AS ts, name FROM e JOIN m ON k = h / 7 % 8)
            """
        }
        let source = "CASE h / 3 % 5 WHEN 0 THEN 'codex' WHEN 1 THEN 'agy' ELSE 'claude' END"
        let id = "printf('msg_01%08dabcdefghijklmnopqrstuvwxyz0123456789', i)"
        let tokens = "i % 900, i % 1700, NULL, (i * 37) % 150000, i % 5000, i % 300"
        try store.db.transaction {
            try store.db.execute("""
            INSERT INTO usage_events \(numbers(0, local)) SELECT \(source), printf('-Users-someone-project-%04d/0a1b2c3d-0000-4000-8000-%012d.jsonl', h % \(projects), s), \(id), ts,
                printf('s%d', s), CASE WHEN h / 3 % 5 = 1 THEN NULL ELSE printf('/Users/someone/project/group-%02d/app-%04d', h % 17, h % \(projects)) END, name, NULL, \(tokens), NULL, NULL FROM f;
            INSERT INTO usage_events SELECT source, 'fork-' || log_id, event_id, ts, session_id, project, model, service_tier, input, output / 2, reasoning,
                cache_read, cache_write_5m, cache_write_1h, channel, generation_ms FROM usage_events WHERE ts % 50 = 0 AND CAST(substr(event_id, 7, 8) AS INTEGER) % 50 = 0;
            """)
        }
        guard sync else { return }
        let devices = try DeviceStore(url: home.appending(path: "devices.sqlite"))
        var batch = SyncBatch(from: SyncPull(state: nil, usage: .start, history: .start))
        batch.state = SyncState(scannedAt: now.milliseconds, sources: [], usage: UsageSource.builtIn(home: home).map {
            .init(ref: $0.id, kind: $0.kind.rawValue, name: $0.name, brand: $0.brandID, enabled: true, builtIn: true, wsl: false, asOf: now.milliseconds)
        })
        try devices.apply(batch, from: SyncHello(id: other, name: "Mini", os: "macos", app: "1", now: now.milliseconds), clockOffset: 0, address: nil, now: now) { true }
        try devices.db.execute("INSERT INTO usage \(numbers(local - rows / 300, rows - local)) SELECT '\(other)', \(source), \(id), ts, name, \(tokens.replacing("NULL, ", with: "")), NULL, NULL FROM f")
    }

    private static func fleet(_ home: URL, sync: Bool) throws -> UsageFleet {
        let builtIn = UsageSource.builtIn(home: home)
        var fleet = UsageFleet(me: me, local: builtIn)
        if sync {
            fleet.isSyncing = true
            fleet.add(try DeviceStore(url: home.appending(path: "devices.sqlite")).devices()[0], builtIn: builtIn)
        }
        return fleet
    }

    private static func footprint(peak: Bool) -> Double {
        var info = task_vm_info_data_t(), count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / 4)
        _ = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) } }
        return Double(peak ? UInt64(info.ledger_phys_footprint_peak) : info.phys_footprint) / 1_048_576
    }

    @Test func run() async throws {
        let env = ProcessInfo.processInfo.environment
        let rows = Int(env["PB_BENCH_ROWS"]!)!, sync = env["PB_BENCH_SYNC"] == "1"
        // 数据只造一次，每次测的是它的副本；只想先造好数据时设 PB_BENCH_FILL_ONLY。
        let made = URL(filePath: env["PB_BENCH_DIR"]!).appending(path: "\(rows)-\(sync)"), home = made.appendingPathExtension("run")
        if !FileManager.default.fileExists(atPath: made.path) { try Self.fill(made, rows: rows, sync: sync) }
        if env["PB_BENCH_FILL_ONLY"] != nil { return }
        try? FileManager.default.removeItem(at: home)
        try FileManager.default.copyItem(at: made, to: home)
        defer { try? FileManager.default.removeItem(at: home) }
        let fleet = try Self.fleet(home, sync: sync)
        let clock = ContinuousClock(), database = home.appending(path: "usage.sqlite")
        let before = Self.footprint(peak: false)
        func report(_ name: String, times: Int = 1, _ body: () async throws -> Void) async throws {
            var all: [Double] = []
            for _ in 0..<times { all.append(try await clock.measure(body) / .milliseconds(1)) }
            print("BENCH rows=\(rows) sync=\(sync) \(name): \(String(format: "%.1f", all.sorted()[times / 2])) ms")
        }
        func summary(_ reader: UsageReader) async throws -> UsageSummary {
            try await reader.summary(fleet, scope: .all, scannedAt: Self.now, now: Self.now, calendar: .current)
        }
        let reader = try UsageReader(databaseURL: database, devicesURL: home.appending(path: "devices.sqlite"))
        try await report("first summary") { _ = try await summary(reader) }
        try await report("summary again", times: 5) { _ = try await summary(reader) }
        let store = try UsageStore(url: database)
        var extra = 0
        try await report("summary after one new request", times: 5) {
            extra += 1
            try store.db.run("INSERT INTO usage_events (source, log_id, event_id, ts, session_id, project, model, service_tier, input, output, reasoning, cache_read, cache_write_5m, cache_write_1h) VALUES ('claude','new',?,?,'s','/p','claude-opus-5-6',NULL,1,2,NULL,3,4,5)", [.text("new-\(extra)"), .int(Self.now.milliseconds - 1000)])
            _ = try await summary(reader)
        }
        for (name, period) in [("last month", UsagePeriod.lastMonth), ("a year", .custom(CalendarDay(Self.now.addingTimeInterval(-364 * 86400), .current), CalendarDay(Self.now, .current)))] {
            try await report(name, times: 5) { _ = try await reader.summary(fleet, scope: .all, period: period, scannedAt: nil, now: Self.now, calendar: .current) }
        }
        try await report("status", times: 5) { _ = try await reader.status() }
        // 详情页：30 天里 5 小时一轮的合计。
        let spans = (0..<144).map { i -> UsageStore.Span in
            let end = Self.now.milliseconds - Int64(i) * 18_000_000 - 123_456
            return UsageStore.Span(range: end - 18_000_000..<end) { model, _ in model?.hasPrefix("claude") == true }
        }
        try await report("144 spans over 30 days", times: 3) { _ = try await reader.totals(of: spans, fleet, scope: .all) }
        print("BENCH rows=\(rows) sync=\(sync) memory: \(Int(before)) MB before, \(Int(Self.footprint(peak: true))) MB peak, \(Int(Self.footprint(peak: false))) MB after")
        let size = try FileManager.default.attributesOfItem(atPath: database.path)[.size] as! Int
        print("BENCH rows=\(rows) sync=\(sync) usage.sqlite: \(size / 1_048_576) MB, total \(try await summary(reader).totals(last: 126).tokens) tokens")
    }
}

/// 打开每个订阅的详情要多久。`PB_SAMPLE_SUPPORT` 指向正式数据目录的副本，用 Release 构建跑，做法同上：
///
///     PB_SAMPLE_SUPPORT=/tmp/copy swift test --skip-build -c release -Xswiftc -enable-testing --filter DetailBenchmark
@MainActor @Suite(.enabled(if: ProcessInfo.processInfo.environment["PB_SAMPLE_SUPPORT"] != nil))
struct DetailBenchmark {
    @Test func opensEveryDetail() async throws {
        let home = URL(filePath: ProcessInfo.processInfo.environment["PB_SAMPLE_SUPPORT"]!), suite = "pb-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = QuotaStore(defaults: defaults, directory: home, readSecret: { _ in nil })
        let state = AppState(defaults: defaults, quotaStore: store, usageSources: .load(from: home.appending(path: "usage-sources.json")), usageDatabaseURL: home.appending(path: "usage.sqlite"))
        // 第一次要建合计，不算在内。
        await state.loadTrend(for: try #require(state.entries.first { $0.source.providerID == "claude" }))
        // 用量页只看某个项目时，详情要自己从库里合计；同步着几台电脑时也走这条路。
        for (name, project) in [("shared summary", nil), ("own summary", UsageProject.unknown)] as [(String, UsageProject?)] {
            state.usageProject = project
            for entry in state.entries {
                var all: [Double] = []
                for _ in 0..<15 {
                    let start = ContinuousClock.now
                    await state.loadTrend(for: entry)
                    all.append((ContinuousClock.now - start) / .milliseconds(1))
                }
                #expect(state.trends[entry.id]?.error == nil)
                print("BENCH \(name) \(entry.source.providerID): \(String(format: "median %.1f ms, max %.1f ms", all.sorted()[7], all.max()!))")
            }
        }
    }
}
