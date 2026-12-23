import Foundation

/// 一次刷新读到的一个数值。
struct QuotaReading: Equatable, Sendable {
    static let percentUnit = "percent"

    /// 窗口 ID；余额为 `balance:CNY:topped_up` 等。
    let seriesID: String
    /// `percent` 或币种代码。
    let unit: String
    let value: Double
    var resetsAt: Date?
    var duration: TimeInterval?
}

extension ProviderSnapshot {
    /// 要记录的数值。5 小时窗口变化太快，不记。
    var readings: [QuotaReading] {
        windows.filter { !QuotaHistoryStore.isShortWindow($0) }.map {
            QuotaReading(seriesID: $0.id, unit: QuotaReading.percentUnit, value: $0.usedPercent, resetsAt: $0.resetsAt, duration: $0.duration)
        } + (balanceAmounts ?? []).map {
            QuotaReading(seriesID: "balance:\($0.currency):\($0.kind.rawValue)", unit: $0.currency, value: $0.value)
        }
    }
}

/// 一段没有变化的时间：`firstAt` 第一次看到这个值，`lastAt` 最后一次看到。
struct QuotaSample: Equatable, Sendable {
    let seriesID: String
    let unit: String
    let firstAt: Date
    var lastAt: Date
    let value: Double
    var resetsAt: Date?
    var duration: TimeInterval?
}

/// `quota-history.sqlite` 里的 `quota_samples` 表：只存厂商返回的原值和 UTC 时间。
/// 哪一天、每天多少都在查询时推算（见 `QuotaTrend`），换时区或改算法不用迁移。任何一步失败都抛错。
actor QuotaSampleStore {
    /// 图上最多看 30 天，再往前多读一个月周期，保证那时的周期是完整的。
    static let lookback: TimeInterval = 70 * 86400

    private let url: URL
    private var opened: SQLiteConnection?

    init(databaseURL: URL) { url = databaseURL }

    /// 值没变且仍是同一周期，只更新最后看到的时间；否则新增一行。
    func record(_ readings: [QuotaReading], sourceID: UUID, at now: Date) throws {
        guard !readings.isEmpty else { return }
        let db = try connection()
        try db.transaction("BEGIN IMMEDIATE") {
            for reading in readings {
                let isPercent = reading.unit == QuotaReading.percentUnit
                let rows = try isPercent
                    ? samples(sourceID, seriesID: reading.seriesID, since: now.addingTimeInterval(-Self.lookback))
                    : samples(sourceID, seriesID: reading.seriesID, limit: 1)
                if let last = rows.last {
                    if now.timeIntervalSince(last.lastAt) < -300 { throw QuotaSampleError.clockBehind }
                    if now <= last.lastAt { continue } // 校时造成的小幅回拨，下次刷新再记
                    let isSameCycle = !isPercent || QuotaTrend.replay(rows).last!.progress
                        .contains(used: reading.value, resetsAt: reading.resetsAt, duration: reading.duration, now: now)
                    if last.value == reading.value, isSameCycle {
                        try db.run("""
                        UPDATE quota_samples SET last_at=?, resets_at=COALESCE(?, resets_at), duration_s=COALESCE(?, duration_s)
                        WHERE source_id=? AND series_id=? AND first_at=?
                        """, [.int(now.milliseconds), .int(reading.resetsAt?.milliseconds), .double(reading.duration),
                              .text(sourceID.uuidString), .text(reading.seriesID), .int(last.firstAt.milliseconds)])
                        continue
                    }
                }
                try db.run("INSERT INTO quota_samples VALUES (?,?,?,?,?,?,?,?)", [
                    .text(sourceID.uuidString), .text(reading.seriesID), .text(reading.unit), .int(now.milliseconds), .int(now.milliseconds),
                    .double(reading.value), .int(reading.resetsAt?.milliseconds), .double(reading.duration),
                ])
            }
        }
    }

    /// 每个系列的记录，从旧到新。
    func load(_ sourceID: UUID, now: Date) throws -> [String: [QuotaSample]] {
        Dictionary(grouping: try samples(sourceID, since: now.addingTimeInterval(-Self.lookback)), by: \.seriesID)
    }

    func delete(_ sourceID: UUID) throws {
        try connection().run("DELETE FROM quota_samples WHERE source_id=?", [.text(sourceID.uuidString)])
    }

    private func samples(_ sourceID: UUID, seriesID: String? = nil, since: Date = .distantPast, limit: Int = -1) throws -> [QuotaSample] {
        var rows: [QuotaSample] = []
        try connection().query("""
        SELECT series_id, unit, first_at, last_at, value, resets_at, duration_s FROM quota_samples
        WHERE source_id=?1 AND (?2 IS NULL OR series_id=?2) AND last_at>=?3 ORDER BY first_at DESC LIMIT ?4
        """, [.text(sourceID.uuidString), .text(seriesID), .int(since.milliseconds), .int(Int64(limit))]) { row in
            rows.append(QuotaSample(
                seriesID: row.string(0)!, unit: row.string(1)!, firstAt: Date(milliseconds: row.int(2)), lastAt: Date(milliseconds: row.int(3)),
                value: row.double(4), resetsAt: row.optionalInt(5).map(Date.init(milliseconds:)), duration: row.optionalDouble(6)
            ))
        }
        return rows.reversed()
    }

    /// 第一次用到时才打开；打开失败下次再试。
    private func connection() throws -> SQLiteConnection {
        if let opened { return opened }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let db = try SQLiteConnection(uri: url.absoluteString, readOnly: false)
        try db.execute("""
        PRAGMA journal_mode=WAL;
        PRAGMA synchronous=NORMAL;
        CREATE TABLE IF NOT EXISTS quota_samples (
            source_id TEXT NOT NULL, series_id TEXT NOT NULL, unit TEXT NOT NULL,
            first_at INTEGER NOT NULL, last_at INTEGER NOT NULL,
            value REAL NOT NULL, resets_at INTEGER, duration_s REAL,
            PRIMARY KEY (source_id, series_id, first_at)
        ) WITHOUT ROWID;
        """)
        opened = db
        return db
    }
}

enum QuotaSampleError: LocalizedMessageError {
    /// 系统时间被调回到上次记录之前。
    case clockBehind

    var message: LocalizedMessage { LocalizedMessage("error.quota.clockBehind") }
}

extension Date {
    /// UTC 毫秒。
    var milliseconds: Int64 { Int64((timeIntervalSince1970 * 1000).rounded()) }
    init(milliseconds: Int) { self.init(timeIntervalSince1970: Double(milliseconds) / 1000) }
}
