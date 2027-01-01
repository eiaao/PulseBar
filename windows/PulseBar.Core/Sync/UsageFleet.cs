using System.Diagnostics;
using Microsoft.Data.Sqlite;

namespace PulseBar;

/// 参加统计的用量来源：本机的，加上别的机器同步来的。只含打开的。
public sealed class UsageFleet
{
    /// `Display`：界面上归到哪一行，几台机器的同一种内置来源归到一行；`Kind`：自动发现的来源是哪种工具，跨机器去重用，
    /// 用户自己添加的目录为空；`AsOf`：统计完整到什么时候。
    public sealed record Source(UsageSource Display, string? Kind, DateTimeOffset? AsOf);

    public string Me { get; }
    /// 打开同步后，不合规的请求在本机也不算，这样每台的合计相同。
    public bool IsSyncing { get; init; }
    public Dictionary<SyncMember, Source> Sources { get; } = [];
    /// 本机的来源 ID → 编号。
    public Dictionary<string, SyncMember> Locals { get; } = [];

    static string Name(LogKind kind) => kind.ToString().ToLowerInvariant();

    public UsageFleet(string me, IEnumerable<UsageSource> local, IReadOnlyDictionary<string, DateTimeOffset>? asOf = null)
    {
        Me = me;
        foreach (var s in local)
        {
            var member = Locals[s.Id] = new(me, SyncId.Source(me, s.Id));
            Sources[member] = new(s, s.Custom ? null : Name(s.Kind), asOf?.TryGetValue(s.Id, out var at) == true ? at : null);
        }
    }

    public void Add(SyncDevice device, IReadOnlyList<UsageSource> builtIn)
    {
        foreach (var u in device.State?.Usage.Where(u => u.Enabled) ?? [])
        {
            // 对方版本较新时，可能有这一版不认识的工具。
            LogKind? kind = Enum.GetValues<LogKind>().Where(k => Name(k) == u.Kind).Select(k => (LogKind?)k).FirstOrDefault();
            var display = u.BuiltIn ? builtIn.FirstOrDefault(s => s.Kind == kind) : null;
            Sources[new(device.Id, u.Ref)] = new(display ?? new($"{device.Id}/{u.Ref}", kind ?? LogKind.Claude, $"{u.Name} · {device.Title}", u.Brand, "", Custom: true),
                u.BuiltIn ? u.Kind : null, u.AsOf is { } at ? DateTimeOffset.FromUnixTimeMilliseconds(at) : null);
        }
    }

    public IEnumerable<string> Devices => Sources.Keys.Select(m => m.Device).Distinct();
    public bool HasRemote(UsageMerge.Scope scope) => Sources.Keys.Any(m => m.Device != Me && scope.Contains(m));
}

/// 大部分用量从 `UsageRollup` 的合计里读；只有边界不在整刻钟上的那几刻钟，和近 24 小时的速率，才去读明细。
/// 查询用独立的常开连接，扫描和同步时照样能读；读到一半别人改了什么都看不到（同一份快照），更正和合计总是同一版。
public sealed class UsageReader(string usagePath, string devicesPath) : IDisposable
{
    public readonly record struct Span(long From, long To, Func<UsageItem, bool> Includes);

    /// 第一次读时才打开：演示、截图时不碰数据目录。
    SqliteConnection db = null!;
    List<UsageRollup> rollups = [];
    /// 用量页、信息条和额度详情可能同时在读，一个连接同一时间只能给一处用。
    readonly Lock gate = new();
    readonly Dictionary<string, UsageProject> projects = [];
    /// 几台机器都有的请求要怎么更正合计，按参加统计的来源和它的工具种类存。这些请求没变就一直用。
    Dictionary<string, Correction> corrections = [];
    /// `corrections` 对应第几版合计。
    long generation;

    sealed class Correction
    {
        public List<UsagePart> Parts = [];
        /// 涉及的每一份在哪一刻钟。
        public HashSet<long> Quarters = [];
    }

    public void Dispose() { lock (gate) Close(); }
    void Close() { db?.Dispose(); (db, rollups, corrections) = (null!, [], []); }

    // MARK: 更新合计

    /// 在同一份快照上读：读到一半，别的连接改了明细或合计，这里都看不到。变过的刻钟先重算好。
    T Reading<T>(Func<T> body)
    {
        lock (gate)
        {
            try { Open(); } catch { Close(); throw; } // 半开的不留，下次从头来
            var busy = Stopwatch.StartNew();
            while (true)
            {
                using (db.BeginTransaction(deferred: true)) // 只读，不占写锁
                    if (Settled()) return body();
                // 等着写的扫描和同步每 150 毫秒试一次，两批之间只空一瞬间它们抢不到，5 秒后就报错：算一秒左右停一下。
                if (busy.ElapsedMilliseconds > 1000) { Thread.Sleep(200); busy.Restart(); }
                RecomputeBatch();
            }
        }
    }

    void Open()
    {
        if (rollups.Count == 0)
        {
            using (new UsageStore(usagePath)) { } // 建表
            db = Sql.Open(usagePath);
            db.Run("PRAGMA synchronous=NORMAL");
            var local = new UsageRollup(db, UsageRollup.Kind.Local);
            local.Prepare();
            rollups = [local];
        }
        // 没有用过同步就没有这个文件，不去建它。有的话，即使现在没打开同步也要一起更新：本机新增的请求要和已经收到的比。
        if (rollups.Count == 1 && File.Exists(devicesPath))
        {
            using (new DeviceStore(devicesPath)) { } // 建表、升级
            db.Run("ATTACH ?1 AS devices", devicesPath);
            var remote = new UsageRollup(db, UsageRollup.Kind.Remote, "devices");
            remote.Prepare();
            rollups.Add(remote);
        }
    }

    /// 没有等着重算的刻钟，两个库也是同一版合计。两个库各有各的日志，一次提交是先后写进去的，可能只看到其中一个。
    bool Settled()
    {
        var generations = rollups.Select(r => r.Generation()).Distinct().ToList();
        if (generations.Count != 1 || rollups.Any(r => !r.IsClean)) return false;
        // 别的连接重算过合计：变过的刻钟已经不在 `usage_dirty` 里，这里看不到变了什么，更正只能全部重来。
        if (generations[0] != generation) (corrections, generation) = ([], generations[0]);
        return true;
    }

    /// 重算一批变过的刻钟。分批提交：第一次要算全部历史，不能让扫描和同步一直等着写。
    void RecomputeBatch()
    {
        using var tx = db.BeginTransaction();
        var latest = rollups.Max(r => r.Generation());
        if (latest != generation) corrections = [];
        foreach (var rollup in rollups)
            foreach (var item in rollup.Dirty(400))
            {
                rollup.Recompute(item);
                FindOverlaps(rollup, item);
            }
        foreach (var rollup in rollups) rollup.SetGeneration(latest + 1);
        tx.Commit();
        generation = latest + 1;
    }

    /// 不止一个来源有的请求，见 `UsageRollup` 建表处。
    IEnumerable<string> Overlaps => rollups.Select(r => $"{r.Schema}.usage_overlaps");
    string IsOverlap => "(" + string.Join(" OR ", Overlaps.Select(table => $"event_id IN (SELECT event_id FROM {table})")) + ")";

    /// 这一刻钟里有没有别的来源也有的请求。
    void FindOverlaps(UsageRollup rollup, UsageRollup.Item item)
    {
        var range = new object?[] { item.Quarter * UsageRollup.Quarter, (item.Quarter + 1) * UsageRollup.Quarter, item.Source };
        var (rows, values) = rollup.Type == UsageRollup.Kind.Local
            ? ("main.usage_events e INDEXED BY usage_events_ts WHERE ts >= ?1 AND ts < ?2 AND source = ?3", range)
            : ("devices.usage e INDEXED BY usage_ts WHERE ts >= ?1 AND ts < ?2 AND source = ?3 AND device = ?4", [.. range, item.Device]);
        void Find(string schema, string elsewhere) => db.Run($"INSERT OR IGNORE INTO {schema}.usage_overlaps SELECT event_id FROM {rows} AND {elsewhere}", values);
        if (rollup.Type == UsageRollup.Kind.Local)
        {
            Find("main", "EXISTS (SELECT 1 FROM main.usage_events o INDEXED BY usage_events_request WHERE o.event_id = e.event_id AND +o.source <> e.source)");
            if (rollups.Count > 1) Find("devices", "EXISTS (SELECT 1 FROM devices.usage o INDEXED BY usage_request WHERE o.event_id = e.event_id)");
        }
        else Find("devices", """
            (EXISTS (SELECT 1 FROM main.usage_events o INDEXED BY usage_events_request WHERE o.event_id = e.event_id)
                OR EXISTS (SELECT 1 FROM devices.usage o INDEXED BY usage_request WHERE o.event_id = e.event_id AND (o.device, o.source) <> (e.device, e.source)))
            """);
        if (corrections.Count > 0 && (corrections.Values.Any(c => c.Quarters.Contains(item.Quarter))
            || db.Rows($"SELECT 1 FROM {rows} AND {IsOverlap} LIMIT 1", r => 0, values).Count > 0)) corrections = [];
    }

    // MARK: 不止一个来源有的请求

    /// 一条请求在某台机器上的那一份。
    readonly record struct Copy(SyncMember Member, UsageEvent Event);

    /// 范围里的来源在读的时候才筛；`filter` 选出要看的请求。CROSS JOIN 固定先读左边；两半都按请求 ID 的次序出来，合起来不用再排。
    void Copies(string filter, object?[] values, UsageFleet fleet, UsageMerge.Scope scope, Action<Copy> body)
    {
        const string columns = "event_id, ts, model, input, output, cache_read, cache_write_5m, cache_write_1h, channel, generation_ms";
        string Expanded(string prefix) => string.Join(", ", columns.Split(", ").Select(c => $"{prefix}{c}"));
        var ids = "(" + string.Join(" UNION ", Overlaps.Select(table => $"SELECT event_id AS id FROM {table} {filter}")) + ")";
        var remote = rollups.Count < 2 ? "" : $"""
            UNION ALL SELECT r.device, r.source, NULL, {Expanded("r.")} FROM {ids} CROSS JOIN devices.usage r INDEXED BY usage_request ON r.event_id = id
            """;
        using var command = Sql.Command(db, $"""
            SELECT '' AS device, e.source, project, {Expanded("e.")} FROM {ids} CROSS JOIN main.usage_events e INDEXED BY usage_events_request ON e.event_id = id WHERE NOT {UsageRollup.IsLoser}
            {remote}
            ORDER BY 4
            """, values);
        using var r = command.ExecuteReader();
        var shared = new Dictionary<string, string>();
        string? Shared(int i) => r.Text(i) is not { } s ? null : shared.TryGetValue(s, out var known) ? known : shared[s] = s;
        while (r.Read())
        {
            SyncMember? member = r.GetString(0).Length == 0 ? (fleet.Locals.TryGetValue(r.GetString(1), out var local) ? local : null) : new SyncMember(r.GetString(0), r.GetString(1));
            if (member is { } m && fleet.Sources.ContainsKey(m) && scope.Contains(m))
            {
                var e = new UsageEvent(r.GetString(3), r.GetInt64(4), "", UsageProject.Root(Shared(2)), Shared(5), null,
                    r.GetInt64(6), r.GetInt64(7), null, r.GetInt64(8), r.GetInt64(9), r.GetInt64(10), Shared(11), r.Whole(12));
                if (SyncUsageRow.Of(m.Ref, e).IsValid)
                    body(new(m, e));
            }
        }
    }

    /// 同一条请求的几份里留下哪些，各算在哪个项目里。别的机器那份留下时，项目仍按本机那份写的算。
    /// 留下的那份补上了别的几份里写着的渠道和生成耗时。
    List<(Copy Copy, UsageProject Project)> Resolved(IReadOnlyList<Copy> copies, UsageFleet fleet)
    {
        var items = copies.Select(c => new UsageMerge.Item(c.Member, fleet.Sources[c.Member].Kind, SyncUsageRow.Of(c.Member.Ref, c.Event))).ToList();
        var kept = UsageMerge.Deduplicated(items).ToDictionary(i => i.Member, i => i.Row);
        var mine = new Dictionary<string, Copy>(); // 每种工具本机的那一份
        foreach (var (copy, item) in copies.Zip(items))
            if (item.Kind is { } kind && copy.Member.Device == fleet.Me) mine.TryAdd(kind, copy);
        List<(Copy, UsageProject)> result = [];
        foreach (var (copy, item) in copies.Zip(items))
        {
            if (!kept.TryGetValue(copy.Member, out var row)) continue;
            // 自己添加的目录各算各的，不能借用别人的项目；留下的就是本机的，按它自己写的。
            var own = copy.Member.Device != fleet.Me && item.Kind is { } kind && mine.TryGetValue(kind, out var local) ? local : copy;
            result.Add((copy with { Event = copy.Event with { Channel = row.Channel, GenerationMs = row.GenerationMs } }, Project(own, fleet)));
        }
        return result;
    }

    UsageProject Project(Copy copy, UsageFleet fleet) => copy.Member.Device == fleet.Me ? Project(copy.Event.Project) : UsageProject.Remote;

    /// 本机的请求算在哪个项目里。项目没有几个，同一个目录只归一一次。
    UsageProject Project(string? path) => path is null ? UsageProject.Unknown : projects.TryGetValue(path, out var known) ? known : projects[path] = UsageProject.Folder(path);

    /// 合计里每个来源各算了一次的，扣到只剩一次。
    Correction CorrectionFor(UsageFleet fleet, UsageMerge.Scope scope)
    {
        var members = fleet.Sources.Where(p => scope.Contains(p.Key)).OrderBy(p => p.Key).ToList();
        // 同一种工具只有一个来源时不会重复。没有打开同步时，本机的各个来源各算各的。
        if (!fleet.IsSyncing || members.Where(p => p.Value.Kind is not null).GroupBy(p => p.Value.Kind).All(g => g.Count() == 1)) return new();
        var kinds = string.Join(';', members.Select(p => $"{p.Key.Device}|{p.Key.Ref}={p.Value.Kind}"));
        if (corrections.TryGetValue(kinds, out var known)) return known;
        var result = new Correction();
        List<Copy> group = [];
        void Finish()
        {
            foreach (var copy in group) result.Quarters.Add(copy.Event.Ts / UsageRollup.Quarter);
            if (group.Count <= 1) return;
            var kept = Resolved(group, fleet);
            void Add(Copy copy, UsageProject project, bool positive)
            {
                var totals = UsagePricing.Totals(copy.Event);
                result.Parts.Add(new(copy.Member, copy.Event.Ts / UsageRollup.Quarter * UsageRollup.Quarter, copy.Event.Model, copy.Event.Channel, project, positive ? totals : totals.Negate()));
            }
            foreach (var copy in group)
            {
                var own = Project(copy, fleet);
                // 留下的那份补过以后的样子、算在哪个项目；被挤掉的没有。
                var (now, project) = kept.FirstOrDefault(k => k.Copy.Member == copy.Member);
                if (project is not null && project.Equals(own) && now == copy) continue;
                Add(copy, own, false);
                if (project is not null) Add(now, project, true);
            }
        }
        Copies("", [], fleet, scope, copy =>
        {
            if (group.Count > 0 && group[^1].Event.Id != copy.Event.Id) { Finish(); group = []; }
            group.Add(copy);
        });
        Finish();
        corrections[kinds] = result;
        return result;
    }

    // MARK: 读

    /// `[from, to)` 里的用量，先定范围再去重。整刻钟给合计；`edges` 里不在整刻钟上的边界，所在的那一刻钟逐条给。
    void ForEachPart(UsageFleet fleet, UsageMerge.Scope scope, long from, long to, long[] edges, Action<UsagePart> body)
    {
        var size = UsageRollup.Quarter;
        var split = edges.Append(from).Append(to).Where(t => t != long.MaxValue && t % size != 0).Select(t => t / size).ToHashSet();
        var first = from / size;
        var last = to == long.MaxValue ? long.MaxValue : (to + size - 1) / size;
        foreach (var rollup in rollups.Where(r => r.Type == UsageRollup.Kind.Local || fleet.IsSyncing))
            using (var command = Sql.Command(db, $"""
                SELECT device, source, quarter, model, project, input, output, cache_read, cache_write, cost, unpriced, channel, timed_output, generation_ms FROM {rollup.Schema}.usage_quarters
                WHERE quarter >= ?1 AND quarter < ?2 AND syncable >= ?3
                """, first, last, fleet.IsSyncing ? 1 : 0))
            using (var r = command.ExecuteReader())
                while (r.Read())
                {
                    SyncMember? member = rollup.Type == UsageRollup.Kind.Local ? (fleet.Locals.TryGetValue(r.GetString(1), out var local) ? local : null) : new SyncMember(r.GetString(0), r.GetString(1));
                    var quarter = r.GetInt64(2);
                    if (member is not { } m || !fleet.Sources.ContainsKey(m) || !scope.Contains(m) || split.Contains(quarter)) continue;
                    var project = rollup.Type == UsageRollup.Kind.Remote ? UsageProject.Remote : Project(r.Text(4));
                    body(new(m, quarter * size, r.Text(3), r.Text(11), project,
                        new UsageTotals(r.GetInt64(5), r.GetInt64(6), r.GetInt64(7), r.GetInt64(8), r.GetDouble(9), r.GetInt64(10), r.GetInt64(12), r.GetInt64(13))));
                }
        foreach (var part in CorrectionFor(fleet, scope).Parts)
            if (part.Ts / size >= first && part.Ts / size < last && !split.Contains(part.Ts / size)) body(part);
        foreach (var quarter in split)
        {
            var (qFrom, qTo) = (Math.Max(from, quarter * size), Math.Min(to, (quarter + 1) * size));
            if (qFrom >= qTo) continue;
            ForEachEvent(fleet, scope, qFrom, qTo, (member, e, project) => body(new(member, e.Ts, e.Model, e.Channel, project, UsagePricing.Totals(e))));
        }
    }

    /// `[from, to)` 里的每条请求，已经去重。只用在很短的时间段上。
    void ForEachEvent(UsageFleet fleet, UsageMerge.Scope scope, long from, long to, Action<SyncMember, UsageEvent, UsageProject> body)
    {
        List<Copy> shared = [];
        var isShared = fleet.IsSyncing ? IsOverlap : "0";
        const string columns = "event_id, ts, model, input, output, cache_read, cache_write_5m, cache_write_1h, channel, generation_ms";
        void Take(SqliteDataReader r, string source, SyncMember? member, string? project)
        {
            if (member is not { } m || !fleet.Sources.ContainsKey(m) || !scope.Contains(m)) return;
            var e = new UsageEvent(r.GetString(2), r.GetInt64(3), "", UsageProject.Root(project), r.Text(4), null,
                r.GetInt64(5), r.GetInt64(6), null, r.GetInt64(7), r.GetInt64(8), r.GetInt64(9), r.Text(10), r.Whole(11));
            if (fleet.IsSyncing && !SyncUsageRow.Of(m.Ref, e).IsValid) return;
            if (r.GetInt64(1) != 0) shared.Add(new(m, e)); else body(m, e, Project(new(m, e), fleet));
        }
        using (var command = Sql.Command(db, $"""
            SELECT source, {isShared}, {columns}, project FROM main.usage_events e INDEXED BY usage_events_ts WHERE ts >= ?1 AND ts < ?2 AND NOT {UsageRollup.IsLoser}
            """, from, to))
        using (var r = command.ExecuteReader())
            while (r.Read()) Take(r, r.GetString(0), fleet.Locals.TryGetValue(r.GetString(0), out var local) ? local : null, r.Text(12));
        if (rollups.Count > 1 && fleet.IsSyncing)
            using (var command = Sql.Command(db, $"""
                SELECT source, {isShared}, {columns}, device FROM devices.usage INDEXED BY usage_ts WHERE ts >= ?1 AND ts < ?2
                """, from, to))
            using (var r = command.ExecuteReader())
                while (r.Read()) Take(r, r.GetString(0), new SyncMember(r.GetString(12), r.GetString(0)), null);
        foreach (var copy in shared)
        {
            List<Copy> group = [];
            Copies("WHERE event_id = ?1", [copy.Event.Id], fleet, scope, group.Add);
            if (Resolved(group, fleet).FirstOrDefault(k => k.Copy.Member == copy.Member) is { Project: not null } kept) body(copy.Member, kept.Copy.Event, kept.Project);
        }
    }

    // MARK: 查询

    /// 日志的扫描情况，和每个来源最新一条请求的时间。
    public Dictionary<string, SourceStatus> Status() => Reading(() =>
    {
        var result = new UsageStore(db).LogStatus();
        foreach (var (source, quarter) in db.Rows("SELECT source, max(quarter) FROM main.usage_quarters GROUP BY source", r => (r.GetString(0), r.GetInt64(1))))
        {
            var latest = db.Rows("SELECT max(ts) FROM main.usage_events INDEXED BY usage_events_ts WHERE ts >= ?1 AND ts < ?2 AND source = ?3",
                r => (DateTimeOffset?)r.Time(0), quarter * UsageRollup.Quarter, (quarter + 1) * UsageRollup.Quarter, source).FirstOrDefault();
            if (result.TryGetValue(source, out var status)) result[source] = status with { Latest = latest };
        }
        return result;
    });

    /// `project`：每日、模型和速率只算这一个项目；各项目的合计不受它影响。
    public UsageSummary Summary(UsageFleet fleet, UsageMerge.Scope scope, DateTimeOffset? scannedAt, DateTimeOffset now, TimeZoneInfo zone, UsageProject? project = null)
    {
        var days = UsageSummary.Days(now, zone);
        var starts = days.Select(d => UsageSummary.StartUtc(d, zone)).ToArray();
        var rates = scannedAt is { } at ? new UsageRates(at, zone) : null;
        Cells cells = new(starts, UsageSummary.ProjectDays, project);
        Reading<object?>(() =>
        {
            ForEachPart(fleet, scope, starts[0], long.MaxValue, starts, part => cells.Add(part, fleet, scope));
            if (rates is not null)
            {
                var (rateFrom, rateTo) = rates.Range;
                ForEachEvent(fleet, scope, rateFrom, rateTo, (member, e, own) =>
                {
                    if (project is null || project.Equals(own)) rates.Add(e, fleet.Sources[member].Display);
                });
            }
            return null;
        });
        return new(days, cells.All, cells.Projects, rates, DayContext.Of(now, zone));
    }

    /// 选定的那段时间里每天的用量，分天、去重和项目筛选与 `Summary` 相同；没有速率。
    public UsageSummary Between(UsageFleet fleet, UsageMerge.Scope scope, UsagePeriod.Range range, DateTimeOffset now, TimeZoneInfo zone, UsageProject? project = null)
    {
        var starts = range.Days.Select(d => UsageSummary.StartUtc(d, zone)).ToArray();
        Cells cells = new(starts, starts.Length, project);
        Reading<object?>(() => { ForEachPart(fleet, scope, range.Start, range.End ?? long.MaxValue, starts, part => cells.Add(part, fleet, scope)); return null; });
        return new(range.Days, cells.All, cells.Projects, context: DayContext.Of(now, zone));
    }

    /// 按 `starts` 这些天的零点分天累加；`projectDays`：最后多少天分项目；`only`：每日和模型只算这一个项目。
    sealed class Cells(long[] starts, int projectDays, UsageProject? only)
    {
        readonly Dictionary<UsageSummary.CellKey, UsageTotals> cells = [];
        readonly Dictionary<UsageSummary.ProjectKey, UsageTotals> projects = [];

        public void Add(UsagePart part, UsageFleet fleet, UsageMerge.Scope scope)
        {
            // 按每天真实的零点划分，夏令时切换日的 23 或 25 小时也正确；时钟回拨等造成的“未来”记录归今天。
            var day = UsageSummary.PartitioningIndex(starts, part.Ts) - 1;
            if (day >= starts.Length - projectDays)
            {
                var key = new UsageSummary.ProjectKey(day, part.Project);
                projects[key] = projects.GetValueOrDefault(key) + part.Totals;
            }
            if (only is not null && !only.Equals(part.Project)) return;
            var cell = Key(day, part, fleet, scope);
            cells[cell] = cells.GetValueOrDefault(cell) + part.Totals;
        }

        /// 重复的全扣掉以后，可能留下 0 token 的行。
        public Dictionary<UsageSummary.CellKey, UsageTotals> All => cells.Where(c => c.Value.Tokens != 0).ToDictionary();
        public Dictionary<UsageSummary.ProjectKey, UsageTotals> Projects => projects.Where(c => c.Value.Tokens != 0).ToDictionary();
    }

    static UsageSummary.CellKey Key(int day, UsagePart part, UsageFleet fleet, UsageMerge.Scope scope) => new(day, fleet.Sources[part.Member].Display, part.Model, part.Channel, scope.Chosen?.Contains(part.Member) == true);
    static UsageItem Item(UsagePart part, UsageFleet fleet, UsageMerge.Scope scope) => Key(0, part, fleet, scope).Item;

    /// 详情页的用量卡片。`summary` 是“每日变化”用的那一份，只有近 18 周；更早的在这里从合计里补上，“全部”才是全部。
    /// `sources` 为空时算 `summary` 里的全部来源。
    public LinkedUsage Linked(UsageFleet fleet, UsageMerge.Scope scope, UsageSummary summary, IReadOnlySet<string>? sources, TimeZoneInfo zone, Func<UsageItem, UsageShare> share)
    {
        Dictionary<UsageSummary.CellKey, UsageTotals> earlier = [];
        Dictionary<long, long> tokens = [];
        Reading<object?>(() =>
        {
            ForEachPart(fleet, scope, 0, UsageSummary.StartUtc(summary.AllDays[0], zone), [], part =>
            {
                var cell = Key(-1, part, fleet, scope);
                if (share(cell.Item) is var how && how == UsageShare.None) return;
                earlier[cell] = earlier.GetValueOrDefault(cell) + part.Totals;
                if (how.Counts()) tokens[part.Ts] = tokens.GetValueOrDefault(part.Ts) + part.Totals.Tokens; // 几台都有的请求会先加后扣，扣完才知道这一刻钟有没有
            });
            return null;
        });
        long[] kept = [.. tokens.Where(p => p.Value != 0).Select(p => p.Key)];
        return new(summary.AllDays, summary.AllCells.Where(c => sources?.Contains(c.Key.Source.Id) != false), earlier.Where(c => c.Value.Tokens != 0),
            kept.Length == 0 ? null : TimeZoneInfo.ConvertTime(DateTimeOffset.FromUnixTimeMilliseconds(kept.Min()), zone).Date, share);
    }

    /// `days` 里最后 `last` 天，每天、每台电脑、每个来源、每种模型、每个项目一行，分天和去重与 `Summary` 相同。
    /// `days` 给界面上起项目短名用的那 30 天，或者自选的那段时间；`end`：到哪一刻为止，为空就是到现在；`names`：设备 ID → 名字。
    public List<UsageExportRow> Export(UsageFleet fleet, UsageMerge.Scope scope, UsageProject? project, DateTime[] days, int last, TimeZoneInfo zone, IReadOnlyDictionary<string, string> names, long? end = null)
    {
        var starts = days.Select(d => UsageSummary.StartUtc(d, zone)).ToArray();
        Dictionary<(int Day, SyncMember Member, string? Model, UsageProject Project), UsageTotals> cells = [];
        HashSet<UsageProject> projects = [];
        Reading<object?>(() =>
        {
            ForEachPart(fleet, scope, starts[0], end ?? long.MaxValue, starts, part =>
            {
                projects.Add(part.Project);
                var day = UsageSummary.PartitioningIndex(starts, part.Ts) - 1;
                if (day < days.Length - last || project is not null && !project.Equals(part.Project)) return;
                var key = (day, part.Member, part.Model, part.Project);
                cells[key] = cells.GetValueOrDefault(key) + part.Totals;
            });
            return null;
        });
        var titles = UsageProject.ExportNames(projects);
        return [.. cells.Where(c => c.Value.Tokens != 0)
            .Select(c => new UsageExportRow(days[c.Key.Day], names[c.Key.Member.Device], fleet.Sources[c.Key.Member].Display.Name, c.Key.Model, titles.GetValueOrDefault(c.Key.Project), c.Value))
            .OrderBy(r => r.Day).ThenBy(r => r.Device, StringComparer.Ordinal).ThenBy(r => r.Source, StringComparer.Ordinal)
            .ThenBy(r => r.Model ?? "", StringComparer.Ordinal).ThenBy(r => r.Project ?? "", StringComparer.Ordinal)];
    }

    /// 各时间段的合计，顺序和 `spans` 一致；各段可以重叠。
    public UsageTotals[] Totals(IReadOnlyList<Span> spans, UsageFleet fleet, UsageMerge.Scope scope)
    {
        var result = new UsageTotals[spans.Count];
        if (spans.Count == 0) return result;
        var from = spans.Min(s => s.From);
        var to = spans.Max(s => s.To);
        Reading<object?>(() =>
        {
            ForEachPart(fleet, scope, from, to, [.. spans.SelectMany(s => new[] { s.From, s.To })], part =>
            {
                UsageTotals? totals = null;
                for (var i = 0; i < spans.Count; i++)
                    if (part.Ts >= spans[i].From && part.Ts < spans[i].To && spans[i].Includes(Item(part, fleet, scope))) result[i] += totals ??= part.Totals;
            });
            return null;
        });
        return result;
    }

    /// 各台机器的 token 数，按去重后留下的那一份归属。
    public Dictionary<string, long> Shares(UsageFleet fleet, UsageMerge.Scope scope, long since, Func<UsageItem, bool> includes)
    {
        Dictionary<string, long> result = [];
        Reading<object?>(() =>
        {
            ForEachPart(fleet, scope, since, long.MaxValue, [], part =>
            {
                if (includes(Item(part, fleet, scope))) result[part.Member.Device] = result.GetValueOrDefault(part.Member.Device) + part.Totals.Tokens;
            });
            return null;
        });
        return result.Where(s => s.Value != 0).ToDictionary();
    }

    /// 内容超出协议限制、没有同步的请求数。
    public int Unsyncable() => Reading(() => db.Rows("SELECT total(requests) FROM main.usage_quarters WHERE syncable = 0", r => (int)r.GetInt64(0)).FirstOrDefault());
}
