using Microsoft.Data.Sqlite;

namespace PulseBar;

/// 一个额度窗口在一个重置周期内的累计消耗。
public sealed record QuotaCycle(long Id, string Provider, string Window, Msg Label, double? Duration, DateTimeOffset? CycleStart, DateTimeOffset? CycleReset,
    DateTimeOffset FirstSeen, DateTimeOffset LastSeen, double LastUsed, double SegmentPeak, double Base, double Total, double Peak, int ResetUses, int Samples, bool Closed, bool Incomplete)
{
    /// 厂商没给起止时间时，用第一次和最后一次看到的时间。
    public DateTimeOffset Start => CycleStart ?? FirstSeen;
    public DateTimeOffset End => CycleReset ?? LastSeen;
    public CycleProgress Progress => new(FirstSeen, CycleReset, Duration, LastUsed, SegmentPeak, Base, ResetUses);
    public bool IsShort => QuotaWindow.ShortWindow(Window, Duration);
}

/// 一个 5 小时窗口最近的使用记录。`Rounds` 是图上的若干轮，`Recent` 是近 7 天的，都从旧到新；没用过的时段不算一轮。
public sealed record ShortHistory(string Window, List<QuotaCycle> Rounds, List<QuotaCycle> Recent)
{
    public Msg Label => Rounds[^1].Label;
    /// 只算已结束的轮；还没有时为空。
    public double? Average => Recent.Where(r => r.Closed).Select(r => (double?)r.Total).Average();
    public int MaxedOut => Recent.Count(r => r.Peak >= 99.5);
}

/// 一个长周期窗口的历史汇总。`Completed` 是算进平均的周期数；`Projected` 是还没有结束过的周期时按进度折算的预计。
public sealed record CycleSummary(string Window, List<QuotaCycle> Cycles, int Completed, double? Average, double? Projected, QuotaCycle Peak, QuotaCycle? Current)
{
    public Msg Label => Cycles[^1].Label;
    public bool Monthly => Cycles[^1].Duration is >= 24 * 86400 || Window.Contains("month");
}

/// `quota-history.sqlite`：周期累计和原始变化点，一次刷新在同一个事务里写两张表。表结构和 macOS 版相同。
/// 每次用完就关，待机时不占内存；调用方保证同一时间只有一处在用。
public sealed class QuotaHistory : IDisposable
{
    public const int ShortChartLimit = 20;
    const int LongLimit = 52, ShortLimit = 180;
    /// 图上最多看 30 天，再往前多读一个月周期，保证那时的周期是完整的。
    internal static readonly TimeSpan Lookback = TimeSpan.FromDays(70);
    /// 结束前这么久没看到、又没用满的周期，算平均时排除。
    internal static readonly TimeSpan IncompleteTail = TimeSpan.FromHours(36);
    readonly SqliteConnection db;

    /// `providers` 是来源编号到厂商的对照，只在升级旧表时用。
    public QuotaHistory(string path, IReadOnlyDictionary<string, string>? providers = null)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        db = Sql.Open(path);
        db.Run("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;");
        if (db.Rows("SELECT 1 FROM pragma_table_info('quota_cycles') WHERE name='window_kind'", _ => 0).Count > 0) Upgrade(providers);
        db.Run(schema);
    }

    /// 周期表的时间是 UTC 秒（小数），变化点是 UTC 毫秒。
    const string schema = """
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
        CREATE TABLE IF NOT EXISTS quota_samples (
            source_id TEXT NOT NULL, series_id TEXT NOT NULL, unit TEXT NOT NULL,
            first_at INTEGER NOT NULL, last_at INTEGER NOT NULL,
            value REAL NOT NULL, resets_at INTEGER, duration_s REAL,
            PRIMARY KEY (source_id, series_id, first_at)
        ) WITHOUT ROWID;
        """;

    /// 试用版的周期表时间存毫秒，窗口名拆成种类和额度池两列。
    void Upgrade(IReadOnlyDictionary<string, string>? providers)
    {
        using var tx = db.BeginTransaction();
        db.Run("ALTER TABLE quota_cycles RENAME TO old_cycles");
        db.Run(schema);
        foreach (var (id, source, kind, name, seconds) in db.Rows("SELECT id, source_id, window_kind, window_name, duration_s FROM old_cycles", r => (r.GetInt64(0), r.GetString(1), r.GetString(2), r.Text(3), r.Real(4))))
        {
            var pool = name is null ? "" : name.StartsWith('@') ? Msg.Of(name[1..]) : name;
            var label = kind switch
            {
                "verbatim" => pool,
                "unit" => Msg.Of("window.unit", ("unit", pool)),
                _ when kind == "hours" || kind.StartsWith("scoped.") => QuotaWindow.LabelFor(seconds, name is null ? null : pool),
                _ => name is null ? Msg.Of("window." + kind) : Msg.Of("window." + kind, ("name", pool)),
            };
            db.Run("""
                INSERT INTO quota_cycles SELECT id, source_id, ?2, window_id, ?3, duration_s, start_at / 1000.0, reset_at / 1000.0, first_seen_at / 1000.0, last_seen_at / 1000.0,
                    last_used, segment_peak, base_used, total_used, peak_used, reset_uses, 1, is_closed, is_incomplete FROM old_cycles WHERE id=?1
                """, id, providers?.GetValueOrDefault(source) ?? "", label.Encoded);
        }
        db.Run("DROP TABLE old_cycles");
        tx.Commit();
    }

    public void Dispose() => db.Dispose();

    // MARK: 写入

    public void Record(string source, string provider, ProviderSnapshot snapshot, DateTimeOffset at)
    {
        var now = at.Stored();
        // Qoder 给的是套餐到期日，plan 仍是持续计量的窗口。到期前接着记，不能把到期当成重置。
        // 占位的百分比不是读数，不记。
        List<QuotaWindow> windows = [.. snapshot.Windows.Where(w => QuotaReadings.IsMeasured(provider, w) && (w.IsRecorded ||
            provider == "qoder" && w.Id == "plan" && w.ExpiresAt > now))];
        // 5 小时窗口变化太快，不记变化点。
        List<QuotaSample> readings = [.. windows.Where(w => !w.IsShort).Select(w => new QuotaSample(w.Id, QuotaSample.Percent, now, now, w.UsedPercent, w.ResetsAt?.Stored(), w.DurationSeconds)),
            .. snapshot.Amounts.Select(a => new QuotaSample($"balance:{a.Currency}:{a.Kind}", a.Currency, now, now, a.Value, null, null))];
        if (windows.Count == 0 && readings.Count == 0) return;
        using var tx = db.BeginTransaction();
        var last = db.Rows("SELECT max(at) FROM (SELECT max(last_seen_at) AS at FROM quota_cycles WHERE source_id=?1 UNION ALL SELECT max(last_at) / 1000.0 FROM quota_samples WHERE source_id=?1)", r => r.Seconds(0), source)[0];
        if (last is { } before)
        {
            if (now - before < TimeSpan.FromMinutes(-5)) throw new MsgException(Msg.Of("error.quota.clockBehind"));
            if (now <= before) return; // 校时造成的小幅回拨，下次刷新再记
        }
        foreach (var w in windows) RecordCycle(source, provider, w with { ResetsAt = w.ResetsAt?.Stored() }, now);
        RecordSamples(source, readings, now);
        tx.Commit();
    }

    void RecordCycle(string source, string provider, QuotaWindow w, DateTimeOffset now)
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
                UPDATE quota_cycles SET window_label=?2, duration_sec=?3, cycle_start_at=?4, cycle_reset_at=?5, last_seen_at=?6, last_used_pct=?7, segment_peak_pct=?8,
                    base_used_pct=?9, total_used_pct=?10, peak_used_pct=?11, reset_card_uses=?12, sample_count=sample_count + 1
                WHERE id=?1
                """, active.Id, w.Label.Encoded, p.Duration, start.Seconds(), p.ResetsAt.Seconds(), now.Seconds(), used, p.SegmentPeak, p.Base, p.Total, Math.Max(active.Peak, used), p.ResetUses);
            return;
        }
        if (active is not null)
        {
            // 换了周期：封存上一期；全程几乎没用的 5 小时窗口直接删掉。
            if (w.IsShort && active.Total < 0.5) db.Run("DELETE FROM quota_cycles WHERE id=?1", active.Id);
            else
            {
                var incomplete = !w.IsShort && active.Total < 99 && active.CycleReset is { } reset && reset - active.LastSeen > IncompleteTail;
                db.Run("UPDATE quota_cycles SET is_closed=1, is_incomplete_tail=?2 WHERE id=?1", active.Id, incomplete ? 1 : 0);
                db.Run("""
                    DELETE FROM quota_cycles WHERE source_id=?1 AND window_id=?2 AND is_closed=1 AND id NOT IN (
                        SELECT id FROM quota_cycles WHERE source_id=?1 AND window_id=?2 AND is_closed=1 ORDER BY COALESCE(cycle_reset_at, last_seen_at) DESC, id DESC LIMIT ?3)
                    """, source, w.Id, w.IsShort ? ShortLimit : LongLimit);
            }
        }
        if (idle) return;
        db.Run("""
            INSERT INTO quota_cycles (source_id, provider_id, window_id, window_label, duration_sec, cycle_start_at, cycle_reset_at, first_seen_at, last_seen_at,
                last_used_pct, segment_peak_pct, base_used_pct, total_used_pct, peak_used_pct, reset_card_uses, sample_count, is_closed, is_incomplete_tail)
            VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?8,?9,?9,0,?9,?9,0,1,0,0)
            """, source, provider, w.Id, w.Label.Encoded, w.DurationSeconds, w is { ResetsAt: { } at, DurationSeconds: > 0 and var length } ? at.AddSeconds(-length).Seconds() : null, w.ResetsAt.Seconds(), now.Seconds(), used);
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
                if (fresh.Unit == QuotaSample.Percent) merged = QuotaTrend.Merge(fresh, Samples(source, fresh.Series, now - Lookback));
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

    // MARK: 同步

    /// 打开同步时登记变化，退出时删干净。
    public void SetSync(bool on) { if (on) SyncOutbox.History(db).Enable(); else SyncOutbox.History(db).Disable(); }

    /// 发给 `device` 的一页变化。`me` 是本机的设备 ID，用来把来源换成编号。
    public SyncPage SyncPage(string device, SyncCursor cursor, string me, int limit = SyncLimits.HistoryPage)
    {
        string Ref(string source) => SyncId.Source(me, source);
        return SyncOutbox.History(db).Page<ISyncRow>(device, cursor, limit,
            r => r.GetString(0) == "s" ? new SyncSampleKey(r.GetString(1), r.GetString(2), r.GetInt64(3)) : new SyncCycleKey(r.GetString(1), long.Parse(r.GetString(2))),
            key => key switch
            {
                SyncSampleKey s => db.Rows("SELECT unit, last_at, value, resets_at, duration_s FROM quota_samples WHERE source_id=?1 AND series_id=?2 AND first_at=?3",
                    r => new SyncSample(Ref(s.Source), s.Series, r.GetString(0), s.First, r.GetInt64(1), r.GetDouble(2), r.Time(3).Ms(), r.Real(4)), s.Source, s.Series, s.First).FirstOrDefault(x => x.IsValid),
                SyncCycleKey c => db.Rows($"SELECT {columns} FROM quota_cycles WHERE id=?1", ReadCycle, c.Id)
                    .Select(x => Shared(x, Ref(c.Source))).FirstOrDefault(x => x.IsValid),
                _ => null,
            },
            key => key switch { SyncSampleKey s => s with { Source = Ref(s.Source) }, SyncCycleKey c => c with { Source = Ref(c.Source) }, _ => null });
    }

    static SyncCycle Shared(QuotaCycle c, string source) => new(source, c.Id, c.Window, c.Label, c.Duration, c.CycleReset.Ms(), c.FirstSeen.Ms(), c.LastSeen.Ms(), c.Total, c.Peak, c.ResetUses, c.Samples, c.Closed);

    /// 几台机器合并历史用的本机这一份。百分比的不限时间，否则较早的周期只能取各台记录里最大的，会漏掉重置卡；它每涨一点才多一行，一年也不多。
    public HistoryMerge.Source MergeSource(string source, SyncMember member, DateTimeOffset now) => new(member, [.. Samples(source, null, null).Where(s => s.IsKept(now))],
        [.. db.Rows($"SELECT {columns} FROM quota_cycles WHERE source_id=?1", ReadCycle, source).Select(c => Shared(c, member.Ref))]);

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
    public Dictionary<string, List<QuotaSample>> Load(string source, DateTimeOffset now) => Samples(source, null, now - Lookback).GroupBy(s => s.Series).ToDictionary(g => g.Key, g => g.ToList());

    const string columns = """
        id, provider_id, window_id, window_label, duration_sec, cycle_start_at, cycle_reset_at, first_seen_at, last_seen_at,
        last_used_pct, segment_peak_pct, base_used_pct, total_used_pct, peak_used_pct, reset_card_uses, sample_count, is_closed, is_incomplete_tail
        """;
    static QuotaCycle ReadCycle(SqliteDataReader r) => new(r.GetInt64(0), r.GetString(1), r.GetString(2), Msg.Decode(r.GetString(3)), r.Real(4), r.Seconds(5), r.Seconds(6), r.Seconds(7)!.Value, r.Seconds(8)!.Value,
        r.GetDouble(9), r.GetDouble(10), r.GetDouble(11), r.GetDouble(12), r.GetDouble(13), r.GetInt32(14), r.GetInt32(15), r.GetInt64(16) != 0, r.GetInt64(17) != 0);

    /// 当前快照里的窗口排在前面，只剩历史记录的补在后面。
    public (List<CycleSummary> Cycles, List<ShortHistory> Short) Overview(string source, IReadOnlyList<QuotaWindow> windows, DateTimeOffset now)
    {
        var ids = db.Rows("SELECT window_id FROM quota_cycles WHERE source_id=?1 GROUP BY window_id ORDER BY max(last_seen_at) DESC", r => r.GetString(0), source);
        return Overview(ids, windows, now, id => db.Rows($"SELECT {columns} FROM quota_cycles WHERE source_id=?1 AND window_id=?2 ORDER BY is_closed, COALESCE(cycle_reset_at, last_seen_at) DESC, id DESC LIMIT ?3", ReadCycle, source, id, OverviewLimit));
    }

    internal const int OverviewLimit = LongLimit + 2;

    /// `records` 给出一个窗口的各期：进行中的在最前，其余从新到旧。
    internal static (List<CycleSummary> Cycles, List<ShortHistory> Short) Overview(IEnumerable<string> known, IReadOnlyList<QuotaWindow> windows, DateTimeOffset now, Func<string, List<QuotaCycle>> records)
    {
        List<CycleSummary> cycles = [];
        List<ShortHistory> brief = [];
        foreach (var id in windows.Select(w => w.Id).Union(known))
        {
            var rows = records(id);
            if (rows.Count == 0) continue;
            if (windows.FirstOrDefault(w => w.Id == id)?.IsShort ?? rows[0].IsShort)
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
