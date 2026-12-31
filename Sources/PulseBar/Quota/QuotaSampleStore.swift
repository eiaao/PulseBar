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
    /// 要记进历史的窗口，周期和变化点两张表都从这里取。
    var recordedWindows: [QuotaWindow] { windows.filter(\.isRecorded) }

    /// 要记录的数值。5 小时窗口变化太快，不记。
    var readings: [QuotaReading] {
        recordedWindows.filter { !QuotaHistoryStore.isShortWindow($0) }.map {
            QuotaReading(seriesID: $0.id, unit: QuotaReading.percentUnit, value: $0.usedPercent, resetsAt: $0.resetsAt, duration: $0.duration)
        } + (balanceAmounts ?? []).map {
            QuotaReading(seriesID: "balance:\($0.currency):\($0.kind.rawValue)", unit: $0.currency, value: NSDecimalNumber(decimal: $0.value).doubleValue)
        }
    }
}

/// 一段没有变化、也没有中断的时间：`firstAt` 第一次看到这个值，`lastAt` 最后一次看到。
struct QuotaSample: Equatable, Sendable {
    let seriesID: String
    let unit: String
    let firstAt: Date
    var lastAt: Date
    let value: Double
    var resetsAt: Date?
    var duration: TimeInterval?
}

/// `quota_samples` 表：只存厂商返回的原值和 UTC 时间。
/// 哪一天、每天多少都在查询时推算（见 `QuotaTrend`），换时区或改算法不用迁移。
extension QuotaSample {
    /// 合并历史时要不要读：余额只画最近的图，不用更早的。
    func isKept(at now: Date) -> Bool { unit == QuotaReading.percentUnit || lastAt >= now.addingTimeInterval(-QuotaSampleTable.lookback) }
}

/// 连接和事务归 `QuotaHistoryStore` 管，和周期表一起提交。
struct QuotaSampleTable {
    /// 图上最多看 30 天，再往前多读一个月周期，保证那时的周期是完整的。
    static let lookback: TimeInterval = 70 * 86400

    static let schema = """
    CREATE TABLE IF NOT EXISTS quota_samples (
        source_id TEXT NOT NULL, series_id TEXT NOT NULL, unit TEXT NOT NULL,
        first_at INTEGER NOT NULL, last_at INTEGER NOT NULL,
        value REAL NOT NULL, resets_at INTEGER, duration_s REAL,
        PRIMARY KEY (source_id, series_id, first_at)
    ) WITHOUT ROWID;
    """

    let db: SQLiteConnection

    /// 能并进上一行就只更新它，否则新增一行。调用前已确认 `now` 晚于上次记录。
    func record(_ readings: [QuotaReading], sourceID: UUID, at now: Date) throws {
        let now = now.storedPrecision
        // 每个币种上次记录的时间，要在写入之前读。
        let units = Set(readings.map(\.unit)).subtracting([QuotaReading.percentUnit])
        let balanceSeenAt = try Dictionary(uniqueKeysWithValues: units.compactMap { unit in try lastSeenAt(sourceID, unit: unit).map { (unit, $0) } })
        for reading in readings {
            let new = QuotaSample(seriesID: reading.seriesID, unit: reading.unit, firstAt: now, lastAt: now, value: reading.value,
                                  resetsAt: reading.resetsAt?.storedPrecision, duration: reading.duration)
            var merged: QuotaSample?
            // 值变了一定是新的一行，不用读出整段历史。
            if let last = try samples(sourceID, seriesID: reading.seriesID, limit: 1).last, last.value == new.value {
                if reading.unit == QuotaReading.percentUnit {
                    merged = QuotaTrend.merging(new, into: try samples(sourceID, seriesID: reading.seriesID, since: now.addingTimeInterval(-Self.lookback)))
                } else if last.lastAt == balanceSeenAt[reading.unit] {
                    // 上次刷新给的是另一种形式（总额或分项）时不能并，否则看不出中间换过。
                    merged = QuotaTrend.merging(new, into: [last])
                }
            }
            if let merged {
                try db.run("""
                UPDATE quota_samples SET last_at=?, resets_at=?, duration_s=? WHERE source_id=? AND series_id=? AND first_at=?
                """, [.int(merged.lastAt.milliseconds), .int(merged.resetsAt?.milliseconds), .double(merged.duration),
                      .text(sourceID.uuidString), .text(merged.seriesID), .int(merged.firstAt.milliseconds)])
            } else {
                try db.run("INSERT INTO quota_samples VALUES (?,?,?,?,?,?,?,?)", [
                    .text(sourceID.uuidString), .text(new.seriesID), .text(new.unit), .int(now.milliseconds), .int(now.milliseconds),
                    .double(new.value), .int(new.resetsAt?.milliseconds), .double(new.duration),
                ])
            }
        }
    }

    /// 每个系列的记录，从旧到新。
    func load(_ sourceID: UUID, now: Date) throws -> [String: [QuotaSample]] {
        Dictionary(grouping: try samples(sourceID, since: now.addingTimeInterval(-Self.lookback)), by: \.seriesID)
    }

    /// 几台机器合并历史用：百分比的不限时间，否则较早的周期只能取各台记录里最大的，会漏掉重置卡。它每涨一点才多一行，一年也不多。
    func loadForMerge(_ sourceID: UUID, now: Date) throws -> [QuotaSample] {
        try samples(sourceID, since: .distantPast).filter { $0.isKept(at: now) }
    }

    func delete(_ sourceID: UUID) throws {
        try db.run("DELETE FROM quota_samples WHERE source_id=?", [.text(sourceID.uuidString)])
    }

    private func lastSeenAt(_ sourceID: UUID, unit: String) throws -> Date? {
        var last: Date?
        try db.query("SELECT max(last_at) FROM quota_samples WHERE source_id=? AND unit=?", [.text(sourceID.uuidString), .text(unit)]) {
            last = $0.optionalInt(0).map(Date.init(milliseconds:))
        }
        return last
    }

    private func samples(_ sourceID: UUID, seriesID: String? = nil, since: Date = .distantPast, limit: Int = -1) throws -> [QuotaSample] {
        var rows: [QuotaSample] = []
        try db.query("""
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
}

enum QuotaSampleError: LocalizedMessageError {
    /// 系统时间被调回到上次记录之前。
    case clockBehind

    var message: LocalizedMessage { LocalizedMessage("error.quota.clockBehind") }
}

extension Date {
    /// UTC 毫秒。
    var milliseconds: Int64 { Int64((timeIntervalSince1970 * 1000).rounded()) }
    /// 去掉存不下的部分，和读回来的值才能直接比较。
    var storedPrecision: Date { Date(milliseconds: Int(milliseconds)) }
    init(milliseconds: Int) { self.init(timeIntervalSince1970: Double(milliseconds) / 1000) }
}
