using Microsoft.Data.Sqlite;
using static PulseBar.TestTools;

namespace PulseBar;

/// 周期、变化点和每日变化的推算。样例和 macOS 版的 QuotaTrendTests 相同。
public sealed class HistoryTests : ChineseTests
{
    const double Week = 7 * 86400;
    static DateTimeOffset L(string s) => new(DateTime.Parse(s)); // 本机时区
    sealed class Box : IDisposable
    {
        public readonly string File = Path.Combine(Temp(), "h.sqlite"); public readonly QuotaHistory H;
        public Box() => H = new(File);
        public void Dispose() => H.Dispose();
        public void See(double used, DateTimeOffset at, DateTimeOffset? reset, string id = "weekly", double? dur = Week, string src = "a") => H.Record(src, "claude", new(null, at) { Windows = [new(id, QuotaWindow.LabelFor(dur), used, reset, dur)] }, at);
        public List<QuotaSample> Rows(DateTimeOffset at, string src = "a") => H.Load(src, at).GetValueOrDefault("weekly") ?? [];
        public List<QuotaCycle> Cyc(DateTimeOffset at, string id = "weekly", string src = "a") => H.Overview(src, [], at).Cycles.FirstOrDefault(c => c.Window == id)?.Cycles ?? [];
    }

    static string Amounts(QuotaTrend t) => string.Join(" ", t.Days.Where(d => d.Amount != 0).Select(d => $"{d.Date:MM-dd}:{Math.Round(d.Amount, 3)}"));

    [Fact] public void Cycles()
    {
        using (var b = new Box())
        {
            DateTimeOffset r1 = now.AddDays(2), r2 = r1.AddDays(7), r3 = r2.AddDays(7), t = r2.AddHours(12);
            b.See(20, r1.AddDays(-3), r1); b.See(64, r1.AddHours(-4), r1.AddSeconds(45)); b.See(8, r1.AddHours(2), r2); b.See(80, r2.AddHours(-6), r2); b.See(30, t, r3);
            var s = b.H.Overview("a", [], t).Cycles[0];
            Eq("周均", $"{s.Cycles.Count} {s.Completed} {s.Average} {s.Peak.Total} {s.Current.Total}", "3 2 72 80 30");
        }
        using (var b = new Box())
        {
            var r = now.AddDays(4); b.See(85, now, r); b.See(2, now.AddHours(1), r); b.See(60, now.AddDays(2), r);
            var c = b.Cyc(now.AddDays(2));
            Eq("重置卡累计", $"{c.Count} {c[0].ResetUses} {c[0].Base} {c[0].Total} {c[0].Peak}", "1 1 85 145 85");
        }
        using (var b = new Box())
        {
            b.See(36, now, now.AddDays(3.5)); var s = b.H.Overview("a", [], now).Cycles[0];
            Eq("首周预计", $"{s.Average} {s.Projected:0}", " 72");
            DateTimeOffset r1 = now.AddDays(5), r2 = r1.AddDays(7); b.See(15, now, r1, src: "b"); b.See(70, r2.AddHours(-3), r2, src: "b"); b.See(10, r2.AddHours(1), r2.AddDays(7), src: "b");
            s = b.H.Overview("b", [], r2.AddHours(1)).Cycles[0];
            Eq("缺尾不算", $"{s.Completed} {s.Average}", "1 70");
        }
        using (var b = new Box())
        {
            const double five = 5 * 3600; b.See(0, now, now.AddHours(5), "5h", five);
            Eq("空闲不建档", b.H.Overview("a", [], now).Short.Count, 0);
            b.See(40, now.AddMinutes(10), now.AddHours(5), "5h", five); var t2 = now.AddHours(5).AddMinutes(10); b.See(98, t2, now.AddHours(10), "5h", five);
            var s = b.H.Overview("a", [], t2).Short[0];
            Eq("短窗口", $"{s.Recent.Count} {s.MaxedOut} {s.Average} {string.Join(",", s.Rounds.Select(x => x.Total))}", "2 0 40 40,98");
        }
        using (var b = new Box())
        {
            void Use(string id, double u, double days) { var start = now.AddDays(-days); b.See(u, start.AddHours(5).AddMinutes(-1), start.AddHours(5), id, 5 * 3600); }
            Use("gemini-5h", 10, 9); Use("gemini-5h", 100, 2); Use("3p-5h", 80, 1.5); Use("gemini-5h", 20, 1); Use("gemini-5h", 5, .1);
            var s = b.H.Overview("a", [], now).Short.First(x => x.Window == "gemini-5h");
            Eq("近 7 天", $"{s.Recent.Count} {s.Average} {s.MaxedOut} {string.Join(",", s.Rounds.Select(x => x.Total))}", "3 60 1 10,100,20,5");
        }
        using (var b = new Box())
        {
            var r = now.AddHours(1); b.See(93, now, r, "3p-5h", 5 * 3600); b.See(0, r.AddSeconds(85), null, "3p-5h", 5 * 3600);
            var s = b.H.Overview("a", [], now).Short[0];
            Eq("自然重置", $"{s.Rounds.Count} {s.Rounds[0].ResetUses} {s.Rounds[0].Closed}", "1 0 True");
        }
    }

    [Fact] public void Samples()
    {
        var s = L("2026-12-14 00:00"); var r = s.AddDays(7);
        using (var b = new Box())
        {
            for (var i = 0; i < 5; i++) b.See(12.345, s.AddMinutes(i), r.AddSeconds(i)); b.See(13, s.AddMinutes(5), r);
            var x = b.Rows(s);
            Eq("只延长行", $"{string.Join(",", x.Select(v => v.Value))} {x[0].FirstAt == s} {x[0].LastAt == s.AddMinutes(4)}", "12.345,13 True True");
        }
        using (var b = new Box()) { b.See(20, s.AddMinutes(-1), s); b.See(20, s.AddMinutes(1), r);
        Eq("新周期新行", b.Rows(s).Count, 2); }
        using (var b = new Box())
        {
            b.See(20, s, null, "5h", 5 * 3600);
            Eq("短窗口不采样", b.H.Load("a", s).Count, 0);
            b.See(1, s, null, src: "x"); b.See(1, s, null, src: "y"); b.H.Delete("x");
            Eq("只删自己", $"{b.Rows(s, "x").Count}{b.Cyc(s, src: "x").Count}{b.Rows(s, "y").Count}{b.Cyc(s, src: "y").Count}", "0011");
            Throws("时钟回拨", () => b.See(2, s.AddHours(-1), null, src: "y"));
        }
        using (var b = new Box())
        {
            var q = s.AddDays(4); b.See(60, s, q); b.See(5, s.AddSeconds(-3), q); b.See(61, s.AddMinutes(1), q); var c = b.Cyc(s)[0];
            Eq("小回拨", $"{string.Join(",", b.Rows(s).Select(v => v.Value))} {c.Total} {c.ResetUses}", "60,61 61 0");
        }
        using (var b = new Box())
        {
            b.See(10, s, null);
            using (var other = Sql.Open(b.File)) other.Run("CREATE TRIGGER stop BEFORE INSERT ON quota_samples BEGIN SELECT RAISE(ABORT, 'stop'); END");
            Assert.Throws<SqliteException>(() => b.See(20, s.AddMinutes(1), null));
            Eq("整体撤销", b.Cyc(s)[0].Total, 10.0);
        }
        using (var b = new Box())
        {
            double[] u = [0, 40, 60, 60]; for (var i = 0; i < 4; i++) b.See(u[i], s.AddMinutes(10 * i), s.AddDays(4).AddHours(Math.Max(0, i - 1) * 4));
            var t = QuotaTrend.Quota(b.Rows(s), s.AddMinutes(50), TimeZoneInfo.Local, null)!;
            Eq("重置漂移", $"{Amounts(t)} {t.Resets.Count}", "12-14:60 0");
        }
        using (var b = new Box())
        {
            b.See(30, s, r); b.See(30, s.AddMinutes(30), r); b.See(30, s.AddMinutes(30).AddHours(25), r); var t = QuotaTrend.Quota(b.Rows(s), s.AddDays(2), TimeZoneInfo.Local, null)!;
            Eq("断开", $"{b.Rows(s).Count} {string.Join(",", t.Points.Select(p => p.Segment))} {Amounts(t)}", "2 0,0,1 ");
        }
    }

    [Fact] public void Trends()
    {
        using (var b = new Box())
        {
            var s = L("2026-11-30 00:00"); b.See(0, s.AddMinutes(-10), s); double used = 0; var t = s;
            for (var k = 0; k < 3024; k++)
            {
                t = s.AddSeconds(k * 600 + 30); if (k % 1008 == 0 || k == 1500) used = 0;
                used += k * 7919 % 13 / 100.0; b.See(Math.Max(0, used + (k % 17 == 0 ? -.4 : 0)), t, s.AddSeconds(Week * (k / 1008 + 1) + k % 3));
            }
            var trend = QuotaTrend.Quota(b.Rows(t), t, TimeZoneInfo.Local, null)!; var c = b.Cyc(t);
            Eq("三周周期", $"{c.Count} {c.Sum(x => x.ResetUses)}", "4 1");
            foreach (var x in c.Where(x => x.Total > 0)) Eq("各天之和 " + x.Start, Math.Abs(trend.Days.Where(d => d.Date >= x.Start.LocalDateTime.AddHours(-1) && d.Date < x.End.LocalDateTime.AddHours(-1)).Sum(d => d.Amount) - x.Total) <= .1, true);
        }
        var r = L("2026-12-16 12:00");
        using (var b = new Box())
        {
            b.See(50, r.AddMinutes(-20), r); b.See(60, r.AddMinutes(-10), r); b.See(55, r.AddMinutes(10), r.AddDays(7)); var t = QuotaTrend.Quota(b.Rows(r), r.AddSeconds(700), TimeZoneInfo.Local, null)!;
            Eq("新周期从零", $"{Amounts(t)} {t.Resets.Single() == r} {t.Points.Select(p => p.Segment).Distinct().Count()}", "12-16:65 True 2");
        }
        var s0 = L("2026-12-16 00:00");
        using (var b = new Box())
        {
            double[] u = [10, 80, 5, 25]; for (var i = 0; i < 4; i++) b.See(u[i], s0.AddMinutes(10 * i), s0.AddDays(7)); var t = QuotaTrend.Quota(b.Rows(s0), s0.AddMinutes(50), TimeZoneInfo.Local, null)!;
            Eq("重置卡保留", $"{Amounts(t)} {t.Resets.Single() == s0.AddMinutes(20)}", "12-16:95 True");
        }
        using (var b = new Box())
        {
            var s = L("2026-12-16 23:35"); double[] u = [40, 50, 42, 50, 51, 43]; for (var i = 0; i < 6; i++) b.See(u[i], s.AddMinutes(10 * i), s.AddDays(7)); var t = QuotaTrend.Quota(b.Rows(s), s.AddHours(1), TimeZoneInfo.Local, null)!;
            Eq("抖动", $"{Amounts(t)} {t.Resets.Count}", "12-16:10 12-17:1 0");
        }
        using (var b = new Box())
        {
            var s = L("2026-12-16 22:00"); var q = s.AddDays(4); b.See(10, s, q); b.See(12, s.AddHours(1), q); b.See(30, s.AddHours(12), q); b.See(31, s.AddHours(12).AddMinutes(10), q); var t = QuotaTrend.Quota(b.Rows(s), s.AddHours(13), TimeZoneInfo.Local, null)!;
            Eq("离线", $"{Amounts(t)} {string.Join(",", t.Days.Where(d => d.Offline).Select(d => d.Date.Day))} {string.Join(",", t.Points.Select(p => p.Segment))}", "12-16:2 12-17:19 17 0,1,2,2");
        }
        if (TimeZoneInfo.Local.Id == "Pacific Standard Time") using (var b = new Box())
        {
            var q = Iso("2026-11-05T00:00:00Z"); b.See(1, Iso("2026-11-01T06:30:00Z")!.Value, q); b.See(4, Iso("2026-11-01T07:30:00Z")!.Value, q); b.See(9, Iso("2026-11-02T07:30:00Z")!.Value, q); b.See(16, Iso("2026-11-02T08:30:00Z")!.Value, q);
            var at = Iso("2026-11-03T20:00:00Z")!.Value;
            Eq("25 小时的一天", QuotaTrend.Quota(b.Rows(at), at, TimeZoneInfo.Local, null)!.Days[^4..].Select(d => d.Amount), new[] { 0.0, 8, 7, 0 });
        }
        Forecast F(int hours, double per, double? resetIn, double from = 0)
        {
            DateTimeOffset s = L("2026-12-14 00:00"), end = s.AddHours(hours);
            return QuotaTrend.Quota([.. Enumerable.Range(0, hours + 1).Select(h => new QuotaSample("w", "percent", s.AddHours(h), s.AddHours(h), from + h * per, resetIn is { } x ? end.AddSeconds(x) : null, Week))], end, TimeZoneInfo.Local, null)!.Forecast;
        }
        Eq("预测", new object[] { F(5, 1, 86400).Kind, F(48, .5, 2 * 86400), F(48, 1, 4 * 86400), F(48, 1, 86400, 52).Kind, F(48, 1, -60).Kind, F(48, 0, null).Kind }, new object[] { ForecastKind.Collecting, new Forecast(ForecastKind.AtReset, Percent: 48), new Forecast(ForecastKind.RunsOut, L("2026-12-18 04:00")), ForecastKind.Full, ForecastKind.Stale, ForecastKind.Idle });
        using (var b = new Box())
        {
            b.See(50, r.AddMinutes(-10), r); b.See(2, r.AddMinutes(10), r.AddDays(7)); b.See(6, r.AddMinutes(20), r.AddDays(7)); b.See(9, r.AddMinutes(30), r.AddDays(7));
            Eq("1% 范围", QuotaTrend.Quota(b.Rows(r), r.AddSeconds(2000), TimeZoneInfo.Local, r.AddMinutes(25))!.Span == new QuotaTrend.Range(r, r.AddMinutes(25), 6), true);
        }
        using (var b = new Box())
        {
            DateTimeOffset f = L("2026-11-25 12:00"), s = f.AddDays(21), seen = s.AddDays(1), at = seen.AddSeconds(700); b.See(50, f.AddDays(-1), f); b.See(20, seen, s.AddDays(7)); b.See(26, seen.AddMinutes(10), s.AddDays(7));
            var t = QuotaTrend.Quota(b.Rows(seen), at, TimeZoneInfo.Local, at)!;
            Eq("跳过几周", $"{t.Resets.Single() == s} {t.Span == new QuotaTrend.Range(s, seen.AddMinutes(10), 26)} {Amounts(t)} {t.Days.Any(d => d.Offline)}", "True True 12-17:26 True");
        }
        using (var b = new Box())
        {
            DateTimeOffset f = L("2026-11-25 12:00"), seen = f.AddDays(14), at = seen.AddSeconds(700); b.See(50, f.AddMinutes(-10), f, dur: null); b.See(20, seen, seen.AddDays(7), dur: null); b.See(26, seen.AddMinutes(10), seen.AddDays(7), dur: null);
            var t = QuotaTrend.Quota(b.Rows(at), at, TimeZoneInfo.Local, at)!;
            Eq("未知起点", $"{t.Resets.Single() == seen} {t.Span == new QuotaTrend.Range(seen, seen.AddMinutes(10), 6)}", "True True");
        }
    }

    [Fact] public void Randomised()
    {
        for (var seed = 0; seed < 8; seed++)
        {
            var g = new Random(seed); using var b = new Box(); var t = L("2026-11-20 00:00"); double used = 0; var reset = t.AddDays(7); List<QuotaSample> raw = [];
            for (var i = 0; i < 400; i++)
            {
                t = t.AddSeconds(new[] { 120, 600, 1700, 1900, 40000 }[g.Next(12) < 10 ? g.Next(3) : 3 + g.Next(2)]); if (t >= reset) { reset = reset.AddDays(7); used = 0; }
                if (g.Next(3) == 0) used += g.Next(6); if (g.Next(60) == 0) used = 0; reset = reset.AddSeconds((g.Next(5) - 2) * (g.Next(2) == 0 ? 3600 : 7));
                DateTimeOffset? a = g.Next(10) == 0 ? null : reset; b.See(used, t, a); raw.Add(new("weekly", "percent", t, t, used, a, Week));
            }
            var m = b.Rows(t); QuotaTrend x = QuotaTrend.Quota(raw, t, TimeZoneInfo.Local, t)!, y = QuotaTrend.Quota(m, t, TimeZoneInfo.Local, t)!;
            Eq($"合并等价 {seed}", $"{m.Count < raw.Count} {Amounts(y)} {string.Join(",", y.Resets.Select(q => q.ToUnixTimeMilliseconds()))} {y.Span?.Start.ToUnixTimeMilliseconds()} {y.Span?.End.ToUnixTimeMilliseconds()} {y.Span?.Gain} {y.Forecast.Kind}", $"True {Amounts(x)} {string.Join(",", x.Resets.Select(q => q.ToUnixTimeMilliseconds()))} {x.Span?.Start.ToUnixTimeMilliseconds()} {x.Span?.End.ToUnixTimeMilliseconds()} {x.Span?.Gain} {x.Forecast.Kind}");
        }
    }

    [Fact] public void Money()
    {
        var s = L("2026-12-16 10:00");
        void Put(Box b, DateTimeOffset at, params (string, double)[] parts) => b.H.Record("d", "deepseek", new(null, at) { Amounts = [.. parts.Select(p => new BalanceAmount(p.Item1 == "u" ? "USD" : "CNY", p.Item1 == "u" ? "total" : p.Item1, p.Item2))] }, at);
        List<(string Currency, QuotaTrend Trend)> Get(Box b, DateTimeOffset at) { var d = new QuotaDetails { Days = QuotaTrend.DayStarts(at, TimeZoneInfo.Local) }; d.Fill(b.H.Load("d", at), at, TimeZoneInfo.Local, null); return d.Money; }
        using (var b = new Box())
        {
            (double, double)[] v = [(10, 5), (8, 5), (58, 4), (55, 4)]; for (var i = 0; i < 4; i++) Put(b, s.AddMinutes(10 * i), ("topped_up", v[i].Item1), ("granted", v[i].Item2));
            var t = Get(b, s.AddDays(2))[0].Trend;
            Eq("充值不抵花费", $"{Amounts(t)} {t.Days.Sum(d => d.TopUp)} {t.Latest} {t.Points[0].Value} {t.Points[^1].Value} {t.DailySpend}", "12-16:6 50 59 15 59 3");
        }
        using (var b = new Box()) { Put(b, s, ("total", 0), ("u", 3));
        Eq("有钱的在前", Get(b, s).Select(m => m.Currency), new[] { "USD", "CNY" }); }
        using (var b = new Box())
        {
            Put(b, s, ("topped_up", 95), ("granted", 5)); Put(b, s.AddMinutes(25), ("total", 90)); Put(b, s.AddMinutes(50), ("topped_up", 75), ("granted", 5)); Put(b, s.AddMinutes(75), ("total", 70));
            var t = Get(b, s.AddMinutes(100))[0].Trend;
            Eq("换形式", $"{string.Join(",", t.Points.Select(p => p.Value))} {Amounts(t)} {t.Days.Sum(d => d.TopUp)}", "100,90,80,70 12-16:30 0");
        }
        using (var b = new Box())
        {
            Put(b, s, ("topped_up", 50), ("granted", 5)); Put(b, s.AddMinutes(10), ("total", 55)); Put(b, s.AddMinutes(20), ("topped_up", 50), ("granted", 5));
            var t = Get(b, s.AddMinutes(50))[0].Trend;
            Eq("分项不并", $"{string.Join(",", t.Points.Select(p => p.Value).Distinct())} {Amounts(t)}", "55 ");
        }
        using (var b = new Box())
        {
            // 欠费后余额是负的，剩余天数是 0，不是负数。
            Put(b, s, ("topped_up", 1)); Put(b, s.AddMinutes(10), ("topped_up", -1));
            var t = Get(b, s.AddDays(1))[0].Trend;
            Eq("欠费", (t.Latest, t.DailySpend, t.DaysLeft), (-1, 2, 0));
        }
    }

    static List<string> Shape(SqliteConnection db) => db.Rows("SELECT sql FROM sqlite_master WHERE sql IS NOT NULL ORDER BY name", r => string.Join(' ', r.GetString(0).Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries)));

    /// 直接拿 Mac 源码里的建表语句比，任何一边改了表结构都会在这里发现。
    [Fact] public void TablesMatchMac()
    {
        var mac = Path.Combine(Repository(), "Sources", "PulseBar");
        string Statements(params string[] path) => string.Join('\n', System.Text.RegularExpressions.Regex.Matches(File.ReadAllText(Path.Combine([mac, .. path])), @"CREATE (TABLE|INDEX)[^;]*;").Select(m => m.Value));
        void Same(string sql, string file)
        {
            using var expected = Sql.Open(":memory:");
            using var actual = Sql.Open(file);
            expected.Run(sql);
            Assert.NotEmpty(Shape(expected));
            Assert.Equal(Shape(expected), Shape(actual));
        }
        using var b = new Box();
        Same(Statements("Quota", "QuotaHistoryStore.swift") + Statements("Quota", "QuotaSampleStore.swift"), b.File);
        var usage = Path.Combine(Temp(), "u.sqlite");
        using (new UsageStore(usage)) { }
        Same(Statements("Usage", "UsageStore.swift"), usage);
    }

    [Fact] public void CycleRowIsWrittenLikeMac()
    {
        using var b = new Box();
        var reset = now.AddDays(3);
        void See(double used, DateTimeOffset at) => b.H.Record("a", "minimax", new(null, at) { Windows = [new("M3-weekly", QuotaWindow.LabelFor(Week, Msg.Quoted("M3")), used, reset, Week)] }, at);
        See(10, now);
        See(12, now.AddMilliseconds(500));
        using var db = Sql.Open(b.File);
        Eq("一行", db.Rows("SELECT provider_id, window_label, first_seen_at, last_seen_at, cycle_reset_at, sample_count FROM quota_cycles", r => $"{r.GetString(0)} {r.GetString(1)} {r.GetDouble(2)} {r.GetDouble(3)} {r.GetDouble(4)} {r.GetInt32(5)}"),
            new[] { """minimax {"key":"window.scoped.weekly","params":{"hours":"168","name":{"key":"common.verbatim","params":{"text":"M3"}}}} 1800000000 1800000000.5 1800259200 2""" });
    }

    /// 试用版的历史要原样带过来，升级后接着累计。
    [Fact] public void OldCycleTableIsUpgraded()
    {
        var file = Path.Combine(Temp(), "old.sqlite");
        using (var db = Sql.Open(file)) db.Run("""
            CREATE TABLE quota_cycles (
                id INTEGER PRIMARY KEY AUTOINCREMENT, source_id TEXT NOT NULL, window_id TEXT NOT NULL, window_kind TEXT NOT NULL, window_name TEXT, duration_s REAL,
                start_at INTEGER, reset_at INTEGER, first_seen_at INTEGER NOT NULL, last_seen_at INTEGER NOT NULL,
                last_used REAL NOT NULL, segment_peak REAL NOT NULL, base_used REAL NOT NULL, total_used REAL NOT NULL, peak_used REAL NOT NULL,
                reset_uses INTEGER NOT NULL, is_closed INTEGER NOT NULL DEFAULT 0, is_incomplete INTEGER NOT NULL DEFAULT 0
            );
            CREATE INDEX quota_cycles_lookup ON quota_cycles(source_id, window_id, is_closed, reset_at DESC);
            INSERT INTO quota_cycles VALUES
                (3,'c','weekly','weekly',NULL,604800,1799395200250,1800000000250,1799400000123,1799999000456,80,80,85,165,85,1,1,0),
                (4,'c','weekly','weekly',NULL,604800,1800000000000,1800604800000,1800000100000,1800000200000,5,5,0,5,5,0,0,0),
                (5,'m','general-5h','scoped.hours','general',14400,NULL,NULL,1800000100000,1800000200000,3,3,0,3,3,0,0,0),
                (6,'m','x-weekly','scoped.weekly','@provider.minimax.modelName',604800,NULL,NULL,1800000100000,1800000200000,3,3,0,3,3,0,0,0),
                (7,'g','mcp','verbatim','MCP',NULL,NULL,NULL,1800000100000,1800000200000,3,3,0,3,3,0,0,0),
                (8,'g','unit9','unit','9',NULL,NULL,NULL,1800000100000,1800000200000,3,3,0,3,3,0,0,0);
            """);
        for (var i = 0; i < 2; i++) // 第二次打开不能再动
        {
            using var h = new QuotaHistory(file, new Dictionary<string, string> { ["c"] = "claude", ["m"] = "minimax", ["g"] = "glm" });
            var c = h.Overview("c", [], now).Cycles.Single().Cycles;
            Eq("周期", c.Select(x => $"{x.Id} {x.Provider} {x.Label.Text} {x.Total} {x.Base} {x.ResetUses} {x.Closed} {x.CycleReset?.ToUnixTimeMilliseconds()} {x.FirstSeen.ToUnixTimeMilliseconds()} {x.LastSeen.ToUnixTimeMilliseconds()}"), new[]
            {
                "3 claude 每周 165 85 1 True 1800000000250 1799400000123 1799999000456", "4 claude 每周 5 0 0 False 1800604800000 1800000100000 1800000200000",
            });
            var m = h.Overview("m", [], now);
            Eq("名字", (string[])[ m.Short[0].Label.Text, m.Cycles[0].Label.Text, .. h.Overview("g", [], now).Cycles.Select(x => x.Label.Text).Order(StringComparer.Ordinal)],
                new[] { I18n.t("window.scoped.hours", ("name", "general"), ("hours", 4)), I18n.t("window.scoped.weekly", ("name", I18n.t("provider.minimax.modelName"))), "MCP", I18n.t("window.unit", ("unit", 9)) });
        }
        using (var h = new QuotaHistory(file)) h.Record("c", "claude", new(null, now.AddHours(1)) { Windows = [new("weekly", Msg.Of("window.weekly"), 9, now.AddDays(7), Week)] }, now.AddHours(1));
        using var check = Sql.Open(file);
        Eq("接着累计", check.Rows("SELECT total_used_pct, sample_count FROM quota_cycles WHERE id=4", r => $"{r.GetDouble(0)} {r.GetInt32(1)}"), new[] { "9 2" });
        Eq("旧表没了", check.Rows("SELECT name FROM sqlite_master WHERE name LIKE 'old%' OR name='quota_cycles_lookup'", r => r.GetString(0)).Count, 0);
    }
}
