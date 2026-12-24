using Microsoft.Data.Sqlite;

namespace PulseBar;

/// 登记哪些数据变了，按游标一页页发给别的机器，见协议第五节。表、索引和触发器与 macOS 版相同。
/// 用量库和历史库各有一份，和数据在同一个文件里：数据从备份恢复时登记也一起倒退，才能发现对不上。
/// `Keys` 是登记表里的键；`Tables` 是要登记的表和它的一行对应哪个键，`$` 换成 NEW 或 OLD；`Existing` 按从新到旧选出现有的键。
sealed record SyncOutbox(SqliteConnection Db, (string Name, string Type)[] Keys, (string Name, string[] Key)[] Tables, string Existing, (string Name, string Columns)? Index)
{
    public static SyncOutbox Usage(SqliteConnection db) => new(db, [("source", "TEXT"), ("event_id", "TEXT")], [("usage_events", ["$.source", "$.event_id"])],
        "SELECT source, event_id FROM usage_events GROUP BY source, event_id ORDER BY max(ts) DESC", ("sync_events", "usage_events(source, event_id)"));

    public static SyncOutbox History(SqliteConnection db) => new(db, [("kind", "TEXT"), ("source_id", "TEXT"), ("item", "TEXT"), ("at", "INTEGER")],
        [("quota_samples", ["'s'", "$.source_id", "$.series_id", "$.first_at"]), ("quota_cycles", ["'c'", "$.source_id", "CAST($.id AS TEXT)", "0"])],
        """
        SELECT kind, source_id, item, at FROM (
            SELECT 's' AS kind, source_id, series_id AS item, first_at AS at, last_at AS seen FROM quota_samples
            UNION ALL SELECT 'c', source_id, CAST(id AS TEXT), 0, last_seen_at * 1000 FROM quota_cycles)
        ORDER BY seen DESC
        """, null);

    static readonly string[] events = ["INSERT", "UPDATE", "DELETE"];
    string Columns => string.Join(", ", Keys.Select(k => k.Name));
    bool Enabled => Db.Rows("SELECT 1 FROM sqlite_master WHERE type='table' AND name='sync_store'", _ => 0).Count > 0;

    /// 打开同步时调用；已经建好就什么也不做。
    public void Enable()
    {
        using var tx = Db.BeginTransaction();
        if (Enabled) return;
        Db.Run($"""
            CREATE TABLE sync_store (id TEXT NOT NULL);
            INSERT INTO sync_store VALUES ('{NewStore()}');
            CREATE TABLE sync_peers (device TEXT PRIMARY KEY, next INTEGER NOT NULL) WITHOUT ROWID;
            CREATE TABLE sync_changes (seq INTEGER PRIMARY KEY AUTOINCREMENT, {string.Join(", ", Keys.Select(k => $"{k.Name} {k.Type} NOT NULL"))}, UNIQUE ({Columns}));
            INSERT INTO sync_changes ({Columns}) {Existing};
            """);
        if (Index is { } index) Db.Run($"CREATE INDEX {index.Name} ON {index.Columns}");
        foreach (var (table, key) in Tables)
            foreach (var e in events)
            {
                var values = key.Select(k => k.Replace("$", e == "DELETE" ? "OLD" : "NEW")).ToList();
                // 先删后插：每个键只留最新的一条，序号只增不减。
                Db.Run($"""
                    CREATE TRIGGER sync_{table}_{e.ToLowerInvariant()} AFTER {e} ON {table} BEGIN
                        DELETE FROM sync_changes WHERE {string.Join(" AND ", Keys.Zip(values, (k, v) => $"{k.Name} = {v}"))};
                        INSERT INTO sync_changes ({Columns}) VALUES ({string.Join(", ", values)});
                    END;
                    """);
            }
        tx.Commit();
    }

    /// 退出同步时全部删掉，下次打开是新的库标识。
    public void Disable()
    {
        using var tx = Db.BeginTransaction();
        foreach (var (table, _) in Tables) foreach (var e in events) Db.Run($"DROP TRIGGER IF EXISTS sync_{table}_{e.ToLowerInvariant()}");
        if (Index is { } index) Db.Run($"DROP INDEX IF EXISTS {index.Name}");
        foreach (var table in new[] { "sync_store", "sync_peers", "sync_changes" }) Db.Run($"DROP TABLE IF EXISTS {table}");
        tx.Commit();
    }

    static string NewStore() => Guid.NewGuid().ToString();

    /// 从 `cursor` 往后的一页。`load` 给出键现在的数据；没有了，或者不能发，就给空，对方会删掉。
    /// `wire` 给出发出去的键；键本身就不合规时为空，它从来没发出去过，直接跳过。
    public SyncPage Page<TKey>(string device, SyncCursor cursor, int limit, Func<SqliteDataReader, TKey> key, Func<TKey, ISyncRow?> load, Func<TKey, ISyncRow?> wire)
    {
        using var tx = Db.BeginTransaction();
        var (store, start) = Position(device, cursor);
        var changes = Db.Rows($"SELECT {Columns}, seq FROM sync_changes WHERE seq > ?1 ORDER BY seq LIMIT ?2", r => (Seq: r.GetInt64(Keys.Length), Key: key(r)), start, limit + 1);
        var more = changes.Count > limit;
        if (more) changes.RemoveAt(limit);
        List<ISyncRow> rows = [], gone = [];
        foreach (var change in changes)
            if (load(change.Key) is { } row) rows.Add(row);
            else if (wire(change.Key) is { } removed) gone.Add(removed);
        if (changes.Count > 0) start = changes[^1].Seq;
        Db.Run("INSERT INTO sync_peers VALUES (?1,?2) ON CONFLICT DO UPDATE SET next=excluded.next", device, start);
        tx.Commit();
        return new(store, rows, gone, start, more);
    }

    /// 从哪里开始发。对方说收到的比本机记得发出的还多，说明本机的库从旧备份恢复过：换新的库标识，从头发。
    (string Store, long Start) Position(string device, SyncCursor cursor)
    {
        var store = Db.Rows("SELECT id FROM sync_store", r => r.GetString(0))[0];
        if (cursor.Store != store) return (store, 0);
        if (cursor.After <= Db.Rows("SELECT next FROM sync_peers WHERE device=?1", r => r.GetInt64(0), device).FirstOrDefault()) return (store, cursor.After);
        store = NewStore();
        Db.Run("UPDATE sync_store SET id=?1", store);
        Db.Run("DELETE FROM sync_peers");
        return (store, 0);
    }
}
