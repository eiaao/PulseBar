using System.Text;
using System.Text.Json;
using Microsoft.Data.Sqlite;
using static PulseBar.TestTools;

namespace PulseBar;

/// 渠道、生成耗时、自选日期。样例和 macOS 版共用，规则见 docs/local-usage.md 第十八到二十节。
public sealed class UsageDetailTests : ChineseTests
{
    static readonly string me = new('a', 32), other = new('b', 32), third = new('c', 32);
    static readonly HashSet<string> noDistros = [];
    static JsonElement Shared(string name) => J(File.ReadAllText(Path.Combine(Repository(), "Tests", "Fixtures", "usage", name)));
    static UsageSource Source(LogKind kind, string root = "") => new(kind.ToString().ToLowerInvariant(), kind, kind.ToString(), "", root);

    // MARK: 渠道

    [Fact] public void ChannelsMatchTheSamples()
    {
        var sample = Shared("channels.json");
        Eq("对应表", UsageChannel.Codes.OrderBy(c => c.Key, StringComparer.Ordinal).Select(c => $"{c.Key}={c.Value}"), sample.GetProperty("codes").EnumerateObject().OrderBy(c => c.Name, StringComparer.Ordinal).Select(c => $"{c.Name}={c.Value}"));
        Assert.Null(UsageChannel.Of("我的代理 https://proxy.example.com"));
        foreach (var c in sample.Items("cases"))
        {
            var totals = c.Items("rows").GroupBy(r => UsageChannel.Share(new(Source(LogKind.OpenCode), UsageChannel.Of(r[0].GetString()), r[1].GetString(), c.Bool("chosen") == true), c.Need("provider"), null))
                .ToDictionary(g => g.Key, g => g.Sum(r => r[2].GetInt64()));
            long Sum(UsageShare share) => totals.GetValueOrDefault(share);
            Eq(c.Need("name"), (Sum(UsageShare.Counted) + Sum(UsageShare.Assigned), Sum(UsageShare.Assigned), Sum(UsageShare.Other), Sum(UsageShare.Unknown)), (c.Int("counted"), c.Int("assigned"), c.Int("other"), c.Int("unknown")));
        }
        Eq("对方新版才有的代号", UsageChannel.Share(new(Source(LogKind.OpenCode), "future-vendor", "glm-5.4"), "glm", null), UsageShare.Unknown);
        Eq("别的工具不看渠道", UsageChannel.Share(new(Source(LogKind.Claude), null, "glm-5.4"), "glm", null), UsageShare.Counted);
    }

    /// OpenCode 的库，只有用得到的列。
    sealed class OpenCode : IDisposable
    {
        public readonly string Root = Temp(), Database = Path.Combine(Temp(), "usage.sqlite");
        public readonly SqliteConnection Db;
        public UsageSource Source => UsageDetailTests.Source(LogKind.OpenCode, Root);
        public OpenCode()
        {
            Db = Sql.Open(Path.Combine(Root, "opencode.db"));
            Db.Run("""
                CREATE TABLE project (id TEXT PRIMARY KEY, worktree TEXT); CREATE TABLE session_v2 (id TEXT PRIMARY KEY, project_id TEXT, directory TEXT);
                CREATE TABLE session_message (id TEXT PRIMARY KEY, session_id TEXT, type TEXT, time_created INTEGER, time_updated INTEGER, data TEXT);
                INSERT INTO session_v2 VALUES ('s', 'p', 'C:\p');
                """);
        }

        public void Message(string id, long at, string provider, long input, long output = 0, long reasoning = 0, string? thought = null, double? first = null, double? streamed = null) =>
            Db.Run("INSERT INTO session_message VALUES (?1, 's', 'assistant', ?2, ?2, ?3)", id, at, JsonSerializer.Serialize(new
            {
                time = new { created = at, completed = at + 9000, firstToken = first is { } f ? at + f : (double?)null, streamed = streamed is { } s ? at + s : (double?)null },
                model = new { id = "glm-5.4", providerID = provider }, content = new[] { new { type = "reasoning", text = thought ?? "" } }, tokens = new { input, output, reasoning, cache = new { read = 0, write = 0 } },
            }));

        public void Scan(bool again = false) { using var store = new UsageStore(Database); Assert.Empty(new UsageScanner(store).Scan([Source], noDistros, rereadAll: again)); }
        public List<UsageEvent> Events { get { Scan(); List<UsageEvent> all = []; using var store = new UsageStore(Database); store.ForEachEvent(0, (_, e) => all.Add(e), ids: true); return [.. all.OrderBy(e => e.Ts)]; } }
        public void Dispose() { Db.Dispose(); SqliteConnection.ClearAllPools(); }
    }

    /// 直连 100、转接 60、看不出 40：总量 200；默认归属 100，明确选了 OpenCode 是 140。供应商的原名哪里都不留。
    [Fact] public void OpenCodeUsageBelongsToWhoeverWasPaid()
    {
        using var code = new OpenCode();
        var at = now.AddHours(-1).Ms();
        code.Message("1", at, "zai-coding-plan", 100);
        code.Message("2", at + 1, "openrouter", 60);
        code.Message("3", at + 2, "secret-proxy", 40);
        Eq("渠道", code.Events.Select(e => e.Channel), new[] { "glm", "other", null });
        Assert.DoesNotContain("secret-proxy", Encoding.UTF8.GetString(File.ReadAllBytes(code.Database)));

        using var reader = new UsageReader(code.Database, Path.Combine(code.Root, "none.sqlite"));
        UsageFleet fleet = new(me, [code.Source]);
        HashSet<SyncMember> linked = [.. fleet.Sources.Keys];
        foreach (var chosen in new[] { false, true })
        {
            UsageMerge.Scope scope = new(Members: linked, Chosen: chosen ? linked : null);
            UsageShare Share(UsageItem item) => UsageChannel.Share(item, "glm", null);
            var usage = reader.Summary(fleet, scope, null, now, TimeZoneInfo.Utc);
            var want = chosen ? 140L : 100L;
            Eq("总量", usage.Totals(1).Tokens, 200L);
            Eq("模型还是一行", usage.Models(1).Select(m => m.Totals.Tokens), new[] { 200L });
            Eq("每日变化", usage.Daily(null, i => Share(i).Counts()).Values.Sum(t => t.Tokens), want);
            Eq("时间段", reader.Totals([new(at, at + 3, i => Share(i).Counts())], fleet, scope)[0].Tokens, want);
            Eq("各台占比", reader.Shares(fleet, scope, 0, i => Share(i).Counts()).Values.Sum(), want);
            var card = reader.Linked(fleet, scope, usage, null, TimeZoneInfo.Utc, Share);
            var all = card.Periods[LinkedUsage.Range.All];
            Eq("用量卡片", (all.Totals.Tokens, all.Assigned, all.Other, all.Unknown), chosen ? (140L, 40L, 60L, 0L) : (100L, 0L, 60L, 40L));
            // 一条都没算进来时也要能说明。
            var kimi = reader.Linked(fleet, scope, usage, null, TimeZoneInfo.Utc, i => Share(i) == UsageShare.Counted ? UsageShare.Other : Share(i) == UsageShare.Other ? UsageShare.Other : UsageShare.Unknown);
            Eq("没有算进来的", (kimi.Since, kimi.Periods[LinkedUsage.Range.All].Totals.Tokens, kimi.Periods[LinkedUsage.Range.All].Other), ((DateTime?)null, 0L, 160L));
        }
    }

    // MARK: 旧库

    const string OldEvents = """
        CREATE TABLE usage_events (source TEXT NOT NULL, log_id TEXT NOT NULL, event_id TEXT NOT NULL, ts INTEGER NOT NULL, session_id TEXT NOT NULL, project TEXT, model TEXT, service_tier TEXT,
            input INTEGER NOT NULL, output INTEGER NOT NULL, reasoning INTEGER, cache_read INTEGER NOT NULL, cache_write_5m INTEGER NOT NULL, cache_write_1h INTEGER NOT NULL, PRIMARY KEY (source, log_id, event_id)) WITHOUT ROWID;
        """;

    /// 把库退回上一版的样子：没有后加的两列，三种工具的日志是第 1 版读的。
    static void Downgrade(string path)
    {
        using var db = Sql.Open(path);
        db.Run("ALTER TABLE usage_events RENAME TO newer");
        db.Run(OldEvents);
        db.Run("""
            INSERT INTO usage_events SELECT source, log_id, event_id, ts, session_id, project, model, service_tier, input, output, reasoning, cache_read, cache_write_5m, cache_write_1h FROM newer;
            DROP TABLE newer;
            UPDATE scan_logs SET parser_version = 1;
            DROP TABLE IF EXISTS usage_rollup;
            """);
    }

    /// 旧库升级：总量不变，重读后补上渠道和耗时；OpenCode 里已经删掉的会话也还在，只是渠道补不回来。
    [Fact] public void AnOldDatabaseKeepsItsHistoryAndFillsInTheRest()
    {
        using var code = new OpenCode();
        var at = now.AddHours(-1).Ms();
        code.Message("kept", at, "zai", 100, output: 50, first: 1000, streamed: 2000);
        code.Message("deleted", at + 1, "zai", 30);
        code.Scan();
        Downgrade(code.Database);
        using (var db = Sql.Open(code.Database)) Eq("旧库 14 列", db.Rows("SELECT count(*) FROM pragma_table_info('usage_events')", r => r.GetInt32(0))[0], 14);
        code.Db.Run("DELETE FROM session_message WHERE id = 'deleted'");
        using (new UsageStore(code.Database)) { }
        using (new UsageStore(code.Database)) { } // 再开一次不会重复补
        using (var reader = new UsageReader(code.Database, Path.Combine(code.Root, "none.sqlite")))
            Eq("还没重读，总量就对", reader.Summary(new(me, [code.Source]), UsageMerge.Scope.All, null, now, TimeZoneInfo.Utc).Totals(1).Tokens, 180L);
        Eq("重读以后", code.Events.Select(e => $"{e.Input} {e.Channel ?? "空"} {e.GenerationMs?.ToString() ?? "空"}"), new[] { "100 glm 1000", "30 空 空" });
        code.Scan(again: true);
        Eq("手动重新扫描也不丢", code.Events.Count, 2);
    }

    /// 别的电脑的旧数据：升级后从头再收一遍，收完以前照常用旧的，收完一起换掉。
    [Fact] public void DeviceDataIsPulledAgainAfterTheUpgrade()
    {
        var path = Path.Combine(Temp(), "devices.sqlite");
        SyncBatch Batch(SyncPull pull, string? channel, long? ms)
        {
            var batch = new SyncBatch(pull);
            batch.Add(new("h", new(1, [], [new("opencode", "opencode", "OpenCode", "opencode", true, true, false, 1)]), new("u", [new SyncUsageRow("opencode", "1", now.Ms(), "glm-5.4", 5, 5, 0, 0, 0, channel, ms)], [], 7, false), new("h", [], [], 3, false)));
            return batch;
        }
        static List<SyncUsageRow> Rows(DeviceStore store) { List<SyncUsageRow> all = []; store.ForEachUsage(0, long.MaxValue, (_, r) => all.Add(r)); return all; }
        using (var store = new DeviceStore(path)) store.Apply(Batch(store.NextPull(other), null, null), new(other, "Mac", "macos", "1", 0), 0, null, null, now, default);
        using (var db = Sql.Open(path)) db.Run("""
            CREATE TABLE older (device TEXT NOT NULL, source TEXT NOT NULL, event_id TEXT NOT NULL, ts INTEGER NOT NULL, model TEXT, input INTEGER NOT NULL, output INTEGER NOT NULL, cache_read INTEGER NOT NULL,
                cache_write_5m INTEGER NOT NULL, cache_write_1h INTEGER NOT NULL, PRIMARY KEY (device, source, event_id)) WITHOUT ROWID;
            INSERT INTO older SELECT device, source, event_id, ts, model, input, output, cache_read, cache_write_5m, cache_write_1h FROM usage;
            DROP TABLE usage; ALTER TABLE older RENAME TO usage;
            """);
        using (var store = new DeviceStore(path))
        {
            var pull = store.NextPull(other);
            Eq("用量从头，历史接着来", (pull.Usage, pull.History), (new SyncCursor(null, 0), new SyncCursor("h", 3)));
            Eq("旧的还在", Rows(store).Single().Input, 5L);
            store.Apply(Batch(pull, "glm", 900), new(other, "Mac", "macos", "1", 0), 0, null, null, now, default);
        }
        using (var store = new DeviceStore(path))
        {
            Eq("换掉了", Rows(store).Select(r => (r.Channel, r.GenerationMs)), new (string?, long?)[] { ("glm", 900L) });
            Eq("只重收一次", store.NextPull(other).Usage, new SyncCursor("u", 7));
        }
    }

    // MARK: 同步

    static byte[] Text(string json) => Encoding.UTF8.GetBytes(json);

    /// `rows` 仍是九项，旧版照收；附加项放在别的字段里，旧版不认识就忽略，新版读旧版的也没有问题。
    [Fact] public void DetailsTravelBesideTheRows()
    {
        var sample = Shared("channels.json");
        string Reply(string? details) => $$$"""{"stateHash":"h","usage":{{{sample.GetProperty("reply").GetProperty("usage").GetRawText()}}}{{{(details is null ? "" : ",\"usageDetails\":" + details)}}},"history":{"store":"h","rows":[],"gone":[],"next":0,"more":false}}""";
        var page = SyncJson.ReadReply(Text(Reply(sample.GetProperty("reply").GetProperty("usageDetails").GetRawText()))).Usage;
        Eq("读出来", page.Rows.Cast<SyncUsageRow>().Select(r => (r.Channel, r.GenerationMs)), new (string?, long?)[] { ("glm", null), ("other", 1500L), (null, null) });
        var written = J(Encoding.UTF8.GetString(SyncJson.Reply("h", null, page, new("h", [], [], 0, false))));
        Assert.True(JsonElement.DeepEquals(written.GetProperty("usageDetails"), sample.GetProperty("reply").GetProperty("usageDetails")), written.GetRawText());
        Assert.All(written.GetProperty("usage").Items("rows"), r => Assert.Equal(9, r.GetArrayLength()));
        Eq("旧版的回复", SyncJson.ReadReply(Text(Reply(null))).Usage.Rows.Cast<SyncUsageRow>().Count(r => r.Channel is null && r.GenerationMs is null), 3);
        var plain = SyncJson.Reply("h", null, page with { Rows = [.. page.Rows.Cast<SyncUsageRow>().Select(r => r with { Channel = null, GenerationMs = null })] }, new("h", [], [], 0, false));
        Assert.False(J(Encoding.UTF8.GetString(plain)).TryGetProperty("usageDetails", out _));
        Eq("以后加的项", ((SyncUsageRow)SyncJson.ReadReply(Text(Reply(sample.GetProperty("extra").GetRawText()))).Usage.Rows[0]).Channel, "future-vendor");
        foreach (var bad in sample.Items("invalid")) Throws(bad.GetRawText(), () => SyncJson.ReadReply(Text(Reply(bad.GetRawText()))));
    }

    /// `linksChosen` 只在选过时写；旧版没有这一项，当作默认关联。
    [Fact] public void ChosenLinksAreMarked()
    {
        QuotaSource Glm(string id, bool chosen) => new() { Id = id, Provider = "glm", UsageSources = chosen ? ["opencode"] : null };
        var state = SyncState.Build(me, null, new[] { Glm("a", true), Glm("b", false) }.Select(s => new SyncState.Local(s, null, null)), new Dictionary<string, List<string>> { ["a"] = ["opencode"], ["b"] = [] }, [], new Dictionary<string, DateTimeOffset>());
        var json = J(Encoding.UTF8.GetString(state.Encoded().Json)).Items("sources").ToList();
        Eq("只写选过的", json.Select(s => s.Bool("linksChosen")), new bool?[] { true, null });
        List<QuotaEntry> Cards(bool? chosen) => new QuotaMerger(me, "PC", [new(other, "Mac", null, "macos", "1", null, 0, null, new(null, [new("r", "glm", "", "x", null, ["opencode"], null, null) { LinksChosen = chosen }], []))], new Dictionary<string, SyncLink>(), new Dictionary<SyncMember, string>(), now).Entries([], new Dictionary<string, List<string>>());
        Eq("新版选过的", Cards(true).Single().Merged!.Chosen.Count, 1);
        Eq("旧版的", (Cards(null).Single().Merged!.Links.Count, Cards(null).Single().Merged!.Chosen.Count), (1, 0));
    }

    /// 只补上渠道、耗时也算变了，要发给别的电脑；没变就不再发。
    [Fact] public void FillingInDetailsIsAChangeOnce()
    {
        var path = Path.Combine(Temp(), "usage.sqlite");
        using var store = new UsageStore(path);
        void Commit(string? channel, long? ms) => store.Commit(new(false, [new UsageEvent("1", now.Ms(), "s", null, "glm-5.4", null, 1, 2, null, 0, 0, 0, channel, ms)], new("/l", null, 0, null, null, 0, 1)), new(Source(LogKind.OpenCode), "l", "/l", new(0, 0)));
        Commit(null, null);
        store.SetSync(true);
        var first = store.SyncPage(other, new(null, 0), me);
        Commit("glm", 900);
        var second = store.SyncPage(other, new(first.Store, first.Next), me);
        Eq("补上的发出去", second.Rows.Cast<SyncUsageRow>().Select(r => (r.Channel, r.GenerationMs)), new (string?, long?)[] { ("glm", 900L) });
        Commit("glm", 900);
        Commit(null, null); // 续读时后来的一行没写，不能冲掉
        Eq("没变的不发", store.SyncPage(other, new(second.Store, second.Next), me).Rows.Count, 0);
    }

    /// 几台都有的同一请求：留 token 最多的，它没写的用别的几份的；三份时不管先后都一样。
    [Fact] public void DuplicatesFillInWhatTheKeptCopyLacks()
    {
        UsageMerge.Item Copy(string device, long output, string? channel, long? ms) => new(new(device, "opencode"), "opencode", new("opencode", "1", 1, "glm-5.4", 0, output, 0, 0, 0, channel, ms));
        UsageMerge.Item[] copies = [Copy(me, 10, null, null), Copy(other, 9, "other", null), Copy(third, 8, "glm", 700)];
        foreach (var order in new[] { new[] { 0, 1, 2 }, [0, 2, 1], [1, 0, 2], [1, 2, 0], [2, 0, 1], [2, 1, 0] })
        {
            var kept = UsageMerge.Deduplicated([.. order.Select(i => copies[i])]).Single();
            Eq(string.Join("", order), (kept.Member.Device, kept.Row.Output, kept.Row.Channel, kept.Row.GenerationMs), (me, 10L, "other", 700L));
        }
    }

    // MARK: 命中率和速度

    /// 先合计再相除：40/4 秒、10/2 秒、10/2 秒是 7.5，不是三个速度的平均；没有耗时的只进覆盖率的分母。
    [Fact] public void RatesAreSumsDividedOnce()
    {
        static UsageTotals One(long output, long? ms, long input = 0, long read = 0, long write = 0) => UsagePricing.Totals(new("", now.Ms(), "", null, "glm-5.4", null, input, output, null, read, write, 0, GenerationMs: ms));
        var all = One(40, 4000) + One(10, 2000) + One(10, 2000) + One(28, null);
        Eq("速度", (all.OutputSpeed, Metric.Speed(all), Metric.Share(all.TimedOutput, all.Output)), (7.5, "7.5 tok/s", "68.1%"));
        Eq("没有耗时", (One(28, null).OutputSpeed, Metric.Speed(One(28, null))), ((double?)null, "—"));
        Eq("没有读写", Metric.HitRate(One(1, null, input: 10)), "—");
        Eq("写了没读到是真的 0", Metric.HitRate(One(1, null, input: 10, write: 5)), "0.0%");
        Eq("不进位", Metric.HitRate(One(1, null, input: 1, read: 9999)), "99.9%");
        Eq("全部命中", Metric.HitRate(One(1, null, read: 5)), "100.0%");
        Eq("扣掉重复的", all + One(10, 2000).Negate(), One(40, 4000) + One(10, 2000) + One(28, null));
    }

    [Theory]
    [InlineData(4000.0, 40, 4000L)] [InlineData(1000.5, 40, 1001L)] [InlineData(1.0, 3, 1L)]
    [InlineData(1.0, 4, null)] // 每秒 4000 个：攒好了一次发来的
    [InlineData(0.9, 1, null)] [InlineData(-5.0, 1, null)] [InlineData(1000.0, 0, null)] [InlineData(null, 40, null)]
    public void ImplausibleTimesAreDropped(double? ms, long output, long? want) => Assert.Equal(want, GenerationTime.Checked(ms, output));

    /// 从第一个 token 到收完，不含等待。推理没有发回来、只发了摘要时，推理 token 比文字还多，不算。
    [Fact] public void OpenCodeTimesTheVisibleStream()
    {
        using var code = new OpenCode();
        var at = now.AddHours(-1).Ms();
        code.Message("plain", at, "zai", 1, output: 40, first: 1500, streamed: 5500);
        code.Message("shown", at + 1, "zai", 2, output: 30, reasoning: 10, thought: "这里的推理文字有十个字以上", first: 0, streamed: 4000);
        code.Message("hidden", at + 2, "zai", 3, output: 30, reasoning: 100, thought: "摘要", first: 0, streamed: 4000);
        code.Message("old", at + 3, "zai", 4, output: 30);
        Eq("耗时", code.Events.Select(e => (e.Output, e.GenerationMs)), new (long, long?)[] { (40, 4000), (40, 4000), (130, null), (30, null) });
    }

    static List<UsageEvent> Read(LogKind kind, string path, params string[] lines)
    {
        var (root, file) = (Temp(), Path.Combine(Temp(), "usage.sqlite"));
        path = Path.Combine(root, path);
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        List<UsageEvent> all = [];
        using var store = new UsageStore(file);
        foreach (var line in lines) // 分几次读，和正在用的时候一样
        {
            File.AppendAllText(path, line + "\n");
            Assert.Empty(new UsageScanner(store).Scan([Source(kind, root)], noDistros));
        }
        store.ForEachEvent(0, (_, e) => all.Add(e), ids: true);
        return [.. all.OrderBy(e => e.Ts)];
    }

    /// 耗时在随后的 `step.end` 里，用量对得上才是同一次；`llmServerDecodeMs` 扣掉了本机的时间，不用它。
    [Fact] public void KimiTakesTheStreamTimeFromTheMatchingStep()
    {
        static string Record(int second, int output) => $$$"""{"type":"usage.record","agentId":"main","model":"kimi-code/k3","usage":{"inputOther":10,"output":{{{output}}},"inputCacheRead":300,"inputCacheCreation":20},"usageScope":"turn","time":{{{1_797_760_800_000 + second * 1000}}}}""";
        static string Step(int output, int ms) => $$$"""{"type":"context.append_loop_event","event":{"type":"step.end","uuid":"s","turnId":"0","step":1,"usage":{"inputOther":10,"output":{{{output}}},"inputCacheRead":300,"inputCacheCreation":20},"llmFirstTokenLatencyMs":900,"llmStreamDurationMs":{{{ms}}},"llmServerDecodeMs":1},"time":1797760801000}""";
        var events = Read(LogKind.Kimi, "sessions/wd_app_0123456789ab/one/agents/main/wire.jsonl", Record(1, 50), Step(50, 2000), Record(2, 60), Step(61, 3000), Record(3, 70));
        Eq("只有对得上的有", events.Select(e => (e.Output, e.GenerationMs)), new (long, long?)[] { (50, 2000), (60, null), (70, null) });
    }

    /// 两项都有、没有推理才算；没写推理按没有。
    [Fact] public void CopilotNeedsBothTimesAndNoReasoning()
    {
        static string Call(int n, string extra) => $$$"""{"type":"session.usage_record","id":"e{{{n}}}","parentId":null,"timestamp":"2026-12-20T10:00:0{{{n}}}.000Z","data":{"usage":{"model":"gpt-6-sol","inputTokens":100,"outputTokens":80{{{extra}}},"accounting":{"sourceSessionId":"one","sequence":{{{n}}},"usageId":"c"} } }}""";
        var events = Read(LogKind.Copilot, "session-state/one/events.jsonl", """{"type":"session.start","id":"s","timestamp":"2026-12-20T10:00:00.000Z","data":{"sessionId":"one","context":{"cwd":"C:\\p"}}}""",
            Call(1, ",\"duration\":5000,\"outputTtftMs\":1000"), Call(2, ",\"duration\":5000,\"outputTtftMs\":1000,\"reasoningTokens\":0"), Call(3, ",\"duration\":5000,\"outputTtftMs\":1000,\"reasoningTokens\":9"), Call(4, ",\"duration\":5000"), Call(5, ""));
        Eq("耗时", events.Select(e => e.GenerationMs), new long?[] { 4000, 4000, null, null, null });
    }

    // MARK: 自选日期

    static UsagePeriod Period(JsonElement c) => c.Need("period") switch
    {
        "thisMonth" => UsagePeriod.ThisMonth, "lastMonth" => UsagePeriod.LastMonth, _ => UsagePeriod.Custom(DateOnly.Parse(c.Need("from")), DateOnly.Parse(c.Need("through"))),
    };

    [Fact] public void PeriodsMatchTheSamples()
    {
        foreach (var c in Shared("periods.json").EnumerateArray())
        {
            var zone = TimeZoneInfo.FindSystemTimeZoneById(c.Need("timeZone"));
            var range = Period(c).At(Iso(c.Need("now"))!.Value, zone);
            Eq(c.Need("name"), $"{range.Days[0]:yyyy-MM-dd} {range.Days[^1]:yyyy-MM-dd} {range.Days.Length} {range.Start} {range.End}", $"{c.Need("first")} {c.Need("last")} {c.Int("days")} {c.Int("start")} {c.Int("end")}");
            foreach (var d in c.Items("longDays"))
            {
                var day = DateTime.Parse(d[0].GetString()!);
                Eq($"{c.Need("name")} {day:MM-dd}", (UsageSummary.StartUtc(day.AddDays(1), zone) - UsageSummary.StartUtc(day, zone)) / 3_600_000.0, d[1].GetDouble());
            }
        }
    }

    /// 首日第一刻、尾日最后一毫秒算进来，前后各差一毫秒的不算；总数、每日、图、模型、项目和 CSV 是同一个数，筛选照样有效。
    [Fact] public void EveryNumberComesFromTheSameDays()
    {
        foreach (var c in Shared("periods.json").EnumerateArray())
        {
            var path = Path.Combine(Temp(), "usage.sqlite");
            var zone = TimeZoneInfo.FindSystemTimeZoneById(c.Need("timeZone"));
            var at = Iso(c.Need("now"))!.Value;
            var range = Period(c).At(at, zone);
            var last = range.End ?? at.Ms();
            using (var store = new UsageStore(path))
            {
                UsageEvent Event(string id, long ts, long output, string project) => new(id, ts, "s", project, "claude-opus-5-6", null, 0, output, null, 0, 0, 0);
                store.Commit(new(true, [Event("before", range.Start - 1, 1000, @"C:\a"), Event("first", range.Start, 1, @"C:\a"), Event("last", last - 1, 2, @"C:\b"), Event("after", last, 4000, @"C:\a")],
                    new("/l", null, 0, null, null, 0, 1)), new(Source(LogKind.Claude), "l", "/l", new(0, 0)));
            }
            using var reader = new UsageReader(path, Path.Combine(Temp(), "none.sqlite"));
            UsageFleet fleet = new(me, [Source(LogKind.Claude)]);
            var expected = range.End is null ? 4003L : 3L; // 到今天为止的不设上界
            var n = range.Days.Length;
            var usage = reader.Between(fleet, UsageMerge.Scope.All, range, at, zone);
            var name = c.Need("name");
            Eq($"{name} 合计", (usage.Count, usage.Totals(n).Output, usage.Models(n).Sum(m => m.Totals.Output), usage.Projects(n).Sum(p => p.Totals.Output)), (n, expected, expected, expected));
            Eq($"{name} 首日", usage.Daily(n)[0].Totals.Output, n == 1 ? expected : 1L);
            Eq($"{name} 图", UsagePeriod.Bars(usage.Daily(n), DayOfWeek.Monday).Sum(b => b.Totals.Output), expected);
            List<UsageExportRow> Rows(UsageProject? only) => reader.Export(fleet, UsageMerge.Scope.All, only, range.Days, n, zone, new Dictionary<string, string> { [me] = "PC" }, range.End);
            Eq($"{name} CSV", Rows(null).Sum(r => r.Totals.Output), expected);
            var b = UsageProject.Folder(@"C:\b");
            Eq($"{name} 只看一个项目", (reader.Between(fleet, UsageMerge.Scope.All, range, at, zone, b).Totals(n).Output, Rows(b).Sum(r => r.Totals.Output)), (2L, 2L));
        }
    }

    [Fact] public void LongPeriodsAreDrawnByWeekThenMonth()
    {
        List<UsageDay> Days(string first, int count) => [.. Enumerable.Range(0, count).Select(i => new UsageDay(DateTime.Parse(first).AddDays(i), new(0, 1, 0, 0, 0, 0)))];
        string Bars(string first, int count, DayOfWeek start = DayOfWeek.Monday) => UsagePeriod.Bars(Days(first, count), start) is var bars ? $"{bars.Count} {bars[0].Date:MM-dd}:{bars[0].Totals.Output} {bars[1].Date:MM-dd}:{bars[1].Totals.Output}" : "";
        Eq("62 天按天", Bars("2026-12-02", 62), "62 12-02:1 12-03:1");
        Eq("63 天按周，首周不满", Bars("2026-12-02", 63), "10 12-02:5 12-07:7");
        Eq("周从系统设置的那天起", Bars("2026-12-02", 63, DayOfWeek.Sunday), "10 12-02:4 12-06:7");
        Eq("401 天按月", Bars("2026-01-15", 401), "14 01-15:17 02-01:28");
        Eq("最早到今天", UsagePeriod.Custom(new(2020, 1, 1), new(2026, 12, 30)).At(DateTimeOffset.Parse("2026-12-30T10:00:00Z"), TimeZoneInfo.Utc).Days.Length, 2556);
    }

    /// 选了还没算好时，不拿别的时间的数字顶替，也不能导出；算好以后文件名写首尾日，内容和页面一样。
    [Fact] public void ThePageSwitchesPeriodsWhole()
    {
        var previousZone = Clock.Zone.Id;
        try { SettingsWindowTests.OnWindowThread(SwitchPeriods); }
        finally { Clock.Use(previousZone); }
    }

    static async Task SwitchPeriods()
    {
        var (data, logs) = (Temp(), Temp());
        File.WriteAllText(Path.Combine(data, "settings.json"), JsonSerializer.Serialize(new Settings { CustomUsage = [new("mine", LogKind.Claude, "Mine", "claude", logs, Custom: true)], DisabledUsage = ["claude", "codex", "agy", "copilot", "kimi", "opencode"], TimeZone = "UTC", Language = "zh-CN" }));
        var folder = Directory.CreateDirectory(Path.Combine(logs, "projects", "p")).FullName;
        var today = DateTimeOffset.UtcNow.UtcDateTime.Date;
        var from = DateOnly.FromDateTime(today.AddDays(-200)); // 比 18 周还早
        void Log(string id, DateTime day, int output) => File.AppendAllText(Path.Combine(folder, "a.jsonl"), JsonSerializer.Serialize(new { type = "assistant", sessionId = "s", cwd = @"C:\one", timestamp = new DateTimeOffset(day.AddHours(1), TimeSpan.Zero), requestId = id, message = new { id, model = "claude-opus-5-6", usage = new { input_tokens = 0, output_tokens = output } } }) + "\n");
        Log("old", today.AddDays(-200), 100);
        Log("next", today.AddDays(-199), 30);
        Log("new", today, 7);
        using var state = new AppState(data) { RunningWslForUsage = () => new HashSet<string>() };
        await state.RefreshUsage();
        Eq("默认 7 天", (state.WantedPeriod, state.Usage.Totals(7).Tokens), ((UsagePeriod?)null, 7L));
        async Task Show(UsagePeriod? period)
        {
            var ready = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            void Changed() { if (state.UsagePeriod == period) ready.TrySetResult(); }
            state.Changed += Changed;
            try
            {
                state.ShowPeriod(period);
                await ready.Task.WaitAsync(TimeSpan.FromSeconds(5));
            }
            finally { state.Changed -= Changed; }
        }

        // 和点击后立即重画一样，在交还界面线程前检查，合计结果此时还没发布。
        var shown = Show(UsagePeriod.Custom(from, from));
        Assert.False(state.CanExport(7));
        Assert.Null(state.PeriodUsage);
        await shown;
        Eq("只有那一天", state.PeriodUsage!.Totals(state.PeriodUsage.Count).Tokens, 100L);
        Eq("快捷范围不受影响", state.Usage.Totals(7).Tokens, 7L);
        var (name, csv) = await state.UsageCsv(7);
        Eq("文件名", name, $"PulseBar-{from:yyyy-MM-dd}.csv");
        Eq("内容", Encoding.UTF8.GetString(csv).Split("\r\n", StringSplitOptions.RemoveEmptyEntries)[1..].Select(l => l.Split(',')[6]), new[] { "100" });
        await Show(null);
        Assert.Null(state.PeriodUsage);
        Assert.StartsWith($"PulseBar-{today.AddDays(-6):yyyy-MM-dd}_", (await state.UsageCsv(7)).Name);
    }
}
