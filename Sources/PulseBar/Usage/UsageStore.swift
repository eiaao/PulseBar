import Foundation

/// `usage.sqlite`：每份日志各存各的结果，查询时按请求 ID 去重。设计见 docs/local-usage.md。
final class UsageStore {
    static var defaultURL: URL {
        QuotaPaths.support.appending(path: "usage.sqlite")
    }

    private let db: SQLiteConnection

    init(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        db = try SQLiteConnection(uri: url.absoluteString, readOnly: false)
        try db.execute("""
        PRAGMA journal_mode=WAL;
        PRAGMA synchronous=NORMAL;
        CREATE TABLE IF NOT EXISTS usage_events (
            source TEXT NOT NULL, log_id TEXT NOT NULL, event_id TEXT NOT NULL,
            ts INTEGER NOT NULL,
            session_id TEXT NOT NULL, project TEXT, model TEXT, service_tier TEXT,
            input INTEGER NOT NULL, output INTEGER NOT NULL, reasoning INTEGER,
            cache_read INTEGER NOT NULL, cache_write_5m INTEGER NOT NULL, cache_write_1h INTEGER NOT NULL,
            PRIMARY KEY (source, log_id, event_id)
        ) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS usage_events_ts ON usage_events(ts);
        CREATE TABLE IF NOT EXISTS scan_logs (
            source TEXT NOT NULL, log_id TEXT NOT NULL, path TEXT NOT NULL,
            signature TEXT, offset INTEGER NOT NULL, tail_hash TEXT, resume_state TEXT,
            bad_lines INTEGER NOT NULL, parser_version INTEGER NOT NULL, last_error TEXT,
            PRIMARY KEY (source, log_id)
        ) WITHOUT ROWID;
        """)
    }

    // MARK: - 写入

    /// 用量和进度在同一个事务里提交。
    func commit(_ result: LogReadResult, for log: UsageLog) throws {
        try db.transaction("BEGIN IMMEDIATE") {
            let key: [SQLiteConnection.Value] = [.text(log.source.id), .text(log.id)]
            if result.replacesAll { try db.run("DELETE FROM usage_events WHERE source=? AND log_id=?", key) }
            for e in result.events {
                // 同一份日志里同一请求有多行：用量以最后一行为准，时间以第一行为准。
                try db.run("""
                INSERT INTO usage_events VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                ON CONFLICT DO UPDATE SET session_id=excluded.session_id, project=excluded.project, model=excluded.model,
                    service_tier=excluded.service_tier, input=excluded.input, output=excluded.output, reasoning=excluded.reasoning,
                    cache_read=excluded.cache_read, cache_write_5m=excluded.cache_write_5m, cache_write_1h=excluded.cache_write_1h
                """, key + [
                    .text(e.id), .int(e.ts), .text(e.sessionID), .text(e.project), .text(e.model), .text(e.serviceTier),
                    .int(Int64(e.input)), .int(Int64(e.output)), .int(e.reasoning.map(Int64.init)),
                    .int(Int64(e.cacheRead)), .int(Int64(e.cacheWrite5m)), .int(Int64(e.cacheWrite1h)),
                ])
            }
            let p = result.progress
            try db.run("INSERT OR REPLACE INTO scan_logs VALUES (?,?,?,?,?,?,?,?,?,NULL)", key + [
                .text(p.path), .text(p.signature?.encoded), .int(p.offset), .text(p.tailHash), .text(p.resumeState),
                .int(Int64(p.badLines)), .int(Int64(p.parserVersion)),
            ])
        }
    }

    /// 只记错误，上次成功的进度和用量都不动。
    func recordFailure(_ message: LocalizedMessage, for log: UsageLog) throws {
        try db.run("""
        INSERT INTO scan_logs VALUES (?,?,?,NULL,0,NULL,NULL,0,?,?)
        ON CONFLICT DO UPDATE SET last_error=excluded.last_error
        """, [.text(log.source.id), .text(log.id), .text(log.path), .int(Int64(log.source.parserVersion)), .text(message.encoded)])
    }

    /// 用户移除来源时，连同它的统计一起删。
    func delete(sourceID: String) throws {
        try db.transaction("BEGIN IMMEDIATE") {
            try db.run("DELETE FROM usage_events WHERE source=?", [.text(sourceID)])
            try db.run("DELETE FROM scan_logs WHERE source=?", [.text(sourceID)])
        }
    }

    // MARK: - 查询

    struct LogState {
        var progress: LogProgress
        var failed: Bool
    }

    func logStates(_ source: UsageSource) throws -> [String: LogState] {
        var states: [String: LogState] = [:]
        try db.query("""
        SELECT log_id, path, signature, offset, tail_hash, resume_state, bad_lines, parser_version, last_error IS NOT NULL
        FROM scan_logs WHERE source=?
        """, [.text(source.id)]) { row in
            states[row.string(0)!] = LogState(
                progress: LogProgress(
                    path: row.string(1)!, signature: row.string(2).flatMap(FileSignature.init(encoded:)),
                    offset: Int64(row.int(3)), tailHash: row.string(4), resumeState: row.string(5),
                    badLines: row.int(6), parserVersion: row.int(7)
                ),
                failed: row.int(8) != 0
            )
        }
        return states
    }

    /// 去重后的请求：同一请求取 token 最多的一份，相同时按日志名取第一份。
    func forEachEvent(since ts: Int64, until end: Int64 = .max, _ body: (String, UsageEvent) -> Void) throws {
        try db.query("""
        SELECT source, event_id, ts, session_id, project, model, service_tier,
               input, output, reasoning, cache_read, cache_write_5m, cache_write_1h
        FROM (SELECT *, row_number() OVER (
                  PARTITION BY source, event_id
                  ORDER BY input + output + cache_read + cache_write_5m + cache_write_1h DESC, log_id) AS pick
              FROM usage_events WHERE ts >= ? AND ts < ?)
        WHERE pick = 1
        """, [.int(ts), .int(end)]) { row in
            body(row.string(0)!, UsageEvent(
                id: row.string(1)!, ts: Int64(row.int(2)), sessionID: row.string(3)!, project: row.string(4),
                model: row.string(5), serviceTier: row.string(6),
                input: row.int(7), output: row.int(8), reasoning: row.optionalInt(9),
                cacheRead: row.int(10), cacheWrite5m: row.int(11), cacheWrite1h: row.int(12)
            ))
        }
    }

    /// 一段时间内、模型符合条件的用量；`range` 是 UTC 毫秒。
    struct Span: Sendable {
        let range: Range<Int64>
        let includes: @Sendable (String?) -> Bool
    }

    /// 各时间段的合计，顺序和 `spans` 一致；各段可以重叠。
    func totals(of spans: [Span], sources: Set<String>) throws -> [UsageTotals] {
        var result = spans.map { _ in UsageTotals() }
        guard let start = spans.map(\.range.lowerBound).min(), let end = spans.map(\.range.upperBound).max() else { return result }
        var pricer = UsagePricer()
        try forEachEvent(since: start, until: end) { source, event in
            guard sources.contains(source) else { return }
            for (index, span) in spans.enumerated() where span.range.contains(event.ts) && span.includes(event.model) {
                result[index] += pricer.totals(of: event)
            }
        }
        return result
    }

    struct SourceStatus: Equatable, Sendable {
        var logs = 0
        var badLines = 0
        var failures = 0
        var lastError: LocalizedMessage?
        var latestEvent: Date?
    }

    func status() throws -> [String: SourceStatus] {
        var result: [String: SourceStatus] = [:]
        try db.query("SELECT source, count(*), sum(bad_lines), count(last_error), max(last_error) FROM scan_logs GROUP BY source") { row in
            result[row.string(0)!] = SourceStatus(
                logs: row.int(1), badLines: row.int(2), failures: row.int(3), lastError: row.string(4).map(LocalizedMessage.init(encoded:))
            )
        }
        try db.query("SELECT source, max(ts) FROM usage_events GROUP BY source") { row in
            result[row.string(0)!]?.latestEvent = Date(timeIntervalSince1970: Double(row.int(1)) / 1000)
        }
        return result
    }
}
