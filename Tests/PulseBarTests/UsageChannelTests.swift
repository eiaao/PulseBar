import Foundation
import Testing
@testable import PulseBar

/// OpenCode 里同一个模型可以直连，也可以经转接平台：算进订阅的只能是直连的。两端共用 `Tests/Fixtures/usage/channels.json`。
@MainActor @Suite struct UsageChannelTests {
    private struct Samples: Decodable {
        struct Case: Decodable, CustomTestStringConvertible {
            struct Row: Decodable {
                let channel, model: String?
                let tokens: Int
                init(from decoder: any Decoder) throws {
                    var item = try decoder.unkeyedContainer()
                    (channel, model, tokens) = try (item.decode(String?.self), item.decode(String?.self), item.decode(Int.self))
                }
            }
            let name, provider: String
            let chosen: Bool
            let rows: [Row]
            let counted, assigned, other, unknown: Int
            var testDescription: String { name }
        }
        let codes: [String: String]
        let cases: [Case]
    }

    private nonisolated static let file = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../Fixtures/usage/channels.json")
    private nonisolated static let samples = try! JSONDecoder().decode(Samples.self, from: Data(contentsOf: file))
    private let now = Date(timeIntervalSince1970: 1_797_883_200)

    /// 每个样例一个 OpenCode 库，走完读日志、存库、归属的整条路。
    private func database(_ rows: [Samples.Case.Row]) async throws -> (UsageTests.Sandbox, UsageTests.OpenCode) {
        let box = try UsageTests.Sandbox(), code = try UsageTests.OpenCode(box)
        try code.session("one")
        for (index, row) in rows.enumerated() {
            let created = 1_797_760_800_000 + index * 1000, provider = row.channel.map { #","providerID":"\#($0)""# } ?? ""
            let data = #"{"time":{"created":\#(created),"completed":\#(created + 900)},"model":{"id":"\#(row.model!)"\#(provider)},"content":[],"tokens":{"input":\#(row.tokens),"output":0,"reasoning":0,"cache":{"read":0,"write":0}}}"#
            try code.db!.execute("INSERT INTO session_message VALUES ('m\(index)', 'one', 'assistant', \(index), \(created), \(created), '\(data)')")
        }
        try await box.scan()
        return (box, code)
    }

    private func state(_ box: UsageTests.Sandbox, provider: String, chosen: Bool) throws -> AppState {
        let defaults = UserDefaults(suiteName: "pb-test-\(UUID().uuidString)")!
        let store = QuotaStore(defaults: defaults, directory: box.home.appending(path: "quota-\(UUID().uuidString)"))
        try store.add(QuotaSource(id: UUID(), providerID: provider, options: [:], usageSourceIDs: chosen ? ["opencode"] : nil, addedAt: now), secret: nil, snapshot: ProviderSnapshot(fetchedAt: now))
        return AppState(defaults: defaults, quotaStore: store, usageSources: UsageSourceConfig(), usageDatabaseURL: box.database)
    }

    @Test(arguments: samples.cases) private func onlyDirectRequestsBelongToTheSubscription(_ sample: Samples.Case) async throws {
        let (box, _) = try await database(sample.rows), state = try state(box, provider: sample.provider, chosen: sample.chosen)
        let entry = try #require(state.entries.first)
        await state.loadTrend(for: entry, now: now)
        #expect(state.usage.totals(last: 7).tokens == sample.rows.map(\.tokens).reduce(0, +)) // 本机总量不受影响
        let trend = try #require(state.trends[entry.id]), period = try #require(trend.linked?.periods[.sevenDays])
        let counts: [Int] = [period.totals.tokens, period.assigned, period.otherChannels, period.unknownChannel]
        #expect(counts == [sample.counted, sample.assigned, sample.other, sample.unknown])
        #expect((trend.usage[""] ?? [:]).values.map(\.tokens).reduce(0, +) == sample.counted) // “每日变化”同一口径
    }

    @Test func knownProvidersAreRecordedAsAVendorOrOther() {
        for (provider, code) in Self.samples.codes { #expect(UsageChannel.code(openCode: provider) == code, "\(provider)") }
        for unknown in ["my-proxy", "https://llm.corp.example/v1", "OpenRouter", "", nil] { #expect(UsageChannel.code(openCode: unknown) == nil) }
    }

    /// 旧版的库：还在的会话重读时补上渠道，已经删掉的留着、不猜；总量不变。供应商的原名不进库。
    @Test func anOldDatabaseIsReadAgainWithoutLosingDeletedSessions() async throws {
        let rows = Self.samples.cases[0].rows, (box, code) = try await database(rows)
        do {
            let old = try UsageStore(url: box.database)
            try old.db.execute("""
            ALTER TABLE usage_events DROP COLUMN channel; ALTER TABLE usage_events DROP COLUMN generation_ms;
            UPDATE scan_logs SET parser_version = 1;
            """)
        }
        try code.db!.execute("DELETE FROM session_message WHERE id = 'm0'")
        try await box.scan()
        let events = try box.events().values.sorted { $0.ts < $1.ts }
        #expect(events.map(\.input) == [100, 60, 40])
        #expect(events.map { $0.channel ?? "-" } == ["-", "other", "-"])
        for file in try FileManager.default.contentsOfDirectory(at: box.database.deletingLastPathComponent(), includingPropertiesForKeys: nil) {
            #expect(!String(decoding: try Data(contentsOf: file), as: UTF8.self).contains("my-proxy"), "\(file.lastPathComponent)")
        }
    }

    // MARK: 多台电脑

    /// 没升级的电脑发来的没有渠道：另一台写了就用写了的；都没写就是待确认。同一请求只算一次。
    @Test func theCopyThatKnowsTheChannelDecides() async throws {
        let box = try UsageRollupTests.Box(), other = UsageRollupTests.others[0], ts = UsageRollupTests.now.milliseconds - 1000
        for (id, channel) in [("1", "'glm'"), ("2", "'other'"), ("3", "NULL"), ("4", "NULL")] {
            try box.usage.db.execute("INSERT INTO usage_events VALUES ('opencode','l','\(id)',\(ts),'s',NULL,'glm-5.4',NULL,100,0,NULL,0,0,0,\(channel),NULL)")
        }
        var batch = SyncBatch(from: try box.devices.nextPull(from: other))
        batch.stateHash = "h"
        batch.state = SyncState(scannedAt: 1, sources: [], usage: [.init(ref: "opencode", kind: "opencode", name: "OpenCode", brand: "opencode", enabled: true, builtIn: true, wsl: false, asOf: 1)])
        batch.usage.changes = [("1", nil), ("2", nil), ("3", "glm"), ("5", nil)].map { id, channel in
            .put(SyncUsageRow(source: "opencode", event: UsageEvent(id: id, ts: ts, sessionID: "", model: "glm-5.4", input: 100, output: 0, cacheRead: 0, cacheWrite5m: 0, cacheWrite1h: 0, channel: channel)))
        }
        try box.devices.apply(batch, from: SyncHello(id: other, name: "PC", os: "windows", app: "1", now: 0), clockOffset: 0, address: nil, now: now) { true }
        let summary = try await box.reader.summary(try box.fleet(), scannedAt: nil, now: UsageRollupTests.now, calendar: .current)
        let tokens: [UsageChannel: Int] = Dictionary(summary.cells.map { ($0.key.channel, $0.value.tokens) }, uniquingKeysWith: +)
        #expect(tokens == [UsageChannel.vendor("glm"): 200, .other: 100, .unknown: 200])
    }

    /// 接收方先升级：以前收到的留着，但要从头再拉一遍，否则对方不会重发没变的行。
    @Test func upgradingPullsEverythingAgain() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "pb-channel-\(UUID().uuidString)"), url = home.appending(path: "devices.sqlite")
        defer { try? FileManager.default.removeItem(at: home) }
        do {
            let old = try DeviceStore(url: url)
            try old.db.execute("""
            INSERT INTO devices (id, name, os, app, clock_offset, usage_store, usage_next, history_store, history_next) VALUES ('a', 'PC', 'windows', '1', 0, 's', 9, 't', 7);
            ALTER TABLE usage DROP COLUMN channel; ALTER TABLE usage DROP COLUMN generation_ms;
            INSERT INTO usage VALUES ('a', 'opencode', '1', 1, 'glm-5.4', 1, 0, 0, 0, 0);
            """)
        }
        let store = try DeviceStore(url: url), pull = try store.nextPull(from: "a")
        #expect(pull.usage.store == nil && pull.usage.after == 0 && pull.history.store == "t" && pull.history.after == 7)
        var kept = 0
        try store.usageRows { _, row in kept += row.input }
        #expect(kept == 1)
        #expect(try DeviceStore(url: url).nextPull(from: "a").history.after == 7)
    }

    /// 每行仍是旧版认的九项，渠道和耗时另放；没有的不写这一项。
    @Test func detailsTravelBesideTheRows() throws {
        let file = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: Self.file)) as? [String: Any])
        func reply(_ details: Any?) throws -> SyncReply {
            var json = try #require(file["reply"] as? [String: Any])
            json["stateHash"] = "h"
            json["history"] = ["store": "t", "rows": [], "gone": [], "next": 0, "more": false]
            json["usageDetails"] = details
            return try JSONDecoder().decode(SyncReply.self, from: JSONSerialization.data(withJSONObject: json))
        }
        let expected = try #require(file["reply"] as? [String: Any]), decoded = try reply(expected["usageDetails"])
        #expect(decoded.usage.rows.map { $0.channel ?? "-" } == ["glm", "other", "-"])
        #expect(decoded.usage.rows.map { $0.generationMs ?? 0 } == [0, 1500, 0])
        let sent = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded)) as? [String: Any])
        #expect((sent["usageDetails"] as! NSArray).isEqual(expected["usageDetails"]))
        #expect((sent["usage"] as! NSDictionary).isEqual(expected["usage"]))

        let old = try reply(nil)
        #expect(old.usage.rows.allSatisfy { $0.channel == nil && $0.generationMs == nil })
        #expect(!String(decoding: try JSONEncoder().encode(old), as: UTF8.self).contains("usageDetails"))
        #expect(try reply(file["extra"]).usage.rows[0].channel == "future-vendor")
        for bad in try #require(file["invalid"] as? [Any]) { #expect(throws: (any Error).self, "\(bad)") { try reply(bad) } }
    }
}
