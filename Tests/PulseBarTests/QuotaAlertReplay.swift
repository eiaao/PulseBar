import Foundation
import Testing
@testable import PulseBar

/// 拿额度历史的副本回放周额度提醒，走真正的 `QuotaAlerts.check`。
/// `PB_REPLAY_DB` 指向 `quota-history.sqlite` 的副本，先对副本执行 `PRAGMA journal_mode=DELETE`；只读，不碰正式的设置和通知。
@MainActor
@Test(.enabled(if: ProcessInfo.processInfo.environment["PB_REPLAY_DB"] != nil)) func replaysQuotaHistory() async throws {
    final class Log: Notifier {
        var bodies: [String] = []
        func isAllowed() async -> Bool { true }
        func requestPermission() async throws -> Bool { true }
        func send(title: String, body: String) async throws { bodies.append(body) }
    }
    struct Sample {
        let source: UUID, window: String, first: Int64, last: Int64, used: Double, resetsAt: Date?, duration: TimeInterval?
    }
    let db = try SQLiteConnection(uri: URL(filePath: ProcessInfo.processInfo.environment["PB_REPLAY_DB"]!).absoluteString + "?mode=ro", readOnly: true)
    // 窗口的种类只写在周期表的名称里。
    var labels: [String: LocalizedMessage] = [:], providers: [UUID: String] = [:]
    try db.query("SELECT source_id, window_id, window_label, provider_id FROM quota_cycles ORDER BY last_seen_at") {
        labels["\($0.string(0)!) \($0.string(1)!)"] = LocalizedMessage(encoded: $0.string(2)!)
        providers[UUID(uuidString: $0.string(0)!)!] = $0.string(3)!
    }
    var samples: [Sample] = []
    try db.query("SELECT source_id, series_id, first_at, last_at, value, resets_at, duration_s FROM quota_samples WHERE unit='percent' ORDER BY first_at") {
        samples.append(Sample(source: UUID(uuidString: $0.string(0)!)!, window: $0.string(1)!, first: Int64($0.int(2)), last: Int64($0.int(3)), used: $0.double(4),
                              resetsAt: $0.optionalInt(5).map(Date.init(milliseconds:)), duration: $0.optionalDouble(6)))
    }
    let suite = "pb-replay-\(UUID().uuidString)", defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(true, forKey: "pb.weeklyAlerts")
    let log = Log(), alerts = QuotaAlerts(defaults: defaults, notifier: log)
    var entries: [QuotaStore.Entry] = []
    alerts.entries = { entries }
    let start = try #require(samples.map(\.first).min()), end = samples.map(\.last).max()!
    let sources = Dictionary(grouping: samples, by: \.source)
    var checks = 0
    // 每 2 分钟一轮，加上每段数值的两头；一轮里各来源、各窗口一起看。
    for time in Set(stride(from: start, through: end, by: 120_000)).union(samples.flatMap { [$0.first, $0.last] }).sorted() {
        let now = Date(milliseconds: Int(time))
        entries = sources.compactMap { id, all in
            guard let providerID = providers[id], let provider = ProviderRegistry.provider(providerID) else { return nil }
            var snapshot = ProviderSnapshot(fetchedAt: now)
            snapshot.windows = all.filter { $0.first <= time && time <= $0.last }.compactMap { sample in
                labels["\(id.uuidString) \(sample.window)"].map { QuotaWindow(id: sample.window, label: $0, usedPercent: sample.used, resetsAt: sample.resetsAt, duration: sample.duration) }
            }
            return QuotaStore.Entry(source: QuotaSource(id: id, providerID: providerID, options: [:], addedAt: now), provider: provider,
                                    state: QuotaStore.SourceState(snapshot: snapshot), effectiveRefreshMinutes: 2)
        }.sorted { $0.id.uuidString < $1.id.uuidString }
        let before = log.bodies.count
        await alerts.check(now: now)
        checks += 1
        for body in log.bodies[before...] { print(replayLog(body, at: now)) }
    }
    print("REPLAY \(Date(milliseconds: Int(start)).ISO8601Format()) → \(Date(milliseconds: Int(end)).ISO8601Format())，\(checks) 轮，\(log.bodies.count) 条通知")
}

/// 合并的通知有好几行，每行都带前缀：`replay.sh` 按前缀筛。
private func replayLog(_ body: String, at now: Date) -> String {
    body.split(separator: "\n").map { "REPLAY \(now.ISO8601Format()) \($0)" }.joined(separator: "\n")
}

@Test func replayKeepsEveryLine() {
    #expect(replayLog("Claude\nCodex", at: Date(timeIntervalSince1970: 0)) == "REPLAY 1970-01-01T00:00:00Z Claude\nREPLAY 1970-01-01T00:00:00Z Codex")
}
