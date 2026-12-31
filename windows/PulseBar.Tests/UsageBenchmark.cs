using System.Diagnostics;
using static PulseBar.TestTools;

namespace PulseBar;

/// 大数据量下的耗时和内存，平时跳过。数据的分布和 macOS 版的 UsageBenchmark 相同。要用 Release 构建，每种规模单独起一个进程，内存峰值才准。
/// 环境变量：`PB_BENCH_ONCE` 每项只测一次（旧版本一次要十几秒）；`PB_BENCH_DIR` 数据和结果放哪里，`PB_BENCH_ROWS` 请求数，`PB_BENCH_OVERLAP` 不为空时三分之一的请求来自另一台机器，其中这么多条两台都有；`PB_BENCH_FILL` 只造数据。
public sealed class UsageBenchmark
{
    static readonly string me = new('a', 32), other = new('b', 32);
    static readonly UsageSource[] builtIn = [new("claude", LogKind.Claude, "Claude Code", "claude", ""), new("codex", LogKind.Codex, "Codex", "codex", ""), new("agy", LogKind.Agy, "Antigravity CLI", "antigravity", "")];
    static string? Env(string name) => Environment.GetEnvironmentVariable(name) is { Length: > 0 } value ? value : null;

    /// 40 次请求一段会话，隔 45 秒一次，散在近 126 天里；300 个项目、8 个模型，2% 的请求在另一份日志里还有一份。
    /// 每个“一刻钟、来源、模型、项目”约 13 次请求，和真实的库相同。
    static void Fill(string home, int rows, int? overlap)
    {
        Directory.CreateDirectory(home);
        var at = DateTimeOffset.Now.Ms();
        File.WriteAllText(Path.Combine(home, "now.txt"), $"{at}");
        string[] models = ["claude-opus-5-6", "claude-sonnet-5-6", "claude-haiku-5-5", "gpt-6.2-sol", "gpt-6-astra", "gemini-4-neon-h", "glm-5.4", "some-unpriced-model"];
        var local = overlap is null ? rows : rows * 2 / 3;
        string Numbers(int from, int count) => $"""
            WITH RECURSIVE n(i) AS (SELECT {from} UNION ALL SELECT i + 1 FROM n WHERE i < {from + count - 1}),
            e AS (SELECT i, i / 40 AS s, (i / 40 * 2654435761) % 4294967296 AS h FROM n),
            m(k, name) AS (VALUES {string.Join(", ", models.Select((m, k) => $"({k}, '{m}')"))}),
            f AS (SELECT i, s, h, {at} - 1800000 - (h % 1088000) * 10000 + (i % 40) * 45000 AS ts, name FROM e JOIN m ON k = h / 7 % 8)
            """;
        const string source = "CASE h / 3 % 5 WHEN 0 THEN 'codex' WHEN 1 THEN 'agy' ELSE 'claude' END", id = "printf('msg_01%08dabcdefghijklmnopqrstuvwxyz0123456789', i)";
        new UsageStore(Path.Combine(home, "usage.sqlite")).Dispose();
        using (var db = Sql.Open(Path.Combine(home, "usage.sqlite")))
            db.Run($"""
                BEGIN;
                INSERT INTO usage_events {Numbers(0, local)} SELECT {source}, printf('C--Users-someone-project-%04d/0a1b2c3d-0000-4000-8000-%012d.jsonl', h % 300, s), {id}, ts,
                    printf('s%d', s), CASE WHEN h / 3 % 5 = 1 THEN NULL ELSE printf('C:\Users\someone\project\group-%02d\app-%04d', h % 17, h % 300) END, name, NULL, i % 900, i % 1700, NULL, (i * 37) % 150000, i % 5000, i % 300, NULL, NULL FROM f;
                INSERT INTO usage_events SELECT source, 'fork-' || log_id, event_id, ts, session_id, project, model, service_tier, input, output / 2, reasoning,
                    cache_read, cache_write_5m, cache_write_1h, channel, generation_ms FROM usage_events WHERE CAST(substr(event_id, 7, 8) AS INTEGER) % 50 = 0;
                COMMIT;
                """);
        using var devices = new DeviceStore(Path.Combine(home, "devices.sqlite"));
        if (overlap is not { } both) return;
        var batch = new SyncBatch(new(null, new(null, 0), new(null, 0)));
        batch.Add(new("h", new(at, [], [.. builtIn.Select(u => new SyncState.UsagePart(u.Id, u.Kind.ToString().ToLowerInvariant(), u.Name, u.BrandId, true, true, false, at))]), new("u", [], [], 1, false), new("h", [], [], 1, false)));
        devices.Apply(batch, new(other, "Mini", "macos", "1", at), 0, null, null, DateTimeOffset.FromUnixTimeMilliseconds(at), default);
        using var remote = Sql.Open(Path.Combine(home, "devices.sqlite"));
        remote.Run($"INSERT INTO usage {Numbers(local - both, rows - local)} SELECT '{other}', {source}, {id}, ts, name, i % 900, i % 1700, (i * 37) % 150000, i % 5000, i % 300, NULL, NULL FROM f");
    }

    [Fact] public void Run()
    {
        if (Env("PB_BENCH_ROWS") is not { } count) return;
        var (rows, overlap, root) = (int.Parse(count), Env("PB_BENCH_OVERLAP") is { } o ? int.Parse(o) : (int?)null, Env("PB_BENCH_DIR")!);
        var made = Path.Combine(root, $"{rows}-{overlap}");
        if (Env("PB_BENCH_FILL") is not null) { Fill(made, rows, overlap); return; }

        // 每次测的是副本，数据只造一次。
        var home = Path.Combine(root, $"run-{Guid.NewGuid():N}");
        Directory.CreateDirectory(home);
        foreach (var file in Directory.GetFiles(made)) File.Copy(file, Path.Combine(home, Path.GetFileName(file)));
        var (now, database, devicesPath) = (DateTimeOffset.FromUnixTimeMilliseconds(long.Parse(File.ReadAllText(Path.Combine(home, "now.txt")))), Path.Combine(home, "usage.sqlite"), Path.Combine(home, "devices.sqlite"));
        List<string> lines = [];
        try { Measure(); } finally { Directory.Delete(home, true); }
        File.WriteAllLines(Env("PB_BENCH_OUT")!, lines);

        void Measure()
        {
            static double Megabytes(long bytes) => bytes / 1048576.0;
            void Memory(string name) { using var p = Process.GetCurrentProcess(); lines.Add($"{name}\t私有 {Megabytes(p.PrivateMemorySize64):0} MB，私有峰值 {Megabytes(p.PeakPagedMemorySize64):0} MB，工作集峰值 {Megabytes(p.PeakWorkingSet64):0} MB"); }
            void Report(string name, int times, Action body)
            {
                if (Env("PB_BENCH_ONCE") is not null) times = 1;
                var all = Enumerable.Range(0, times).Select(_ => { var watch = Stopwatch.StartNew(); body(); return watch.Elapsed.TotalMilliseconds; }).Order().ToList();
                lines.Add($"{name}\t{all[times / 2]:0.0} ms");
            }

            UsageStore store = null!;
            Report("打开库（含升级表结构）", 1, () => store = new(database));
            using var devices = new DeviceStore(devicesPath);
            var fleet = new UsageFleet(me, builtIn) { IsSyncing = overlap is not null };
            foreach (var d in devices.Devices()) fleet.Add(d, builtIn);
            using var reader = new UsageReader(database, devicesPath);
            UsageSummary summary = null!;
            void Read() => summary = reader.Summary(fleet, UsageMerge.Scope.All, now, now, TimeZoneInfo.Local);
            Memory("读之前");
            Report("第一次合计", 1, Read);
            Memory("第一次合计后");
            lines.Add($"第一次的合计\t{summary.Totals(UsageSummary.DayCount).Tokens} token，${summary.Totals(UsageSummary.DayCount).Cost:0.000000}");
            Report("再次合计", 5, Read);
            var extra = 0;
            Report("来一条新请求后合计", 5, () =>
            {
                using (var db = Sql.Open(database)) db.Run("INSERT INTO usage_events VALUES ('claude','new',?1,?2,'s','C:\\p','claude-opus-5-6',NULL,1,2,NULL,3,4,5,NULL,NULL)", $"new-{extra++}", now.Ms() - 1000);
                Read();
            });
            if (overlap is not null) Report("对方来一条新请求后合计", 5, () =>
            {
                using (var db = Sql.Open(devicesPath)) db.Run("INSERT INTO usage VALUES (?1,'claude',?2,?3,'claude-opus-5-6',1,2,3,4,5,NULL,NULL)", other, $"far-{extra++}", now.Ms() - 1000);
                Read();
            });
            // 详情页：30 天里 5 小时一轮的合计。
            List<UsageReader.Span> spans = [.. Enumerable.Range(0, 144).Select(i => now.Ms() - i * 18_000_000L - 123_456).Select(end => new UsageReader.Span(end - 18_000_000, end, item => item.Model?.StartsWith("claude") == true))];
            Report("详情页 144 段合计", 3, () => reader.Totals(spans, fleet, UsageMerge.Scope.All));
            Memory("全部跑完");
            lines.Add($"最后的合计\t{summary.Totals(UsageSummary.DayCount).Tokens} token，${summary.Totals(UsageSummary.DayCount).Cost:0.000000}");
            store.Dispose();
            lines.Add($"usage.sqlite\t{Megabytes(new FileInfo(database).Length):0} MB（造好时 {Megabytes(new FileInfo(Path.Combine(made, "usage.sqlite")).Length):0} MB）");
        }
    }
}
