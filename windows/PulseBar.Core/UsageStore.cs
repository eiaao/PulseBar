using Microsoft.Data.Sqlite;

namespace PulseBar;

public sealed record SourceStatus(int Logs, int BadLines, int Failures, Msg? LastError, DateTimeOffset? Latest);

/// `usage.sqlite`：每份日志各存各的结果，查询时按请求 ID 去重。表结构和 macOS 版相同，见 docs/local-usage.md。
public sealed class UsageStore : IDisposable
{
    readonly SqliteConnection db;

    /// 用 `UsageReader` 常开的连接查来源状态，不再另开一个。
    internal UsageStore(SqliteConnection connection) => db = connection;

    public UsageStore(string path)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        db = Sql.Open(path);
        Execute("""
            PRAGMA journal_mode=WAL;
            PRAGMA synchronous=NORMAL;
            PRAGMA cache_size=-1024;
            CREATE TABLE IF NOT EXISTS usage_events (
                source TEXT NOT NULL, log_id TEXT NOT NULL, event_id TEXT NOT NULL,
                ts INTEGER NOT NULL,
                session_id TEXT NOT NULL, project TEXT, model TEXT, service_tier TEXT,
                input INTEGER NOT NULL, output INTEGER NOT NULL, reasoning INTEGER,
                cache_read INTEGER NOT NULL, cache_write_5m INTEGER NOT NULL, cache_write_1h INTEGER NOT NULL,
                channel TEXT, generation_ms INTEGER,
                PRIMARY KEY (source, log_id, event_id)
            ) WITHOUT ROWID;
            CREATE INDEX IF NOT EXISTS usage_events_ts ON usage_events(ts);
            CREATE TABLE IF NOT EXISTS scan_logs (
                source TEXT NOT NULL, log_id TEXT NOT NULL, path TEXT NOT NULL,
                signature TEXT, offset INTEGER NOT NULL, tail_hash TEXT, resume_state TEXT,
                bad_lines INTEGER NOT NULL, parser_version INTEGER NOT NULL, last_error TEXT,
                PRIMARY KEY (source, log_id)
            ) WITHOUT ROWID;
            """);
        db.AddColumns("usage_events", "channel TEXT", "generation_ms INTEGER");
    }

    public void Dispose() => db.Dispose();

    SqliteCommand Command(string sql, params object?[] args) => Sql.Command(db, sql, args);
    void Execute(string sql, params object?[] args) => db.Run(sql, args);

    /// 同一请求在一份日志里只占一行，时间以外的各列。
    static readonly string[] details = ["session_id", "project", "model", "service_tier", "input", "output", "reasoning", "cache_read", "cache_write_5m", "cache_write_1h", "channel", "generation_ms"];

    /// 有哪一列不同才更新：没变的行不写，同步时就不会当成变化再发一遍。整份重读时，时间也可能更正。
    static string Upsert(bool withTime)
    {
        string[] columns = withTime ? ["ts", .. details] : details;
        // 续读时后来的一行没写渠道、耗时，不能把已经读到的冲掉。
        string New(string c) => !withTime && c is "channel" or "generation_ms" ? $"coalesce(excluded.{c}, usage_events.{c})" : $"excluded.{c}";
        return $"""
            INSERT INTO usage_events VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14,?15,?16)
            ON CONFLICT DO UPDATE SET {string.Join(", ", columns.Select(c => $"{c}={New(c)}"))}
            WHERE {string.Join(" OR ", columns.Select(c => $"usage_events.{c} IS NOT {New(c)}"))}
            """;
    }

    /// 用量和进度在同一个事务里提交。
    public void Commit(LogReadResult result, UsageLog log)
    {
        // 同一份日志里同一请求有多行：用量以最后一行为准，时间以第一行为准。
        Dictionary<string, UsageEvent> events = [];
        foreach (var e in result.Events) events[e.Id] = events.TryGetValue(e.Id, out var first) ? e with { Ts = first.Ts, Channel = e.Channel ?? first.Channel, GenerationMs = e.GenerationMs ?? first.GenerationMs } : e;
        using var tx = db.BeginTransaction();
        if (result.ReplacesAll)
            foreach (var id in db.Rows("SELECT event_id FROM usage_events WHERE source=?1 AND log_id=?2", r => r.GetString(0), log.Source.Id, log.Id))
                if (!events.ContainsKey(id)) Execute("DELETE FROM usage_events WHERE source=?1 AND log_id=?2 AND event_id=?3", log.Source.Id, log.Id, id);
        if (events.Count > 0)
        {
            using var insert = Command(Upsert(result.ReplacesAll), new object?[16]);
            foreach (var e in events.Values)
            {
                object?[] row = [log.Source.Id, log.Id, e.Id, e.Ts, e.SessionId, e.Project, e.Model, e.ServiceTier,
                    e.Input, e.Output, e.Reasoning, e.CacheRead, e.CacheWrite5m, e.CacheWrite1h, e.Channel, e.GenerationMs];
                for (var i = 0; i < row.Length; i++) insert.Parameters[i].Value = row[i] ?? DBNull.Value;
                insert.ExecuteNonQuery();
            }
        }
        var p = result.Progress;
        Execute("INSERT OR REPLACE INTO scan_logs VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,NULL)",
            log.Source.Id, log.Id, p.Path, p.Signature?.Encoded, p.Offset, p.TailHash, p.ResumeState, p.BadLines, p.ParserVersion);
        tx.Commit();
    }

    /// 只记错误，上次成功的进度和用量都不动。
    public void RecordFailure(Msg message, UsageLog log) => Execute("""
        INSERT INTO scan_logs VALUES (?1,?2,?3,NULL,0,NULL,NULL,0,?4,?5)
        ON CONFLICT DO UPDATE SET last_error=excluded.last_error
        """, log.Source.Id, log.Id, log.Path, log.Source.ParserVersion, message.Encoded);

    /// 用户移除来源时，连同它的统计一起删。
    public void Delete(string source)
    {
        using var tx = db.BeginTransaction();
        Execute("DELETE FROM usage_events WHERE source=?1", source);
        Execute("DELETE FROM scan_logs WHERE source=?1", source);
        tx.Commit();
    }

    public Dictionary<string, (LogProgress Progress, bool Failed)> LogStates(UsageSource source)
    {
        Dictionary<string, (LogProgress, bool)> states = [];
        using var c = Command("""
            SELECT log_id, path, signature, offset, tail_hash, resume_state, bad_lines, parser_version, last_error IS NOT NULL
            FROM scan_logs WHERE source=?1
            """, source.Id);
        using var r = c.ExecuteReader();
        while (r.Read())
            states[r.GetString(0)] = (new(r.GetString(1), FileSignature.Decode(Text(r, 2)), r.GetInt64(3), Text(r, 4), Text(r, 5), r.GetInt32(6), r.GetInt32(7)), r.GetInt64(8) != 0);
        return states;
    }

    static string? Text(SqliteDataReader r, int i) => r.Text(i);

    /// 去重后的请求：同一请求取 token 最多的一份，相同时按日志名取第一份。请求 ID 有几万个，要和别的机器去重时才读。
    public void ForEachEvent(long since, Action<string, UsageEvent> body, long until = long.MaxValue, bool ids = false)
    {
        using var c = Command($"""
            SELECT source, ts, model, input, output, cache_read, cache_write_5m, cache_write_1h, {(ids ? "event_id" : "''")}, channel, generation_ms
            FROM (SELECT *, row_number() OVER (
                      PARTITION BY source, event_id
                      ORDER BY input + output + cache_read + cache_write_5m + cache_write_1h DESC, log_id) AS pick
                  FROM usage_events WHERE ts >= ?1 AND ts < ?2)
            WHERE pick = 1
            """, since, until);
        using var r = c.ExecuteReader();
        // 来源和模型只有几种，共用同一个字符串，省掉几万次分配。
        Dictionary<string, string> names = [];
        string? Shared(int i)
        {
            if (Text(r, i) is not { } s) return null;
            return names.TryGetValue(s, out var known) ? known : names[s] = s;
        }
        while (r.Read())
            body(Shared(0)!, new(ids ? r.GetString(8) : "", r.GetInt64(1), "", null, Shared(2), null, r.GetInt64(3), r.GetInt64(4), null, r.GetInt64(5), r.GetInt64(6), r.GetInt64(7), Shared(9), r.Whole(10)));
    }

    /// 打开同步时登记变化，退出时删干净。
    public void SetSync(bool on) { if (on) SyncOutbox.Usage(db).Enable(); else SyncOutbox.Usage(db).Disable(); }

    /// 发给 `device` 的一页变化。`me` 是本机的设备 ID，用来把来源换成编号。
    public SyncPage SyncPage(string device, SyncCursor cursor, string me, int limit = SyncLimits.UsagePage)
    {
        SqliteCommand? pick = null;
        try
        {
            return SyncOutbox.Usage(db).Page<SyncUsageKey>(device, cursor, limit, r => new(r.GetString(0), r.GetString(1)), key =>
            {
                // 不写明索引时 SQLite 会选主键，12 万条的库取一页要十几秒。
                pick ??= Command("""
                    SELECT ts, model, input, output, cache_read, cache_write_5m, cache_write_1h, channel, generation_ms FROM usage_events INDEXED BY sync_events
                    WHERE source=?1 AND event_id=?2 ORDER BY input + output + cache_read + cache_write_5m + cache_write_1h DESC, log_id LIMIT 1
                    """, "", "");
                (pick.Parameters[0].Value, pick.Parameters[1].Value) = (key.Source, key.Id);
                using var r = pick.ExecuteReader();
                if (!r.Read()) return null;
                var row = new SyncUsageRow(SyncId.Source(me, key.Source), key.Id, r.GetInt64(0), Text(r, 1), r.GetInt64(2), r.GetInt64(3), r.GetInt64(4), r.GetInt64(5), r.GetInt64(6), Text(r, 7), r.Whole(8));
                return row.IsValid ? row : null;
            }, key => SyncLimits.Id(key.Id) ? key with { Source = SyncId.Source(me, key.Source) } : null);
        }
        finally { pick?.Dispose(); }
    }

    public Dictionary<string, SourceStatus> Status()
    {
        var latest = db.Rows("SELECT source, max(ts) FROM usage_events GROUP BY source", r => (r.GetString(0), r.Time(1))).ToDictionary(x => x.Item1, x => x.Item2);
        return LogStatus().ToDictionary(s => s.Key, s => s.Value with { Latest = latest.GetValueOrDefault(s.Key) });
    }

    /// 只有扫描情况，不含最新一条请求的时间：那要读全部明细，`UsageReader.Status` 从合计里找。
    internal Dictionary<string, SourceStatus> LogStatus()
    {
        return db.Rows("SELECT source, count(*), sum(bad_lines), count(last_error), max(last_error) FROM scan_logs GROUP BY source",
            r => (Id: r.GetString(0), Status: new SourceStatus(r.GetInt32(1), r.GetInt32(2), r.GetInt32(3), r.Text(4) is { } e ? Msg.Decode(e) : null, null)))
            .ToDictionary(x => x.Id, x => x.Status);
    }
}
