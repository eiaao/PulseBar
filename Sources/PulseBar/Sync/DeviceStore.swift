import Foundation

/// 一次拉取收到的全部内容。收完所有页才写库，中途断线就整个丢掉。
struct SyncBatch: Sendable {
    struct Part<Item: Sendable, Key: Sendable>: Sendable {
        enum Change: Sendable { case put(Item), delete(Key) }

        /// 对方换了库：用这次收到的整个换掉旧的。
        var replaces = false
        var changes: [Change] = []
        var cursor: SyncCursor

        /// 加进一页。中途又换了库，前面收的几页就不要了。
        mutating func add(_ page: SyncPage<Item, Key>) where Item: Codable, Key: Codable {
            if page.store != cursor.store {
                replaces = true
                changes = []
            }
            changes += page.rows.map(Change.put) + page.gone.map(Change.delete)
            cursor = SyncCursor(store: page.store, after: page.next)
        }
    }

    var stateHash: String?
    /// 没变时为 nil。
    var state: SyncState?
    var usage: Part<SyncUsageRow, SyncUsageKey>
    var history: Part<SyncHistoryRow, SyncHistoryKey>

    init(from pull: SyncPull) {
        stateHash = pull.state
        usage = .init(cursor: pull.usage)
        history = .init(cursor: pull.history)
    }

    var hasNews: Bool { state != nil || usage.replaces || history.replaces || !usage.changes.isEmpty || !history.changes.isEmpty }
    var pull: SyncPull { SyncPull(state: stateHash, usage: usage.cursor, history: history.cursor) }

    mutating func add(_ reply: SyncReply) throws {
        try reply.usage.check(after: usage.cursor, limit: SyncLimits.usagePage)
        try reply.history.check(after: history.cursor, limit: SyncLimits.historyPage)
        try reply.state?.check()
        guard reply.state != nil || reply.stateHash == stateHash else { throw SyncError.invalid("stateHash") }
        stateHash = reply.stateHash
        state = reply.state ?? state
        usage.add(reply.usage)
        history.add(reply.history)
    }
}

/// 同步过的另一台机器。
struct SyncDevice: Equatable, Identifiable, Sendable {
    let id: String
    /// 对方报的名字；本机改过名就用 `alias`。
    var name: String
    var alias: String?
    var os: String
    var app: String
    /// 上次完整同步的时间。
    var syncedAt: Date?
    /// 对方的时钟减本机的。
    var clockOffset: TimeInterval
    /// 手动输入的地址；自动发现的为 nil。
    var address: String?
    var state: SyncState?

    var title: String { alias ?? name }
}

/// `devices.sqlite`：别的机器的数据，每行带设备 ID。本机的两个库里只有本机的数据。
final class DeviceStore {
    let db: SQLiteConnection

    init(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        db = try SQLiteConnection(uri: url.absoluteString, readOnly: false)
        try db.execute("""
        PRAGMA journal_mode=WAL;
        PRAGMA synchronous=NORMAL;
        CREATE TABLE IF NOT EXISTS devices (
            id TEXT PRIMARY KEY, name TEXT NOT NULL, alias TEXT, os TEXT NOT NULL, app TEXT NOT NULL, synced_at INTEGER, clock_offset REAL NOT NULL, address TEXT,
            state TEXT, state_hash TEXT, usage_store TEXT, usage_next INTEGER NOT NULL DEFAULT 0, history_store TEXT, history_next INTEGER NOT NULL DEFAULT 0
        ) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS removed_devices (id TEXT PRIMARY KEY, name TEXT NOT NULL, address TEXT) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS last_addresses (device TEXT PRIMARY KEY, address TEXT NOT NULL) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS usage (
            device TEXT NOT NULL, source TEXT NOT NULL, event_id TEXT NOT NULL, ts INTEGER NOT NULL, model TEXT,
            input INTEGER NOT NULL, output INTEGER NOT NULL, cache_read INTEGER NOT NULL, cache_write_5m INTEGER NOT NULL, cache_write_1h INTEGER NOT NULL,
            channel TEXT, generation_ms INTEGER,
            PRIMARY KEY (device, source, event_id)
        ) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS usage_ts ON usage(ts);
        CREATE TABLE IF NOT EXISTS samples (
            device TEXT NOT NULL, source TEXT NOT NULL, series TEXT NOT NULL, first_at INTEGER NOT NULL, last_at INTEGER NOT NULL,
            unit TEXT NOT NULL, value REAL NOT NULL, resets_at INTEGER, duration_s REAL,
            PRIMARY KEY (device, source, series, first_at)
        ) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS cycles (
            device TEXT NOT NULL, source TEXT NOT NULL, id INTEGER NOT NULL, window TEXT NOT NULL, label TEXT NOT NULL, duration_s REAL, resets_at INTEGER,
            first_at INTEGER NOT NULL, last_at INTEGER NOT NULL, total REAL NOT NULL, peak REAL NOT NULL, resets INTEGER NOT NULL, samples INTEGER NOT NULL, closed INTEGER NOT NULL,
            PRIMARY KEY (device, source, id)
        ) WITHOUT ROWID;
        """)
        // 以前收到的行里没有渠道和耗时，对方也不会再发没变的行：游标清掉，下次从头拉一遍，收完才整个换上。
        try db.addColumns(["channel TEXT", "generation_ms INTEGER"], to: "usage", then: "UPDATE devices SET usage_store=NULL, usage_next=0")
        try UsageRollup(db: db, kind: .remote).prepare()
    }

    // MARK: - 设备

    func devices() throws -> [SyncDevice] {
        var result: [SyncDevice] = []
        try db.query("SELECT id, name, alias, os, app, synced_at, clock_offset, address, state FROM devices ORDER BY id") { row in
            result.append(SyncDevice(
                id: row.string(0)!, name: row.string(1)!, alias: row.string(2), os: row.string(3)!, app: row.string(4)!,
                syncedAt: row.optionalInt(5).map(Date.init(milliseconds:)), clockOffset: row.double(6), address: row.string(7),
                state: try row.string(8).map { try JSONDecoder().decode(SyncState.self, from: Data($0.utf8)) }
            ))
        }
        return result
    }

    /// 从上次收到的地方接着拉。
    func nextPull(from device: String) throws -> SyncPull {
        var pull = SyncPull(state: nil, usage: .start, history: .start)
        try db.query("SELECT state_hash, usage_store, usage_next, history_store, history_next FROM devices WHERE id=?", [.text(device)]) {
            pull = SyncPull(state: $0.string(0), usage: SyncCursor(store: $0.string(1), after: Int64($0.int(2))), history: SyncCursor(store: $0.string(3), after: Int64($0.int(4))))
        }
        return pull
    }

    func isRemoved(_ device: String) throws -> Bool {
        var found = false
        try db.query("SELECT 1 FROM removed_devices WHERE id=?", [.text(device)]) { _ in found = true }
        return found
    }

    func removedDevices() throws -> [(id: String, name: String)] {
        var result: [(id: String, name: String)] = []
        try db.query("SELECT id, name FROM removed_devices ORDER BY name") { result.append(($0.string(0)!, $0.string(1)!)) }
        return result
    }

    func rename(_ device: String, to alias: String?) throws {
        try db.run("UPDATE devices SET alias=? WHERE id=?", [.text(alias), .text(device)])
    }

    /// 删掉它的全部数据，并且以后不再和它往来。
    func remove(_ device: String) throws {
        try db.transaction("BEGIN IMMEDIATE") {
            try db.run("INSERT OR REPLACE INTO removed_devices SELECT id, coalesce(alias, name), address FROM devices WHERE id=?", [.text(device)])
            for table in ["usage", "usage_quarters", "samples", "cycles"] { try db.run("DELETE FROM \(table) WHERE device=?", [.text(device)]) }
            try db.run("DELETE FROM devices WHERE id=?", [.text(device)])
        }
    }

    /// 返回它以前手动输入的地址，恢复后接着用。
    func restore(_ device: String) throws -> String? {
        var address: String?
        try db.query("SELECT address FROM removed_devices WHERE id=?", [.text(device)]) { address = $0.string(0) }
        try db.run("DELETE FROM removed_devices WHERE id=?", [.text(device)])
        return address
    }

    /// 每台上次连上时的地址。和手动输入的分开存；移除一台时留着，恢复后接着用。
    func lastAddresses() throws -> [String: String] {
        var result: [String: String] = [:]
        try db.query("SELECT device, address FROM last_addresses") { result[$0.string(0)!] = $0.string(1)! }
        return result
    }

    /// 这个地址已经是别的机器的了。
    func forgetLastAddress(of device: String) throws { try db.run("DELETE FROM last_addresses WHERE device=?", [.text(device)]) }

    /// 退出同步：别的机器的数据、地址和已移除名单都不留。
    func clear() throws {
        try db.transaction("BEGIN IMMEDIATE") {
            for table in ["usage", "usage_quarters", "samples", "cycles", "devices", "removed_devices", "last_addresses"] { try db.execute("DELETE FROM \(table)") }
        }
    }

    // MARK: - 写入一次拉取

    /// 状态、全部行、删除和新游标在一个事务里换上。`isCurrent` 为假说明期间换了码、移除了它或退出了同步，这次收到的不能写。
    func apply(_ batch: SyncBatch, from hello: SyncHello, clockOffset: TimeInterval, address: String?, lastAddress: String? = nil, now: Date, isCurrent: () -> Bool) throws {
        try db.transaction("BEGIN IMMEDIATE") {
            guard isCurrent() else { throw SyncError.closed }
            let id = hello.id, state = try batch.state.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
            try db.run("""
            INSERT INTO devices VALUES (?1,?2,NULL,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13)
            ON CONFLICT DO UPDATE SET name=?2, os=?3, app=?4, synced_at=?5, clock_offset=?6, address=coalesce(?7, address), state=coalesce(?8, state), state_hash=?9,
                usage_store=?10, usage_next=?11, history_store=?12, history_next=?13
            """, [
                .text(id), .text(hello.name), .text(hello.os), .text(hello.app), .int(now.milliseconds), .double(clockOffset), .text(address),
                .text(state), .text(batch.stateHash), .text(batch.usage.cursor.store), .int(batch.usage.cursor.after), .text(batch.history.cursor.store), .int(batch.history.cursor.after),
            ])
            if let lastAddress { try db.run("INSERT OR REPLACE INTO last_addresses VALUES (?,?)", [.text(id), .text(lastAddress)]) }
            if batch.usage.replaces { try db.run("DELETE FROM usage WHERE device=?", [.text(id)]) }
            for change in batch.usage.changes {
                switch change {
                case let .put(r):
                    // 不用 REPLACE：它悄悄删掉旧行，触发器看不到旧的时间。
                    try db.run("""
                    INSERT INTO usage VALUES (?,?,?,?,?,?,?,?,?,?,?,?) ON CONFLICT DO UPDATE SET ts=excluded.ts, model=excluded.model, input=excluded.input, output=excluded.output,
                        cache_read=excluded.cache_read, cache_write_5m=excluded.cache_write_5m, cache_write_1h=excluded.cache_write_1h,
                        channel=excluded.channel, generation_ms=excluded.generation_ms
                    """, [
                        .text(id), .text(r.source), .text(r.id), .int(r.ts), .text(r.model), .int(Int64(r.input)), .int(Int64(r.output)),
                        .int(Int64(r.cacheRead)), .int(Int64(r.cacheWrite5m)), .int(Int64(r.cacheWrite1h)),
                        .text(r.channel), .int(r.generationMs.map(Int64.init)),
                    ])
                case let .delete(key): try db.run("DELETE FROM usage WHERE device=? AND source=? AND event_id=?", [.text(id), .text(key.source), .text(key.id)])
                }
            }
            if batch.history.replaces { for table in ["samples", "cycles"] { try db.run("DELETE FROM \(table) WHERE device=?", [.text(id)]) } }
            for change in batch.history.changes {
                switch change {
                case let .put(.sample(s)):
                    try db.run("INSERT OR REPLACE INTO samples VALUES (?,?,?,?,?,?,?,?,?)", [
                        .text(id), .text(s.source), .text(s.series), .int(s.first), .int(s.last), .text(s.unit), .double(s.value), .int(s.resetsAt), .double(s.duration),
                    ])
                case let .put(.cycle(c)):
                    try db.run("INSERT OR REPLACE INTO cycles VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)", [
                        .text(id), .text(c.source), .int(c.id), .text(c.window), .text(c.label.encoded), .double(c.duration), .int(c.resetsAt), .int(c.first), .int(c.last),
                        .double(c.total), .double(c.peak), .int(Int64(c.resets)), .int(Int64(c.samples)), .int(c.closed ? 1 : 0),
                    ])
                case let .delete(.sample(source, series, first)):
                    try db.run("DELETE FROM samples WHERE device=? AND source=? AND series=? AND first_at=?", [.text(id), .text(source), .text(series), .int(first)])
                case let .delete(.cycle(source, cycle)):
                    try db.run("DELETE FROM cycles WHERE device=? AND source=? AND id=?", [.text(id), .text(source), .int(cycle)])
                }
            }
        }
    }

    // MARK: - 读

    func samples(device: String, source: String) throws -> [SyncSample] {
        var rows: [SyncSample] = []
        try db.query("SELECT series, unit, first_at, last_at, value, resets_at, duration_s FROM samples WHERE device=? AND source=? ORDER BY first_at", [.text(device), .text(source)]) {
            rows.append(SyncSample(source: source, series: $0.string(0)!, unit: $0.string(1)!, first: Int64($0.int(2)), last: Int64($0.int(3)), value: $0.double(4),
                                   resetsAt: $0.optionalInt(5).map(Int64.init), duration: $0.optionalDouble(6)))
        }
        return rows
    }

    func cycles(device: String, source: String) throws -> [SyncCycle] {
        var rows: [SyncCycle] = []
        try db.query("""
        SELECT id, window, label, duration_s, resets_at, first_at, last_at, total, peak, resets, samples, closed FROM cycles WHERE device=? AND source=? ORDER BY id
        """, [.text(device), .text(source)]) {
            rows.append(SyncCycle(
                source: source, id: Int64($0.int(0)), window: $0.string(1)!, label: LocalizedMessage(encoded: $0.string(2)!), duration: $0.optionalDouble(3),
                resetsAt: $0.optionalInt(4).map(Int64.init), first: Int64($0.int(5)), last: Int64($0.int(6)), total: $0.double(7), peak: $0.double(8),
                resets: $0.int(9), samples: $0.int(10), closed: $0.int(11) != 0
            ))
        }
        return rows
    }
}
