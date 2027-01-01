using Microsoft.Data.Sqlite;
using System.Text;

namespace PulseBar;

/// 同步过的另一台机器。`Name` 是对方报的名字，本机改过名就用 `Alias`；`ClockOffset` 是对方的时钟减本机的，单位是秒。
/// `Address` 是手动输入的地址，自动发现的为空。
public sealed record SyncDevice(string Id, string Name, string? Alias, string Os, string App, DateTimeOffset? SyncedAt, double ClockOffset, string? Address, SyncState? State)
{
    public string Title => Alias ?? Name;
}

/// `devices.sqlite`：别的机器的数据，每行带设备 ID；本机的两个库里只有本机的数据。
/// 表结构和 macOS 版相同。
public sealed class DeviceStore : IDisposable
{
    readonly SqliteConnection db;

    public DeviceStore(string path)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        db = Sql.Open(path);
        db.Run("""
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
            """);
        Upgrade();
    }

    /// 旧库没有渠道和耗时。对方不会重发没变的行，所以忘掉用量收到哪里了，下次从头拉；收完以前照常用已有的，收完再一起换掉。
    void Upgrade()
    {
        if (db.Rows("SELECT 1 FROM pragma_table_info('usage') WHERE name='generation_ms'", _ => 0).Count > 0) return;
        using var tx = db.BeginTransaction();
        if (db.Rows("SELECT 1 FROM pragma_table_info('usage') WHERE name='generation_ms'", _ => 0).Count > 0) return; // 别的连接刚补上
        db.Run("ALTER TABLE usage ADD COLUMN channel TEXT");
        db.Run("ALTER TABLE usage ADD COLUMN generation_ms INTEGER");
        db.Run("UPDATE devices SET usage_store=NULL, usage_next=0");
        tx.Commit();
    }

    public void Dispose() => db.Dispose();

    // MARK: 设备

    public List<SyncDevice> Devices() => db.Rows("SELECT id, name, alias, os, app, synced_at, clock_offset, address, state FROM devices ORDER BY id",
        r => new SyncDevice(r.GetString(0), r.GetString(1), r.Text(2), r.GetString(3), r.GetString(4), r.Time(5), r.GetDouble(6), r.Text(7), r.Text(8) is { } state ? SyncJson.State(state) : null));

    /// 从上次收到的地方接着拉。
    public SyncPull NextPull(string device) => db.Rows("SELECT state_hash, usage_store, usage_next, history_store, history_next FROM devices WHERE id=?1",
        r => new SyncPull(r.Text(0), new(r.Text(1), r.GetInt64(2)), new(r.Text(3), r.GetInt64(4))), device).FirstOrDefault() ?? new(null, new(null, 0), new(null, 0));

    public bool IsRemoved(string device) => db.Rows("SELECT 1 FROM removed_devices WHERE id=?1", _ => 0, device).Count > 0;
    public Dictionary<string, string> Removed() => db.Rows("SELECT id, name FROM removed_devices", r => (Id: r.GetString(0), Name: r.GetString(1))).ToDictionary(r => r.Id, r => r.Name);
    public void Rename(string device, string? alias) => db.Run("UPDATE devices SET alias=?2 WHERE id=?1", device, alias);
    /// 每台上次连上的地址，对方的广播收不到时用。移除时也留着，恢复后接着用。
    public Dictionary<string, string> LastAddresses() => db.Rows("SELECT device, address FROM last_addresses", r => (Id: r.GetString(0), Address: r.GetString(1))).ToDictionary(r => r.Id, r => r.Address);
    /// 这个地址已经是别的机器的了。
    public void ForgetLastAddress(string device) => db.Run("DELETE FROM last_addresses WHERE device=?1", device);

    /// 删掉它的全部数据，并且以后不再和它往来。
    public void Remove(string device, string name)
    {
        using var tx = db.BeginTransaction();
        db.Run("INSERT OR REPLACE INTO removed_devices VALUES (?1, ?2, (SELECT address FROM devices WHERE id=?1))", device, name);
        foreach (var table in tables) db.Run($"DELETE FROM {table} WHERE device=?1", device);
        db.Run("DELETE FROM devices WHERE id=?1", device);
        tx.Commit();
    }

    /// 返回以前手动输入的地址，恢复后接着用。
    public string? Restore(string device)
    {
        var known = db.Rows("SELECT address FROM removed_devices WHERE id=?1", r => r.Text(0), device).FirstOrDefault();
        db.Run("DELETE FROM removed_devices WHERE id=?1", device);
        return known;
    }

    static readonly string[] tables = ["usage", "samples", "cycles"];

    /// 退出同步：别的机器的数据、地址和已移除名单都不留。
    public void Clear()
    {
        using var tx = db.BeginTransaction();
        foreach (var table in (string[])[.. tables, "devices", "removed_devices", "last_addresses"]) db.Run($"DELETE FROM {table}");
        tx.Commit();
    }

    // MARK: 写入一次拉取

    /// 状态、全部行、删除和新游标在一个事务里换上。`stop` 已取消，说明期间换了码、移除了它或退出了同步，这次收到的不能写。
    public void Apply(SyncBatch batch, SyncHello from, double clockOffset, string? address, string? lastAddress, DateTimeOffset now, CancellationToken stop)
    {
        using var tx = db.BeginTransaction();
        stop.ThrowIfCancellationRequested();
        db.Run("""
            INSERT INTO devices VALUES (?1,?2,NULL,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13)
            ON CONFLICT DO UPDATE SET name=?2, os=?3, app=?4, synced_at=?5, clock_offset=?6, address=coalesce(?7, address), state=coalesce(?8, state), state_hash=?9,
                usage_store=?10, usage_next=?11, history_store=?12, history_next=?13
            """, from.Id, from.Name, from.Os, from.App, now.Ms(), clockOffset, address, batch.State is { } state ? Encoding.UTF8.GetString(SyncJson.Encode(state)) : null, batch.StateHash,
            batch.Usage.Cursor.Store, batch.Usage.Cursor.After, batch.History.Cursor.Store, batch.History.Cursor.After);
        if (lastAddress is not null) db.Run("INSERT OR REPLACE INTO last_addresses VALUES (?1,?2)", from.Id, lastAddress);
        if (batch.Usage.Replaces) db.Run("DELETE FROM usage WHERE device=?1", from.Id);
        if (batch.History.Replaces) foreach (var table in tables[1..]) db.Run($"DELETE FROM {table} WHERE device=?1", from.Id);

        // 第一次有几万行，每种语句只准备一次。
        Dictionary<string, SqliteCommand> prepared = [];
        void Run(string sql, params object?[] args)
        {
            if (!prepared.TryGetValue(sql, out var command)) command = prepared[sql] = Sql.Command(db, sql, args);
            else for (var i = 0; i < args.Length; i++) command.Parameters[i].Value = args[i] ?? DBNull.Value;
            command.ExecuteNonQuery();
        }
        try
        {
            foreach (var change in batch.Usage.Changes.Concat(batch.History.Changes))
                switch (change)
                {
                    // 不用 REPLACE：它悄悄删掉旧行，触发器看不到旧的时间，旧刻钟的合计就不会重算。
                    case SyncUsageRow r: Run("""
                        INSERT INTO usage VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12) ON CONFLICT DO UPDATE SET ts=excluded.ts, model=excluded.model, input=excluded.input, output=excluded.output,
                            cache_read=excluded.cache_read, cache_write_5m=excluded.cache_write_5m, cache_write_1h=excluded.cache_write_1h, channel=excluded.channel, generation_ms=excluded.generation_ms
                        """, from.Id, r.Source, r.Id, r.Ts, r.Model, r.Input, r.Output, r.CacheRead, r.CacheWrite5m, r.CacheWrite1h, r.Channel, r.GenerationMs); break;
                    case SyncUsageKey k: Run("DELETE FROM usage WHERE device=?1 AND source=?2 AND event_id=?3", from.Id, k.Source, k.Id); break;
                    case SyncSample s: Run("INSERT OR REPLACE INTO samples VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9)", from.Id, s.Source, s.Series, s.First, s.Last, s.Unit, s.Value, s.ResetsAt, s.Duration); break;
                    case SyncSampleKey k: Run("DELETE FROM samples WHERE device=?1 AND source=?2 AND series=?3 AND first_at=?4", from.Id, k.Source, k.Series, k.First); break;
                    case SyncCycle c: Run("INSERT OR REPLACE INTO cycles VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14)", from.Id, c.Source, c.Id, c.Window, c.Label.Encoded, c.Duration, c.ResetsAt, c.First, c.Last, c.Total, c.Peak, c.Resets, c.Samples, c.Closed ? 1 : 0); break;
                    case SyncCycleKey k: Run("DELETE FROM cycles WHERE device=?1 AND source=?2 AND id=?3", from.Id, k.Source, k.Id); break;
                }
        }
        finally { foreach (var command in prepared.Values) command.Dispose(); }
        tx.Commit();
    }

    // MARK: 读

    public void ForEachUsage(long since, long until, Action<string, SyncUsageRow> body)
    {
        using var c = Sql.Command(db, "SELECT device, source, event_id, ts, model, input, output, cache_read, cache_write_5m, cache_write_1h, channel, generation_ms FROM usage WHERE ts >= ?1 AND ts < ?2", since, until);
        using var r = c.ExecuteReader();
        while (r.Read()) body(r.GetString(0), new(r.GetString(1), r.GetString(2), r.GetInt64(3), r.Text(4), r.GetInt64(5), r.GetInt64(6), r.GetInt64(7), r.GetInt64(8), r.GetInt64(9), r.Text(10), r.Whole(11)));
    }

    /// 一个额度来源的历史，用来和别的机器合并。
    public HistoryMerge.Source History(SyncMember member) => new(member,
        db.Rows("SELECT series, unit, first_at, last_at, value, resets_at, duration_s FROM samples WHERE device=?1 AND source=?2 ORDER BY first_at",
            r => new QuotaSample(r.GetString(0), r.GetString(1), r.Time(2)!.Value, r.Time(3)!.Value, r.GetDouble(4), r.Time(5), r.Real(6)), member.Device, member.Ref),
        db.Rows("SELECT id, window, label, duration_s, resets_at, first_at, last_at, total, peak, resets, samples, closed FROM cycles WHERE device=?1 AND source=?2 ORDER BY id",
            r => new SyncCycle(member.Ref, r.GetInt64(0), r.GetString(1), Msg.Decode(r.GetString(2)), r.Real(3), r.IsDBNull(4) ? null : r.GetInt64(4), r.GetInt64(5), r.GetInt64(6),
                r.GetDouble(7), r.GetDouble(8), r.GetInt64(9), r.GetInt64(10), r.GetInt64(11) != 0), member.Device, member.Ref));
}
