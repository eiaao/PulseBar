import Foundation
import SQLite3

// MARK: - 数据模型

/// 一个额度窗口在一个自然重置周期内的累计消耗记录。
struct QuotaCycleRecord: Equatable, Identifiable, Sendable {
    let id: Int64
    let sourceID: UUID
    let providerID: String
    let windowID: String
    var windowLabel: LocalizedMessage
    var duration: TimeInterval?
    var cycleStartAt: Date?
    var cycleResetAt: Date?
    let firstSeenAt: Date
    var lastSeenAt: Date
    /// 最近一次刷新看到的窗口 `usedPercent`。
    var lastUsedPercent: Double
    /// 当前分段（上次重置卡清零之后）出现过的最高 `usedPercent`。
    var segmentPeakPercent: Double
    /// 同周期内因使用重置卡清零而锁定的历史分段消耗之和。
    var baseUsedPercent: Double
    /// 本周期累计真实总消耗（`= baseUsedPercent + segmentPeakPercent`，用过重置卡时可超过 100）。
    var totalUsedPercent: Double
    /// 周期内单次观测到的最高水位（看单轮是否触顶）。
    var peakUsedPercent: Double
    /// 本周期内检测到重置卡清零的次数。
    var resetCardUses: Int
    var sampleCount: Int
    /// `true` 表示已跨过重置时间封账归档；`false` 表示当前正在进行中的周期。
    var isClosed: Bool
    /// `true` 表示封账前距 `cycleResetAt` 超过 36 小时未再刷新（例如长假关机），算完整周均值时排除。
    var isIncompleteTail: Bool

    /// 起止时间；厂商没给时用第一次和最后一次看到的时间。
    var startAt: Date { cycleStartAt ?? firstSeenAt }
    var endAt: Date { cycleResetAt ?? lastSeenAt }

    /// 结合当前时间推算本周期已经走过的进度比例（0...1），用于首周尚未封账时估算整周消耗。
    func elapsedFraction(now: Date) -> Double? {
        guard let duration, duration > 0, let reset = cycleResetAt else { return nil }
        let remaining = reset.timeIntervalSince(now)
        let elapsed = duration - max(0, remaining)
        guard elapsed > 0 else { return nil }
        return min(1.0, max(0.0, elapsed / duration))
    }
}

/// 一个 5 小时窗口最近的使用记录。不同额度池各有一份，不混在一起算。
struct ShortWindowHistory: Equatable, Identifiable, Sendable {
    let windowID: String
    let windowLabel: LocalizedMessage
    /// 最近若干轮，从旧到新；没用过的时段不算一轮。
    let rounds: [QuotaCycleRecord]
    /// 近 7 天的轮，从旧到新；以下几项都只看它。
    let recent: [QuotaCycleRecord]
    /// 只算已结束的轮；还没有时为 nil。
    let averageUsedPercent: Double?
    let maxedOutCount: Int

    var id: String { windowID }
    var recentCount: Int { recent.count }
}

/// 单个长周期窗口（如「每周」「Opus 周」「本月总额」）的历史汇总，直接供详情页渲染。
struct QuotaWindowHistorySummary: Equatable, Identifiable, Sendable {
    let windowID: String
    let windowLabel: LocalizedMessage
    let duration: TimeInterval?
    /// 按时间正序（旧 → 新）排列的最近若干个周期，最后一项通常是当前进行中周期。
    let cycles: [QuotaCycleRecord]
    /// 全部已封账的完整周期数量（不仅限于图上展示的最近 8 期）。
    let completedCount: Int
    /// 已封账完整周期的平均消耗百分比；还没有已封账完整周期时为 nil。
    let averageUsedPercent: Double?
    /// 首周尚未产生任何封账记录时，按当前已过时间比例折算的预计整期消耗（至少走过 6 小时才估算）。
    let projectedCurrentPercent: Double?
    /// 历史单期最高累计消耗记录。
    let peakCycle: QuotaCycleRecord?
    /// 当前进行中的周期。
    let currentCycle: QuotaCycleRecord?

    var id: String { windowID }

    var isMonthly: Bool {
        if let duration, duration >= 24 * 86400 { return true }
        return windowID.contains("month")
    }

}

// MARK: - 周期和重置卡的判断

/// 一个周期的累计。周期和重置卡怎么判断只写在这里，`quota_cycles` 和每日变化共用。
struct QuotaCycleProgress: Equatable, Sendable {
    /// 判定同周期内「使用了重置卡」的最小回落幅度（百分比）。
    static let resetCardDropThreshold: Double = 10.0

    let firstSeenAt: Date
    private(set) var resetsAt: Date?
    private(set) var duration: TimeInterval?
    private(set) var lastUsed: Double
    /// 当前分段（上次重置卡清零之后）的最高值；小幅回落是厂商抖动，不影响它。
    private(set) var segmentPeak: Double
    /// 用重置卡清零前各分段的消耗之和。
    private(set) var base = 0.0
    private(set) var resetCardUses = 0

    var total: Double { base + segmentPeak }

    init(used: Double, resetsAt: Date?, duration: TimeInterval?, at now: Date) {
        firstSeenAt = now
        self.resetsAt = resetsAt
        self.duration = duration
        lastUsed = used
        segmentPeak = used
    }

    init(_ record: QuotaCycleRecord) {
        firstSeenAt = record.firstSeenAt
        resetsAt = record.cycleResetAt
        duration = record.duration
        lastUsed = record.lastUsedPercent
        segmentPeak = record.segmentPeakPercent
        base = record.baseUsedPercent
        resetCardUses = record.resetCardUses
    }

    /// 加入同一周期的新读数。
    mutating func add(used: Double, resetsAt: Date?, duration: TimeInterval?) {
        if lastUsed - used >= Self.resetCardDropThreshold {
            base += max(segmentPeak, lastUsed)
            segmentPeak = used
            resetCardUses += 1
        } else {
            segmentPeak = max(segmentPeak, used)
        }
        lastUsed = used
        self.resetsAt = resetsAt ?? self.resetsAt
        self.duration = duration ?? self.duration
    }

    /// 新读数是否仍属于这个周期。
    func contains(used: Double, resetsAt incomingReset: Date?, duration incomingDuration: TimeInterval?, now: Date) -> Bool {
        let duration = incomingDuration ?? duration
        let tolerance = Self.anchorTolerance(for: duration)

        if let oldReset = resetsAt, let newReset = incomingReset {
            return Self.isSameCycle(oldReset, newReset, duration: duration, now: now)
        }

        // 新返回暂时没带 resetsAt，但旧记录有：只要当前时间还没越过旧重置点（留 2 分钟缓冲），仍在同一周期
        if let oldReset = resetsAt, incomingReset == nil {
            // 到点前后用量掉下来是正常重置，不是用了重置卡。
            if now > oldReset.addingTimeInterval(-120), lastUsed - used >= Self.resetCardDropThreshold { return false }
            return now < oldReset.addingTimeInterval(120)
        }

        // 旧记录没带 resetsAt，新返回补上了：若推算的周期起点不晚于首次观测时间太多，视为同一周期补全锚点
        if resetsAt == nil, let newReset = incomingReset {
            if let duration, duration > 0 {
                let impliedStart = newReset.addingTimeInterval(-duration)
                return firstSeenAt >= impliedStart.addingTimeInterval(-tolerance)
            }
            return newReset > firstSeenAt
        }

        // 两边都没有 resetsAt（如部分无重置时间的套餐）：按窗口时长或用量骤降判断
        if let duration, duration > 0, now.timeIntervalSince(firstSeenAt) >= duration {
            return false
        }
        if lastUsed - used >= Self.resetCardDropThreshold,
           now.timeIntervalSince(firstSeenAt) >= 24 * 3600 {
            return false
        }
        return true
    }

    /// 同一个窗口两次给出的重置时间，说的是不是同一个周期。周额度提醒也用它。
    static func isSameCycle(_ old: Date, _ new: Date, duration: TimeInterval?, now: Date) -> Bool {
        let delta = new.timeIntervalSince(old), tolerance = anchorTolerance(for: duration)
        if abs(delta) <= tolerance { return true }
        // 明显往后推了：进入下一周、下一轮
        if delta > tolerance { return false }
        // 明显更早（极少见：如换了套餐或重置点提前）：若旧重置点已过则换新周期，否则视为同周期修正
        return now < new && abs(delta) < (duration ?? 7 * 86400) * 0.5
    }

    static func anchorTolerance(for duration: TimeInterval?) -> TimeInterval {
        guard let duration, duration > 0 else { return 6 * 3600 }
        if duration <= 12 * 3600 { return 20 * 60 }      // 5h 窗口：±20 分钟容差
        if duration <= 36 * 3600 { return 2 * 3600 }     // 日窗口：±2 小时容差
        return 6 * 3600                                  // 周/月窗口：±6 小时容差（覆盖夏令时与秒级抖动）
    }
}

// MARK: - SQLite 存储实现

/// `quota-history.sqlite`：周期累计（`quota_cycles`）和原始变化点（`quota_samples`）。
/// 一次刷新在同一个事务里写两张表，要么都写上，要么都不写；写入失败一律抛错。
/// 所有读写串行化在独立队列内执行，不阻塞主线程 UI。
final class QuotaHistoryStore: @unchecked Sendable {
    /// 长周期窗口封账时，若最后一次观测距重置点超过该时长且未用满，标为尾部缺失。
    static let incompleteTailThreshold: TimeInterval = 36 * 3600
    /// 每个长周期窗口最多保留的已封账历史期数（52 周 ≈ 1 年）。
    static let maxClosedLongCycles = 52
    /// 每个短期（5h）窗口最多保留的活跃会话数。
    static let maxClosedShortCycles = 180
    /// 5 小时图上最多画几轮。
    static let shortChartLimit = 20

    private let dbURL: URL
    private let busyTimeout: Int32
    private let queue = DispatchQueue(label: "com.local.pulsebar.quota-history", qos: .utility)
    private var opened: SQLiteConnection?
    /// 只给下面的查询用；没打开时查询结果为空。
    private var db: OpaquePointer? { opened?.db }

    init(databaseURL: URL? = nil, busyTimeout: Int32 = 5000) {
        self.dbURL = databaseURL ?? QuotaPaths.support.appendingPathComponent("quota-history.sqlite")
        self.busyTimeout = busyTimeout
        queue.sync {
            do {
                _ = try connection()
            } catch {
                NSLog("PulseBar: cannot open quota-history.sqlite: \(error)") // 写入时会再试，再失败就显示在卡片上
            }
        }
    }

    // MARK: - 写入（每次刷新或添加快照时调用）

    func record(sourceID: UUID, providerID: String, snapshot: ProviderSnapshot, at now: Date) async throws {
        try await perform { try $0.recordSync(sourceID: sourceID, providerID: providerID, snapshot: snapshot, now: now) }
    }

    /// 同步写入，供测试写完立刻查询。
    func recordImmediately(sourceID: UUID, providerID: String, snapshot: ProviderSnapshot, now: Date) throws {
        try queue.sync { try recordSync(sourceID: sourceID, providerID: providerID, snapshot: snapshot, now: now) }
    }

    /// 启动时：如果某个已有来源在缓存里有快照、但历史库还没有任何记录，用缓存快照做一次初始种子。
    func seedIfEmpty(sourceID: UUID, providerID: String, snapshot: ProviderSnapshot) {
        queue.async { [weak self] in
            guard let self, self.countRows(for: sourceID) == 0 else { return }
            do {
                try self.recordSync(sourceID: sourceID, providerID: providerID, snapshot: snapshot, now: snapshot.fetchedAt)
            } catch {
                NSLog("PulseBar: cannot seed the quota history: \(error)") // 种子只是锦上添花，下次刷新会正常记录并报告错误
            }
        }
    }

    func removeSource(_ sourceID: UUID) async throws {
        try await perform { store in
            let db = try store.connection()
            try db.transaction("BEGIN IMMEDIATE") {
                try db.run("DELETE FROM quota_cycles WHERE source_id=?", [.text(sourceID.uuidString)])
                try QuotaSampleTable(db: db).delete(sourceID)
            }
        }
    }

    /// 近期的原始变化点，按系列分组，从旧到新。
    func samples(_ sourceID: UUID, now: Date) async throws -> [String: [QuotaSample]] {
        try await perform { try QuotaSampleTable(db: $0.connection()).load(sourceID, now: now) }
    }

    func perform<T: Sendable>(_ body: @escaping @Sendable (QuotaHistoryStore) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try body(self) }) }
        }
    }

    // MARK: - 查询（供详情页展示）

    func loadOverview(
        for sourceID: UUID,
        currentWindows: [QuotaWindow],
        chartLimit: Int = 8,
        now: Date = Date()
    ) -> (summaries: [QuotaWindowHistorySummary], short: [ShortWindowHistory]) {
        queue.sync {
            buildOverviewSync(for: sourceID, currentWindows: currentWindows, chartLimit: chartLimit, now: now)
        }
    }

    func records(sourceID: UUID, windowID: String, limit: Int = 52) -> [QuotaCycleRecord] {
        queue.sync {
            fetchRecords(sourceID: sourceID.uuidString, windowID: windowID, limit: limit)
        }
    }

    // MARK: - 核心周期演进逻辑

    private func recordSync(sourceID: UUID, providerID: String, snapshot: ProviderSnapshot, now: Date) throws {
        let db = try connection(), windows = snapshot.recordedWindows, readings = snapshot.readings
        guard !windows.isEmpty || !readings.isEmpty else { return }
        try db.transaction("BEGIN IMMEDIATE") {
            // 整次刷新一起判断收不收：只有一张表拒绝乱序的话，两边会永远对不上。
            if let last = try lastRecordedAt(sourceID, db: db) {
                if now.timeIntervalSince(last) < -300 { throw QuotaSampleError.clockBehind }
                if now.milliseconds <= last.milliseconds { return } // 校时造成的小幅回拨，下次刷新再记
            }
            for window in windows {
                try recordWindowSync(sourceID: sourceID, providerID: providerID, window: window, now: now, db: db)
            }
            try QuotaSampleTable(db: db).record(readings, sourceID: sourceID, at: now)
        }
    }

    /// 这个来源上一次记下的刷新时间，两张表取较晚的。
    private func lastRecordedAt(_ sourceID: UUID, db: SQLiteConnection) throws -> Date? {
        var last: Date?
        try db.query("""
        SELECT max(at) FROM (SELECT max(last_seen_at) AS at FROM quota_cycles WHERE source_id=?1
                             UNION ALL SELECT max(last_at) / 1000.0 FROM quota_samples WHERE source_id=?1)
        """, [.text(sourceID.uuidString)]) { last = $0.optionalDouble(0).map(Date.init(timeIntervalSince1970:)) }
        return last
    }

    private func recordWindowSync(sourceID: UUID, providerID: String, window: QuotaWindow, now: Date, db: SQLiteConnection) throws {
        let sourceKey = sourceID.uuidString
        let used = max(0, window.usedPercent)
        let shortWindow = Self.isShortWindow(window)

        guard let active = try fetchActiveRecord(sourceID: sourceKey, windowID: window.id, db: db) else {
            // 短期（5h）窗口空闲为 0% 时不落库，避免睡眠期间产生大量无意义的 0% 空行；长周期（周/月）即使 0% 也立即建档。
            if shortWindow && used < 0.5 { return }
            try insertActiveRecord(sourceID: sourceKey, providerID: providerID, window: window, used: used, now: now, db: db)
            return
        }

        if QuotaCycleProgress(active).contains(used: window.usedPercent, resetsAt: window.resetsAt, duration: window.duration, now: now) {
            try updateActiveRecord(active, incoming: window, used: used, now: now, db: db)
        } else {
            // 跨入新周期：先把上一周期封账（短期窗口若全程几乎为 0 则清理），再开启新周期
            if shortWindow && active.totalUsedPercent < 0.5 {
                try db.run("DELETE FROM quota_cycles WHERE id=?", [.int(active.id)])
            } else {
                try closeRecord(active, shortWindow: shortWindow, db: db)
                try pruneClosedRecords(
                    sourceID: sourceKey, windowID: window.id,
                    keep: shortWindow ? Self.maxClosedShortCycles : Self.maxClosedLongCycles, db: db
                )
            }
            if !(shortWindow && used < 0.5) {
                try insertActiveRecord(sourceID: sourceKey, providerID: providerID, window: window, used: used, now: now, db: db)
            }
        }
    }

    static func isShortWindow(_ window: QuotaWindow) -> Bool { isShortWindow(id: window.id, duration: window.duration) }

    static func isShortWindow(id: String, duration: TimeInterval?) -> Bool {
        if let duration, duration > 0, duration <= 24 * 3600 { return true }
        return id == "5h" || id.hasSuffix("-5h")
    }

    private func updateActiveRecord(_ active: QuotaCycleRecord, incoming: QuotaWindow, used: Double, now: Date, db: SQLiteConnection) throws {
        var progress = QuotaCycleProgress(active)
        progress.add(used: used, resetsAt: incoming.resetsAt, duration: incoming.duration)
        let peak = max(active.peakUsedPercent, used)
        let startAt: Date? = {
            if let resetAt = progress.resetsAt, let duration = progress.duration, duration > 0 {
                return resetAt.addingTimeInterval(-duration)
            }
            return active.cycleStartAt
        }()

        try db.run("""
        UPDATE quota_cycles
        SET window_label=?, duration_sec=?, cycle_start_at=?, cycle_reset_at=?, last_seen_at=?, last_used_pct=?, segment_peak_pct=?,
            base_used_pct=?, total_used_pct=?, peak_used_pct=?, reset_card_uses=?, sample_count=sample_count + 1
        WHERE id=?
        """, [
            .text(incoming.label.encoded), .double(progress.duration), .double(startAt?.timeIntervalSince1970),
            .double(progress.resetsAt?.timeIntervalSince1970), .double(now.timeIntervalSince1970), .double(used), .double(progress.segmentPeak),
            .double(progress.base), .double(progress.total), .double(peak), .int(Int64(progress.resetCardUses)), .int(active.id),
        ])
    }

    private func insertActiveRecord(sourceID: String, providerID: String, window: QuotaWindow, used: Double, now: Date, db: SQLiteConnection) throws {
        let startAt: Date? = {
            if let reset = window.resetsAt, let d = window.duration, d > 0 {
                return reset.addingTimeInterval(-d)
            }
            return nil
        }()
        try db.run("""
        INSERT INTO quota_cycles (
            source_id, provider_id, window_id, window_label, duration_sec,
            cycle_start_at, cycle_reset_at, first_seen_at, last_seen_at,
            last_used_pct, segment_peak_pct, base_used_pct, total_used_pct, peak_used_pct,
            reset_card_uses, sample_count, is_closed, is_incomplete_tail
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, ?, ?, 0, 1, 0, 0)
        """, [
            .text(sourceID), .text(providerID), .text(window.id), .text(window.label.encoded), .double(window.duration),
            .double(startAt?.timeIntervalSince1970), .double(window.resetsAt?.timeIntervalSince1970),
            .double(now.timeIntervalSince1970), .double(now.timeIntervalSince1970), .double(used), .double(used), .double(used), .double(used),
        ])
    }

    private func closeRecord(_ active: QuotaCycleRecord, shortWindow: Bool, db: SQLiteConnection) throws {
        let incompleteTail: Bool = {
            guard !shortWindow, active.totalUsedPercent < 99, let reset = active.cycleResetAt else { return false }
            return reset.timeIntervalSince(active.lastSeenAt) > Self.incompleteTailThreshold
        }()
        try db.run("UPDATE quota_cycles SET is_closed=1, is_incomplete_tail=? WHERE id=?", [.int(incompleteTail ? 1 : 0), .int(active.id)])
    }

    private func pruneClosedRecords(sourceID: String, windowID: String, keep: Int, db: SQLiteConnection) throws {
        try db.run("""
        DELETE FROM quota_cycles
        WHERE source_id = ?1 AND window_id = ?2 AND is_closed = 1
          AND id NOT IN (
              SELECT id FROM quota_cycles
              WHERE source_id = ?1 AND window_id = ?2 AND is_closed = 1
              ORDER BY COALESCE(cycle_reset_at, last_seen_at) DESC, id DESC
              LIMIT ?3
          )
        """, [.text(sourceID), .text(windowID), .int(Int64(keep))])
    }

    // MARK: - 汇总构建

    private func buildOverviewSync(
        for sourceID: UUID,
        currentWindows: [QuotaWindow],
        chartLimit: Int,
        now: Date
    ) -> (summaries: [QuotaWindowHistorySummary], short: [ShortWindowHistory]) {
        let sourceKey = sourceID.uuidString
        return Self.overview(windowIDs: distinctWindows(for: sourceKey), currentWindows: currentWindows, chartLimit: chartLimit, now: now) {
            fetchRecords(sourceID: sourceKey, windowID: $0, limit: Self.maxClosedLongCycles + 2)
        }
    }

    typealias Overview = (summaries: [QuotaWindowHistorySummary], short: [ShortWindowHistory])

    /// `records` 给出一个窗口的各期：进行中的在最前，其余从新到旧。
    static func overview(
        windowIDs: [String], currentWindows: [QuotaWindow], chartLimit: Int = 8, now: Date, records: (String) -> [QuotaCycleRecord]
    ) -> Overview {
        // 按当前快照的窗口顺序排在最前，数据库里历史遗留窗口补在后面
        var orderedWindowIDs: [String] = []
        for w in currentWindows where !orderedWindowIDs.contains(w.id) {
            orderedWindowIDs.append(w.id)
        }
        for wID in windowIDs where !orderedWindowIDs.contains(wID) {
            orderedWindowIDs.append(wID)
        }

        var summaries: [QuotaWindowHistorySummary] = []
        var short: [ShortWindowHistory] = []
        for wID in orderedWindowIDs {
            let records = records(wID)
            guard let latest = records.first else { continue }
            if currentWindows.first(where: { $0.id == wID }).map(Self.isShortWindow) ?? Self.isShortWindow(id: wID, duration: latest.duration) {
                short.append(makeShortHistory(windowID: wID, recordsDesc: records, now: now))
            } else {
                summaries.append(makeSummary(windowID: wID, recordsDesc: records, chartLimit: chartLimit, now: now))
            }
        }
        return (summaries, short)
    }

    private static func makeShortHistory(windowID: String, recordsDesc: [QuotaCycleRecord], now: Date) -> ShortWindowHistory {
        // 7 天最多 34 轮，读取的条数够用。
        let recent = recordsDesc.filter { ($0.cycleResetAt ?? $0.lastSeenAt) > now.addingTimeInterval(-7 * 86400) }
        let closed = recent.filter(\.isClosed)
        return ShortWindowHistory(
            windowID: windowID,
            windowLabel: recordsDesc[0].windowLabel,
            rounds: recordsDesc.prefix(Self.shortChartLimit).reversed(),
            recent: recent.reversed(),
            averageUsedPercent: closed.isEmpty ? nil : closed.map(\.totalUsedPercent).reduce(0, +) / Double(closed.count),
            maxedOutCount: recent.filter { $0.peakUsedPercent >= 99.5 }.count
        )
    }

    private static func makeSummary(
        windowID: String,
        recordsDesc: [QuotaCycleRecord],
        chartLimit: Int,
        now: Date
    ) -> QuotaWindowHistorySummary {
        let latest = recordsDesc[0]
        let closedAll = recordsDesc.filter(\.isClosed)
        let closedComplete = closedAll.filter { !$0.isIncompleteTail }
        let avgPool = closedComplete.isEmpty ? closedAll : closedComplete
        let average: Double? = avgPool.isEmpty
            ? nil
            : avgPool.map(\.totalUsedPercent).reduce(0, +) / Double(avgPool.count)

        let current = recordsDesc.first { !$0.isClosed }
        let projected: Double? = {
            guard average == nil, let current, let fraction = current.elapsedFraction(now: now) else { return nil }
            let duration = current.duration ?? 7 * 86400
            // 至少走过 6 小时（或周期的 5%）才给出折算预估，避免刚重置头几分钟放大噪声
            guard duration * fraction >= 6 * 3600 || fraction >= 0.05 else { return nil }
            return current.totalUsedPercent / fraction
        }()

        let peak = recordsDesc.max { $0.totalUsedPercent < $1.totalUsedPercent }
        let chartCycles = Array(recordsDesc.prefix(max(1, chartLimit)).reversed())

        return QuotaWindowHistorySummary(
            windowID: windowID,
            windowLabel: latest.windowLabel,
            duration: latest.duration,
            cycles: chartCycles,
            completedCount: avgPool.count,
            averageUsedPercent: average,
            projectedCurrentPercent: projected,
            peakCycle: peak,
            currentCycle: current
        )
    }

    // MARK: - SQLite 底层查询与初始化

    /// 打开失败时下次用到再试。
    func connection() throws -> SQLiteConnection {
        if let opened { return opened }
        try FileManager.default.createDirectory(at: dbURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let db = try SQLiteConnection(uri: dbURL.absoluteString, readOnly: false, busyTimeout: busyTimeout)
        try db.execute("""
        PRAGMA journal_mode = WAL;
        PRAGMA synchronous = NORMAL;
        CREATE TABLE IF NOT EXISTS quota_cycles (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            source_id TEXT NOT NULL,
            provider_id TEXT NOT NULL,
            window_id TEXT NOT NULL,
            window_label TEXT NOT NULL,
            duration_sec REAL,
            cycle_start_at REAL,
            cycle_reset_at REAL,
            first_seen_at REAL NOT NULL,
            last_seen_at REAL NOT NULL,
            last_used_pct REAL NOT NULL,
            segment_peak_pct REAL NOT NULL,
            base_used_pct REAL NOT NULL DEFAULT 0,
            total_used_pct REAL NOT NULL,
            peak_used_pct REAL NOT NULL,
            reset_card_uses INTEGER NOT NULL DEFAULT 0,
            sample_count INTEGER NOT NULL DEFAULT 1,
            is_closed INTEGER NOT NULL DEFAULT 0,
            is_incomplete_tail INTEGER NOT NULL DEFAULT 0
        );
        CREATE INDEX IF NOT EXISTS idx_quota_cycles_lookup
            ON quota_cycles(source_id, window_id, is_closed, cycle_reset_at DESC);
        \(QuotaSampleTable.schema)
        """)
        opened = db
        return db
    }

    private static let selectColumns = """
    id, source_id, provider_id, window_id, window_label, duration_sec,
    cycle_start_at, cycle_reset_at, first_seen_at, last_seen_at,
    last_used_pct, segment_peak_pct, base_used_pct, total_used_pct, peak_used_pct,
    reset_card_uses, sample_count, is_closed, is_incomplete_tail
    """

    private func fetchActiveRecord(sourceID: String, windowID: String, db: SQLiteConnection) throws -> QuotaCycleRecord? {
        var record: QuotaCycleRecord?
        try db.query("""
        SELECT \(Self.selectColumns) FROM quota_cycles
        WHERE source_id = ? AND window_id = ? AND is_closed = 0
        ORDER BY id DESC LIMIT 1
        """, [.text(sourceID), .text(windowID)]) { record = readRow($0.statement) }
        return record
    }

    private func fetchRecords(sourceID: String, windowID: String, limit: Int) -> [QuotaCycleRecord] {
        let sql = """
        SELECT \(Self.selectColumns)
        FROM quota_cycles
        WHERE source_id = ? AND window_id = ?
        ORDER BY is_closed ASC, COALESCE(cycle_reset_at, last_seen_at) DESC, id DESC
        LIMIT ?;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, sourceID)
        bindText(stmt, 2, windowID)
        sqlite3_bind_int(stmt, 3, Int32(limit))

        var out: [QuotaCycleRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let rec = readRow(stmt) { out.append(rec) }
        }
        return out
    }

    private func distinctWindows(for sourceID: String) -> [String] {
        let sql = """
        SELECT window_id FROM quota_cycles
        WHERE source_id = ?
        GROUP BY window_id
        ORDER BY MAX(last_seen_at) DESC;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, sourceID)
        var ids: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let c = sqlite3_column_text(stmt, 0) {
                ids.append(String(cString: c))
            }
        }
        return ids
    }

    private func countRows(for sourceID: UUID) -> Int {
        let sql = "SELECT COUNT(*) FROM quota_cycles WHERE source_id = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, sourceID.uuidString)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int(stmt, 0))
    }

    private func readRow(_ stmt: OpaquePointer?) -> QuotaCycleRecord? {
        guard let stmt,
              let srcText = sqlite3_column_text(stmt, 1),
              let srcUUID = UUID(uuidString: String(cString: srcText)),
              let provText = sqlite3_column_text(stmt, 2),
              let winIDText = sqlite3_column_text(stmt, 3),
              let winLabelText = sqlite3_column_text(stmt, 4)
        else { return nil }

        let duration: TimeInterval? = sqlite3_column_type(stmt, 5) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 5)
        let startAt: Date? = sqlite3_column_type(stmt, 6) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 6))
        let resetAt: Date? = sqlite3_column_type(stmt, 7) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 7))

        return QuotaCycleRecord(
            id: sqlite3_column_int64(stmt, 0),
            sourceID: srcUUID,
            providerID: String(cString: provText),
            windowID: String(cString: winIDText),
            windowLabel: LocalizedMessage(encoded: String(cString: winLabelText)).restoringWindowName(duration: duration),
            duration: duration,
            cycleStartAt: startAt,
            cycleResetAt: resetAt,
            firstSeenAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 8)),
            lastSeenAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 9)),
            lastUsedPercent: sqlite3_column_double(stmt, 10),
            segmentPeakPercent: sqlite3_column_double(stmt, 11),
            baseUsedPercent: sqlite3_column_double(stmt, 12),
            totalUsedPercent: sqlite3_column_double(stmt, 13),
            peakUsedPercent: sqlite3_column_double(stmt, 14),
            resetCardUses: Int(sqlite3_column_int(stmt, 15)),
            sampleCount: Int(sqlite3_column_int(stmt, 16)),
            isClosed: sqlite3_column_int(stmt, 17) != 0,
            isIncompleteTail: sqlite3_column_int(stmt, 18) != 0
        )
    }

    private func bindText(_ stmt: OpaquePointer?, _ index: Int32, _ value: String) {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, index, value, -1, transient)
    }
}
