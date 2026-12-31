using System.Text.Json;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using static PulseBar.TestTools;

namespace PulseBar;

/// 窗口的期限和占位的百分比。样例和 macOS 版共用，规则见 docs/status-bar-quota.md 第一节和 docs/sync-protocol.md。
public sealed class WindowExpiryTests : ChineseTests
{
    static QuotaEntry Entry(string id, string provider, DateTimeOffset at, params QuotaWindow[] windows) => new(new() { Id = id, Provider = provider }, new() { Snapshot = new(null, at) { Windows = [.. windows] } });
    static QuotaWindow Plan(double left, DateTimeOffset? expires = null, string id = "plan") => new(id, Msg.Of("window.plan"), 100 - left, null, null) { ExpiresAt = expires };
    static QuotaWindow Weekly(double left, DateTimeOffset at) => new("weekly", Msg.Of("window.weekly"), 100 - left, at.AddDays(3), 604_800);
    static SyncState.Snapshot Sent(ProviderSnapshot s) => JsonSerializer.Deserialize<SyncState.Snapshot>(JsonSerializer.Serialize(SyncState.Snapshot.From(s), SyncJson.Options), SyncJson.Options)!;

    /// 对方传来的，和本机自己读到再传一遍的，结论都一样；没有的字段不写出来。
    [Fact] public void LimitsMatchTheSamples()
    {
        var f = J(File.ReadAllText(Path.Combine(Repository(), "Tests", "Fixtures", "sync", "window-expiry.json")));
        var (at, cases) = (DateTimeOffset.FromUnixTimeMilliseconds(f.Int("now")!.Value), f.Items("cases").ToList());
        Eq("例数", (cases.Count, cases.Count(c => c.Bool("valid") == false)), (22, 3));
        foreach (var c in cases)
        {
            var name = c.Need("name");
            SyncState.Window? window = null;
            try { window = c.Get("window")!.Value.Deserialize<SyncState.Window>(SyncJson.Options); } catch (JsonException) { }
            Eq(name + "：收不收", window?.IsValid == true, c.Bool("valid"));
            if (c.Bool("valid") == false) continue;
            var received = new SyncState.Snapshot(f.Int("readAt")!.Value, null, [window!], [], null, [], []).Local;
            foreach (var s in new[] { received, Sent(received).Local })
            {
                var w = Entry("1", c.Need("provider"), s.FetchedAt, [.. s.Windows]).Readings(at).Single();
                Eq(name, (char.ToLowerInvariant(w.Reading.ToString()[0]) + w.Reading.ToString()[1..], w.Limit switch { ReadingLimit.None => null, ReadingLimit.Undated => "unknown", var limit => limit.ToString().ToLowerInvariant() }), (c.Need("state"), c.Str("until")));
            }
            var json = JsonSerializer.Serialize(SyncState.Snapshot.From(received).Windows[0], SyncJson.Options);
            Eq(name + "：写不写", (json.Contains("expiresAt"), json.Contains("measured")), (window!.ExpiresAt is not null, window.Measured is not null));
        }
        Eq("晚于 2100 年的写成上限", Sent(new(null, now) { Windows = [Plan(3, DateTimeOffset.MaxValue)] }).Windows[0].ExpiresAt, 4_102_444_800_000);
    }

    /// 作废的、占位的、不知道期限的都不排在现在的 30% 前面，也不能固定出一个旧数；同一张卡上别的窗口照样算。
    [Fact] public void OnlyUsableWindowsCompete()
    {
        var healthy = Entry("ok", "codex", now, Weekly(30, now));
        foreach (var (provider, window, tip) in new[]
        {
            ("stepfun", Plan(3, now), "套餐额度：已到期（上次读到是 1 分钟前）"), ("qoder", Plan(25, now.AddSeconds(-1)), "套餐额度：已到期（上次读到是 1 分钟前）"),
            ("mimo", Plan(0) with { Measured = false, ResetsAt = now.AddDays(3) }, "套餐额度：现在读不到"), ("mimo", Plan(0) with { ResetsAt = now.AddDays(3) }, "套餐额度：现在读不到"),
            ("stepfun", Plan(3), "套餐额度：上次读到 3%（1 分钟前），之后没有更新\n到期时间未知"), ("qoder", Plan(25), "套餐额度：上次读到 25%（1 分钟前），之后没有更新\n到期时间未知"),
        })
        {
            var entry = Entry("x", provider, now, window);
            var remaining = tip.EndsWith("未知") ? window.Remaining : (double?)null;
            Eq(tip, new QuotaSlots([entry, healthy], [], now).Shown(1).Single().Entry!.Id, "ok");
            var pinned = new QuotaSlots([entry, healthy], [QuotaPin.Of(entry, window)], now).Shown(1).Single();
            Eq("固定的", (pinned.Entry!.Id, pinned.Remaining, pinned.IsCurrent, Strip.Tip(pinned, now)), ("x", remaining, false, $"{entry.Title} · {tip}"));
            var mixed = Entry("x", provider, now, window, Plan(8, now.AddDays(1), "other"));
            Eq("同一张卡上的 8%", new QuotaSlots([mixed, healthy], [], now).Shown(1).Single() is var s ? (s.Entry!.Id, s.Remaining, s.IsCurrent) : default, ("x", 8.0, true));
        }
        Eq("还没到期的照常告急", new QuotaSlots([Entry("x", "stepfun", now, Plan(3, now.AddSeconds(1))), healthy], [], now).Shown(1).Single().Remaining, 3.0);
        Eq("真的用完", new QuotaSlots([Entry("x", "mimo", now, Plan(0) with { Measured = true, ResetsAt = now.AddDays(3) }), healthy], [], now).Shown(1).Single().Remaining, 0.0);
    }

    /// 占位的 100% 不记成用完，真的用完照记；Qoder 续费只是期限变了，还是同一段历史。
    [Fact] public void HistoryKeepsRealReadingsOnly()
    {
        using var history = new QuotaHistory(Path.Combine(Temp(), "h.sqlite"));
        ProviderSnapshot MiMo(int total, int used) => KeyProviders.ReadMiMoPlan(J($$"""{"period":{"start_at":"2027-01-01 00:00:00","end_at":"2027-02-01 00:00:00"},"quota":{"total_credits":{{total}},"used_credits":{{used}}},"plan_code":"p"}"""), now);
        double[] Seen(string source, int minutes) => [.. history.Load(source, now.AddMinutes(minutes))["plan"].Select(s => s.Value)];
        history.Record("m", "mimo", MiMo(1000, 400), now);
        history.Record("m", "mimo", MiMo(0, 0), now.AddMinutes(5));
        history.Record("m", "mimo", MiMo(0, 0) with { Windows = [MiMo(0, 0).Windows[0] with { Measured = null }] }, now.AddMinutes(10)); // 旧缓存
        Eq("占位不记", Seen("m", 10), new[] { 40.0 });
        history.Record("m", "mimo", MiMo(1000, 1000), now.AddMinutes(15));
        Eq("真的用完", Seen("m", 15), new[] { 40.0, 100.0 });

        history.Record("q", "qoder", new(null, now) { Windows = [Plan(75, now.AddDays(1))] }, now);
        history.Record("q", "qoder", new(null, now) { Windows = [Plan(25, now.AddDays(31))] }, now.AddMinutes(5));
        var cycle = history.Overview("q", [Plan(25)], now.AddMinutes(5)).Cycles.Single().Cycles.Single();
        Eq("续费", (cycle.Total, cycle.CycleReset), (75.0, (DateTimeOffset?)null));
        Eq("续费前后", Seen("q", 5), new[] { 25.0, 75.0 });
    }

    static IEnumerable<string> Texts(DependencyObject root)
    {
        for (var i = 0; i < VisualTreeHelper.GetChildrenCount(root); i++)
        {
            var child = VisualTreeHelper.GetChild(root, i);
            if (child is TextBlock text) yield return string.Concat(text.Inlines.OfType<System.Windows.Documents.Run>().Select(r => r.Text));
            foreach (var inner in Texts(child)) yield return inner;
        }
    }

    /// 总览和详情画出来的字。远端的阶跃到期后不能说“已过重置时间”，也不能标告急。
    [Fact] public void TheViewsSayWhy() => SettingsWindowTests.OnWindowThread(async () =>
    {
        var at = DateTimeOffset.Now;
        foreach (var remote in new[] { false, true })
            foreach (var (provider, window, value, why) in new[]
            {
                ("stepfun", Plan(3, at.AddSeconds(-1)), "—", "已到期"), ("mimo", Plan(0) with { Measured = false, ResetsAt = at.AddDays(3), DurationSeconds = 604_800 }, "—", "不可用"), ("qoder", Plan(3), "3%", "到期时间未知"),
            })
            {
                using var state = new AppState(Temp());
                void Put(string field, object data) => typeof(AppState).GetField(field, System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Instance)!.SetValue(state, data);
                List<QuotaEntry> locals = [Entry("ok", "codex", at, Weekly(60, at))];
                if (remote)
                    Put("demoDevices", new List<SyncDevice> { new(new('c', 32), "远", null, "windows", "1", at, 0, null, new(null, [new("r", provider, "", "x", null, [], null, Sent(new(null, at) { Windows = [window] }))], [])) });
                else locals.Add(Entry("x", provider, at, window));
                Put("demoEntries", locals);
                I18n.Use("zh-CN");
                PopoverView view = new(state) { FullHeight = true };
                foreach (var detail in new[] { false, true })
                {
                    view.Show(PopoverView.Page.Quotas, detail ? state.Entries.Single(e => e.Source.Provider == provider).Id : null);
                    view.Measure(new(view.Width, double.PositiveInfinity)); view.Arrange(new(view.DesiredSize)); view.UpdateLayout();
                    var texts = Texts(view).ToList();
                    var place = $"{provider} 远端 {remote} 详情 {detail}";
                    Eq(place + "：数字", texts.Contains(value), true);
                    Eq(place + "：原因", texts.Any(x => x.Contains(why)), true);
                    Eq(place + "：不该有的", texts.Where(x => x.Contains("告急") || x.Contains("重置时间") || x.Contains("待刷新") || x.Contains("超速")), Array.Empty<string>());
                }
                await HistoryWritten(state); // 详情在后台读历史库
            }
    });
}
