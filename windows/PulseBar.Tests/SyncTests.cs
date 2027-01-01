using System.Buffers.Binary;
using System.IO.Compression;
using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using Microsoft.Data.Sqlite;
using static PulseBar.TestTools;

namespace PulseBar;

/// 协议样本在 Tests/Fixtures/sync/，和 macOS 版共用。
public sealed class SyncTests : ChineseTests
{
    static JsonElement Fixture(string name) => J(File.ReadAllText(Path.Combine(Repository(), "Tests", "Fixtures", "sync", name + ".json")));
    static readonly string sender = new('b', 32), receiver = new('a', 32);
    static readonly SyncCursor start = new(null, 0);

    // MARK: 标识和加密

    [Fact] public void IdentitiesMatchTheSamples()
    {
        var f = Fixture("identity");
        foreach (var s in f.Items("device")) Eq("设备", SyncId.Device(s.Need("hardware"), s.Need("user")), s.Need("id"));
        foreach (var s in f.Items("account"))
        {
            Eq("账号", SyncId.Account(s.Need("provider"), s.Need("site"), s.Need("account")), s.Need("key"));
            // 站点从来源的设置里取，结果要一样。
            var source = new QuotaSource { Id = "x", Provider = s.Need("provider"), Region = s.Str("site") is { Length: > 0 } site ? site : null };
            Eq("来源的账号", new ProviderContext(source, null, null, false, "").AccountKey(s.Need("account")), s.Need("key"));
        }
        foreach (var s in f.Items("source")) Eq("来源", SyncId.Source(s.Need("device"), s.Need("local")), s.Need("ref"));
        foreach (var s in f.Items("request"))
        {
            var (source, log) = (s.Need("source"), s.Get("log")!.Value);
            Eq("来源编号", SyncId.Source("d", source), source);
            Eq("请求", source == "opencode" ? OpenCodeLogReader.RequestId(log.Int("time")!.Value, log.Int("input")!.Value, log.Int("output")!.Value, log.Int("cacheRead")!.Value, log.Int("cacheWrite")!.Value)
                : source == "kimi" ? KimiLogReader.RequestId(log.Int("time")!.Value, new(log.Int("input")!.Value, log.Int("output")!.Value, log.Int("cacheRead")!.Value, log.Int("cacheWrite")!.Value))
                : CopilotLogReader.RequestId(log.Need("session"), log.Int("sequence")!.Value), s.Need("id"));
        }
        Eq("本机", SyncId.ThisDevice().Length, 32);
    }

    /// 匿名机器号的两端校验向量：同一设备 ID 在 macOS 和 Windows 上算出同一个号。
    [Fact] public void MachineIdsMatchAcrossPlatforms()
    {
        const string device = "6a05d08bcf5314ca0dda8650ec7e8d32";
        Eq("Mac", SyncId.Machine("macos", device), "mac-9abb8e");
        Eq("Windows", SyncId.Machine("windows", device), "windows-9abb8e");
        Eq("其他系统", SyncId.Machine("linux", device), "device-9abb8e");
        Eq("设备参与哈希", SyncId.Machine("macos", "other"), "mac-663a80");
    }

    /// 脚本别名的规范化与读取侧校验共用同一套字符规则。
    [Fact] public void MachineAliasesAreNormalizedAndValidated()
    {
        Eq("空即清除", MachineAlias.Normalize(null), null);
        Eq("空白即清除", MachineAlias.Normalize("  \r\n\t "), null);
        Eq("不变", MachineAlias.Normalize("mf"), "mf");
        Eq("去首尾空白", MachineAlias.Normalize("  书房  "), "书房");
        Eq("控制字符换空格", MachineAlias.Normalize("a\tb"), "a b");
        Eq("回车换行换空格", MachineAlias.Normalize("a\r\nb"), "a  b");
        Eq("零宽空格换空格", MachineAlias.Normalize("a\u200Bb"), "a b");
        Eq("段落符换空格", MachineAlias.Normalize("a\u2028b"), "a b");
        Eq("截到 32 个标量", MachineAlias.Normalize(new string('书', 40)), new string('书', 32));
        Eq("第 32 个标量是空格时不留尾空格", MachineAlias.Normalize(new string('a', 31) + " b"), new string('a', 31));
        Eq("代理对按标量截", MachineAlias.Normalize(string.Concat(Enumerable.Repeat("😀", 40))), string.Concat(Enumerable.Repeat("😀", 32)));
        Assert.True(MachineAlias.Valid("mf") && MachineAlias.Valid("书房 \"PC\"") && MachineAlias.Valid(new string('书', 32)));
        Assert.False(MachineAlias.Valid("") || MachineAlias.Valid(new string('书', 33)) ||
            MachineAlias.Valid("a\nb") || MachineAlias.Valid("a\u200Bb") || MachineAlias.Valid("a\u2028b"));
    }

    [Fact] public void ChannelMatchesTheSamples()
    {
        var f = Fixture("channel");
        var code = SyncCode.Parse(f.Need("code"))!;
        foreach (var text in f.Items("accepted")) Eq("同步码", SyncCode.Parse(text.GetString()!)?.Text, code.Text);
        var group = new SyncGroup(code);
        Eq("组密钥", Convert.ToHexStringLower(group.Key), f.Need("groupKey"));
        Eq("组标签", group.Tag, f.Need("groupTag"));
        byte[] Greeting(string name) => [.. "PBS1"u8, .. Convert.FromHexString(f.Need(name))];
        byte[] client = Greeting("clientRandom"), server = Greeting("serverRandom");
        // 解样本的一端，和自己加密、自己解开的两端。
        SyncCipher End(bool isClient) => isClient ? new(group, client, server, true) : new(group, server, client, false);
        using SyncCipher readsClient = End(false), readsServer = End(true), sendsClient = End(true), sendsServer = End(false), checksClient = End(false), checksServer = End(true);
        foreach (var frame in f.Items("frames"))
        {
            var isClient = frame.Need("from") == "client";
            void Same(byte[] plain) => Assert.True(JsonElement.DeepEquals(J(Encoding.UTF8.GetString(plain)), frame.GetProperty("json")));
            Same((isClient ? readsClient : readsServer).Open(Convert.FromHexString(frame.Need("bytes"))));
            Same((isClient ? checksClient : checksServer).Open((isClient ? sendsClient : sendsServer).Seal(Encoding.UTF8.GetBytes(frame.GetProperty("json").GetRawText()))));
        }
    }

    [Fact] public void CodesThatAreNotCompleteAreRejected()
    {
        Eq("少一组", SyncCode.Parse("VNWW-1S1M-RR1V"), null);
        Eq("没有 U", SyncCode.Parse("VNWW-1S1M-RR1V-T0XU"), null);
        var code = SyncCode.Generate();
        Eq("显示后还能读回", SyncCode.Parse(code.Display), code);
        Eq("长度", code.Display.Length, 19);
    }

    [Fact] public void BadFramesAreRejected()
    {
        var group = new SyncGroup(SyncCode.Generate());
        byte[] a = SyncCipher.Greeting(), b = SyncCipher.Greeting();
        using SyncCipher client = new(group, a, b, true), server = new(group, b, a, false);
        byte[] first = client.Seal("1"u8.ToArray()), second = client.Seal("2"u8.ToArray());
        Throws("次序不对", () => server.Open(second), "同步码不一致");
        Eq("按次序", Encoding.UTF8.GetString([.. server.Open(first), .. server.Open(second)]), "12");
        Throws("解压后太大", () => { using var big = new SyncCipher(group, a, b, true); big.Seal(new byte[SyncCipher.MaxPlain + 1]); }, "无法识别");
        // 绕过发送方的检查，造一帧很小、解开很大的。
        using var packed = new MemoryStream();
        using (var deflate = new DeflateStream(packed, CompressionLevel.Optimal, true)) deflate.Write(new byte[SyncCipher.MaxPlain + 1]);
        var keys = HKDF.DeriveKey(HashAlgorithmName.SHA256, group.Key, 64, [.. a[4..], .. b[4..]], "pulsebar-session-v1"u8.ToArray());
        using var aes = new AesGcm(keys.AsSpan(0, 32), 16);
        var frame = new byte[4 + packed.Length + 16];
        BinaryPrimitives.WriteInt32BigEndian(frame, (int)packed.Length + 16);
        aes.Encrypt(new byte[12], packed.ToArray(), frame.AsSpan(4, (int)packed.Length), frame.AsSpan(4 + (int)packed.Length), frame.AsSpan(0, 4));
        using var fresh = new SyncCipher(group, b, a, false);
        Throws("撑满内存的一帧", () => fresh.Open(frame), "无法识别");
        Throws("长度太小", () => SyncCipher.BodyLength([0, 0, 0, 15]));
        Throws("长度太大", () => SyncCipher.BodyLength([1, 0, 0, 1]));
    }

    [Fact] public void MissingFieldsAreRejected()
    {
        static SyncMessage Read(string s) => SyncJson.Read(Encoding.UTF8.GetBytes(s));
        Eq("拉取", Read("""{"pull":{"state":null,"usage":{"store":null,"after":0},"history":{"store":"x","after":7}},"新的":1}""").Pull, new SyncPull(null, start, new("x", 7)));
        Throws("少了 state", () => Read("""{"pull":{"usage":{"store":null,"after":0},"history":{"store":null,"after":0}}}"""), "state");
        Throws("少了 store", () => Read("""{"pull":{"state":null,"usage":{"after":0},"history":{"store":null,"after":0}}}"""), "store");
        Throws("类型不对", () => Read("""{"pull":{"state":1,"usage":{"store":null,"after":0},"history":{"store":null,"after":0}}}"""));
        Throws("不是 JSON", () => Read("{"));
        Eq("null 要写出来", Encoding.UTF8.GetString(SyncJson.Encode(new SyncMessage { Pull = new(null, start, start) })), """{"pull":{"state":null,"usage":{"store":null,"after":0},"history":{"store":null,"after":0}}}""");
    }

    // MARK: 登记变化和发送

    /// 收的一方：按协议第五节收下每一页，编号到内容。
    sealed class Received
    {
        public string? Store; public long After; public int Pages;
        public readonly Dictionary<string, JsonElement> Rows = [];
        static string Key(JsonElement row) => row[0].GetString() is "s" or "c" && row.GetArrayLength() > 2 ? $"{row[0]} {row[1]} {row[2]}{(row[0].GetString() == "s" ? " " + row[row.GetArrayLength() == 4 ? 3 : 4] : "")}" : $"{row[0]} {row[1]}";
        public void Pull(Func<SyncCursor, SyncPage> page)
        {
            for (Pages = 0; ;)
            {
                // 过一遍 JSON，和真的收到时一样。
                var empty = new SyncPage("", [], [], 0, false);
                var reply = J(Encoding.UTF8.GetString(SyncJson.Reply("h", null, page(new(Store, After)), empty))).GetProperty("usage");
                Assert.DoesNotContain("secret", reply.GetRawText());
                if (reply.Need("store") != Store) Rows.Clear();
                foreach (var row in reply.Items("rows")) Rows[Key(row)] = row;
                foreach (var row in reply.Items("gone")) Rows.Remove(Key(row));
                (Store, After, Pages) = (reply.Need("store"), reply.Int("next")!.Value, Pages + 1);
                if (reply.Bool("more") != true) return;
            }
        }
    }

    sealed class Sender : IDisposable
    {
        public readonly string Path = System.IO.Path.Combine(Temp(), "usage.sqlite");
        public readonly UsageStore Usage;
        public readonly Received Received = new();
        public Sender() => Usage = new(Path);
        public void Dispose() => Usage.Dispose();
        public void Log(string id, params (string Id, long Output)[] events) => Usage.Commit(new(true, [.. events.Select(e => new UsageEvent(e.Id, 1_800_000_000_000, "s", @"C:\secret", "claude-opus-5-6", null, 1, e.Output, null, 0, 0, 0))],
            new("/" + id, null, 0, null, null, 0, 1)), new(new("claude", LogKind.Claude, "C", "claude", @"C:\x"), id, "/" + id, new(0, 0)));
        public string Pull(int limit = 2) { Received.Pull(c => Usage.SyncPage(receiver, c, sender, limit)); return string.Join(" ", Received.Rows.Values.Select(r => $"{r[1]}={r[5]}").Order(StringComparer.Ordinal)); }
    }

    [Fact] public void ChangesArriveIncrementally()
    {
        using var s = new Sender();
        s.Log("one", ("1", 10), ("2", 20), ("3", 30));
        s.Usage.SetSync(true);
        Eq("第一次", s.Pull(), "1=10 2=20 3=30");
        Eq("分两页", s.Received.Pages, 2);
        s.Pull();
        Eq("没有变化", s.Received.Pages, 1);
        // 另一份日志里同一请求 token 更多；原来那份少了一条，又多了一条。
        s.Log("two", ("1", 15));
        s.Log("one", ("1", 10), ("3", 30), ("4", 40));
        Eq("增量", s.Pull(), "1=15 3=30 4=40");
        s.Usage.Delete("claude");
        Eq("删了来源", s.Pull(), "");
    }

    /// 发出去以后变得不合规的行，对方要删掉；请求 ID 本身就太长的直接跳过，发删除对方也会拒绝整个回复。
    [Fact] public void InvalidRowsAreWithdrawn()
    {
        using var s = new Sender();
        s.Log("one", ("1", 10), ("2", 20));
        s.Usage.SetSync(true);
        s.Pull();
        s.Log("one", ("1", 10), ("2", SyncLimits.MaxTokens + 1));
        Eq("撤回", s.Pull(), "1=10");
        var before = s.Received.After;
        s.Log("one", ("1", 10), (new string('x', 201), 5));
        var page = s.Usage.SyncPage(receiver, new(s.Received.Store, before), sender);
        Assert.All(page.Rows.Concat(page.Gone), r => Assert.True(((r as SyncUsageRow)?.Id ?? ((SyncUsageKey)r).Id).Length <= 200));
        s.Log("one", ("1", 10), ("3", 31));
        Eq("之后照常", s.Pull(), "1=10 3=31");
        Assert.True(s.Received.After > before);
    }

    /// 发送方的库从旧备份恢复：游标对不上，要换库标识、从头发。
    [Fact] public void ARestoredDatabaseIsSentAgain()
    {
        using var s = new Sender();
        s.Log("one", ("1", 10));
        s.Usage.SetSync(true);
        s.Pull();
        var backup = Path.Combine(Temp(), "backup.sqlite");
        using (var db = Sql.Open(s.Path)) db.Run($"VACUUM INTO '{backup}'");
        s.Log("one", ("1", 10), ("lost", 99));
        Eq("恢复前", s.Pull(), "1=10 lost=99");
        var store = s.Received.Store;
        using var restored = new UsageStore(backup);
        s.Received.Pull(c => restored.SyncPage(receiver, c, sender));
        Eq("恢复后", string.Join(" ", s.Received.Rows.Values.Select(r => r[1].ToString())), "1");
        Assert.NotEqual(store, s.Received.Store);
        store = s.Received.Store;
        s.Received.Pull(c => restored.SyncPage(receiver, c, sender));
        Eq("之后继续增量", s.Received.Store, store);
    }

    /// 日志只是修改时间变了，整份重读：内容没变的行不能当成变化再发一遍。
    [Fact] public void OnlyChangedRowsAreRegistered()
    {
        using var s = new Sender();
        UsageEvent E(string id, long output, string? model = null, long ts = 5, long? reasoning = null) => new(id, ts, "s", null, model, null, 1, output, reasoning, 0, 0, 0);
        void Commit(bool all, params UsageEvent[] events) => s.Usage.Commit(new(all, [.. events], new("/a", null, 0, null, null, 0, 1)), new(new("claude", LogKind.Claude, "C", "claude", @"C:\x"), "a", "/a", new(0, 0)));
        long Seq() { using var db = Sql.Open(s.Path); return db.Rows("SELECT max(seq) FROM sync_changes", r => r.GetInt64(0))[0]; }
        string Rows() { using var db = Sql.Open(s.Path); return string.Join(" ", db.Rows("SELECT event_id, ts, output, model, reasoning FROM usage_events ORDER BY event_id", r => $"{r.GetString(0)}:{r.GetInt64(1)}:{r.GetInt64(2)}:{r.Text(3)}:{r.Real(4)}")); }
        // 同一请求有两行：时间取第一行，其余取最后一行。
        UsageEvent[] log = [E("1", 10, ts: 5), E("1", 11, ts: 6), E("2", 20), E("3", 30, "m", reasoning: 0)];
        Commit(true, log);
        s.Usage.SetSync(true);
        var (before, rows) = (Seq(), Rows());
        Eq("内容", rows, "1:5:11:: 2:5:20:: 3:5:30:m:0");
        Commit(true, log);
        Eq("原样重读", (Seq() - before, Rows()), (0, rows));
        Commit(true, E("1", 12, ts: 5), log[3]);
        Eq("改一条、删一条", (Seq() - before, Rows()), (2, "1:5:12:: 3:5:30:m:0"));
        Commit(true, E("1", 12, "m", ts: 5), log[3]);
        Eq("空变成有", (Seq() - before, Rows()), (3, "1:5:12:m: 3:5:30:m:0"));
        Commit(true, E("1", 12, ts: 5), E("3", 30, "m"));
        Eq("有变成空，0 变成空", (Seq() - before, Rows()), (5, "1:5:12:: 3:5:30:m:"));
        Commit(false, E("1", 12, ts: 9));
        Eq("接着读：时间仍是第一行的", (Seq() - before, Rows()), (5, "1:5:12:: 3:5:30:m:"));
        Commit(true, E("1", 12, ts: 9), E("3", 30, "m"));
        Eq("整份重读：时间更正", (Seq() - before, Rows()), (6, "1:9:12:: 3:5:30:m:"));
    }

    /// 只写变化的行以后，库里的内容要和原来“先全删再逐行写”完全一样。
    [Fact] public void CommitsGiveTheSameRowsAsBefore()
    {
        var random = new Random(7);
        string Fresh() { var path = Path.Combine(Temp(), "u.sqlite"); using (new UsageStore(path)) { } return path; }
        var (path, before) = (Fresh(), Fresh());
        using var store = new UsageStore(path);
        using var old = Sql.Open(before);
        UsageSource source = new("claude", LogKind.Claude, "C", "claude", @"C:\x");
        for (var round = 0; round < 200; round++)
        {
            var (all, log) = (random.Next(3) == 0, "log" + random.Next(2));
            string? Maybe(string text) => random.Next(3) == 0 ? null : text + random.Next(2);
            var events = Enumerable.Range(0, random.Next(8)).Select(_ => new UsageEvent("e" + random.Next(6), random.Next(4), "s" + random.Next(2), Maybe("p"), Maybe("m"), Maybe("t"),
                random.Next(2), random.Next(2), random.Next(2) == 0 ? null : random.Next(2), random.Next(2), random.Next(2), random.Next(2), Maybe("c"), random.Next(2) == 0 ? null : random.Next(2))).ToList();
            store.Commit(new(all, events, new("/" + log, null, 0, null, null, 0, 1)), new(source, log, "/" + log, new(0, 0)));
            if (all) old.Run("DELETE FROM usage_events WHERE source='claude' AND log_id=?1", log);
            foreach (var e in events)
                old.Run("""
                    INSERT INTO usage_events VALUES ('claude',?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14,?15)
                    ON CONFLICT DO UPDATE SET session_id=excluded.session_id, project=excluded.project, model=excluded.model,
                        service_tier=excluded.service_tier, input=excluded.input, output=excluded.output, reasoning=excluded.reasoning,
                        cache_read=excluded.cache_read, cache_write_5m=excluded.cache_write_5m, cache_write_1h=excluded.cache_write_1h,
                        channel=coalesce(excluded.channel, usage_events.channel), generation_ms=coalesce(excluded.generation_ms, usage_events.generation_ms)
                    """, log, e.Id, e.Ts, e.SessionId, e.Project, e.Model, e.ServiceTier, e.Input, e.Output, e.Reasoning, e.CacheRead, e.CacheWrite5m, e.CacheWrite1h, e.Channel, e.GenerationMs);
        }
        static List<string> Dump(SqliteConnection db) => db.Rows("SELECT * FROM usage_events ORDER BY 1, 2, 3", r => string.Join("|", Enumerable.Range(0, r.FieldCount).Select(i => r.IsDBNull(i) ? "null" : r.GetValue(i))));
        using var mine = Sql.Open(path);
        Eq("两种写法", Dump(mine), Dump(old));
    }

    /// 取一页必须用上索引，否则十几万条的库要十几秒。
    [Fact] public void PagesAreFast()
    {
        using var s = new Sender();
        using (var db = Sql.Open(s.Path)) db.Run("""
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 60000)
            INSERT INTO usage_events SELECT 'claude', 'log' || (i % 300), 'msg' || i, 1700000000000 + i, 's', NULL, 'm', NULL, 1, 2, NULL, 3, 4, 5, NULL, NULL FROM n
            """);
        s.Usage.SetSync(true);
        var watch = System.Diagnostics.Stopwatch.StartNew();
        s.Pull(SyncLimits.UsagePage);
        Eq("全部收到", (s.Received.Rows.Count, s.Received.Pages), (60000, 12));
        Assert.True(watch.Elapsed.TotalSeconds < 10, $"用了 {watch.Elapsed.TotalSeconds:0.0} 秒");
    }

    [Fact] public void HistoryArrives()
    {
        using var h = new QuotaHistory(Path.Combine(Temp(), "h.sqlite"));
        var reset = now.AddDays(3);
        void Record(double used, double minutes) => h.Record("SRC", "claude", new(null, now) { Windows = [new("weekly", Msg.Of("window.weekly"), used, reset, 604_800)] }, now.AddMinutes(minutes));
        var r = new Received();
        void Pull() => r.Pull(c => h.SyncPage(receiver, c, sender, 1));
        Record(10, 0);
        h.SetSync(true);
        Pull();
        Record(10, 2);
        Record(30, 4);
        Pull();
        var id = SyncId.Source(sender, "SRC");
        long t0 = now.ToUnixTimeMilliseconds(), at = reset.ToUnixTimeMilliseconds();
        Eq("变化点", r.Rows.Values.Where(x => x[0].GetString() == "s").Select(x => x.GetRawText()).Order(StringComparer.Ordinal), new[]
        {
            $"""["s","{id}","weekly","percent",{t0},{t0 + 120_000},10,{at},604800]""", $"""["s","{id}","weekly","percent",{t0 + 240_000},{t0 + 240_000},30,{at},604800]""",
        });
        var cycle = r.Rows.Values.Single(x => x[0].GetString() == "c");
        Eq("周期", cycle.GetRawText(), $$$"""["c","{{{id}}}",{{{cycle[2]}}},"weekly",{"key":"window.weekly","params":{}},604800,{{{at}}},{{{t0}}},{{{t0 + 240_000}}},30,30,0,3,false]""");
        h.Delete("SRC");
        Pull();
        Eq("删了来源", r.Rows.Count, 0);
    }

    [Fact] public void LeavingRestoresTheDatabases()
    {
        using var s = new Sender();
        List<string> Schema() { using var db = Sql.Open(s.Path); return db.Rows("SELECT name FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' ORDER BY name", r => r.GetString(0)); }
        var before = Schema();
        s.Usage.SetSync(true);
        Eq("建了表", Schema().Except(before).Order(StringComparer.Ordinal), new[] { "sync_changes", "sync_events", "sync_peers", "sync_store", "sync_usage_events_delete", "sync_usage_events_insert", "sync_usage_events_update" });
        s.Usage.SetSync(true); // 重复打开没有影响
        s.Usage.SetSync(false);
        Eq("删干净", Schema(), before);
        s.Log("one", ("1", 10)); // 触发器也要删干净
    }

    // MARK: 接收

    /// 一项不对就整个拒绝，不能写进一部分。
    [Theory]
    [InlineData("""["claude","1",5,null,1,2,3,4]""", "usage.rows")] // 少一项
    [InlineData("""["claude","1",5,null,1,2,3,4,-1]""", "usage.rows")]
    [InlineData("""["claude","1",5,null,1,2,3,4,1.5]""", "JSON")]
    [InlineData("""["claude",null,5,null,1,2,3,4,5]""", "JSON")]
    [InlineData("""["claude","1",4102444800001,null,1,2,3,4,5]""", "usage.rows")]
    public void InvalidRepliesAreRejected(string row, string what)
    {
        static byte[] Reply(string rows, string history = "", string state = "") => Encoding.UTF8.GetBytes(
            $$$"""{"stateHash":"h",{{{state}}}"usage":{"store":"u","rows":[{{{rows}}}],"gone":[],"next":1,"more":false},"history":{"store":"h","rows":[{{{history}}}],"gone":[["s","r","weekly",1],["c","r",2]],"next":1,"more":false}}""");
        Eq("好的", SyncJson.ReadReply(Reply("""["claude","1",5,null,1,2,3,4,5]""", """["s","r","weekly","percent",1,2,42.5,null,null],["c","r",2,"weekly",{"key":"window.weekly","params":{}},604800,3,1,2,62,42.5,1,3,false]""")).History.Rows.Count, 2);
        Throws(row, () => SyncJson.ReadReply(Reply(row)), what);
        Throws("首次晚于最后", () => SyncJson.ReadReply(Reply("", """["s","r","weekly","percent",3,2,42.5,null,null]""")), "history.rows");
        Throws("不认识的种类", () => SyncJson.ReadReply(Reply("", """["x","r"]""")), "history.rows");
        Throws("状态缺字段", () => SyncJson.ReadReply(Reply("", state: """ "state":{"sources":[],"usage":[]},""")), "JSON");
        Throws("状态里有空项", () => SyncJson.ReadReply(Reply("", state: """ "state":{"scannedAt":null,"sources":[null],"usage":[]},""")), "state");
        Throws("对方拒绝", () => SyncJson.ReadReply("""{"error":"removed"}"""u8.ToArray()), Msg.Of("error.sync.removed").Text);
    }

    static readonly SyncHello from = new(sender, "Mini", "macos", "1", 0);
    static SyncPage Page(string store, long next, bool more, params ISyncRow[] changes) => new(store, [.. changes.Where(c => c is not SyncUsageKey)], [.. changes.Where(c => c is SyncUsageKey)], next, more);
    static SyncUsageRow Row(string id, long output) => new("claude", id, 5, null, 1, output, 0, 0, 0);
    static string Rows(DeviceStore d) { List<string> rows = []; d.ForEachUsage(0, long.MaxValue, (_, r) => rows.Add($"{r.Id}={r.Output}")); return string.Join(" ", rows.Order(StringComparer.Ordinal)); }

    [Fact] public void PullsAreWrittenAsAWhole()
    {
        using var devices = new DeviceStore(Path.Combine(Temp(), "devices.sqlite"));
        var none = Page("h", 0, false);
        void Pull(CancellationToken stop, params SyncPage[] pages)
        {
            var batch = new SyncBatch(devices.NextPull(sender));
            foreach (var page in pages) batch.Add(new("s", batch.StateHash is null ? new(1, [], []) : null, page, none));
            devices.Apply(batch, from, -7, null, "1.2.3.4:5", now, stop);
        }
        Pull(default, Page("a", 2, true, Row("1", 10), Row("2", 20)), Page("a", 3, false, Row("3", 30)));
        Eq("收到", Rows(devices), "1=10 2=20 3=30");
        Eq("设备", devices.Devices().Select(d => (d.Title, d.ClockOffset, devices.LastAddresses()[d.Id], d.SyncedAt, d.State!.ScannedAt)), new[] { ("Mini", -7.0, "1.2.3.4:5", (DateTimeOffset?)now, 1L) });
        Eq("下次接着", devices.NextPull(sender), new SyncPull("s", new("a", 3), new("h", 0)));
        // 同一个键出现几次，以最后一次为准：先删后有是有，先有后删是没有。
        Pull(default, Page("a", 4, true, new SyncUsageKey("claude", "1"), Row("2", 21)), Page("a", 5, false, Row("1", 11), new SyncUsageKey("claude", "2")));
        Eq("次序", Rows(devices), "1=11 3=30");
        // 对方中途换了库：前面收的不要，旧的整个换掉。
        Pull(default, Page("a", 6, true, Row("4", 40)), Page("b", 1, false, Row("5", 50)));
        Eq("换库", Rows(devices), "5=50");
        Throws("游标倒退", () => Pull(default, Page("b", 0, false)), "page");
        Throws("还有却不前进", () => Pull(default, Page("b", 1, true)), "page");
        // 期间移除或换码：晚到的不能写。
        Assert.Throws<OperationCanceledException>(() => Pull(new(true), Page("b", 2, false, Row("6", 60))));
        Eq("没有写", (Rows(devices), devices.NextPull(sender).Usage.After), ("5=50", 1L));

        devices.Rename(sender, "书房");
        Pull(default, Page("b", 2, false));
        Eq("改过的名字留着", devices.Devices()[0].Title, "书房");
        devices.Remove(sender, "书房");
        Eq("移除", (Rows(devices), devices.Devices().Count, devices.Removed()[sender], devices.NextPull(sender)), ("", 0, "书房", new SyncPull(null, start, start)));
        Eq("上次的地址留着，恢复后接着用", (devices.Restore(sender), devices.IsRemoved(sender), devices.LastAddresses()[sender]), ((string?)null, false, "1.2.3.4:5"));
    }

    /// 合并周期要用全部百分比记录，不能只看最近 70 天，否则会漏掉重置卡；余额照旧。
    [Fact] public void OldSamplesStillCountInCycles()
    {
        using var h = new QuotaHistory(Path.Combine(Temp(), "h.sqlite"));
        var old = now.AddDays(-100);
        foreach (var (hours, used) in new[] { (0, 20.0), (1, 90), (2, 40) })
            h.Record("x", "deepseek", new(null, now) { Windows = [new("weekly", Msg.Of("window.weekly"), used, old.AddDays(5), 604_800)], Amounts = [new("CNY", "total", used)] }, old.AddHours(hours));
        var source = h.MergeSource("x", new("a", "1"), now);
        var cycle = HistoryMerge.Cycles("weekly", false, [source], HistoryMerge.Samples([source])["weekly"]).Single();
        Eq("一直读到最早", (source.Samples.Count, source.Cycles.Count, cycle.Total, cycle.Resets), (3, 1, 130.0, 1L));
    }

    // MARK: 状态和账号

    [Fact] public void TheStateLeavesPrivateTextOut()
    {
        var source = new QuotaSource { Id = Guid.NewGuid().ToString(), Provider = "claude", Nickname = "工作", Root = @"\\wsl.localhost\Ubuntu\home\someone\.claude", ToolPath = @"C:\Users\someone\bin" };
        var snapshot = new ProviderSnapshot("MAX", now)
        {
            Account = "someone@example.com", AccountKey = "abc", Windows = [new("weekly", Msg.Of("window.weekly"), 40, null, 604_800)],
            Notes = [Msg.Of("provider.claude.resetsMissing"), Msg.Of("provider.credit.unreadable", ("reason", @"C:\Users\someone\x")), "someone 的原文"],
        };
        UsageSource wsl = new("claude@Ubuntu/someone", LogKind.Claude, "Claude Code · WSL", "claude", source.Root), custom = new(Guid.NewGuid().ToString(), LogKind.Claude, ".glm", "zai", @"C:\Users\someone\.glm", Custom: true), codex = new("codex", LogKind.Codex, "Codex", "codex", @"C:\Users\someone\.codex");
        var state = SyncState.Build(receiver, null, [new(source, snapshot, SyncFailure.Setup), new(new() { Id = "k", Provider = "kimi", Region = "international" }, null, null)], new Dictionary<string, List<string>> { [source.Id] = [wsl.Id, custom.Id] },
            [(codex, true), (wsl, false), (custom, true)], new Dictionary<string, DateTimeOffset> { ["codex"] = DateTimeOffset.FromUnixTimeMilliseconds(5) });
        var json = Encoding.UTF8.GetString(state.Encoded().Json);
        foreach (var secret in new[] { "someone", "Ubuntu", source.Id, custom.Id, "Users" }) Assert.DoesNotContain(secret, json);
        string weRef = SyncId.Source(receiver, wsl.Id), cuRef = SyncId.Source(receiver, custom.Id);
        Eq("状态", json, $$$$"""
            {"scannedAt":null,"sources":[{"ref":"{{{{SyncId.Source(receiver, source.Id)}}}}","provider":"claude","site":"","account":"abc","title":"工作","links":["{{{{weRef}}}}","{{{{cuRef}}}}"],"error":"setup","snapshot":{"at":1800000000000,"plan":"MAX","windows":[{"id":"weekly","label":{"key":"window.weekly","params":{}},"used":40,"resetsAt":null,"duration":604800}],"resets":[],"resetsAt":null,"balances":[],"notes":[{"key":"provider.claude.resetsMissing","params":{}}]}},{"ref":"{{{{SyncId.Source(receiver, "k")}}}}","provider":"kimi","site":"international","account":null,"title":null,"links":[],"error":null,"snapshot":null}],"usage":[{"ref":"codex","kind":"codex","name":"Codex","brand":"codex","enabled":true,"builtIn":true,"wsl":false,"asOf":5},{"ref":"{{{{weRef}}}}","kind":"claude","name":"Claude Code · WSL","brand":"claude","enabled":false,"builtIn":true,"wsl":true,"asOf":null},{"ref":"{{{{cuRef}}}}","kind":"claude","name":".glm","brand":"zai","enabled":true,"builtIn":false,"wsl":false,"asOf":null}]}
            """);
    }

    [Fact] public void AccountsAreReadFromEachProvidersOwnFile()
    {
        var home = Temp();
        Eq("默认目录", ClaudeProvider.AccountPath(ProviderInfo.DefaultRoot("claude")), ProviderInfo.DefaultRoot("claude") + ".json");
        Eq("WSL", ClaudeProvider.AccountPath(@"\\wsl.localhost\U\home\a\.claude"), @"\\wsl.localhost\U\home\a\.claude.json");
        Eq("没有文件", ClaudeProvider.Account(home), null);
        File.WriteAllText(Path.Combine(home, ".claude.json"), """{"oauthAccount":{"accountUuid":"AAAA","organizationUuid":"BBBB"}}""");
        Eq("另设的目录", ClaudeProvider.Account(home), "aaaa/bbbb");
        var body = Convert.ToBase64String("""{"https://api.openai.com/auth":{"chatgpt_user_id":"user-abc"},"sub":"auth0|user_01ABC"}"""u8).TrimEnd('=');
        Eq("codex", CodexProvider.Account($"x.{body}.y", "acct-def"), "user-abc/acct-def");
        Eq("codex 没有工作区", CodexProvider.Account($"x.{body}.y", null), null);
        Eq("cursor", GrokBotProvider.User(Jwt.Payload($"x.{body}.y")), "user_01ABC");
    }

    [Fact] public void ResetsAreKeptForTheSameAccount()
    {
        var old = new ProviderSnapshot(null, now) { AccountKey = "x", Resets = [new("R", 1, null, null)], ResetsReadAt = now };
        var same = new ProviderSnapshot(null, now) { AccountKey = "x" }.KeepResets(old);
        Eq("同一账号", (same.Resets.Count, same.ResetsReadAt), (1, (DateTimeOffset?)now));
        var other = new ProviderSnapshot(null, now) { AccountKey = "y" }.KeepResets(old);
        Eq("换了账号", (other.Resets.Count, other.ResetsReadAt), (0, (DateTimeOffset?)null));
        // Claude：查询被拒时沿用旧的卡，成功读到的时间不变；读到了才更新。
        ProviderSnapshot Claude(string s, bool rejected, ProviderSnapshot? previous, int minutes) => ClaudeProvider.Build(J(s), null, true, true, rejected, previous, now.AddMinutes(minutes));
        var first = Claude("""{"five_hour":{"utilization":1},"cedar_ember":{"eligible":true,"grants":[]}}""", false, null, 0);
        var second = Claude("""{"five_hour":{"utilization":1}}""", true, first, 60);
        Eq("读到零张也算；被拒不变", (first.ResetsReadAt, second.ResetsReadAt, second.ResetsFetchedAt), ((DateTimeOffset?)now, (DateTimeOffset?)now, (DateTimeOffset?)now.AddMinutes(60)));
    }

    /// 错误的种类要和 macOS 版分得一样，直接拿它的源码对照。
    [Fact] public void FailuresMatchMac()
    {
        var checkedKeys = 0;
        var mine = string.Concat(Directory.GetFiles(Path.Combine(Repository(), "windows", "PulseBar.Core"), "*Providers.cs").Select(File.ReadAllText));
        foreach (var file in Directory.GetFiles(Path.Combine(Repository(), "Sources", "PulseBar", "Quota"), "*.swift", SearchOption.AllDirectories))
            foreach (Match m in Regex.Matches(File.ReadAllText(file), """(?:ProviderError)?\.(notConfigured|authExpired|toolFailed|vendor|responseChanged)\(LocalizedMessage\("([^"]+)"|(authHint): LocalizedMessage\("([^"]+)"|\b(authHint)[^\n]*"(provider\.[^"]+)"""))
            {
                var (kind, key) = m.Groups[1].Success ? (m.Groups[1].Value, m.Groups[2].Value) : ("authExpired", m.Groups[4].Success ? m.Groups[4].Value : m.Groups[6].Value);
                if (!mine.Contains($"\"{key}\"") || mine.Contains($"Changed(Msg.Of(\"{key}\"")) continue; // Windows 版没有的，或外面统一包了一层“格式变了”的
                var want = kind switch { "notConfigured" => SyncFailure.Setup, "authExpired" => SyncFailure.Auth, "responseChanged" => SyncFailure.Changed, _ => SyncFailure.Other };
                Eq(key, ProviderException.FailureOf(key), want);
                checkedKeys++;
            }
        Assert.True(checkedKeys > 20, $"只对照了 {checkedKeys} 个");
    }

    [Fact] public void OnlyListedSourcesAreComplete()
    {
        using var store = new UsageStore(Path.Combine(Temp(), "u.sqlite"));
        var there = Temp();
        Directory.CreateDirectory(Path.Combine(there, "projects"));
        var scanner = new UsageScanner(store);
        var problems = scanner.Scan([new("claude", LogKind.Claude, "没装", "claude", Path.Combine(there, "none")), new("ok", LogKind.Claude, "在", "claude", there, true),
            new("lost", LogKind.Claude, "盘没挂上", "claude", Path.Combine(there, "lost"), true), new("wsl", LogKind.Claude, "没在运行", "claude", @"\\wsl.localhost\None\home\a\.claude")], new HashSet<string>());
        Eq("统计完整的", scanner.Listed.Order(StringComparer.Ordinal), new[] { "claude", "ok" });
        Eq("有问题的", problems.Keys, new[] { "lost" });
    }

    [Fact] public void NamesAreEscapedForDns()
    {
        Eq("点", ServiceAnnouncement.Label(@"My.PC\1"), @"My\.PC\\1");
        Eq("63 个字节", ServiceAnnouncement.Label(new string('中', 30)).Length, 21);
    }
}

/// 通过本机的网络接口真的连一次。不广播，免得打扰局域网。
public sealed class SyncCenterTests : ChineseTests
{
    sealed class MemoryCode : ISyncCodeStorage { string? code; public string? Read() => code; public void Save(string c) => code = c; public void Delete() => code = null; }

    sealed class Machine(string letter, SyncSettings? settings = null) : ISyncHost
    {
        public readonly string Home = Temp();
        public readonly SyncSettings Settings = settings ?? new() { Name = "Machine " + letter };
        readonly SemaphoreSlim gate = new(1);
        SyncCenter? center;
        readonly MemoryCode code = new();
        public string Usage => Path.Combine(Home, "usage.sqlite");
        public string Devices => Path.Combine(Home, "devices.sqlite");
        public SyncCenter Center => center ??= new(new string(letter[0], 32), Settings, code, Usage, Devices, this, "1.0.0", discovers: false);
        public Task<SyncState> State() => Task.FromResult(new SyncState(1, [], []));
        public async Task<T> History<T>(Func<QuotaHistory, T> body)
        {
            await gate.WaitAsync();
            try { using var h = new QuotaHistory(Path.Combine(Home, "h.sqlite")); return body(h); } finally { gate.Release(); }
        }
        public void SaveSettings() { }
        public void Restart() => center = null;
    }

    /// 另一台机器：按协议手动走一遍。
    static async Task<SyncConnection> Connect(int port, SyncCode code)
    {
        var socket = new Socket(AddressFamily.InterNetwork, SocketType.Stream, ProtocolType.Tcp);
        await socket.ConnectAsync(IPAddress.Loopback, port);
        var connection = new SyncConnection(socket);
        await connection.Open(new(code), true, Limit);
        return connection;
    }
    static CancellationToken Limit => new CancellationTokenSource(TimeSpan.FromSeconds(15)).Token;
    static readonly string peer = new('b', 32);
    static async Task<JsonElement> Ask(SyncConnection c, SyncMessage message)
    {
        await c.Send(SyncJson.Encode(message), Limit);
        return J(Encoding.UTF8.GetString(await c.Receive(Limit)));
    }
    static SyncMessage Hello(string? id = null, int v = 1) => new() { Hello = new(id ?? peer, "对方", "macos", "1", 1_800_000_000_000, v) };
    static readonly SyncMessage pull = new() { Pull = new(null, new(null, 0), new(null, 0)) };
    static async Task Closed(SyncConnection c) => await Assert.ThrowsAnyAsync<IOException>(() => c.Receive(Limit));

    [Fact] public async Task APeerCanPull()
    {
        var m = new Machine("a");
        using (var u = new UsageStore(m.Usage)) { }
        using (var db = Sql.Open(m.Usage)) db.Run("INSERT INTO usage_events VALUES ('claude','l','1',1800000000000,'s',NULL,'m',NULL,1,2,NULL,3,4,5,NULL,NULL)");
        var code = SyncCode.Generate();
        await m.Center.Join(code);
        using var c = await Connect(m.Center.Port!.Value, code);
        var hello = (await Ask(c, Hello())).GetProperty("hello");
        Eq("回的 hello", (hello.Need("id"), hello.Need("name"), hello.Need("os"), hello.Int("v")), (new string('a', 32), "Machine a", "windows", 1L));
        Eq("连着的机器", m.Center.Connected.Select(x => x.Name), new[] { "对方" });
        var reply = await Ask(c, pull);
        Eq("第一次", (reply.Get("state") is not null, reply.GetProperty("usage").GetProperty("rows").GetRawText()), (true, """[["claude","1",1800000000000,"m",1,2,3,4,5]]"""));
        SyncCursor Next(string part) => new(reply.GetProperty(part).Need("store"), reply.GetProperty(part).Int("next")!.Value);
        reply = await Ask(c, new() { Pull = new(reply.Need("stateHash"), Next("usage"), Next("history")) });
        Eq("没有变化", (reply.Get("state") is null, reply.GetProperty("usage").GetProperty("rows").GetArrayLength()), (true, 0));

        // 移除名单每次回复前都查：已经连着的也要断开。
        using (var d = new DeviceStore(m.Devices)) d.Remove(peer, "对方");
        await Assert.ThrowsAnyAsync<IOException>(() => Ask(c, pull));
        using var again = await Connect(m.Center.Port.Value, code);
        Eq("再来连", (await Ask(again, Hello())).Need("error"), "removed");
        await Closed(again);
        await m.Center.Leave();
        using (var d = new DeviceStore(m.Devices)) Eq("名单也清了", d.IsRemoved(peer), false);
        using (var db = Sql.Open(m.Usage)) Eq("登记也清了", db.Rows("SELECT name FROM sqlite_master WHERE name LIKE 'sync_%'", r => r.GetString(0)).Count, 0);
    }

    [Fact] public async Task StrangersGetNothing()
    {
        var m = new Machine("a");
        var code = SyncCode.Generate();
        await m.Center.Join(code);
        var port = m.Center.Port!.Value;
        using (var wrong = await Connect(port, SyncCode.Generate()))
        {
            await wrong.Send(SyncJson.Encode(Hello()), Limit);
            await Closed(wrong);
        }
        using (var self = await Connect(port, code)) Eq("自己", (await Ask(self, Hello(new('a', 32)))).Need("error"), "removed");
        using (var newer = await Connect(port, code)) Eq("版本不同", (await Ask(newer, Hello(v: 2))).GetRawText(), """{"error":"version","v":1}""");
        Eq("没有算作连着", m.Center.Connected.Count, 0);

        // 没通过验证的最多 8 条，多出来的马上关掉。
        List<Socket> idle = [];
        for (var i = 0; i < 9; i++) { var s = new Socket(AddressFamily.InterNetwork, SocketType.Stream, ProtocolType.Tcp); await s.ConnectAsync(IPAddress.Loopback, port); idle.Add(s); }
        int last;
        try { last = await idle[8].ReceiveAsync(new byte[1], Limit); } catch (SocketException) { last = 0; }
        Eq("第 9 条", (last, idle[0].Poll(0, SelectMode.SelectRead)), (0, false));
        idle.ForEach(s => s.Dispose());

        // 换码：断开所有连接，旧码连不上。
        using var old = await ConnectWhenFree(port, code);
        await Ask(old, Hello());
        await m.Center.Join(SyncCode.Generate());
        await Assert.ThrowsAnyAsync<IOException>(() => Ask(old, pull));
        Eq("端口不变", m.Center.Port, port);
        await m.Center.Leave();
        await Assert.ThrowsAsync<SocketException>(() => Connect(port, code));
    }

    /// 前面那些连接要过一会儿才被清掉，名额满时重试。
    static async Task<SyncConnection> ConnectWhenFree(int port, SyncCode code)
    {
        for (var i = 0; ; i++)
            try { return await Connect(port, code); } catch (Exception e) when (i < 50 && e is IOException or SocketException) { await Task.Delay(50); }
    }

    [Fact] public async Task ThePortStaysTheSame()
    {
        var a = new Machine("a");
        Eq("没打开时不监听", a.Center.Port, null);
        await a.Center.Resume();
        Eq("没打开过，恢复也不监听", a.Center.Port, null);
        var code = SyncCode.Generate();
        await a.Center.Join(code);
        var port = a.Center.Port;
        using (var c = await Connect(port!.Value, code))
        {
            await Ask(c, Hello());
            await a.Center.Rename("改名了");
            await Closed(c);
        }
        Eq("改名不换端口", a.Center.Port, port);
        using (var c = await Connect(port.Value, code)) Eq("新名字", (await Ask(c, Hello())).GetProperty("hello").Need("name"), "改名了");
        // 重启：接着同步，端口不变。
        await a.Center.Stop();
        a.Restart();
        await a.Center.Resume();
        Eq("重启后", (a.Center.Port, a.Center.Code), (port, code));
        // 端口被占着：换一个，不能起不来。
        var b = new Machine("b", new() { Port = port.Value });
        await b.Center.Join(code);
        Assert.True(b.Center.Port is { } other && other != port);
        await b.Center.Leave();
        await a.Center.Leave();
        Eq("退出后", (a.Center.IsOn, a.Center.Port, a.Settings.Port), (false, (int?)null, port.Value));
    }

    [Fact] public async Task EmptyDeviceNameFallsBackWhenJoiningSync()
    {
        var a = new Machine("a");
        await a.Center.Rename("   ");
        Eq("未开同步时允许留空", a.Center.DeviceName, "");
        var code = SyncCode.Generate();
        await a.Center.Join(code);
        Assert.False(string.IsNullOrWhiteSpace(a.Center.DeviceName));
        using (var c = await Connect(a.Center.Port!.Value, code))
            Eq("握手不发空名", (await Ask(c, Hello())).GetProperty("hello").Need("name"), a.Center.DeviceName);
        await a.Center.Rename("   ");
        Assert.False(string.IsNullOrWhiteSpace(a.Center.DeviceName));
        await a.Center.Leave();
    }

    static async Task Until(string what, Func<bool> done, Action? nudge = null)
    {
        for (var watch = System.Diagnostics.Stopwatch.StartNew(); !done(); await Task.Delay(50))
        {
            Assert.True(watch.Elapsed.TotalSeconds < 15, "等不到：" + what);
            nudge?.Invoke();
        }
    }

    static string Pulled(Machine m) { using var d = new DeviceStore(m.Devices); List<string> rows = []; d.ForEachUsage(0, long.MaxValue, (device, r) => rows.Add($"{device[0]}{r.Id}={r.Output}")); return string.Join(" ", rows.Order(StringComparer.Ordinal)); }
    static void Write(Machine m, string id, long output) { using var db = Sql.Open(m.Usage); db.Run("INSERT OR REPLACE INTO usage_events VALUES ('claude','l',?1,1800000000000,'s',NULL,'m',NULL,1,?2,NULL,0,0,0,NULL,NULL)", id, output); }
    static readonly string idA = new('a', 32), idB = new('b', 32);
    static bool Online(Machine m, string id) => m.Center.Links.GetValueOrDefault(id) is { State: SyncLinkState.Online };

    [Fact] public async Task TwoMachinesPullFromEachOther()
    {
        Machine a = new("a"), b = new("b");
        foreach (var m in new[] { a, b }) using (new UsageStore(m.Usage)) { }
        Write(b, "1", 10);
        var code = SyncCode.Generate();
        await a.Center.Join(code);
        await b.Center.Join(code);
        Eq("地址不对", a.Center.Connect("没有端口"), false);
        Eq("手动连接", a.Center.Connect($"127.0.0.1:{b.Center.Port}"), true);
        await Until("连上", () => Online(a, idB));
        Eq("收到", (Pulled(a), a.Center.Devices.Single().Title, a.Center.Addresses.Count), ("b1=10", "Machine b", 0));

        Write(b, "2", 20);
        await Until("增量", () => Pulled(a) == "b1=10 b2=20", a.Center.PullNow);

        // 对方重新启动：不靠手动地址和系统发现，用上次的地址自己连回来。
        await a.Center.Stop();
        using (var db = Sql.Open(a.Devices)) db.Run("UPDATE devices SET address=NULL");
        a.Restart();
        await a.Center.Resume();
        await Until("用上次的地址", () => Online(a, idB));
        await b.Center.Stop();
        await Until("关着算离线，不算出错", () => !a.Center.Links.ContainsKey(idB), a.Center.PullNow);
        Eq("数据留着", Pulled(a), "b1=10 b2=20");
        Write(b, "3", 30);
        b.Restart();
        await b.Center.Resume();
        await Until("重新连上", () => Online(a, idB) && Pulled(a) == "b1=10 b2=20 b3=30", a.Center.PullNow);

        // 移除：数据删掉、不再连；恢复：用上次的地址从头收。
        await a.Center.Remove(idB);
        Eq("移除", (Pulled(a), a.Center.Devices.Count, a.Center.Links.Count, a.Center.Removed[idB]), ("", 0, 0, "Machine b"));
        await a.Center.Restore(idB);
        await Until("恢复", () => Online(a, idB));
        Eq("恢复以后", (Pulled(a), a.Center.Removed.Count), ("b1=10 b2=20 b3=30", 0));

        // 换码：两边的码不同就连不上，已经收到的留着；退出才清掉。
        await b.Center.Join(SyncCode.Generate());
        await Until("码不同", () => !Online(a, idB), a.Center.PullNow);
        Eq("还在", Pulled(a), "b1=10 b2=20 b3=30");
        await a.Center.Leave();
        Eq("退出", (Pulled(a), a.Center.Devices.Count, a.Center.Links.Count), ("", 0, 0));
        await b.Center.Leave();
    }

    /// 记着的地址现在是另一台机器的：不能把它的数据算到原来那台名下。
    [Fact] public async Task AnAddressThatChangedHandsIsDropped()
    {
        Machine a = new("a"), b = new("b");
        using (new UsageStore(b.Usage)) { }
        Write(b, "1", 10);
        var code = SyncCode.Generate();
        await b.Center.Join(code);
        var gone = new string('c', 32);
        using (var d = new DeviceStore(a.Devices))
            d.Apply(new(new(null, new(null, 0), new(null, 0))), new(gone, "旧的", "macos", "1", 0), 0, null, $"127.0.0.1:{b.Center.Port}", DateTimeOffset.UtcNow, default);
        await a.Center.Join(code);
        bool Forgotten() { using var d = new DeviceStore(a.Devices); return d.LastAddresses().Count == 0; }
        await Until("忘掉这个地址", Forgotten);
        Eq("不收", Pulled(a), "");
        await Until("算离线", () => a.Center.Links.Count == 0);
        Eq("也不去连那台新的", a.Center.Devices.Select(d => d.Id), new[] { gone });
        await a.Center.Leave();
        await b.Center.Leave();
    }

    /// 退出做到一半就关了：下次启动只接着清理，不再联网。
    [Fact] public async Task LeavingIsFinishedAfterARestart()
    {
        var m = new Machine("a");
        await m.Center.Join(SyncCode.Generate());
        await m.Center.Stop();
        m.Settings.Leaving = true;
        m.Restart();
        await m.Center.Resume();
        Eq("已经退出", (m.Settings.On, m.Settings.Leaving, m.Center.Port), (false, false, (int?)null));
        using var db = Sql.Open(m.Usage);
        Eq("清干净", db.Rows("SELECT name FROM sqlite_master WHERE name LIKE 'sync_%'", r => r.GetString(0)).Count, 0);
    }
}
