import Foundation

/// 用量的中间合计：每个来源、每一刻钟、每种模型、每个项目一行，和明细放在同一个库里。设计见 docs/local-usage.md 第十一节。
///
/// - 粒度取 UTC 的一刻钟：现行时区和夏令时的偏移都是 15 分钟的整数倍，任何时区的零点都落在刻钟边上，换时区不用重算。
/// - 明细的增、改、删由触发器登记到 `usage_dirty`，和明细在同一个事务里；读之前把登记过的刻钟从明细整个重算，不做加减。
/// - 费用逐条请求算好再合计：长上下文加价看的是单次请求。价格表一变，全部重算。
struct UsageRollup {
    static let quarter: Int64 = 900_000
    /// 表结构、触发器、计价公式或项目的归法变了就加一，已有的合计会全部重算。
    private static let version = 7

    enum Kind {
        /// `usage.sqlite`：同一请求可能在几份日志里，只算 token 最多的一份。
        case local
        /// `devices.sqlite`：发送方已经去过重。
        case remote
    }

    let db: SQLiteConnection
    let kind: Kind
    /// 库在这个连接里的名字。
    var schema = "main"

    private var events: String { kind == .local ? "usage_events" : "usage" }

    /// 同一来源里还有更好的一份：token 更多，或者一样多而日志名在前。`e` 是正在看的这一份。
    static let isLoser = """
    EXISTS (SELECT 1 FROM main.usage_events o INDEXED BY usage_events_request WHERE o.event_id = e.event_id AND +o.source = e.source AND o.log_id <> e.log_id
        AND (o.input + o.output + o.cache_read + o.cache_write_5m + o.cache_write_1h, e.log_id) > (e.input + e.output + e.cache_read + e.cache_write_5m + e.cache_write_1h, o.log_id))
    """

    // MARK: - 建表

    /// 第一次用、升级或改了价格后调用：建好表，并把现有的明细全部登记成要重算。
    func prepare() throws {
        let current = "\(Self.version) \(UsagePricing.fingerprint)"
        guard try storedVersion() != current else { return }
        try db.transaction("BEGIN IMMEDIATE") {
            guard try storedVersion() != current else { return } // 另一个连接刚做完
            try db.execute(definition)
            try db.run("INSERT INTO \(schema).usage_rollup VALUES (?, ?)", [.text(current), .int(Date().milliseconds)])
        }
    }

    private func storedVersion() throws -> String? {
        var exists = false, version: String?
        try db.query("SELECT 1 FROM \(schema).sqlite_master WHERE type='table' AND name='usage_rollup'") { _ in exists = true }
        if exists { try db.query("SELECT version FROM \(schema).usage_rollup") { version = $0.string(0) } }
        return version
    }

    /// 第几版合计，每重算一批就变。读取器据此发现合计被别的连接更新过。
    func generation() throws -> Int64 {
        var generation: Int64 = 0
        try db.query("SELECT generation FROM \(schema).usage_rollup") { generation = Int64($0.int(0)) }
        return generation
    }

    func setGeneration(_ generation: Int64) throws { try db.run("UPDATE \(schema).usage_rollup SET generation = ?", [.int(generation)]) }

    private var definition: String {
        let device = kind == .local ? "''" : "device"
        func dirty(_ row: String) -> String {
            "INSERT INTO usage_dirty VALUES (\(kind == .local ? "''" : "\(row).device"), \(row).source, \(row).ts / \(Self.quarter)) ON CONFLICT DO NOTHING;"
        }
        // 这一行，和本机别的日志里的同一请求：一份变了，另一份可能改由它计入，或者不再计入。
        func copies(_ row: String) -> String {
            kind == .remote ? (row == "NEW" ? dirty(row) : "") : """
            INSERT INTO usage_dirty SELECT '', source, ts / \(Self.quarter) FROM usage_events WHERE event_id = \(row).event_id AND +source = \(row).source ON CONFLICT DO NOTHING;
            """
        }
        var sql = """
        DROP TABLE IF EXISTS \(schema).usage_rollup;
        DROP TABLE IF EXISTS \(schema).usage_quarters;
        DROP TABLE IF EXISTS \(schema).usage_dirty;
        CREATE TABLE \(schema).usage_rollup (version TEXT NOT NULL, generation INTEGER NOT NULL);
        CREATE TABLE \(schema).usage_quarters (
            quarter INTEGER NOT NULL, device TEXT NOT NULL, source TEXT NOT NULL, n INTEGER NOT NULL,
            model TEXT, project TEXT, syncable INTEGER NOT NULL, requests INTEGER NOT NULL,
            input INTEGER NOT NULL, output INTEGER NOT NULL, cache_read INTEGER NOT NULL, cache_write INTEGER NOT NULL, cost REAL NOT NULL, unpriced INTEGER NOT NULL,
            channel TEXT, timed_output INTEGER NOT NULL, generation_ms INTEGER NOT NULL,
            PRIMARY KEY (quarter, device, source, n)
        ) WITHOUT ROWID;
        CREATE TABLE \(schema).usage_dirty (device TEXT NOT NULL, source TEXT NOT NULL, quarter INTEGER NOT NULL, PRIMARY KEY (device, source, quarter)) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS \(schema).\(events)_request ON \(events)(event_id);
        INSERT INTO \(schema).usage_dirty SELECT DISTINCT \(device), source, ts / \(Self.quarter) FROM \(schema).\(events);

        """
        for (event, body) in [("insert", copies("NEW")), ("update", dirty("OLD") + copies("NEW")), ("delete", dirty("OLD") + copies("OLD") + dropOverlap)] {
            sql += """
            DROP TRIGGER IF EXISTS \(schema).usage_dirty_\(event);
            CREATE TRIGGER \(schema).usage_dirty_\(event) AFTER \(event) ON \(events) BEGIN \(body) END;

            """
        }
        if kind == .remote {
            // 几台机器都有的请求。宁多勿少：读的时候按来源和范围再判断。
            sql += "CREATE TABLE IF NOT EXISTS \(schema).usage_overlaps (event_id TEXT PRIMARY KEY) WITHOUT ROWID;"
        }
        return sql
    }

    /// 别的机器都没有这条请求了。
    private var dropOverlap: String {
        kind == .local ? "" : "DELETE FROM usage_overlaps WHERE event_id = OLD.event_id AND NOT EXISTS (SELECT 1 FROM usage WHERE event_id = OLD.event_id);"
    }

    // MARK: - 重算

    struct Dirty {
        let device: String, source: String, quarter: Int64
    }

    func dirty(limit: Int) throws -> [Dirty] {
        var result: [Dirty] = []
        try db.query("SELECT device, source, quarter FROM \(schema).usage_dirty LIMIT ?", [.int(Int64(limit))]) {
            result.append(Dirty(device: $0.string(0)!, source: $0.string(1)!, quarter: Int64($0.int(2))))
        }
        return result
    }

    /// 从明细重算这一刻钟。在事务里调用。
    func recompute(_ item: Dirty, pricer: inout UsagePricer) throws {
        struct Key: Hashable { let model: String?, project: String?, syncable: Bool, channel: String? }
        var cells: [Key: (requests: Int, totals: UsageTotals)] = [:]
        try events(item) { event in
            let totals = pricer.totals(of: event)
            let key = Key(model: event.model, project: event.project, syncable: kind == .remote || SyncUsageRow(source: "", event: event).isValid, channel: event.channel)
            cells[key, default: (0, UsageTotals())].requests += 1
            cells[key]!.totals += totals
        }
        let place: [SQLiteConnection.Value] = [.int(item.quarter), .text(item.device), .text(item.source)]
        try db.run("DELETE FROM \(schema).usage_quarters WHERE quarter=? AND device=? AND source=?", place)
        for (n, cell) in cells.enumerated() {
            let t = cell.value.totals
            try db.run("INSERT INTO \(schema).usage_quarters VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)", place + [
                .int(Int64(n)), .text(cell.key.model), .text(cell.key.project), .int(cell.key.syncable ? 1 : 0), .int(Int64(cell.value.requests)),
                .int(Int64(t.input)), .int(Int64(t.output)), .int(Int64(t.cacheRead)), .int(Int64(t.cacheWrite)), .double(t.cost), .int(Int64(t.unpricedTokens)),
                .text(cell.key.channel), .int(Int64(t.timedOutput)), .int(Int64(t.generationMs)),
            ])
        }
        try db.run("DELETE FROM \(schema).usage_dirty WHERE device=? AND source=? AND quarter=?", [.text(item.device), .text(item.source), .int(item.quarter)])
    }

    private func events(_ item: Dirty, _ body: (UsageEvent) -> Void) throws {
        let range: [SQLiteConnection.Value] = [.int(item.quarter * Self.quarter), .int((item.quarter + 1) * Self.quarter), .text(item.source)]
        switch kind {
        case .local:
            try db.query("""
            SELECT event_id, ts, model, input, output, cache_read, cache_write_5m, cache_write_1h, channel, generation_ms, project
            FROM \(schema).usage_events e INDEXED BY usage_events_ts WHERE ts >= ? AND ts < ? AND source = ? AND NOT \(Self.isLoser)
            """, range) { body(UsageEvent(tokens: $0, project: UsageProject.root(of: $0.string(10)))) }
        case .remote:
            try db.query("""
            SELECT event_id, ts, model, input, output, cache_read, cache_write_5m, cache_write_1h, channel, generation_ms
            FROM \(schema).usage INDEXED BY usage_ts WHERE ts >= ? AND ts < ? AND source = ? AND device = ?
            """, range + [.text(item.device)]) { body(UsageEvent(tokens: $0, project: nil)) }
        }
    }
}

extension UsageEvent {
    /// 从第 `first` 列起依次是请求 ID、时间、模型、五项 token、渠道和生成耗时。
    init(tokens row: SQLiteConnection.Row, first: Int32 = 0, project: String?) {
        self.init(id: row.string(first)!, ts: Int64(row.int(first + 1)), sessionID: "", project: project, model: row.string(first + 2),
                  input: row.int(first + 3), output: row.int(first + 4), cacheRead: row.int(first + 5), cacheWrite5m: row.int(first + 6), cacheWrite1h: row.int(first + 7),
                  channel: row.string(first + 8), generationMs: row.optionalInt(first + 9))
    }
}
