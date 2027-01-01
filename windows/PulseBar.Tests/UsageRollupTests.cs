using Microsoft.Data.Sqlite;
using static PulseBar.TestTools;

namespace PulseBar;

/// 按刻钟的中间合计：怎么改明细，合计都和从明细重新算的一样。
public sealed class UsageRollupTests : ChineseTests
{
    const string me = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", other = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", third = "cccccccccccccccccccccccccccccccc";
    static readonly string[] others = [other, third];

    /// 本机的库，加上两台别的机器。
    sealed class Box : IDisposable
    {
        public readonly string Home = Temp();
        public string Database => Path.Combine(Home, "usage.sqlite");
        public string DevicesPath => Path.Combine(Home, sync ? "devices.sqlite" : "unused.sqlite");
        readonly bool sync;
        public readonly UsageStore Store;
        public readonly DeviceStore Devices;
        public readonly UsageReader Reader;
        public readonly UsageSource[] BuiltIn = [new("claude", LogKind.Claude, "Claude Code", "claude", ""), new("codex", LogKind.Codex, "Codex", "codex", ""), new("claude@wsl/me", LogKind.Claude, "Claude Code · WSL", "claude", "")];

        public Box(bool sync = true)
        {
            this.sync = sync;
            Store = new(Database);
            Devices = new(DevicesPath);
            Reader = new(Database, DevicesPath);
        }

        public void Dispose() { Reader.Dispose(); Devices.Dispose(); Store.Dispose(); }

        public UsageFleet Fleet(bool syncing = true, ISet<string>? disabled = null)
        {
            var fleet = new UsageFleet(me, BuiltIn.Where(b => !(disabled?.Contains(b.Id) ?? false))) { IsSyncing = syncing };
            if (!syncing) return fleet;
            foreach (var d in Devices.Devices()) fleet.Add(d, BuiltIn);
            return fleet;
        }
    }

    /// 从明细直接算：先定范围，再去重。
    static List<(SyncMember Member, UsageEvent Event)> Reference(Box box, UsageFleet fleet, UsageMerge.Scope scope)
    {
        List<UsageMerge.Item> items = [];
        box.Store.ForEachEvent(0, (id, e) =>
        {
            if (fleet.Locals.TryGetValue(id, out var member) && scope.Contains(member))
            {
                var row = SyncUsageRow.Of(member.Ref, e);
                if (!fleet.IsSyncing || row.IsValid) items.Add(new(member, fleet.Sources[member].Kind, row));
            }
        }, ids: true);
        if (fleet.IsSyncing)
            box.Devices.ForEachUsage(0, long.MaxValue, (device, row) =>
            {
                var member = new SyncMember(device, row.Source);
                if (fleet.Sources.TryGetValue(member, out var source) && scope.Contains(member)) items.Add(new(member, source.Kind, row));
            });
        // 没有打开同步时，本机的各个来源各算各的。
        return [.. (fleet.IsSyncing ? UsageMerge.Deduplicated(items) : items).Select(i => (i.Member, Row(i.Row)))];

        static UsageEvent Row(SyncUsageRow r) => new(r.Id, r.Ts, "", null, r.Model, null, r.Input, r.Output, null, r.CacheRead, r.CacheWrite5m, r.CacheWrite1h, r.Channel, r.GenerationMs);
    }

    /// 本机每条去重后的请求写着什么项目。
    static Dictionary<(string Source, string Id), UsageProject> LocalProjects(Box box)
    {
        using var db = Sql.Open(box.Database);
        return db.Rows("""
            SELECT source, event_id, project FROM (SELECT *, row_number() OVER (PARTITION BY source, event_id
                ORDER BY input + output + cache_read + cache_write_5m + cache_write_1h DESC, log_id) AS pick FROM usage_events)
            WHERE pick = 1
            """, r => (r.GetString(0), r.GetString(1), UsageProject.Root(r.Text(2))))
            .GroupBy(x => (x.Item1, x.Item2))
            .ToDictionary(g => g.Key, g => g.First().Item3 is { } path ? UsageProject.Folder(path) : UsageProject.Unknown);
    }

    /// 合计、速率、各项目、任意时间段和各台占比，都和从明细算的一样。
    void Check(Box box, UsageFleet fleet, UsageMerge.Scope scope, string note)
    {
        var zone = TimeZoneInfo.FindSystemTimeZoneById("Asia/Kathmandu");
        var summary = box.Reader.Summary(fleet, scope, now, now, zone);
        var all = Reference(box, fleet, scope);
        var starts = summary.AllDays.Select(d => UsageSummary.StartUtc(d, zone)).ToArray();
        Dictionary<UsageSummary.CellKey, UsageTotals> expected = [];
        var rates = new UsageRates(now, zone);
        foreach (var (member, e) in all.Where(x => x.Event.Ts >= starts[0]))
        {
            var day = Day(starts, e.Ts);
            var key = new UsageSummary.CellKey(day, fleet.Sources[member].Display, e.Model, e.Channel, scope.Chosen?.Contains(member) == true);
            expected[key] = expected.GetValueOrDefault(key) + UsagePricing.Totals(e);
            rates.Add(e, fleet.Sources[member].Display);
        }
        Eq($"{note} 行", summary.AllCells.Keys.OrderBy(k => k.Day).ThenBy(k => k.Source.Id).ThenBy(k => k.Model ?? "").ThenBy(k => k.Channel ?? "").ThenBy(k => k.Chosen).ToArray(),
           expected.Keys.OrderBy(k => k.Day).ThenBy(k => k.Source.Id).ThenBy(k => k.Model ?? "").ThenBy(k => k.Channel ?? "").ThenBy(k => k.Chosen).ToArray());
        foreach (var (key, want) in expected) Same($"{note} 值 {key.Day} {key.Source.Id} {key.Model}", summary.AllCells.GetValueOrDefault(key), want);
        if (summary.Rates is { } got)
        {
            Eq($"{note} 当前速率", got.Current, rates.Current);
            Eq($"{note} 每段速率", got.Buckets[..], rates.Buckets[..]);
            var axis = got.AxisTimes();
            Assert.True(axis.Count is >= 3 and <= 4 && axis.Values.All(v => v.Contains(':') || v.Contains('/')), $"{note} 速率刻度 {axis.Count}");
        }

        // 详情页的四个范围：几台机器上的同一请求只算一次，“全部”从最早的一条算起。
        var linked = box.Reader.Linked(fleet, scope, summary, null, zone, item => item.Model != "b" ? UsageShare.Counted : UsageShare.None);
        var mine = all.Where(x => x.Event.Model != "b" && x.Event.Tokens > 0).ToList();
        foreach (var (range, start) in new[] { (LinkedUsage.Range.Today, starts[^1]), (LinkedUsage.Range.SevenDays, starts[^7]), (LinkedUsage.Range.ThirtyDays, starts[^30]), (LinkedUsage.Range.All, 0) })
        {
            var want = mine.Where(x => x.Event.Ts >= start).Aggregate(new UsageTotals(), (sum, x) => sum + UsagePricing.Totals(x.Event));
            Same($"{note} 详情 {range}", linked.Periods[range].Totals, want);
            Same($"{note} 详情各模型 {range}", linked.Periods[range].Models.Aggregate(new UsageTotals(), (sum, m) => sum + m.Totals), want);
        }
        Eq($"{note} 最早", linked.Since, mine.Count == 0 ? null : TimeZoneInfo.ConvertTime(DateTimeOffset.FromUnixTimeMilliseconds(mine.Min(x => x.Event.Ts)), zone).Date);

        // 各项目加起来等于总计，token 多的在前。
        var projects = LocalProjects(box);
        // 留下的是本机的就按它自己写的；是别的机器的，找本机同一种工具里第一个也有它的。
        UsageProject ProjectOf(SyncMember member, string id)
        {
            IEnumerable<SyncMember> mine = member.Device == me ? [member] : fleet.Sources[member].Kind is not { } kind ? []
                : fleet.Sources.Where(s => s.Key.Device == me && s.Value.Kind == kind && scope.Contains(s.Key)).Select(s => s.Key);
            var found = mine.SelectMany(m => box.BuiltIn.Where(b => fleet.Locals.GetValueOrDefault(b.Id) == m)).Where(b => projects.ContainsKey((b.Id, id)) && (!fleet.IsSyncing || id.Length <= 200)).ToList();
            return found.Count > 0 ? projects[(found[0].Id, id)] : UsageProject.Remote;
        }
        foreach (var count in new[] { 1, 7, 30 })
        {
            var rows = summary.Projects(count);
            Same($"{note} 项目合计 {count}", rows.Aggregate(new UsageTotals(), (sum, r) => sum + r.Totals), summary.Totals(count));
            Assert.True(rows.Zip(rows.Skip(1)).All(p => p.First.Totals.Tokens >= p.Second.Totals.Tokens), $"{note} 项目次序");
        }
        var recent = all.Where(x => x.Event.Ts >= starts[^UsageSummary.ProjectDays]).GroupBy(x => ProjectOf(x.Member, x.Event.Id))
            .ToDictionary(g => g.Key, g => g.Aggregate(new UsageTotals(), (sum, x) => sum + UsagePricing.Totals(x.Event)));
        var shown = summary.Projects(30);
        Eq($"{note} 项目集合", shown.Select(r => r.Project.ToString()).Order().ToArray(), recent.Keys.Select(p => p.ToString()).Order().ToArray());
        foreach (var row in shown) Same($"{note} 项目 {row.Project.Path}", row.Totals, recent.GetValueOrDefault(row.Project));

        // 自选的时间段：中间七天，和快捷范围里的同几天一样。
        var (first, last) = (summary.AllDays[^10], summary.AllDays[^4]);
        var ranged = box.Reader.Between(fleet, scope, UsagePeriod.Custom(DateOnly.FromDateTime(first), DateOnly.FromDateTime(last)).At(now, zone), now, zone);
        Same($"{note} 自选", ranged.Totals(7), summary.Daily(10).Take(7).Aggregate(new UsageTotals(), (sum, d) => sum + d.Totals));
        Same($"{note} 自选各项目", ranged.Projects(7).Aggregate(new UsageTotals(), (sum, r) => sum + r.Totals), ranged.Totals(7));

        // 导出的每一行加起来，按模型都和界面上的一样；不带路径。
        var names = fleet.Devices.Append(me).Distinct().ToDictionary(d => d, d => d);
        foreach (var (count, only) in new (int, UsageProject?)[] { (1, null), (7, null), (30, null), (30, shown.LastOrDefault()?.Project) })
        {
            var page = only is null ? summary : box.Reader.Summary(fleet, scope, null, now, zone, only);
            var rows = box.Reader.Export(fleet, scope, only, summary.AllDays[^UsageSummary.ProjectDays..], count, zone, names);
            static Dictionary<string, UsageTotals> ByModel(IEnumerable<(string Key, UsageTotals Totals)> list) => list.GroupBy(x => x.Key).ToDictionary(g => g.Key, g => g.Aggregate(new UsageTotals(), (sum, x) => sum + x.Totals));
            var (got2, want2) = (ByModel(rows.Select(r => ($"{r.Source} {r.Model}", r.Totals))), ByModel(page.Models(count).Select(m => ($"{m.Source.Name} {m.Model}", m.Totals))));
            Eq($"{note} 导出 {count}", got2.Keys.Order().ToArray(), want2.Keys.Order().ToArray());
            foreach (var (key, want) in want2) Same($"{note} 导出 {count} {key}", got2[key], want);
            Assert.All(rows, r => Assert.True(r.Totals.Unpriced == 0 || r.Totals.Unpriced == r.Totals.Tokens && r.Totals.Cost == 0, $"{note} 一行里有的有价格、有的没有"));
            Assert.DoesNotContain(rows, r => r.Project is { } p && p.Contains('/') || scope.Device is { } d && d != me && r.Device == me);
        }

        var edges = new[] { now.Ms() - 3_000_001, now.Ms() - 900_000 * 3, now.Ms() - 1_700_000, now.Ms() - 5 };
        var spans = Enumerable.Zip(edges, edges[1..]).Select(p => (From: p.First, To: p.Second))
            .Concat([(From: edges[0], To: edges[3]), (From: 0L, To: edges[1]), (From: edges[2], To: long.MaxValue)]).ToList();
        var totals = box.Reader.Totals([.. spans.Select(s => new UsageReader.Span(s.From, s.To, item => item.Model != "b" && item.Channel != "other"))], fleet, scope);
        for (var i = 0; i < spans.Count; i++)
        {
            var want = all.Where(x => x.Event.Ts >= spans[i].From && x.Event.Ts < spans[i].To && x.Event.Model != "b" && x.Event.Channel != "other")
                .Aggregate(new UsageTotals(), (sum, x) => sum + UsagePricing.Totals(x.Event));
            Same($"{note} 时段 {i}", totals[i], want);
        }
        var shares = all.GroupBy(x => x.Member.Device).ToDictionary(g => g.Key, g => g.Sum(x => x.Event.Tokens)).Where(s => s.Value > 0).OrderBy(s => s.Key);
        Eq($"{note} 占比", box.Reader.Shares(fleet, scope, 0, _ => true).Where(s => s.Value > 0).OrderBy(s => s.Key), shares);
    }

    /// token 完全一致；费用是浮点数，相加的次序不同会差在 1e-15 上下。
    static void Same(string what, UsageTotals got, UsageTotals want)
    {
        Assert.True(got with { Cost = 0 } == want with { Cost = 0 } && Math.Abs(got.Cost - want.Cost) < 1e-9, $"{what}\n  得到 {got}\n  应为 {want}");
    }

    static int Day(long[] starts, long ts)
    {
        int low = 0, high = starts.Length;
        while (low < high)
        {
            var middle = (low + high) / 2;
            if (starts[middle] > ts) high = middle; else low = middle + 1;
        }
        return low - 1;
    }

    static LogProgress Progress(string path) => new(path, new FileSignature(1, 1, 1), 0, null, null, 0, 1);
    static UsageLog Log(UsageSource source, string id) => new(source, id, "/x", new(1, 1, 1));

    /// 随机地追加、整份重读、更正时间和模型、删来源、收到别的机器的数据、移除机器；每一步之后，合计都要和从明细重新算的一样。
    [Theory]
    [InlineData(0)] [InlineData(1)] [InlineData(2)] [InlineData(3)]
    public void MatchesTheRawRequestsAfterEveryChange(int seed)
    {
        var random = new Random(seed);
        const string custom = "0123456789abcdef";
        string?[] models = [null, "claude-opus-5-6", "gpt-6.2-sol", "b"];
        string?[] projects = [null, "/a", "/b"];
        UsageEvent Event(int id) => new(
            id == 0 ? new string('长', 201) : id.ToString(), // 太长的不能同步
            now.Ms() - (random.Next(2) == 0 ? random.Next(-10, 4_000_000) : random.Next(0, 2_000_000_000)),
            "s", projects[random.Next(3)], models[random.Next(4)], null,
            new[] { 1, 200_000, 300_000 }[random.Next(3)], random.Next(3), 0, 0, 0, 0,
            new[] { null, "glm", "other" }[random.Next(3)], random.Next(2) == 0 ? null : random.Next(5000));

        using var box = new Box();
        // 多数时候接着上次的游标收，旧的行还在；偶尔对方换了库，从头发。
        Dictionary<string, SyncCursor> cursors = [];
        for (var step = 0; step < 40; step++)
        {
            switch (random.Next(10))
            {
                case < 5:
                    var source = box.BuiltIn[random.Next(3)];
                    var events = Enumerable.Range(0, random.Next(9)).Select(_ => Event(random.Next(20))).ToList();
                    box.Store.Commit(new(random.Next(2) == 0, events, Progress("/x")), Log(source, $"log{random.Next(3)}"));
                    break;
                case 5:
                    box.Store.Delete(box.BuiltIn[random.Next(3)].Id);
                    break;
                case 6:
                    var gone = others[random.Next(2)];
                    cursors.Remove(gone);
                    if (box.Devices.IsRemoved(gone)) box.Devices.Restore(gone); else box.Devices.Remove(gone, "gone");
                    break;
                default:
                    var device = others[random.Next(2)];
                    box.Devices.Restore(device);
                    var known = random.Next(5) == 0 ? new(null, 0) : cursors.GetValueOrDefault(device, new(null, 0));
                    var batch = new SyncBatch(new(null, known, new(null, 0)));
                    var changes = Enumerable.Range(0, random.Next(13)).Select(_ =>
                    {
                        var from = box.BuiltIn.Append(new UsageSource(custom, LogKind.Claude, "X", "zai", "", Custom: true)).Select(s => s.Id).ToArray();
                        var picked = from[random.Next(from.Length)];
                        var made = Event(random.Next(1, 20));
                        return (ISyncRow)(random.Next(4) == 0 ? new SyncUsageKey(picked, made.Id) : SyncUsageRow.Of(picked, made));
                    }).ToList();
                    batch.Add(new("h",
                        new(now.Ms() - 1000, [], [.. box.BuiltIn.Select(b => new SyncState.UsagePart(b.Id, b.Kind.ToString().ToLowerInvariant(), b.Name, b.BrandId, true, true, false, 1)),
                            new(custom, "claude", "X", "zai", true, device == other, false, 1)]),
                        new("u", [.. changes.OfType<SyncUsageRow>()], [.. changes.OfType<SyncUsageKey>()], known.After + 1, false),
                        new("h", [], [], 1, false)));
                    cursors[device] = batch.Usage.Cursor;
                    box.Devices.Apply(batch, new(device, device, "macos", "1", 0), 0, null, null, now, default);
                    break;
            }
            if (random.Next(3) == 0) continue; // 有时隔几步才读一次
            var fleet = box.Fleet(disabled: random.Next(2) == 0 ? null : new HashSet<string> { "codex" });
            var picked = fleet.Sources.Keys.Order().Where(_ => random.Next(2) == 0).ToHashSet();
            foreach (var scope in new[] { UsageMerge.Scope.All, new UsageMerge.Scope(me), new UsageMerge.Scope(other),
                new UsageMerge.Scope(Members: picked, Chosen: picked.Where(m => m.Device == me).ToHashSet()) })
                Check(box, fleet, scope, $"{seed}/{step} {scope.Device ?? (scope.Members is { } m ? $"{m.Count} 个来源" : "全部")}");
            if (step % 9 == 0) Check(box, box.Fleet(syncing: false), UsageMerge.Scope.All, $"{seed}/{step} 没有同步");
        }
        // 改掉版本号，重新建一遍，结果不变。
        using (var db = Sql.Open(box.Database)) db.Run("UPDATE usage_rollup SET version = 'old'");
        using var fresh = new UsageReader(box.Database, box.DevicesPath);
        var fleet2 = box.Fleet();
        var before = box.Reader.Summary(fleet2, UsageMerge.Scope.All, null, now, TimeZoneInfo.Utc).Totals(126);
        Same($"{seed} 重建", fresh.Summary(fleet2, UsageMerge.Scope.All, null, now, TimeZoneInfo.Utc).Totals(126), before);
    }

    /// 对方那条请求的时间更正到别的刻钟、又挪回来、最后没了，都是接着上次的游标收：旧刻钟里的要扣掉。
    /// 从对方的日志入库一直走到本机的合计，每次都重新打开读取器。
    [Fact]
    public void IncrementalCorrectionsLeaveNothingBehind()
    {
        using var box = new Box();
        using var sender = new UsageStore(Path.Combine(Temp(), "usage.sqlite"));
        sender.SetSync(true);
        var midnight = new DateTimeOffset(now.UtcDateTime.Date, TimeSpan.Zero);
        var cursor = new SyncCursor(null, 0);
        var reference = SyncId.Source(other, "claude");
        (long Total, long Yesterday, long Today) Receive(DateTimeOffset? at, long output)
        {
            List<UsageEvent> events = at is { } t ? [new("same", t.Ms(), "s", null, "claude-opus-5-6", null, 0, output, null, 0, 0, 0)] : [];
            sender.Commit(new(true, events, Progress("/x")), Log(box.BuiltIn[0], "log"));
            var batch = new SyncBatch(new(null, cursor, new(null, 0)));
            var page = sender.SyncPage(me, cursor, other);
            batch.Add(new("h", new(now.Ms(), [], [new SyncState.UsagePart(reference, "claude", "Claude", "claude", true, true, false, 1)]), page, new("h", [], [], 1, false)));
            Assert.Equal(cursor.Store is null, batch.Usage.Replaces);
            box.Devices.Apply(batch, new(other, "Test", "macos", "1", 0), 0, null, null, now, default);
            cursor = batch.Usage.Cursor;
            using var reader = new UsageReader(box.Database, box.DevicesPath);
            var days = reader.Summary(box.Fleet(), UsageMerge.Scope.All, now, now, TimeZoneInfo.Utc).Daily(7);
            return (days.Sum(d => d.Totals.Tokens), days[^2].Totals.Tokens, days[^1].Totals.Tokens);
        }
        Assert.Equal((10, 10, 0), Receive(midnight.AddSeconds(-10), 10));
        Assert.Equal((25, 0, 25), Receive(midnight.AddSeconds(10), 25));
        Assert.Equal((7, 7, 0), Receive(midnight.AddSeconds(-10), 7));
        Assert.Equal((8, 0, 8), Receive(midnight.AddMinutes(40), 8));
        Assert.Equal((0, 0, 0), Receive(null, 0));
    }

    /// 第 2 版写同步来的更正时用 REPLACE，旧刻钟的合计会一直多着；明细是对的。升级后要自己重算好，不用清库。
    [Fact]
    public void RebuildsTotalsLeftWrongByTheOldVersion()
    {
        using var box = new Box();
        var batch = new SyncBatch(new(null, new(null, 0), new(null, 0)));
        batch.Add(new("h", new(now.Ms(), [], [new SyncState.UsagePart("claude", "claude", "Claude", "claude", true, true, false, 1)]), new("u", [new SyncUsageRow("claude", "same", now.Ms() - 7_200_000, "claude-opus-5-6", 0, 10, 0, 0, 0)], [], 1, false), new("h", [], [], 1, false)));
        box.Devices.Apply(batch, new(other, "Test", "macos", "1", 0), 0, null, null, now, default);
        long Total() { using var reader = new UsageReader(box.Database, box.DevicesPath); return reader.Summary(box.Fleet(), UsageMerge.Scope.All, now, now, TimeZoneInfo.Utc).Totals(7).Tokens; }
        Assert.Equal(10, Total());
        using (var db = Sql.Open(box.DevicesPath)) db.Run("INSERT OR REPLACE INTO usage VALUES (?1,'claude','same',?2,'claude-opus-5-6',0,25,0,0,0,NULL,NULL)", other, now.Ms() - 1000);
        Assert.Equal(35, Total()); // 旧版留下的错
        foreach (var path in new[] { box.Database, box.DevicesPath })
            using (var db = Sql.Open(path)) db.Run("UPDATE usage_rollup SET version = '2 ' || substr(version, instr(version, ' ') + 1)");
        Assert.Equal(25, Total());
        Assert.Equal(25, Total());
    }

    /// 同一对库有两个读取器：一个重算过合计，另一个也要跟着更正，不能拿旧的更正去扣新的合计。
    [Fact]
    public void ReadersFollowEachOther()
    {
        using var box = new Box();
        var batch = new SyncBatch(new(null, new(null, 0), new(null, 0)));
        batch.Add(new("h", new(now.Ms() - 1000, [], [new SyncState.UsagePart("claude", "claude", "Claude", "claude", true, true, false, 1)]), new("u", [], [], 1, false), new("h", [], [], 1, false)));
        box.Devices.Apply(batch, new(other, "Test", "macos", "1", 0), 0, null, null, now, default);
        using var second = new UsageReader(box.Database, box.DevicesPath);
        var fleet = box.Fleet();
        var ts = now.Ms() - 1000;
        using (var db = Sql.Open(box.Database)) db.Run("INSERT INTO usage_events VALUES ('claude','a','same',?1,'s','/local','claude-opus-5-6',NULL,0,10,NULL,0,0,0,NULL,NULL)", ts);
        using (var db = Sql.Open(box.DevicesPath)) db.Run("INSERT INTO usage VALUES (?1,'claude','same',?2,'claude-opus-5-6',0,20,0,0,0,NULL,NULL)", other, ts);

        void Check(UsageReader reader, long tokens)
        {
            var summary = reader.Summary(fleet, UsageMerge.Scope.All, now, now, TimeZoneInfo.Utc);
            Assert.True(summary.Totals(1).Tokens == tokens && summary.Rates?.Current.Tokens == tokens, $"{summary.Totals(1).Tokens} 应为 {tokens}");
            var projects = summary.Projects(1);
            Assert.True(projects.Count == 1 && projects[0].Project.Path == "/local" && projects[0].Totals.Tokens == tokens, "项目归属");
        }
        Check(box.Reader, 20);
        foreach (var output in new long[] { 5, 30, 7 })
        {
            using (var db = Sql.Open(box.DevicesPath)) db.Run("UPDATE usage SET output=?1", output);
            Check(second, Math.Max(10, output));
            Check(box.Reader, Math.Max(10, output));
        }
    }

    /// 一个读取器在读、另一个在重算和写：读到的都是同一版合计加同一版更正，不会扣出负数。
    [Fact]
    public async Task ReadsOneSnapshotWhileOthersRecompute()
    {
        using var box = new Box();
        var batch = new SyncBatch(new(null, new(null, 0), new(null, 0)));
        batch.Add(new("h", new(now.Ms() - 1000, [], [new SyncState.UsagePart("claude", "claude", "Claude", "claude", true, true, false, 1)]), new("u", [], [], 1, false), new("h", [], [], 1, false)));
        box.Devices.Apply(batch, new(other, "Test", "macos", "1", 0), 0, null, null, now, default);
        using var second = new UsageReader(box.Database, box.DevicesPath);
        var fleet = box.Fleet();
        var ts = now.Ms() - 1000;
        using (var db = Sql.Open(box.Database)) db.Run("INSERT INTO usage_events VALUES ('claude','a','same',?1,'s','/local','claude-opus-5-6',NULL,0,10,NULL,0,0,0,NULL,NULL)", ts);
        using (var db = Sql.Open(box.DevicesPath)) db.Run("INSERT INTO usage VALUES (?1,'claude','same',?2,'claude-opus-5-6',0,20,0,0,0,NULL,NULL)", other, ts);
        // 本机多一些不相干的历史，读两个库之间才有足够的间隔。
        using (var db = Sql.Open(box.Database)) db.Run("""
            WITH RECURSIVE seq(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM seq WHERE x < 20000)
            INSERT INTO usage_events SELECT 'claude','a','extra-' || x,?1 - 864000000 - (x % 600) * 900000,'s','/demo/' || (x / 600),'claude-opus-5-6',NULL,0,1,NULL,0,0,0,NULL,NULL FROM seq
            """, ts);

        // 一边不停地改对方那份、由另一个读取器重算，一边读。
        using var stop = new CancellationTokenSource();
        var changes = 0;
        var writing = Task.Run(() =>
        {
            using var db = Sql.Open(box.DevicesPath);
            for (; !stop.IsCancellationRequested; changes++) { db.Run("UPDATE usage SET output=?1", changes % 2 == 0 ? 5 : 20); second.Unsyncable(); Thread.Sleep(changes % 10 == 9 ? 200 : 5); } // 等锁的一方每 150 毫秒试一次，一直不空出来会超时，那不是这里要测的
        });
        var watch = System.Diagnostics.Stopwatch.StartNew();
        var step = 0;
        for (; (step < 40 || Volatile.Read(ref changes) < 40) && watch.Elapsed.TotalSeconds < 60; step++) // 按次数算，机器忙时也够
        {
            var today = box.Reader.Summary(fleet, UsageMerge.Scope.All, now, now, TimeZoneInfo.Utc);
            // 对方 5 时留本机的 10，对方 20 时留对方的；中间的值说明合计和更正不是同一版。
            Assert.True(today.Totals(1).Tokens is 10 or 20 && today.Totals(30).Tokens == today.Totals(1).Tokens + 20000, $"第 {step} 次读到 {today.Totals(1)}");
            Assert.True(today.Projects(1) is [{ Project.Path: "/local" }], $"第 {step} 次项目 {string.Join(" ", today.Projects(1))}");
            Assert.Equal(today.Totals(1).Tokens, today.Rates!.Current.Tokens);
        }
        stop.Cancel();
        await writing;
        Assert.True(changes >= 40 && step >= 40, $"只改了 {changes} 次、读了 {step} 次");
    }

    /// 日志里的空目录等于没写，归到未知项目。
    [Fact]
    public void EmptyDirectoryIsUnknown()
    {
        Eq("空目录", UsageProject.Root(""), null);
        using var box = new Box(sync: false);
        var ts = now.Ms() - 1000;
        using (var db = Sql.Open(box.Database)) db.Run("""
            INSERT INTO usage_events VALUES ('claude','a','1',?1,'s','','claude-opus-5-6',NULL,0,10,NULL,0,0,0,NULL,NULL),('claude','a','2',?1,'s',NULL,'claude-opus-5-6',NULL,0,20,NULL,0,0,0,NULL,NULL)
            """, ts);
        var rows = box.Reader.Summary(box.Fleet(syncing: false), UsageMerge.Scope.All, null, now, TimeZoneInfo.Utc).Projects(1);
        Eq("未知项目", (rows.Count, rows[0].Totals.Tokens), (1, 30L));
        Assert.True(rows[0].Project.Path is null && !rows[0].Project.IsRemote, "是未知，不是别的电脑");
    }

    // MARK: 项目

    [Fact]
    public void ProjectNamesAreShortUntilTheyClash()
    {
        var home = @"C:\Users\me";
        string[] paths = [@"C:\Users\me\shop\web", @"C:\Users\me\blog\web", @"C:\Users\me\api", @"c:/users/me", @"C:\", @"D:\x\blog\web", @"D:\Web", "/home/me/app"];
        var names = UsageProject.Names(paths.Select(UsageProject.Folder), home);
        Eq("短名", paths.Select(p => names[UsageProject.Folder(p)]), new[] { @"shop\web", @"me\blog\web", "api", "~", @"C:\", @"x\blog\web", @"D:\Web", "app" });
        // 只差大小写、斜杠、末尾分隔符、`\\?\` 前缀的是同一个目录。
        Eq("写法不同", new[] { @"D:\Work\App", "d:/work/app/", @"\\?\D:\work\app" }.Select(UsageProject.Folder).Distinct().Count(), 1);
        Eq("Linux 区分大小写", new[] { "/a/App", "/a/app" }.Select(UsageProject.Folder).Distinct().Count(), 2);
        foreach (var (directory, root) in new (string?, string?)[]
        {
            (@"D:\a\App\.claude\worktrees\fix\src", @"D:\a\App"), ("d:/a/App/.Claude/Worktrees/fix", @"D:\a\App"), (@"D:\a\App\src\", @"D:\a\App\src"), (@"D:\.claude\worktrees\x", @"D:\"),
            ("c:/", @"C:\"), ("c:", @"C:\"), ("x", "x"), ("/", "/"), ("/home/me/app/.claude/worktrees/fix", "/home/me/app"), ("/.claude/worktrees/x", "/.claude/worktrees/x"),
            (@"\\?\UNC\srv\share\app", @"\\srv\share\app"), (@"\\wsl.localhost\Ubuntu\home\me", @"\\wsl.localhost\Ubuntu\home\me"), ("", null), (null, null),
        }) Eq($"目录 {directory}", UsageProject.Root(directory), root);
    }

    /// 同一个目录的几种写法合成一行，按它筛选时也都算上。
    [Fact]
    public void SpellingsOfOneFolderAreOneProject()
    {
        using var box = new Box(sync: false);
        using (var db = Sql.Open(box.Database)) db.Run("""
            INSERT INTO usage_events VALUES ('claude','a','1',?1,'s','D:\Work\App','claude-opus-5-6',NULL,0,10,NULL,0,0,0,NULL,NULL),('claude','a','2',?1,'s','d:/work/app','claude-opus-5-6',NULL,0,20,NULL,0,0,0,NULL,NULL)
            """, now.Ms() - 1000);
        UsageSummary Read(UsageProject? project) => box.Reader.Summary(box.Fleet(syncing: false), UsageMerge.Scope.All, now, now, TimeZoneInfo.Utc, project);
        Eq("一行", Read(null).Projects(1).Select(r => $"{r.Title} {r.Totals.Tokens}"), new[] { Read(null).Projects(1)[0].Title + " 30" });
        var only = Read(UsageProject.Folder(@"D:\WORK\APP"));
        Eq("筛选", (only.Totals(1).Tokens, only.Rates!.Current.Tokens), (30L, 30L));
    }

    // MARK: 时区

    /// 任何现行时区的零点都落在 UTC 的整刻钟上，所以按刻钟存的合计换了时区也能准确分天。
    [Fact]
    public void EveryMidnightIsOnAQuarter()
    {
        foreach (var zone in TimeZones.All.Select(TimeZoneInfo.FindSystemTimeZoneById).DistinctBy(z => z.Id))
        {
            for (var day = 1_704_067_200L; day < 1_861_920_000; day += 86_400) // 2024 到 2028 年
            {
                var midnight = UsageSummary.StartUtc(TimeZoneInfo.ConvertTime(DateTimeOffset.FromUnixTimeSeconds(day), zone).Date, zone);
                Assert.True(midnight % UsageRollup.Quarter == 0, $"{zone.Id} {midnight}");
            }
        }
    }

    /// 设置里能选的时区：各地都有，每个都算得出零点，偏移写得对。
    [Fact]
    public void TimeZonesToChooseFrom()
    {
        var winter = DateTimeOffset.Parse("2026-12-24T00:00:00Z");
        Assert.True(TimeZones.All.Count > 300, $"{TimeZones.All.Count}");
        foreach (var (id, offset) in new[] { ("Asia/Shanghai", "UTC+8"), ("Asia/Kolkata", "UTC+5:30"), ("Asia/Kathmandu", "UTC+5:45"), ("Australia/Eucla", "UTC+8:45"), ("Pacific/Chatham", "UTC+13:45"), ("America/St_Johns", "UTC−3:30"), ("America/New_York", "UTC−5") })
        {
            Assert.Contains(id, TimeZones.All);
            Eq(id, TimeZones.Offset(id, winter), offset);
        }
        Eq("查塔姆群岛冬令时", TimeZones.Offset("Pacific/Chatham", winter.AddMonths(6)), "UTC+12:45");
        Assert.DoesNotContain(TimeZones.All, id => !TimeZoneInfo.TryFindSystemTimeZoneById(id, out _));
        try
        {
            Clock.Use("Asia/Kathmandu");
            Eq("按指定的", winter.Wall(), new DateTime(2026, 12, 24, 5, 45, 0));
            Clock.Use("Mars/Base");
            Eq("不认识的跟随系统", Clock.Zone.Id, TimeZoneInfo.Local.Id);
        }
        finally { Clock.Use(null); }
    }

    /// 速率图标当地的 0、6、12、18 点，偏移不是整 10 分钟的时区也有。
    [Theory]
    [InlineData("UTC")] [InlineData("Asia/Kolkata")] [InlineData("Asia/Kathmandu")] [InlineData("Pacific/Chatham")] [InlineData("America/New_York")]
    public void RateAxisTimes(string id)
    {
        var zone = TimeZoneInfo.FindSystemTimeZoneById(id);
        for (var hour = 0; hour < 24; hour += 6)
        {
            var rates = new UsageRates(now.AddHours(hour), zone);
            var times = rates.AxisTimes();
            Assert.True(times.Count is >= 3 and <= 4, $"{id} 刻度 {times.Count}");
            foreach (var index in times.Keys)
            {
                var start = rates.Start(index); // 格子按 UTC 的整 10 分钟切，当地整点落在格子里
                Assert.True(start.AddMinutes(9.999) is { Minute: < 10 } end && end.Hour % 6 == 0, $"{id} {start}");
                Assert.True(index >= 4 && index <= UsageRates.BucketCount - 5, $"{id} 贴边 {index}");
            }
        }
    }

    /// 每半小时一条：换夏令时的那天有 23、25 或 24.5 小时，都算在当天。
    [Theory]
    [InlineData("America/New_York", "2026-11-01", 50)] [InlineData("America/New_York", "2026-03-08", 46)]
    [InlineData("Australia/Lord_Howe", "2026-04-05", 49)] [InlineData("Asia/Kathmandu", "2026-04-05", 48)]
    [InlineData("Asia/Beirut", "2026-03-29", 46)] [InlineData("Atlantic/Azores", "2026-10-25", 50)]
    public void DaylightSavingDaysAreWhole(string id, string date, long requests)
    {
        using var box = new Box(sync: false);
        var zone = TimeZoneInfo.FindSystemTimeZoneById(id);
        var noon = DateTimeOffset.Parse(date + "T12:00:00Z");
        var start = TimeZoneInfo.ConvertTime(noon, zone).Date;
        var end = start.AddDays(1);
        // 按绝对时刻每半小时一条，前后各多一天，全在一个事务里写。
        using (var db = Sql.Open(box.Database))
        {
            using var tx = db.BeginTransaction();
            for (var at = noon.Ms() - 3 * 86_400_000; at < noon.Ms() + 2 * 86_400_000; at += 1_800_000)
                db.Run("INSERT INTO usage_events VALUES ('claude','l',?1,?2,'s','/p','claude-opus-5-6',NULL,0,1,NULL,0,0,0,NULL,NULL)", $"t{at}", at);
            tx.Commit();
        }
        var days = box.Reader.Summary(box.Fleet(syncing: false), UsageMerge.Scope.All, null, DateTimeOffset.FromUnixTimeMilliseconds(UsageSummary.StartUtc(end, zone)).AddHours(1), zone).Daily(2);
        Eq($"{id} {date}", (days[0].Date == start, days[0].Totals.Output), (true, requests));
    }

    /// 边界正好在零点：前一毫秒算前一天。四个范围和“每日变化”同几天加起来一样，“全部”连 18 周以前的也算，别家的模型都不算。
    [Fact]
    public void DetailRangesMatchTheDailyBars()
    {
        using var box = new Box(sync: false);
        var midnight = DateTimeOffset.Parse("2026-12-21T00:00:00Z");
        // 每条的输出各不相同，合计对得上就说明算进去的正是这几条。
        (int Days, int Offset)[] moments = [(0, 0), (0, -1), (6, 0), (6, -1), (29, 0), (29, -1), (125, 0), (125, -1), (400, 0)];
        using (var db = Sql.Open(box.Database))
        {
            void Add(string id, string model, long output, DateTimeOffset at) => db.Run("INSERT INTO usage_events VALUES ('claude','l',?1,?2,'s','/p',?3,NULL,0,?4,NULL,0,0,0,NULL,NULL)", id, at.Ms(), model, output);
            foreach (var (m, i) in moments.Select((m, i) => (m, i))) Add($"r{i}", "claude-opus-5-5", 1 << i, midnight.AddDays(-m.Days).AddMilliseconds(m.Offset));
            Add("glm", "glm-5.3", 1 << 20, midnight.AddDays(-500));
        }
        var (fleet, zone) = (box.Fleet(syncing: false), TimeZoneInfo.Utc);
        static UsageShare Mine(UsageItem item) => UsageChannel.Share(item, "claude", null);
        var summary = box.Reader.Summary(fleet, UsageMerge.Scope.All, null, midnight.AddHours(3), zone);
        var linked = box.Reader.Linked(fleet, UsageMerge.Scope.All, summary, new HashSet<string> { "claude" }, zone, Mine);
        var daily = summary.Daily(new HashSet<string> { "claude" }, item => Mine(item).Counts());
        foreach (var (range, days, count) in new[] { (LinkedUsage.Range.Today, 1, 1), (LinkedUsage.Range.SevenDays, 7, 3), (LinkedUsage.Range.ThirtyDays, 30, 5) })
        {
            Eq($"{range}", linked.Periods[range].Totals.Output, (1L << count) - 1);
            Same($"{range} 每日", linked.Periods[range].Totals, summary.AllDays[^days..].Aggregate(new UsageTotals(), (sum, d) => sum + daily.GetValueOrDefault(d)));
        }
        var all = linked.Periods[LinkedUsage.Range.All];
        Eq("全部", all.Totals.Output, (1L << 9) - 1);
        Eq("模型和来源", $"{string.Join(",", all.Models.Select(m => m.Name))} {string.Join(",", all.Sources)}", "claude-opus-5-5 Claude Code");
        Eq("最早", linked.Since, midnight.AddDays(-400).DateTime);
    }

    /// +5:45 的零点是 UTC 18:15：前一毫秒算昨天。
    [Fact]
    public void DaysAreExactInQuarterHourZones()
    {
        using var box = new Box(sync: false);
        var midnight = DateTimeOffset.Parse("2026-12-21T18:15:00Z");
        using (var db = Sql.Open(box.Database)) db.Run("""
            INSERT INTO usage_events VALUES ('claude','l','a',?1,'s','/p','claude-opus-5-6',NULL,0,3,NULL,0,0,0,NULL,NULL),('claude','l','b',?2,'s','/p','claude-opus-5-6',NULL,0,4,NULL,0,0,0,NULL,NULL)
            """, midnight.AddMilliseconds(-1).Ms(), midnight.Ms());
        long[] Days(string id)
        {
            var zone = TimeZoneInfo.FindSystemTimeZoneById(id);
            return [.. box.Reader.Summary(box.Fleet(syncing: false), UsageMerge.Scope.All, null, midnight.AddMinutes(1), zone).Daily(2).Select(d => d.Totals.Output)];
        }
        Eq("加德满都", Days("Asia/Kathmandu"), new long[] { 3, 4 });
        Eq("加尔各答", Days("Asia/Kolkata"), new long[] { 0, 7 });
        Eq("UTC", Days("UTC"), new long[] { 0, 7 });
    }
}
