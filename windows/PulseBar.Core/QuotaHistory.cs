using Microsoft.Data.Sqlite;

namespace PulseBar;

/// 一个额度窗口在一个重置周期内的累计消耗。
public sealed record QuotaCycle(long Id, string Window, string Kind, string? Name, double? Duration, DateTimeOffset? CycleStart, DateTimeOffset? CycleReset,
    DateTimeOffset FirstSeen, DateTimeOffset LastSeen, double LastUsed, double SegmentPeak, double Base, double Total, double Peak, int ResetUses, bool Closed, bool Incomplete)
{
    /// 厂商没给起止时间时，用第一次和最后一次看到的时间。
    public DateTimeOffset Start => CycleStart ?? FirstSeen;
    public DateTimeOffset End => CycleReset ?? LastSeen;
    public CycleProgress Progress => new(FirstSeen, CycleReset, Duration, LastUsed, SegmentPeak, Base, ResetUses);
    public string Label => QuotaWindow.TextOf(Kind, Name, Duration, false);
    public bool IsShort => new QuotaWindow(Window, Kind, Name, 0, null, Duration).IsShort;
}

/// 一个 5 小时窗口最近的使用记录。`Rounds` 是图上的若干轮，`Recent` 是近 7 天的，都从旧到新；没用过的时段不算一轮。
public sealed record ShortHistory(string Window, List<QuotaCycle> Rounds, List<QuotaCycle> Recent)
{
    public string Label => Rounds[^1].Label;
    /// 只算已结束的轮；还没有时为空。
    public double? Average => Recent.Where(r => r.Closed).Select(r => (double?)r.Total).Average();
    public int MaxedOut => Recent.Count(r => r.Peak >= 99.5);
}

/// 一个长周期窗口的历史汇总。`Completed` 是算进平均的周期数；`Projected` 是还没有结束过的周期时按进度折算的预计。
public sealed record CycleSummary(string Window, List<QuotaCycle> Cycles, int Completed, double? Average, double? Projected, QuotaCycle Peak, QuotaCycle? Current)
{
    public string Label => Cycles[^1].Label;
    public bool Monthly => Cycles[^1].Duration is >= 24 * 86400 || Window.Contains("month");
}

/// `quota-history.sqlite`：周期累计和原始变化点，一次刷新在同一个事务里写两张表。
/// 每次用完就关，待机时不占内存；调用方保证同一时间只有一处在用。
public sealed class QuotaHistory : IDisposable
{
    public const int ShortChartLimit = 20;
    const int LongLimit = 52, ShortLimit = 180;
    /// 图上最多看 30 天，再往前多读一个月周期，保证那时的周期是完整的。
    static readonly TimeSpan lookback = TimeSpan.FromDays(70);
    readonly SqliteConnection db;

    public QuotaHistory(string path)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        db = Sql.Open(path);
        db.Run("""
            PRAGMA journal_mode=WAL;
            PRAGMA synchronous=NORMAL;
            CREATE TABLE IF NOT EXISTS quota_cycles (
                id INTEGER PRIMARY KEY AUTOINCREMENT, source_id TEXT NOT NULL, window_id TEXT NOT NULL, window_kind TEXT NOT NULL, window_name TEXT, duration_s REAL,
                start_at INTEGER, reset_at INTEGER, first_seen_at INTEGER NOT NULL, last_seen_at INTEGER NOT NULL,
                last_used REAL NOT NULL, segment_peak REAL NOT NULL, base_used REAL NOT NULL, total_used REAL NOT NULL, peak_used REAL NOT NULL,
                reset_uses INTEGER NOT NULL, is_closed INTEGER NOT NULL DEFAULT 0, is_incomplete INTEGER NOT NULL DEFAULT 0
            );
            CREATE INDEX IF NOT EXISTS quota_cycles_lookup ON quota_cycles(source_id, window_id, is_closed, reset_at DESC);
            CREATE TABLE IF NOT EXISTS quota_samples (
                source_id TEXT NOT NULL, series_id TEXT NOT NULL, unit TEXT NOT NULL, first_at INTEGER NOT NULL, last_at INTEGER NOT NULL,
                value REAL NOT NULL, resets_at INTEGER, duration_s REAL, PRIMARY KEY (source_id, series_id, first_at)
            ) WITHOUT ROWID;
            """);
    }

    public void Dispose() => db.Dispose();

    // MARK: 写入

    public void Record(string source, ProviderSnapshot snapshot, DateTimeOffset at)
    {
        var now = at.Stored();
        // 5 小时窗口变化太快，不记变化点。
        List<QuotaSample> readings = [.. snapshot.Windows.Where(w => !w.IsShort).Select(w => new QuotaSample(w.Id, QuotaSample.Percent, now, now, w.UsedPercent, w.ResetsAt?.Stored(), w.DurationSeconds)),
            .. snapshot.Amounts.Select(a => new QuotaSample($"balance:{a.Currency}:{a.Kind}", a.Currency, now, now, a.Value, null, null))];
        if (snapshot.Windows.Count == 0 && readings.Count == 0) return;
        using var tx = db.BeginTransaction();
        var last = db.Rows("SELECT max(at) FROM (SELECT max(last_seen_at) AS at FROM quota_cycles WHERE source_id=?1 UNION ALL SELECT max(last_at) FROM quota_samples WHERE source_id=?1)", r => r.Time(0), source)[0];
        if (last is { } before)
        {
            if (now - before < TimeSpan.FromMinutes(-5)) throw new MsgException(Msg.Of("error.quota.clockBehind"));
            if (now <= before) return; // 校时造成的小幅回拨，下次刷新再记
        }
        foreach (var w in snapshot.Windows) RecordCycle(source, w with { ResetsAt = w.ResetsAt?.Stored() }, now);
        RecordSamples(source, readings, now);
        tx.Commit();
    }

    void RecordCycle(string source, QuotaWindow w, DateTimeOffset now)
    {
        var used = Math.Max(0, w.UsedPercent);
        // 5 小时窗口空闲时不建档，免得睡觉期间产生大量空行。
        var idle = w.IsShort && used < 0.5;
        var active = db.Rows($"SELECT {columns} FROM quota_cycles WHERE source_id=?1 AND window_id=?2 AND is_closed=0 ORDER BY id DESC LIMIT 1", ReadCycle, source, w.Id).FirstOrDefault();
        if (active is not null && active.Progress.Contains(w.UsedPercent, w.ResetsAt, w.DurationSeconds, now))
        {
            var p = active.Progress.Add(used, w.ResetsAt, w.DurationSeconds);
            var start = p is { ResetsAt: { } r, Duration: > 0 and var d } ? r.AddSeconds(-d) : active.CycleStart;
            db.Run("""
                UPDATE quota_cycles SET window_kind=?2, window_name=?3, duration_s=?4, start_at=?5, reset_at=?6, last_seen_at=?7, last_used=?8, segment_peak=?9, base_used=?10, total_used=?11, peak_used=?12, reset_uses=?13
                WHERE id=?1
                """, active.Id, w.Kind, w.Name, p.Duration, start.Ms(), p.ResetsAt.Ms(), now.Ms(), used, p.SegmentPeak, p.Base, p.Total, Math.Max(active.Peak, used), p.ResetUses);
            return;
        }
        if (active is not null)
        {
            // 换了周期：封存上一期；全程几乎没用的 5 小时窗口直接删掉。
            if (w.IsShort && active.Total < 0.5) db.Run("DELETE FROM quota_cycles WHERE id=?1", active.Id);
            else
            {
                // 最后 36 小时没看到、又没用满的，算平均时排除。
                var incomplete = !w.IsShort && active.Total < 99 && active.CycleReset is { } reset && reset - active.LastSeen > TimeSpan.FromHours(36);
                db.Run("UPDATE quota_cycles SET is_closed=1, is_incomplete=?2 WHERE id=?1", active.Id, incomplete ? 1 : 0);
                db.Run("""
                    DELETE FROM quota_cycles WHERE source_id=?1 AND window_id=?2 AND is_closed=1 AND id NOT IN (
                        SELECT id FROM quota_cycles WHERE source_id=?1 AND window_id=?2 AND is_closed=1 ORDER BY COALESCE(reset_at, last_seen_at) DESC, id DESC LIMIT ?3)
                    """, source, w.Id, w.IsShort ? ShortLimit : LongLimit);
            }
        }
        if (idle) return;
        db.Run("""
            INSERT INTO quota_cycles (source_id, window_id, window_kind, window_name, duration_s, start_at, reset_at, first_seen_at, last_seen_at, last_used, segment_peak, base_used, total_used, peak_used, reset_uses)
            VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?8,?9,?9,0,?9,?9,0)
            """, source, w.Id, w.Kind, w.Name, w.DurationSeconds, w is { ResetsAt: { } at, DurationSeconds: > 0 and var length } ? at.AddSeconds(-length).Ms() : null, w.ResetsAt.Ms(), now.Ms(), used);
    }

    /// 能并进上一行就只更新它，否则新增一行。
    void RecordSamples(string source, List<QuotaSample> readings, DateTimeOffset now)
    {
        // 每个币种上次记录的时间，要在写入之前读。
        var seen = readings.Select(r => r.Unit).Where(u => u != QuotaSample.Percent).Distinct()
            .ToDictionary(u => u, u => db.Rows("SELECT max(last_at) FROM quota_samples WHERE source_id=?1 AND unit=?2", r => r.Time(0), source, u)[0]);
        foreach (var fresh in readings)
        {
            QuotaSample? merged = null;
            // 值变了一定是新的一行，不用读出整段历史。
            if (Samples(source, fresh.Series, null, 1) is [var last] && last.Value == fresh.Value)
            {
                if (fresh.Unit == QuotaSample.Percent) merged = QuotaTrend.Merge(fresh, Samples(source, fresh.Series, now - lookback));
                // 上次刷新给的是另一种形式（总额或分项）时不能并，否则看不出中间换过。
                else if (last.LastAt == seen[fresh.Unit]) merged = QuotaTrend.Merge(fresh, [last]);
            }
            if (merged is not null)
                db.Run("UPDATE quota_samples SET last_at=?4, resets_at=?5, duration_s=?6 WHERE source_id=?1 AND series_id=?2 AND first_at=?3", source, merged.Series, merged.FirstAt.Ms(), merged.LastAt.Ms(), merged.ResetsAt.Ms(), merged.Duration);
            else db.Run("INSERT INTO quota_samples VALUES (?1,?2,?3,?4,?4,?5,?6,?7)", source, fresh.Series, fresh.Unit, now.Ms(), fresh.Value, fresh.ResetsAt.Ms(), fresh.Duration);
        }
    }

    public void Delete(string source)
    {
        using var tx = db.BeginTransaction();
        db.Run("DELETE FROM quota_cycles WHERE source_id=?1", source);
        db.Run("DELETE FROM quota_samples WHERE source_id=?1", source);
        tx.Commit();
    }

    // MARK: 查询

    List<QuotaSample> Samples(string source, string? series, DateTimeOffset? since, int limit = -1)
    {
        var rows = db.Rows("""
            SELECT series_id, unit, first_at, last_at, value, resets_at, duration_s FROM quota_samples
            WHERE source_id=?1 AND (?2 IS NULL OR series_id=?2) AND last_at>=?3 ORDER BY first_at DESC LIMIT ?4
            """, r => new QuotaSample(r.GetString(0), r.GetString(1), r.Time(2)!.Value, r.Time(3)!.Value, r.GetDouble(4), r.Time(5), r.Real(6)), source, series, since?.Ms() ?? 0, limit);
        rows.Reverse();
        return rows;
    }

    /// 近期的原始变化点，按系列分组，从旧到新。
    public Dictionary<string, List<QuotaSample>> Load(string source, DateTimeOffset now) => Samples(source, null, now - lookback).GroupBy(s => s.Series).ToDictionary(g => g.Key, g => g.ToList());

    const string columns = "id, window_id, window_kind, window_name, duration_s, start_at, reset_at, first_seen_at, last_seen_at, last_used, segment_peak, base_used, total_used, peak_used, reset_uses, is_closed, is_incomplete";
    static QuotaCycle ReadCycle(SqliteDataReader r) => new(r.GetInt64(0), r.GetString(1), r.GetString(2), r.Text(3), r.Real(4), r.Time(5), r.Time(6), r.Time(7)!.Value, r.Time(8)!.Value,
        r.GetDouble(9), r.GetDouble(10), r.GetDouble(11), r.GetDouble(12), r.GetDouble(13), r.GetInt32(14), r.GetInt64(15) != 0, r.GetInt64(16) != 0);

    /// 当前快照里的窗口排在前面，只剩历史记录的补在后面。
    public (List<CycleSummary> Cycles, List<ShortHistory> Short) Overview(string source, IEnumerable<QuotaWindow> windows, DateTimeOffset now)
    {
        List<CycleSummary> cycles = [];
        List<ShortHistory> brief = [];
        var ids = windows.Select(w => w.Id).Union(db.Rows("SELECT window_id FROM quota_cycles WHERE source_id=?1 GROUP BY window_id ORDER BY max(last_seen_at) DESC", r => r.GetString(0), source));
        foreach (var id in ids)
        {
            var rows = db.Rows($"SELECT {columns} FROM quota_cycles WHERE source_id=?1 AND window_id=?2 ORDER BY is_closed, COALESCE(reset_at, last_seen_at) DESC, id DESC LIMIT ?3", ReadCycle, source, id, LongLimit + 2);
            if (rows.Count == 0) continue;
            if (rows[0].IsShort)
                brief.Add(new(id, [.. rows.Take(ShortChartLimit).Reverse()], [.. rows.Where(r => r.End > now.AddDays(-7)).Reverse()]));
            else cycles.Add(Summary(id, rows, now));
        }
        return (cycles, brief);
    }

    static CycleSummary Summary(string id, List<QuotaCycle> rows, DateTimeOffset now)
    {
        var closed = rows.Where(r => r.Closed).ToList();
        var pool = closed.Where(r => !r.Incomplete).ToList();
        if (pool.Count == 0) pool = closed;
        var current = rows.FirstOrDefault(r => !r.Closed);
        double? projected = null;
        if (pool.Count == 0 && current is { Duration: > 0 and var length, CycleReset: { } reset })
        {
            var elapsed = Math.Clamp(length - (reset - now).TotalSeconds, 0, length);
            // 至少走过 6 小时（或周期的 5%）才折算，避免刚重置时放大误差。
            if (elapsed >= 6 * 3600 || elapsed / length >= 0.05) projected = current.Total / (elapsed / length);
        }
        return new(id, [.. rows.Take(8).Reverse()], pool.Count, pool.Select(r => (double?)r.Total).Average(), projected, rows.MaxBy(r => r.Total)!, current);
    }
}
