using Microsoft.Data.Sqlite;

namespace PulseBar;

/// 用量的中间合计：每个来源、每一刻钟、每种模型、每个项目、每个渠道存一行合计，和明细放在同一个库里。
/// 设计见 docs/local-usage.md 第十一节。
///
/// - 粒度取 UTC 的一刻钟：现行时区和夏令时的偏移都是 15 分钟的整数倍，任何时区的零点都落在刻钟边上，换时区不用重算。
/// - 明细的增、改、删由触发器登记到 `usage_dirty`，和明细在同一个事务里；读之前把登记过的刻钟从明细整个重算，不做加减。
/// - 费用逐条请求算好再合计：长上下文加价看的是单次请求。价格表一变，全部重算。
/// - 触发器体里没写库名的表都按触发器所在的库解析，所以 `usage` 库的触发器登记到 `devices.usage_dirty`。
public sealed class UsageRollup
{
    readonly SqliteConnection db;
    readonly Kind kind;
    readonly string schema;

    public UsageRollup(SqliteConnection db, Kind kind, string schema = "main") => (this.db, this.kind, this.schema) = (db, kind, schema);

    /// 一刻钟的毫秒数。
    public const long Quarter = 900_000;
    /// 表结构、触发器、计价公式或项目的归法变了就加一，已有的合计会全部重算。
    /// 3：第 2 版收到同步来的时间更正时，旧刻钟的合计没有重算，要整个重来（macOS 版没有这个问题，不用跟着加）。
    /// 4：DeepSeek 高峰翻倍，模型名不分大小写。
    /// 5：认得 Copilot 写的 Claude 型号，Kimi Code 的型号 ID 有了价格。
    /// 7：查价格时去掉转发工具加的前缀和末尾的渠道名。
    /// 8：合计分渠道，另记有生成耗时的输出和耗时。
    public const int Version = 8;

    /// `local`：`usage.sqlite`，同一请求可能在几份日志里，只算 token 最多的一份。`remote`：`devices.sqlite`，发送方已经去过重。
    public enum Kind { Local, Remote }

    public sealed record Item(string Device, string Source, long Quarter);

    public Kind Type => kind;
    public string Schema => schema;

    string Events => kind == Kind.Local ? "usage_events" : "usage";

    /// 同一来源里还有更好的一份：token 更多，或者一样多而日志名在前。`e` 是正在看的这一份。
    public const string IsLoser = """
        EXISTS (SELECT 1 FROM main.usage_events o INDEXED BY usage_events_request WHERE o.event_id = e.event_id AND +o.source = e.source AND o.log_id <> e.log_id
            AND (o.input + o.output + o.cache_read + o.cache_write_5m + o.cache_write_1h, e.log_id) > (e.input + e.output + e.cache_read + e.cache_write_5m + e.cache_write_1h, o.log_id))
        """;

    // MARK: 建表

    /// 第一次用、升级或改了价格后调用：建好表，并把现有的明细全部登记成要重算。
    public void Prepare()
    {
        var current = $"{Version} {UsagePricing.Fingerprint}";
        if (StoredVersion() == current) return;
        using var tx = db.BeginTransaction(); // IMMEDIATE：另一个连接同时做也只有一个动表
        if (StoredVersion() != current)
        {
            db.Run(Definition());
            db.Run($"INSERT INTO {schema}.usage_rollup VALUES (?1, ?2)", current, DateTimeOffset.Now.Ms());
        }
        tx.Commit();
    }

    string? StoredVersion() => db.Rows($"SELECT 1 FROM {schema}.sqlite_master WHERE type='table' AND name='usage_rollup'", r => 0).Count > 0
        ? db.Rows($"SELECT version FROM {schema}.usage_rollup", r => r.GetString(0)).FirstOrDefault()
        : null;

    /// 第几版合计，每重算一批就变。读取器据此发现合计被别的连接更新过。
    public long Generation() => db.Rows($"SELECT generation FROM {schema}.usage_rollup", r => r.GetInt64(0)).FirstOrDefault();

    public void SetGeneration(long generation) => db.Run($"UPDATE {schema}.usage_rollup SET generation=?1", generation);

    string Definition()
    {
        string Dirty(string row) =>
            $"INSERT INTO usage_dirty VALUES ({(kind == Kind.Local ? "''" : $"{row}.device")}, {row}.source, {row}.ts / {Quarter}) ON CONFLICT DO NOTHING;";
        // 这一行，和本机别的日志里的同一请求：一份变了，另一份可能改由它计入，或者不再计入。
        string Copies(string row) => kind == Kind.Remote ? (row == "NEW" ? Dirty(row) : "") : $"""
            INSERT INTO usage_dirty SELECT '', source, ts / {Quarter} FROM usage_events WHERE event_id = {row}.event_id AND +source = {row}.source ON CONFLICT DO NOTHING;
            """;
        // 别的机器都没有这条请求了；本机的库里则是没有第二个来源有它了。
        var dropOverlap = "DELETE FROM usage_overlaps WHERE event_id = OLD.event_id AND " + (kind == Kind.Local
            ? "(SELECT count(DISTINCT source) FROM usage_events WHERE event_id = OLD.event_id) < 2;"
            : "NOT EXISTS (SELECT 1 FROM usage WHERE event_id = OLD.event_id);");
        var sql = $"""
            DROP TABLE IF EXISTS {schema}.usage_rollup;
            DROP TABLE IF EXISTS {schema}.usage_quarters;
            DROP TABLE IF EXISTS {schema}.usage_dirty;
            CREATE TABLE {schema}.usage_rollup (version TEXT NOT NULL, generation INTEGER NOT NULL);
            CREATE TABLE {schema}.usage_quarters (
                quarter INTEGER NOT NULL, device TEXT NOT NULL, source TEXT NOT NULL, n INTEGER NOT NULL,
                model TEXT, project TEXT, syncable INTEGER NOT NULL, requests INTEGER NOT NULL,
                input INTEGER NOT NULL, output INTEGER NOT NULL, cache_read INTEGER NOT NULL, cache_write INTEGER NOT NULL, cost REAL NOT NULL, unpriced INTEGER NOT NULL,
                channel TEXT, timed_output INTEGER NOT NULL, generation_ms INTEGER NOT NULL,
                PRIMARY KEY (quarter, device, source, n)
            ) WITHOUT ROWID;
            CREATE TABLE {schema}.usage_dirty (device TEXT NOT NULL, source TEXT NOT NULL, quarter INTEGER NOT NULL, PRIMARY KEY (device, source, quarter)) WITHOUT ROWID;
            CREATE INDEX IF NOT EXISTS {schema}.{Events}_request ON {Events}(event_id);
            INSERT INTO {schema}.usage_dirty SELECT DISTINCT {(kind == Kind.Local ? "''" : "device")}, source, ts / {Quarter} FROM {schema}.{Events};

            """;
        (string, string)[] triggers = [("insert", Copies("NEW")), ("update", Dirty("OLD") + Copies("NEW")), ("delete", Dirty("OLD") + Copies("OLD") + dropOverlap)];
        foreach (var (name, body) in triggers)
            sql += $"""
            DROP TRIGGER IF EXISTS {schema}.usage_dirty_{name};
            CREATE TRIGGER {schema}.usage_dirty_{name} AFTER {name} ON {Events} BEGIN {body} END;

            """;
        // 不止一个来源有的请求。宁多勿少：读的时候按来源和范围再判断。`devices.sqlite` 里的是几台机器都有的；
        // 本机的库里的是本机几个来源都有的，例如 Windows 和 WSL 各有一份 Claude Code，日志从一边拷到了另一边（macOS 版没有这种情况，也没有这张表）。
        sql += $"CREATE TABLE IF NOT EXISTS {schema}.usage_overlaps (event_id TEXT PRIMARY KEY) WITHOUT ROWID;";
        return sql;
    }

    // MARK: 重算

    public List<Item> Dirty(long limit = long.MaxValue) =>
        db.Rows($"SELECT device, source, quarter FROM {schema}.usage_dirty LIMIT ?1", r => new Item(r.GetString(0), r.GetString(1), r.GetInt64(2)), limit);

    public bool IsClean => Dirty(1).Count == 0;

    /// 从明细重算这一刻钟。在写事务里调用。
    public void Recompute(Item item)
    {
        Dictionary<(string? Model, string? Project, string? Channel, bool Syncable), (int Requests, UsageTotals Totals)> cells = [];
        ReadEvents(item, e =>
        {
            var totals = UsagePricing.Totals(e);
            var key = (e.Model, e.Project, e.Channel, kind == Kind.Remote || SyncUsageRow.Of("", e).IsValid);
            var cell = cells.GetValueOrDefault(key);
            cells[key] = (cell.Requests + 1, cell.Totals + totals);
        });
        var place = new object?[] { item.Quarter, item.Device, item.Source };
        db.Run($"DELETE FROM {schema}.usage_quarters WHERE quarter=?1 AND device=?2 AND source=?3", place);
        var n = 0;
        foreach (var (key, cell) in cells)
        {
            var t = cell.Totals;
            db.Run($"""
                INSERT INTO {schema}.usage_quarters VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14,?15,?16,?17)
                """,
                [.. place, n++, key.Model, key.Project, key.Syncable ? 1 : 0, cell.Requests, t.Input, t.Output, t.CacheRead, t.CacheWrite, t.Cost, t.Unpriced, key.Channel, t.TimedOutput, t.GenerationMs]);
        }
        db.Run($"DELETE FROM {schema}.usage_dirty WHERE device=?1 AND source=?2 AND quarter=?3", item.Device, item.Source, item.Quarter);
    }

    /// 这一刻钟里能计入的明细。本机的项目按归并后的算；别的机器同步来的没有项目。
    void ReadEvents(Item item, Action<UsageEvent> body)
    {
        var range = new object?[] { item.Quarter * Quarter, (item.Quarter + 1) * Quarter, item.Source };
        if (kind == Kind.Local)
            foreach (var e in db.Rows($"""
                SELECT event_id, ts, model, input, output, cache_read, cache_write_5m, cache_write_1h, project, channel, generation_ms
                FROM {schema}.usage_events e INDEXED BY usage_events_ts WHERE ts >= ?1 AND ts < ?2 AND source = ?3 AND NOT {IsLoser}
                """, r => new UsageEvent(r.GetString(0), r.GetInt64(1), "", UsageProject.Root(r.Text(8)), r.Text(2), null,
                    r.GetInt64(3), r.GetInt64(4), null, r.GetInt64(5), r.GetInt64(6), r.GetInt64(7), r.Text(9), r.Whole(10)), range))
                body(e);
        else
            foreach (var e in db.Rows($"""
                SELECT event_id, ts, model, input, output, cache_read, cache_write_5m, cache_write_1h, channel, generation_ms
                FROM {schema}.usage INDEXED BY usage_ts WHERE ts >= ?1 AND ts < ?2 AND source = ?3 AND device = ?4
                """, r => new UsageEvent(r.GetString(0), r.GetInt64(1), "", null, r.Text(2), null,
                    r.GetInt64(3), r.GetInt64(4), null, r.GetInt64(5), r.GetInt64(6), r.GetInt64(7), r.Text(8), r.Whole(9)), [.. range, item.Device]))
                body(e);
    }
}
