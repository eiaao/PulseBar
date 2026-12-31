import Foundation

/// 登记哪些数据变了，按游标一页页发给别的机器，见协议第五节。
/// 用量库和历史库各有一份，和数据在同一个文件里：数据从备份恢复时登记也一起倒退，才能发现对不上。
struct SyncOutbox {
    let db: SQLiteConnection
    /// 登记表里的键，例如 `source, event_id`。
    let keys: [(name: String, type: String)]
    /// 要登记的表，以及这张表的一行对应哪个键；`$` 换成 `NEW` 或 `OLD`。
    let tables: [(name: String, key: [String])]
    /// 首次登记：按键选出现有的数据，从新到旧。
    let existing: String
    let index: (name: String, columns: String)?

    static func usage(_ db: SQLiteConnection) -> SyncOutbox {
        SyncOutbox(
            db: db, keys: [("source", "TEXT"), ("event_id", "TEXT")], tables: [("usage_events", ["$.source", "$.event_id"])],
            existing: "SELECT source, event_id FROM usage_events GROUP BY source, event_id ORDER BY max(ts) DESC",
            index: ("sync_events", "usage_events(source, event_id)")
        )
    }

    static func history(_ db: SQLiteConnection) -> SyncOutbox {
        SyncOutbox(
            db: db, keys: [("kind", "TEXT"), ("source_id", "TEXT"), ("item", "TEXT"), ("at", "INTEGER")],
            tables: [("quota_samples", ["'s'", "$.source_id", "$.series_id", "$.first_at"]), ("quota_cycles", ["'c'", "$.source_id", "CAST($.id AS TEXT)", "0"])],
            existing: """
            SELECT kind, source_id, item, at FROM (
                SELECT 's' AS kind, source_id, series_id AS item, first_at AS at, last_at AS seen FROM quota_samples
                UNION ALL SELECT 'c', source_id, CAST(id AS TEXT), 0, last_seen_at * 1000 FROM quota_cycles)
            ORDER BY seen DESC
            """,
            index: nil
        )
    }

    private var columns: String { keys.map(\.name).joined(separator: ", ") }

    func isEnabled() throws -> Bool {
        var found = false
        try db.query("SELECT 1 FROM sqlite_master WHERE type='table' AND name='sync_store'") { _ in found = true }
        return found
    }

    /// 打开同步时调用；已经建好就什么也不做。
    func enable() throws {
        try db.transaction("BEGIN IMMEDIATE") {
            guard try !isEnabled() else { return }
            let definitions = keys.map { "\($0.name) \($0.type) NOT NULL" }.joined(separator: ", ")
            var sql = """
            CREATE TABLE sync_store (id TEXT NOT NULL);
            INSERT INTO sync_store VALUES ('\(UUID().uuidString)');
            CREATE TABLE sync_peers (device TEXT PRIMARY KEY, next INTEGER NOT NULL) WITHOUT ROWID;
            CREATE TABLE sync_changes (seq INTEGER PRIMARY KEY AUTOINCREMENT, \(definitions), UNIQUE (\(columns)));
            INSERT INTO sync_changes (\(columns)) \(existing);

            """
            if let index { sql += "CREATE INDEX \(index.name) ON \(index.columns);\n" }
            for table in tables {
                for event in ["INSERT", "UPDATE", "DELETE"] {
                    let values = table.key.map { $0.replacingOccurrences(of: "$", with: event == "DELETE" ? "OLD" : "NEW") }
                    let same = zip(keys, values).map { "\($0.name) = \($1)" }.joined(separator: " AND ")
                    // 先删后插：每个键只留最新的一条，序号只增不减。
                    sql += """
                    CREATE TRIGGER sync_\(table.name)_\(event.lowercased()) AFTER \(event) ON \(table.name) BEGIN
                        DELETE FROM sync_changes WHERE \(same);
                        INSERT INTO sync_changes (\(columns)) VALUES (\(values.joined(separator: ", ")));
                    END;

                    """
                }
            }
            try db.execute(sql)
        }
    }

    /// 退出同步时全部删掉，下次打开是新的库标识。
    func disable() throws {
        try db.transaction("BEGIN IMMEDIATE") {
            for table in tables { for event in ["insert", "update", "delete"] { try db.execute("DROP TRIGGER IF EXISTS sync_\(table.name)_\(event)") } }
            if let index { try db.execute("DROP INDEX IF EXISTS \(index.name)") }
            for table in ["sync_store", "sync_peers", "sync_changes"] { try db.execute("DROP TABLE IF EXISTS \(table)") }
        }
    }

    /// 从 `cursor` 往后的一页。`load` 给出键现在的数据；没有了，或者不能发，就给 nil，对方会删掉。
    /// `wire` 给出发出去的键；键本身就不合规时为 nil，它从来没发出去过，直接跳过。
    func page<Item: Codable & Sendable, Key: Codable & Sendable>(
        for device: String, after cursor: SyncCursor, limit: Int,
        key: (SQLiteConnection.Row) -> Key, load: (Key) throws -> Item?, wire: (Key) -> Key?
    ) throws -> SyncPage<Item, Key> {
        try db.transaction("BEGIN IMMEDIATE") {
            var (store, start) = try position(of: device, cursor)
            var changes: [(seq: Int64, key: Key)] = []
            try db.query("SELECT \(columns), seq FROM sync_changes WHERE seq > ? ORDER BY seq LIMIT ?", [.int(start), .int(Int64(limit + 1))]) {
                changes.append((Int64($0.int(Int32(keys.count))), key($0)))
            }
            let more = changes.count > limit
            if more { changes.removeLast() }
            var rows: [Item] = [], gone: [Key] = []
            for change in changes {
                if let row = try load(change.key) { rows.append(row) } else if let key = wire(change.key) { gone.append(key) }
            }
            start = changes.last?.seq ?? start
            try db.run("INSERT INTO sync_peers VALUES (?,?) ON CONFLICT DO UPDATE SET next=excluded.next", [.text(device), .int(start)])
            return SyncPage(store: store, rows: rows, gone: gone, next: start, more: more)
        }
    }

    /// 从哪里开始发。对方说收到的比本机记得发出的还多，说明本机的库从旧备份恢复过：换新的库标识，从头发。
    private func position(of device: String, _ cursor: SyncCursor) throws -> (store: String, start: Int64) {
        var store = "", sent: Int64 = 0
        try db.query("SELECT id FROM sync_store") { store = $0.string(0)! }
        guard cursor.store == store else { return (store, 0) }
        try db.query("SELECT next FROM sync_peers WHERE device=?", [.text(device)]) { sent = Int64($0.int(0)) }
        guard cursor.after > sent else { return (store, cursor.after) }
        store = UUID().uuidString
        try db.run("UPDATE sync_store SET id=?", [.text(store)])
        try db.execute("DELETE FROM sync_peers")
        return (store, 0)
    }
}

// MARK: - 用量

extension UsageStore {
    func setSync(enabled: Bool) throws {
        let outbox = SyncOutbox.usage(db)
        if enabled { try outbox.enable() } else { try outbox.disable() }
    }

    /// `me`：本机的设备 ID，用来把来源换成编号。
    func syncPage(for device: String, after cursor: SyncCursor, me: String, limit: Int = SyncLimits.usagePage) throws -> SyncPage<SyncUsageRow, SyncUsageKey> {
        func ref(_ source: String) -> String { SyncID.source(device: me, local: source) }
        return try SyncOutbox.usage(db).page(for: device, after: cursor, limit: limit, key: { SyncUsageKey(source: $0.string(0)!, id: $0.string(1)!) }, load: { key in
            var row: SyncUsageRow?
            // 不写明索引时 SQLite 会选主键，12 万条的库取一页要十几秒。
            try db.query("""
            SELECT ts, model, input, output, cache_read, cache_write_5m, cache_write_1h, channel, generation_ms FROM usage_events INDEXED BY sync_events
            WHERE source=? AND event_id=? ORDER BY input + output + cache_read + cache_write_5m + cache_write_1h DESC, log_id LIMIT 1
            """, [.text(key.source), .text(key.id)]) {
                row = SyncUsageRow(source: ref(key.source), event: UsageEvent(
                    id: key.id, ts: Int64($0.int(0)), sessionID: "", model: $0.string(1),
                    input: $0.int(2), output: $0.int(3), cacheRead: $0.int(4), cacheWrite5m: $0.int(5), cacheWrite1h: $0.int(6),
                    channel: $0.string(7), generationMs: $0.optionalInt(8)
                ))
            }
            return row.flatMap { $0.isValid ? $0 : nil }
        }, wire: { SyncLimits.id($0.id) ? SyncUsageKey(source: ref($0.source), id: $0.id) : nil })
    }
}

// MARK: - 额度历史

extension QuotaHistoryStore {
    func setSync(enabled: Bool) async throws {
        try await perform { store in
            let outbox = SyncOutbox.history(try store.connection())
            if enabled { try outbox.enable() } else { try outbox.disable() }
        }
    }

    func syncPage(for device: String, after cursor: SyncCursor, me: String, limit: Int = SyncLimits.historyPage) async throws -> SyncPage<SyncHistoryRow, SyncHistoryKey> {
        try await perform { try Self.syncPage($0.connection(), for: device, after: cursor, me: me, limit: limit) }
    }

    /// 本机一个额度来源的历史，和别的机器的合并时用。
    func mergeSource(_ id: UUID, member: SyncMember, now: Date) async throws -> HistoryMerge.Source {
        try await perform { store in
            var source = HistoryMerge.Source(member: member, samples: try QuotaSampleTable(db: store.connection()).loadForMerge(id, now: now))
            try Self.cycles(store.connection(), source: member.ref, "source_id=?", .text(id.uuidString)) { source.cycles.append($0) }
            return source
        }
    }

    private static func cycles(_ db: SQLiteConnection, source: String, _ filter: String, _ value: SQLiteConnection.Value, _ body: (SyncCycle) -> Void) throws {
        try db.query("""
        SELECT id, window_id, window_label, duration_sec, cycle_reset_at, first_seen_at, last_seen_at, total_used_pct, peak_used_pct, reset_card_uses, sample_count, is_closed
        FROM quota_cycles WHERE \(filter)
        """, [value]) {
            func time(_ seconds: Double) -> Int64 { Date(timeIntervalSince1970: seconds).milliseconds }
            let duration = $0.optionalDouble(3)
            body(SyncCycle(
                source: source, id: Int64($0.int(0)), window: $0.string(1)!, label: LocalizedMessage(encoded: $0.string(2)!).restoringWindowName(duration: duration), duration: duration,
                resetsAt: $0.optionalDouble(4).map(time), first: time($0.double(5)), last: time($0.double(6)), total: $0.double(7), peak: $0.double(8),
                resets: $0.int(9), samples: $0.int(10), closed: $0.int(11) != 0
            ))
        }
    }

    private static func syncPage(
        _ db: SQLiteConnection, for device: String, after cursor: SyncCursor, me: String, limit: Int
    ) throws -> SyncPage<SyncHistoryRow, SyncHistoryKey> {
        func ref(_ source: String) -> String { SyncID.source(device: me, local: source) }
        return try SyncOutbox.history(db).page(for: device, after: cursor, limit: limit, key: { row in
            row.string(0) == "s" ? .sample(source: row.string(1)!, series: row.string(2)!, first: Int64(row.int(3)))
                : .cycle(source: row.string(1)!, id: Int64(row.string(2)!)!)
        }, load: { key in
            var row: SyncHistoryRow?
            switch key {
            case let .sample(source, series, first):
                try db.query("SELECT unit, last_at, value, resets_at, duration_s FROM quota_samples WHERE source_id=? AND series_id=? AND first_at=?",
                             [.text(source), .text(series), .int(first)]) {
                    row = .sample(SyncSample(source: ref(source), series: series, unit: $0.string(0)!, first: first, last: Int64($0.int(1)), value: $0.double(2),
                                             resetsAt: $0.optionalInt(3).map(Int64.init), duration: $0.optionalDouble(4)))
                }
            case let .cycle(source, id):
                try cycles(db, source: ref(source), "id=?", .int(id)) { row = .cycle($0) }
            }
            return row.flatMap { $0.isValid ? $0 : nil }
        }, wire: { key in
            switch key {
            case let .sample(source, series, first): .sample(source: ref(source), series: series, first: first)
            case let .cycle(source, id): .cycle(source: ref(source), id: id)
            }
        })
    }
}
