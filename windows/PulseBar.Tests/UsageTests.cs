using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Microsoft.Data.Sqlite;
using static PulseBar.TestTools;

namespace PulseBar;

/// 日志读取、入库、来源归属和凭据。
public sealed class UsageTests : ChineseTests
{
    static string Line(string id, string model = "claude-opus-5-5", string time = "2027-01-15T07:00:00.000Z") => $$$$"""{"type":"assistant","timestamp":"{{{{time}}}}","sessionId":"s1","requestId":"r{{{{id}}}}","message":{"id":"m{{{{id}}}}","model":"{{{{model}}}}","usage":{"input_tokens":10,"output_tokens":7,"cache_read_input_tokens":90,"cache_creation_input_tokens":30}}}""" + "\n";
    static readonly HashSet<string> noDistros = [];

    /// 一个 Claude 目录和它的库。
    sealed class Folder : IDisposable
    {
        public readonly string Root = Temp();
        public readonly UsageStore Store = new(Path.Combine(Temp(), "u.sqlite"));
        public readonly UsageSource Source;
        public string Log => Path.Combine(Root, "projects", "p", "a.jsonl");
        public Folder() { Source = new("x", LogKind.Claude, "X", "claude", Root, Custom: true); Directory.CreateDirectory(Path.GetDirectoryName(Log)!); }
        public Dictionary<string, Msg> Scan(bool again = false) => new UsageScanner(Store).Scan([Source], noDistros, rereadAll: again);
        public long Tokens { get { long sum = 0; Store.ForEachEvent(0, (_, e) => sum += e.Tokens); return sum; } }
        public string? Error => Store.Status().GetValueOrDefault("x")?.LastError?.Text;
        public void Dispose() => Store.Dispose();
    }

    /// 从 Orca 这类设了 WSL_UTF8 的程序里启动时，wsl.exe 会改用 UTF-8 输出。
    [Fact]
    public void RunningDistrosIgnoreWslUtf8()
    {
        var before = Environment.GetEnvironmentVariable("WSL_UTF8");
        try
        {
            Environment.SetEnvironmentVariable("WSL_UTF8", null);
            var expected = Wsl.Running().Order().ToList();
            Environment.SetEnvironmentVariable("WSL_UTF8", "1");
            Assert.Equal(expected, Wsl.Running().Order());
        }
        finally { Environment.SetEnvironmentVariable("WSL_UTF8", before); }
    }

    [Fact] public void ClaudeCountsEachRequestOnce()
    {
        using var f = new Folder();
        File.WriteAllText(f.Log, Line("1") + Line("1") + Line("2", "glm-5.3") + Line("9")[..^20] + "\n" + Line("3").TrimEnd('\n')[..^5]);
        f.Scan();
        Eq("两次请求，半行不算", $"{f.Tokens} {f.Store.Status()["x"].BadLines}", "274 1");
        File.WriteAllText(f.Log, Line("1") + Line("1") + Line("2", "glm-5.3") + Line("9")[..^20] + "\n" + Line("3"));
        f.Scan();
        Eq("补完再读", f.Tokens, 411L);
        f.Scan(again: true);
        Eq("重新扫描不变", f.Tokens, 411L);
    }

    static string Turn(string id, string model, string directory) => $$$"""{"timestamp":"2026-12-20T10:00:00.000Z","type":"turn_context","payload":{"turn_id":"{{{id}}}","model":"{{{model}}}","cwd":{{{JsonSerializer.Serialize(directory)}}}}}""" + "\n";
    static string Used(string id, string turn, string? model = null) => $$$$"""{"timestamp":"2026-12-20T10:00:01.000Z","type":"token_usage_record","payload":{"response_id":"{{{{id}}}}","session_id":"s","turn_id":"{{{{turn}}}}"{{{{(model is null ? "" : $",\"model\":\"{model}\"")}}}},"usage":{"input_tokens":100,"cached_input_tokens":80,"output_tokens":9,"reasoning_output_tokens":4}}}""" + "\n";

    /// 分两次写进同一份日志，每次写完扫描一遍；`again` 再整份重读一遍。返回每条请求的目录和模型。
    static string Codex(string first, string then, bool again = false)
    {
        var root = Temp();
        var log = Path.Combine(root, "sessions", "2026", "rollout-1.jsonl");
        Directory.CreateDirectory(Path.GetDirectoryName(log)!);
        var database = Path.Combine(Temp(), "u.sqlite");
        using var store = new UsageStore(database);
        void Scan(bool all) => new UsageScanner(store).Scan([new("codex", LogKind.Codex, "Codex", "codex", root)], noDistros, rereadAll: all);
        File.WriteAllText(log, first);
        Scan(false);
        if (then != "") { File.AppendAllText(log, then); Scan(false); }
        if (again) Scan(true);
        using var db = Sql.Open(database);
        return string.Join(" ", db.Rows("SELECT event_id, project, model FROM usage_events ORDER BY event_id", r => $"{r.GetString(0)}={r.Text(1)}:{r.Text(2)}"));
    }

    /// 用量先于这一轮的 `turn_context` 出现：目录和模型都等它来了再定，同一次读到还是下一轮才写进日志都一样。记录自带模型的只补目录。
    [Theory] [InlineData(null)] [InlineData("own")]
    public void CodexWaitsForTheTurnsDirectory(string? model)
    {
        string old = Turn("t1", "m1", @"C:\old") + Used("r1", "t1"), early = Used("r2", "t2", model), late = Turn("t2", "m2", @"C:\new"), after = Used("r3", "t2");
        var want = $@"r1=C:\old:m1 r2=C:\new:{model ?? "m2"} r3=C:\new:m2";
        Eq("一次读到", Codex(old + early + late + after, ""), want);
        Eq("下一轮才到", Codex(old + early, late + after), want);
        Eq("到之前先记在上一轮", Codex(old + early, ""), $@"r1=C:\old:m1 r2=C:\old:{model ?? "m1"}");
    }

    /// 几轮交错着写：每条用量按自己的 `turn_id` 归项目和模型，不管分几次读到、上下文先后怎么到。
    [Fact] public void CodexTurnsDoNotMix()
    {
        string c1 = Turn("t1", "m1", "/one"), c2 = Turn("t2", "m2", "/two"), c3 = Turn("t3", "m3", "/three"), r2 = Used("r2", "t2"), r3 = Used("r3", "t3"), r4 = Used("r4", "t2");
        foreach (var lines in new string[][] { [c1, r2, c2, c3, r3, r4], [c1, r2, r3, c3, c2, r4], [c1, r2, c3, c2, r3, r4], [c1, c2, c3, r2, r3, r4], [r3, c2, r2, c1, r4, c3] })
            for (var cut = 0; cut <= lines.Length; cut++)
                foreach (var again in new[] { false, true })
                    Eq($"从第 {cut} 行分开", Codex(string.Concat(lines[..cut]), string.Concat(lines[cut..]), again), "r2=/two:m2 r3=/three:m3 r4=/two:m2");
    }

    /// 一种工具的目录和它的库，按顺序写几批日志，每批写完扫描一遍。
    sealed class Tool(LogKind kind) : IDisposable
    {
        public readonly string Root = Temp();
        readonly string database = Path.Combine(Temp(), "u.sqlite");
        readonly UsageSource source = new(kind.ToString().ToLowerInvariant(), kind, "T", "claude", "");
        public void Write(string path, string text)
        {
            path = Path.Combine(Root, path);
            Directory.CreateDirectory(Path.GetDirectoryName(path)!);
            File.AppendAllText(path, text);
        }
        public void Scan(bool rereadAll = false) { using var store = new UsageStore(database); Assert.Empty(new UsageScanner(store).Scan([source with { Root = Root }], noDistros, rereadAll: rereadAll)); }
        public SourceStatus Status { get { using var store = new UsageStore(database); return store.Status()[source.Id]; } }
        /// 去重后的请求，按时间排。
        public List<UsageEvent> Events
        {
            get
            {
                using var db = Sql.Open(database);
                return [.. db.Rows("SELECT event_id, ts, session_id, project, model, input, output, reasoning, cache_read, cache_write_5m, cache_write_1h FROM usage_events ORDER BY ts, log_id",
                    r => new UsageEvent(r.GetString(0), r.GetInt64(1), r.GetString(2), r.Text(3), r.Text(4), null, r.GetInt64(5), r.GetInt64(6), r.IsDBNull(7) ? null : r.GetInt64(7), r.GetInt64(8), r.GetInt64(9), r.GetInt64(10))).DistinctBy(e => e.Id)];
            }
        }
        public void Dispose() => SqliteConnection.ClearAllPools();
    }

    /// 字段和官方 CLI 写出的一致：input 含缓存读写，output 含推理。`id` 是这一行自己的 ID，抄到别处会变。
    static string Copilot(int sequence, string id) => $$$$$"""{"type":"session.usage_record","id":"{{{{{id}}}}}","parentId":null,"timestamp":"2026-12-20T10:00:0{{{{{sequence}}}}}.000Z","data":{"usage":{"model":"claude-opus-4.6-1m","inputTokens":1200,"outputTokens":80,"cacheReadTokens":1000,"cacheWriteTokens":150,"reasoningTokens":20,"accounting":{"sourceSessionId":"one","sequence":{{{{{sequence}}}}},"usageId":"call"}}}}""" + "\n";

    /// 累计值、分叉出来的副本、附件里的文件都不能再算一遍；目录写在别的行里，续读时也要记得。
    [Fact] public void CopilotCountsEachCallOnce()
    {
        using var t = new Tool(LogKind.Copilot);
        t.Write("session-state/one/events.jsonl", """{"type":"session.start","id":"s","timestamp":"2026-12-20T10:00:00.000Z","data":{"sessionId":"one","context":{"cwd":"C:\\p"}}}""" + "\n" + Copilot(1, "e1")
            + """{"type":"session.shutdown","id":"d","timestamp":"2026-12-20T11:00:00.000Z","data":{"modelMetrics":{"claude-opus-4.6-1m":{"requests":{"count":1},"usage":{"inputTokens":1200,"outputTokens":80}}}}}""" + "\n");
        t.Scan();
        t.Write("session-state/one/events.jsonl", Copilot(2, "e2"));
        t.Write("session-state/two/events.jsonl", Copilot(1, "copied"));
        t.Write("session-state/one/files/copy/events.jsonl", Copilot(9, "attachment"));
        t.Scan();
        Eq("两次调用", t.Events.Select(e => $"{e.Input} {e.Output} {e.CacheRead} {e.CacheWrite5m} {e.CacheWrite1h} {e.Reasoning} {e.Project}"), Enumerable.Repeat(@"50 80 1000 150 0 20 C:\p", 2));
        Eq("读不了的行", t.Status.BadLines, 0);
        Assert.All(t.Events, e => Assert.True(e.Id.Length == 32 && !e.Id.Contains("one"))); // 会同步出去，不能带会话 ID
    }

    static string KimiLog(string session, string agent = "main") => $"sessions/wd_app_0123456789ab/{session}/agents/{agent}/wire.jsonl";
    /// 字段和官方源码写出的一致。`time` 是秒数，写进日志时是毫秒。
    static string Kimi(int time, string scope = "turn", string model = "kimi-code/k3", int output = 5) => $$$"""{"type":"usage.record","agentId":"main","model":"{{{model}}}","usage":{"inputOther":10,"output":{{{output}}},"inputCacheRead":300,"inputCacheCreation":20},"usageScope":"{{{scope}}}","time":{{{1_797_760_800_000 + time * 1000}}}}""" + "\n";
    static string KimiStep(int output, string? model = null) => $$$$"""{"type":"context.append_loop_event","event":{"type":"step.end","uuid":"s","turnId":"0","step":1,"usage":{"inputOther":10,"output":{{{{output}}}},"inputCacheRead":300,"inputCacheCreation":20}{{{{(model is null ? "" : $",\"model\":\"{model}\"")}}}}},"time":1797760801000}""" + "\n";

    /// 三种范围都是单次请求，不是累计；`step.end` 里的同一份用量不能再算；分叉把记录连同时间原样抄到新会话，只算一次。
    [Fact] public void KimiCountsEachRequestOnce()
    {
        using var t = new Tool(LogKind.Kimi);
        var request = """{"type":"llm.request","agentId":"main","kind":"loop","model":"kimi-for-coding","modelAlias":"my-model","time":1797760800000}""" + "\n";
        t.Write("sessions/wd_app_0123456789ab/one/state.json", """{"id":"one","version":2,"cwd":"C:\\p"}""");
        t.Write(KimiLog("one"), request + KimiStep(5) + Kimi(1));
        t.Scan();
        t.Write(KimiLog("one"), Kimi(2, "session", output: 6) + Kimi(3, "prediction", "my-model", 7));
        t.Write(KimiLog("one", "agent-0"), Kimi(4, output: 8));
        t.Write(KimiLog("fork"), request + Kimi(1) + Kimi(2, "session", output: 6));
        t.Scan();
        Eq("四次请求", t.Events.Select(e => $"{e.Model} {e.Input} {e.Output} {e.CacheRead} {e.CacheWrite5m} {e.CacheWrite1h}"), new[] { "k3 10 5 300 20 0", "k3 10 6 300 20 0", "kimi-for-coding 10 7 300 20 0", "k3 10 8 300 20 0" });
        Eq("项目", t.Events[3].Project, @"C:\p");
        Eq("读不了的行", t.Status.BadLines, 0);
    }

    /// 用量记录写的是用户起的别名，新版在随后的 `step.end` 里才有型号，两条可能不在同一批读到。
    [Fact] public void KimiAliasTakesTheModelFromTheStepThatFollows()
    {
        using var t = new Tool(LogKind.Kimi);
        static string Used(int time, string scope = "turn", string model = "k3-max") => Kimi(time, scope, model, time);
        void Then(string what, string lines, params string[] want) { t.Write(KimiLog("one"), lines); t.Scan(); Eq(what, t.Events.Select(e => e.Model), want); }
        Then("还没见过对应的型号，保留原名", Used(1, "session") + Used(2), "k3-max", "k3-max");
        Then("下一批才读到也能改过来；压缩上下文没有 step.end，沿用认出的型号", KimiStep(2, "k3") + Used(3, "session"), "k3-max", "k3", "k3");
        Then("用量对不上的不是同一次请求", Used(4, model: "other") + KimiStep(99, "k3.1-pro"), "k3-max", "k3", "k3", "other");
        Then("别名改指别的型号，以前的不变", Used(5) + KimiStep(5, "k3.1-pro") + Used(6, "prediction"), "k3-max", "k3", "k3", "other", "k3.1-pro", "k3.1-pro");
        Eq("读不了的行", t.Status.BadLines, 0);
    }

    /// OpenCode 的库。表和字段照官方源码，只留用得到的列；和 macOS 版的测试相同。
    sealed class OpenCodeDb : IDisposable
    {
        public readonly Tool Tool = new(LogKind.OpenCode);
        public readonly string Path;
        public SqliteConnection Db;

        public OpenCodeDb()
        {
            Path = System.IO.Path.Combine(Tool.Root, "opencode.db");
            Db = Sql.Open(Path);
            Run("""
                PRAGMA journal_mode=WAL;
                CREATE TABLE project (id TEXT PRIMARY KEY, worktree TEXT NOT NULL);
                CREATE TABLE session_v2 (id TEXT PRIMARY KEY, project_id TEXT NOT NULL, fork_session_id TEXT, directory TEXT NOT NULL);
                CREATE TABLE session_message (id TEXT PRIMARY KEY, session_id TEXT NOT NULL REFERENCES session_v2(id) ON DELETE CASCADE, type TEXT NOT NULL, seq INTEGER NOT NULL, time_created INTEGER NOT NULL, time_updated INTEGER NOT NULL, data TEXT NOT NULL);
                INSERT INTO project VALUES ('p', 'C:\p');
                """);
        }

        public void Run(string sql) => Db.Run(sql);
        public void Session(string id, string directory = @"C:\p") => Run($"INSERT INTO session_v2 VALUES ('{id}', 'p', NULL, '{directory}')");

        /// `time` 是秒数，也用作输出 token 数。没写完的消息没有 `completed`。
        public void Message(string id, string session, int time, string type = "assistant", string provider = "zen", int? updated = null, bool completed = true, bool tokens = true)
        {
            long At(int seconds) => 1_797_760_800_000 + seconds * 1000;
            var end = completed ? $",\"completed\":{At(time) + 500}" : "";
            var usage = tokens ? $$$""","cost":9,"tokens":{"input":10,"output":{{{time}}},"reasoning":3,"cache":{"read":300,"write":20}}""" : "";
            Run($$$"""INSERT OR REPLACE INTO session_message VALUES ('{{{id}}}', '{{{session}}}', '{{{type}}}', {{{time}}}, {{{At(time)}}}, {{{At(updated ?? time)}}}, '{"time":{"created":{{{At(time)}}}{{{end}}}},"model":{"id":"glm-5.4","providerID":"{{{provider}}}"},"content":[]{{{usage}}}}')""");
        }

        /// 像官方那样退出：没有附属文件。
        public void Close() { Db.Dispose(); foreach (var x in new[] { "-wal", "-shm" }) File.Delete(Path + x); }
        public void Reopen() => Db = Sql.Open(Path);
        public string Outputs { get { Tool.Scan(); return string.Join(" ", Tool.Events.Select(e => e.Output)); } }
        public void Dispose() { Db.Dispose(); Tool.Dispose(); }
    }

    [Fact] public void OpenCodeReadsOnlyChangesAndKeepsWhatWasDeleted()
    {
        using var code = new OpenCodeDb();
        code.Session("one");
        code.Message("m1", "one", 1);
        code.Message("m2", "one", 2, completed: false);
        code.Message("failed", "one", 3, tokens: false);
        code.Message("user", "one", 4, type: "user");
        code.Message("compact", "one", 5, type: "compaction", completed: false);
        Eq("推理加进输出", code.Outputs, "4 8");
        Eq("各项", code.Tool.Events[0], new UsageEvent("1797760801000:10:4:300:20", 1_797_760_801_000, "one", @"C:\p", "glm-5.4", null, 10, 4, 3, 300, 20, 0));
        code.Message("m2", "one", 2, updated: 10);
        Eq("写完了，还没写进主文件", code.Outputs, "4 5 8");
        code.Run("UPDATE session_message SET data = json_set(data, '$.tokens.output', 90) WHERE id = 'm1'");
        Eq("没动修改时间的行不再读", code.Outputs, "4 5 8");
        code.Run("INSERT INTO session_message VALUES ('bad', 'one', 'assistant', 9, 0, 1797760811000, 'broken')");
        code.Tool.Scan();
        code.Run("UPDATE session_v2 SET directory = 'C:\\q'");
        code.Tool.Scan();
        Eq("坏行只数一次", code.Tool.Status.BadLines, 1);
        // 用户删掉会话、退出、再打开接着用
        code.Run("PRAGMA foreign_keys=ON; DELETE FROM session_v2 WHERE id = 'one'");
        code.Close();
        code.Tool.Scan();
        Eq("不留文件", Directory.GetFiles(code.Tool.Root).Select(Path.GetFileName), new[] { "opencode.db" });
        code.Reopen();
        code.Session("two");
        code.Message("m6", "two", 20);
        Eq("删掉的还在，新的读到了", code.Outputs, "4 5 8 23");
        code.Tool.Scan(rereadAll: true);
        Eq("重新扫描也不删", string.Join(" ", code.Tool.Events.Select(e => e.Output)), "4 5 8 23");
    }

    /// 分叉换新的消息编号，时间和用量不变。Claude Agent 的对话已经在 Claude Code 的日志里，它的压缩没有。
    [Fact] public void OpenCodeCountsForksAndClaudeAgentTurnsOnce()
    {
        using var code = new OpenCodeDb();
        code.Session("one");
        code.Session("fork", code.Tool.Root.Replace('\\', '/') + "/worktree/p/fix");
        code.Message("m1", "one", 1);
        code.Message("evt_1", "fork", 1);
        code.Message("m2", "fork", 2);
        code.Message("m3", "one", 3, provider: "claude-agent");
        code.Message("m4", "one", 4, type: "compaction", provider: "claude-agent");
        Eq("各算一次", code.Outputs, "4 5 7");
        Eq("自己建的工作树算进原项目", code.Tool.Events[1].Project, @"C:\p");
    }

    /// 1.x 的表。1.3.16 以前 `output` 已含推理；升级后两张表都有同一条消息，编号不变。
    [Fact] public void OpenCodeOldTableAddsReasoningOnlyWhenItIsSeparate()
    {
        using var code = new OpenCodeDb();
        code.Run("""
            CREATE TABLE session (id TEXT PRIMARY KEY, project_id TEXT NOT NULL, directory TEXT NOT NULL);
            CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT NOT NULL, time_created INTEGER NOT NULL, time_updated INTEGER NOT NULL, data TEXT NOT NULL);
            INSERT INTO session VALUES ('one', 'p', 'C:\p');
            """);
        void Old(string id, long time, int output, int? total, string role = "assistant", int input = 10)
        {
            var sum = total is { } t ? $"\"total\":{t}," : "";
            code.Run($$$"""INSERT INTO message VALUES ('{{{id}}}', 'one', {{{time}}}, {{{time}}}, '{"role":"{{{role}}}","modelID":"glm-5.4","providerID":"zen","tokens":{{{{sum}}}"input":{{{input}}},"output":{{{output}}},"reasoning":3,"cache":{"read":300,"write":20} } }')""");
        }
        code.Session("one");
        Old("m1", 1_797_760_801_000, 11, 341); // 含
        Old("m2", 1_797_760_802_000, 12, 345); // 不含
        Old("m3", 1_775_447_108_999, 13, null); // 没有总数，1.3.16 发布前：含
        Old("m4", 1_775_447_109_000, 14, null); // 发布后：不含
        Old("m5", 1_797_760_805_000, 15, null, input: -5); // 早期写过负数
        Old("u", 1_797_760_806_000, 99, null, role: "user");
        code.Message("m1", "one", 1);
        code.Message("new", "one", 50);
        Eq("输出", code.Outputs, "13 17 11 15 18 53");
        Eq("负数当 0", code.Tool.Events[4].Input, 0L);
        Assert.All(code.Tool.Events, e => Assert.Equal(@"C:\p", e.Project));
    }

    /// 报错要是当前语言的句子，不能是系统的英文或内部代号。
    [Fact] public void LockedLogIsExplainedThenRecovers()
    {
        using var f = new Folder();
        File.WriteAllText(f.Log, Line("1"));
        using (new FileStream(f.Log, FileMode.Open, FileAccess.ReadWrite, FileShare.None)) f.Scan();
        Eq("被占用", f.Error, I18n.t("error.usage.openLog", ("reason", I18n.t("win.error.inUse"))));
        I18n.Use("de-DE");
        Eq("跟着语言变", f.Error, I18n.t("error.usage.openLog", ("reason", I18n.t("win.error.inUse"))));
        f.Scan();
        Eq("下轮恢复", $"{f.Error} {f.Tokens}", " 137");
    }

    /// 今天是固定的，换着起始日试，等于试遍一周里的每一天。
    [Fact] public void HeatmapStartsOnTheGivenDay()
    {
        var summary = new UsageSummary(UsageSummary.Days(DateTimeOffset.Now, TimeZoneInfo.Local), [], []);
        foreach (var first in Enum.GetValues<DayOfWeek>())
        {
            var weeks = summary.Weeks(first);
            Assert.Equal(UsageSummary.WeekCount, weeks.Length);
            foreach (var week in weeks)
                for (var row = 0; row < 7; row++)
                    if (week[row] is { } day) Assert.Equal((DayOfWeek)(((int)first + row) % 7), day.Date.DayOfWeek);
            Assert.Equal(summary.Today, weeks.SelectMany(w => w).Last(d => d is not null)!.Date);
            Assert.DoesNotContain(null, weeks[..^1].SelectMany(w => w));
        }
    }

    /// 另选了目录的订阅，默认只关联那个目录里的日志，不会拿走默认目录的。按日志种类对，和用户选的图标无关。
    [Fact] public void DefaultLinkFollowsTheLoginDirectory()
    {
        UsageSource[] usage = [new("claude", LogKind.Claude, "C", "claude", ProviderInfo.DefaultRoot("claude")), new("agy", LogKind.Agy, "A", "antigravity", @"C:\a"), new("work", LogKind.Claude, "W", "zai", @"D:\work\.claude", Custom: true)];
        QuotaSource S(string id, string provider, string? root = null) => new() { Id = id, Provider = provider, Root = root };
        var links = UsageLink.Resolve([S("second", "claude", @"D:\Work\.claude"), S("main", "claude"), S("agy", "antigravity"), S("codex", "codex", @"D:\work\.codex")], usage);
        Eq("关联", links.OrderBy(l => l.Key, StringComparer.Ordinal).Select(l => $"{l.Key}={string.Join("+", l.Value)}"), new[] { "agy=agy", "codex=", "main=claude", "second=work" });
    }

    [Fact] public void LinksAndModels()
    {
        UsageSource[] usage = [new("claude", LogKind.Claude, "C", "claude", ProviderInfo.DefaultRoot("claude")), new("custom", LogKind.Claude, "X", "claude", @"C:\x", Custom: true)];
        QuotaSource S(string id, string p, params string[] l) => new() { Id = id, Provider = p, UsageSources = l.Length > 0 ? [.. l] : null };
        string R(params QuotaSource[] q) => string.Join(" ", UsageLink.Resolve(q, usage).OrderBy(x => x.Key).Select(x => $"{x.Key}={string.Join("+", x.Value)}"));
        Eq("归属", R(S("1", "claude"), S("2", "claude"), S("3", "glm", "claude"), S("4", "openrouter")), "1=claude 2= 3=claude");
        Eq("用户选的优先", R(S("1", "claude"), S("2", "claude", "claude", "custom")), "1= 2=claude+custom");
        foreach (var (p, w, yes, no) in new (string, string, string, string)[] {
            ("claude", "weekly", "claude-opus-5-5", "glm-5.3,gpt-6-sol"), ("claude", "model:opus", "claude-opus-5-5", "claude-sonnet-5-5"), ("codex", "secondary", "gpt-6-sol,codex-auto-review,o3", "glm-5.4,claude-opus-5-5"), ("codex", "Spark-s", "gpt-5.3-codex-spark", "gpt-5.3-codex"),
            ("antigravity", "gemini-weekly", "gemini-4-neon-h,Gemini 4 Neon", "claude-opus-5-5,gpt-oss-120b"), ("antigravity", "3p-weekly", "claude-opus-5-5,gpt-oss-120b", "gemini-4-neon"), ("antigravity", "gemini-argon-wtu-weekly", "gemini-4-argon", "gemini-4-neon"),
            ("glm", "weekly", "glm-5.4,GLM-4.6", "claude-opus-5-5"), ("kimi", "plan", "kimi-for-coding,k3.1-pro", "claude-opus-5-5,kling-1"), ("minimax", "MiniMax-M3-weekly", "MiniMax-M3,MiniMax-M3[1m]", "MiniMax-M3.1-Flash,MiniMax-M4"),
            ("minimax", "MiniMax-M*-weekly", "MiniMax-M3,MiniMax-M4", "glm-5.4"), ("minimax", "general-weekly", "MiniMax-M4", "glm-5.4"), ("minimax", "speech-hd-weekly", "", "MiniMax-M4"), ("deepseek", "", "deepseek-chat", "deep-thought"), ("glm", "mcp", "", "glm-5.3"),
            ("copilot", "chat-P1M", "", "claude-opus-4.6"), ("mistral", "api-week", "", "mistral-large-4"), ("openrouter", "", "", "deepseek-chat") })
        {
            foreach (var x in yes.Split(',', StringSplitOptions.RemoveEmptyEntries)) Eq($"{p} {w} {x}", UsageLink.Includes(x, p, w), true);
            foreach (var x in no.Split(',', StringSplitOptions.RemoveEmptyEntries)) Eq($"{p} {w} 不含 {x}", UsageLink.Includes(x, p, w), false);
            Eq($"{p} {w} 未知", UsageLink.Includes(null, p, w), w == "secondary");
        }
    }

    static readonly UsageSource[] builtIn = [.. Enum.GetValues<LogKind>().Select(k => new UsageSource(k.ToString().ToLowerInvariant(), k, k.ToString(), "", k switch { LogKind.Claude => ProviderInfo.DefaultRoot("claude"), LogKind.Codex => ProviderInfo.DefaultRoot("codex"), _ => "" }))];
    static QuotaSource Of(string provider, params string[]? picked) => new() { Id = provider, Provider = provider, UsageSources = picked is { Length: > 0 } ? [.. picked] : null };
    static string Links(params QuotaSource[] sources) => string.Join(" ", UsageLink.Resolve(sources, builtIn).OrderBy(x => x.Key, StringComparer.Ordinal).Select(x => $"{x.Key}={string.Join("+", x.Value)}"));

    /// 填 key 的没有自己的目录：默认看全部工具，但不看花自己额度的 Copilot CLI、Antigravity。同一系列的两个订阅仍然只归一个。
    [Fact] public void KeysFollowTheirModelsIntoEveryTool()
    {
        const string shared = "claude+codex+kimi+opencode";
        Eq("默认", Links(Of("glm"), Of("deepseek"), Of("copilot"), Of("antigravity"), Of("kimi"), Of("moonshot")), $"antigravity=agy copilot=copilot deepseek={shared} glm={shared} kimi={shared} moonshot=opencode");
        Eq("OpenCode 分得出渠道，但选过的优先", Links(Of("kimi"), Of("moonshot", "opencode")), "kimi=claude+codex+kimi moonshot=opencode");
        Eq("同一家的两个仍只归一个", Links(Of("kimi"), Of("kimi") with { Id = "work" }), $"kimi={shared} work=");
        Eq("Kimi Code 登录的是套餐", Links(Of("moonshot")), "moonshot=claude+codex+opencode");
        Eq("手选的优先", Links(Of("glm"), Of("glm", "opencode") with { Id = "work" }), "glm=claude+codex+kimi work=opencode");
    }

    /// 花自己额度的工具，日志不能选给别家，它们的订阅也不能选别的工具；所以别的订阅添加、移除都不影响归属。
    [Fact] public void ToolsKeepTheirOwnLogs()
    {
        string[] all = [.. builtIn.Select(u => u.Id)];
        const string others = "claude+codex+kimi+opencode";
        var (codex, copilot, agy) = (Of("codex", all), Of("copilot", "copilot", "opencode"), Of("antigravity", all));
        Eq("都在", Links(codex, copilot, agy), $"antigravity=agy codex={others} copilot=copilot");
        Eq("移除两个", Links(codex), $"codex={others}");
        Eq("默认的也一样", Links(Of("glm"), copilot), $"copilot=copilot glm={others}");
    }

    /// 不管怎么选，任何一条用量最多算进一个订阅。
    [Fact] public void NoUsageCountsTwice()
    {
        string[] providers = ["claude", "codex", "antigravity", "copilot", "glm", "kimi", "moonshot", "minimax", "deepseek", "xai", "mistral", "stepfun", "mimo", "sakana"], all = [.. builtIn.Select(u => u.Id)];
        string?[] models = ["claude-opus-4.6-1m", "gpt-6-sol", "gemini-4-neon", "ccs-claude-zhipu--glm-5.3[1M]", "k3.1-pro", "moonshot-v1-8k", "MiniMax-M4", "deepseek/deepseek-v4-pro",
            "grok-4.7", "devstral-2512", "step-3.5-flash", "mimo-v2.5-pro", "fugu-ultra", "qwen4-max", null];
        foreach (var picks in new[] { [], ["claude"], ["glm", "claude", "antigravity"], providers })
        {
            QuotaSource[] sources = [.. providers.Concat(providers.Reverse()).Select((p, i) => Of(p, picks.Contains(p) ? all : null) with { Id = $"{i}" })];
            var links = UsageLink.Resolve(sources, builtIn);
            foreach (var usage in all)
                foreach (var model in models)
                foreach (var channel in usage == "opencode" ? new[] { null, "other", "kimi", "moonshot" } : [null])
                {
                    string[] owners = [.. sources.Where(s => links[s.Id].Contains(usage) && UsageChannel.Share(new(builtIn.Single(u => u.Id == usage), channel, model, s.UsageSources is not null), s.Provider, null).Counts()).Select(s => s.Provider)];
                    Assert.True(owners.Length <= 1, $"{usage} {model} {channel} {string.Join(",", owners)}");
                }
        }
    }

    /// 转发工具在型号前后加的名字不影响归属，前面那段里的别家名字也不算数。
    [Theory]
    [InlineData("glm", "ccs-claude-zhipu--glm-5.3[1M]")] [InlineData("deepseek", "ccs-claude-agw-dsv4--deepseek-v4.1-flash-1017-aliyun[1M]")] [InlineData("glm", "z-ai/glm-5.4")]
    [InlineData("kimi", "Kimi-K3.1-Pro-hs")] [InlineData("kimi", "moonshotai/kimi-k3.1-pro-aliyun")] [InlineData("claude", "anthropic/claude-opus-4.6")] [InlineData("xai", "x-ai/grok-4.7")]
    [InlineData("mistral", "labs-devstral-small-2512")] [InlineData("mistral", "mistral-large-4")] [InlineData("stepfun", "step-3.5-flash")] [InlineData("mimo", "xiaomi/mimo-v2.5-pro")] [InlineData("sakana", "fugu-ultra-v2.0")]
    public void PrefixesAndSuffixesDoNotMatter(string owner, string model)
    {
        foreach (var provider in new[] { "claude", "codex", "glm", "kimi", "minimax", "deepseek", "xai", "mistral", "stepfun", "mimo", "sakana" })
            Eq($"{model} {provider}", UsageLink.Includes(model, provider, null), provider == owner);
    }

    /// 期望值照官方价格页（2026-12-25）手算，每次各 100 万：输入、输出、缓存读、5 分钟写、1 小时写。和 macOS 版的 kimiMiniMaxDeepSeekPrices 相同。
    [Fact] public void KimiMiniMaxDeepSeekPrices()
    {
        const long m = 1_000_000;
        static UsageTotals Totals(string model, long[] n, string at = "2026-12-21T00:00:00Z") => UsagePricing.Totals(new("", Iso(at)!.Value.ToUnixTimeMilliseconds(), "", null, model, null, n[0], n[1], null, n[2], n[3], n[4]));
        static void Costs(double want, string model, long[] n, string at = "2026-12-21T00:00:00Z") => Assert.True(Totals(model, n, at) is { Unpriced: 0 } t && Math.Abs(t.Cost - want) < 1e-9, $"{model} {at} 得到 {Totals(model, n, at)}，应为 {want}");
        Costs(2 + 10 + 0.2 + 2 + 4, "kimi-k3.1-pro", [m, m, m, m, m]);
        Costs(4 + 20 + 0.2 + 4 + 8, "kimi-k3.1-pro-highspeed", [m, m, m, m, m]);
        Costs(0.8 + 3.1 + 0.05, "MiniMax-M4[1m]", [m, m, m, 0, 0]);
        // 转发工具加的前缀、末尾的渠道名不影响查价；短日期后缀不在规则里，不猜。
        foreach (var (relayed, model) in new[] { ("Kimi-K3.1-Pro-hs", "kimi-k3.1-pro"), ("kimi-k3.1-pro-aliyun[1M]", "kimi-k3.1-pro"), ("ccs-claude-zhipu--glm-5.3[1M]", "glm-5.3"), ("relay/x--claude-opus-4.6-1m", "claude-opus-4-6") })
            Costs(Totals(model, [m, m, m, m, m]).Cost, relayed, [m, m, m, m, m]);
        Assert.NotEqual(0, Totals("ccs-claude-agw-dsv4--deepseek-v4.1-flash-1017-aliyun[1M]", [m, 0, 0, 0, 0]).Unpriced);
        // MiniMax-M3 的分档看含缓存的输入，刚好 512k 还是低档
        Costs(0.15 + 1.2 + 0.00072, "MiniMax-M3", [500_000, m, 12_000, 0, 0]);
        Costs(2 * (0.15 + 1.2 + 0.06 * 0.012001), "MiniMax-M3", [500_000, m, 12_001, 0, 0]);
        // DeepSeek 高峰：UTC 周一到周五 1–4 点、6–10 点
        foreach (var (time, factor) in new[] { ("2026-12-21T00:59:59Z", 1), ("2026-12-21T01:00:00Z", 2), ("2026-12-21T03:59:59Z", 2), ("2026-12-21T04:00:00Z", 1), ("2026-12-21T06:00:00Z", 2),
            ("2026-12-21T10:00:00Z", 1), ("2026-12-25T09:59:59Z", 2), ("2026-12-26T02:00:00Z", 1), ("2026-12-27T02:00:00Z", 1) })
            Costs(factor * (0.66 + 1.98 + 0.022), "deepseek-v4-pro", [m, m, m, 0, 0], time);
        Costs(0.15, "deepseek-v4-flash", [m, 0, 0, 0, 0]);
        // Kimi Code 里的型号 ID、Copilot 的写法都和公开 API 的不同
        foreach (var (id, model) in new[] { ("k3.1-pro", "kimi-k3.1-pro"), ("k3.1-pro-highspeed", "kimi-k3.1-pro-highspeed"), ("k3", "kimi-k3"), ("k3-256k", "kimi-k3"), ("kimi-for-coding-highspeed", "kimi-k2.7-code-highspeed"),
            ("claude-opus-4.6-1m", "claude-opus-4-6"), ("claude-opus-4.6-1m-internal", "claude-opus-4-6"), ("claude-haiku-4.5", "claude-haiku-4-5"), ("anthropic/claude-opus-4.6", "claude-opus-4-6") })
            Costs(Totals(model, [m, m, m, m, m]).Cost, id, [m, m, m, m, m]);
        Costs(2 * (0.25000125 + 2.5), "x-ai/grok-4.3", [200_001, m, 0, 0, 0]);
        foreach (var unpublished in new[] { "kimi-for-coding", "MiniMax-M2.7", "deepseek-chat" }) Assert.Equal(m, Totals(unpublished, [m, 0, 0, 0, 0]).Unpriced);
    }

    [StructLayout(LayoutKind.Sequential)] struct B { public int Size; public IntPtr Data; }
    [DllImport("crypt32", SetLastError = true)] static extern bool CryptProtectData(ref B input, string? d, IntPtr e, IntPtr r, IntPtr p, int flags, out B output);

    [Fact] public void SecretsAndSafeStorage()
    {
        var id = "check-" + Guid.NewGuid();
        try { Eq("没存过", SecretStore.Read(id), null); SecretStore.Save(id, "sk-测试"); SecretStore.Save(id, "sk-测试2"); Eq("存取", SecretStore.Read(id), "sk-测试2"); }
        finally { SecretStore.Delete(id); }
        Eq("删了", SecretStore.Read(id), null);
        // 按 Electron 在 Windows 上的格式造一份：DPAPI 包住钥匙，AES-GCM 加密令牌。
        var home = Temp(); var key = RandomNumberGenerator.GetBytes(32); var pin = GCHandle.Alloc(key, GCHandleType.Pinned); var input = new B { Size = 32, Data = pin.AddrOfPinnedObject() };
        CryptProtectData(ref input, null, 0, 0, 0, 1, out var o); var wrapped = new byte[o.Size]; Marshal.Copy(o.Data, wrapped, 0, o.Size); pin.Free();
        File.WriteAllText(Path.Combine(home, "Local State"), JsonSerializer.Serialize(new { os_crypt = new { encrypted_key = Convert.ToBase64String([.. "DPAPI"u8, .. wrapped]) } }));
        byte[] nonce = RandomNumberGenerator.GetBytes(12), plain = "eyJ.token.x"u8.ToArray(), c = new byte[plain.Length], tag = new byte[16]; using (var aes = new AesGcm(key, 16)) aes.Encrypt(nonce, plain, c, tag);
        byte[] data = [.. "v10"u8, .. nonce, .. c, .. tag];
        Eq("safeStorage", SafeStorage.Decrypt(Convert.ToBase64String(data), home, "t"), "eyJ.token.x"); data[^1] ^= 1;
        Throws("解不开", () => SafeStorage.Decrypt(Convert.ToBase64String(data), home, "t"));
        Throws("格式不认识", () => SafeStorage.Decrypt("AAAA", home, "t"));
    }

    static byte[] V(long v) { List<byte> o = []; do { o.Add((byte)(v & 0x7F | (v > 0x7F ? 0x80L : 0))); v >>= 7; } while (v > 0); return [.. o]; }
    static byte[] F(int n, long v) => [.. V(n << 3), .. V(v)];
    static byte[] F(int n, byte[] v) => [.. V((uint)n << 3 | 2), .. V(v.Length), .. v];
    static byte[] F(int n, string v) => F(n, Encoding.UTF8.GetBytes(v));
    static byte[] U(string id) => [.. F(2, 10), .. F(3, 7), .. F(5, 90), .. F(9, 3), .. F(11, id)];
    static SqliteConnection MakeAgy(string path)
    {
        var db = Sql.Open(path); byte[] step = [.. F(1, F(1, 1_797_760_800)), .. F(9, U("g1")), .. F(28, F(2, U("retry")))], gen = F(1, [.. F(4, U("g1")), .. F(19, "gemini-4-neon-h"), .. F(20, [.. F(1, "last_step_index"), .. F(2, "3")])]);
        db.Run($"PRAGMA journal_mode=WAL; CREATE TABLE steps (idx integer PRIMARY KEY, metadata blob); CREATE TABLE gen_metadata (idx integer PRIMARY KEY, data blob); INSERT INTO steps VALUES (3, x'{Convert.ToHexString(step)}'); INSERT INTO gen_metadata VALUES (0, x'{Convert.ToHexString(gen)}');");
        return db;
    }

    [Fact] public void Agy()
    {
        var root = Path.Combine(Temp(), "空格 #中文"); var dir = Path.Combine(root, "conversations"); Directory.CreateDirectory(dir); var file = Path.Combine(dir, "c.db");
        using (MakeAgy(file)) { } 
        foreach (var x in new[] { "-wal", "-shm" }) File.Delete(file + x);
        using var store = new UsageStore(Path.Combine(Temp(), "u.sqlite")); var src = new UsageSource("agy", LogKind.Agy, "A", "antigravity", root);
        Dictionary<string, SourceStatus> Scan() { new UsageScanner(store).Scan([src], new HashSet<string>()); return store.Status(); }
        List<UsageEvent> Ev() { List<UsageEvent> l = []; store.ForEachEvent(0, (_, e) => l.Add(e)); return l; }
        var st = Scan();
        Eq("agy 关着的库", $"{string.Join(";", Ev().Select(e => $"{e.Model} {e.Ts} {e.Output}"))} {st["agy"].LastError?.Text}", "gemini-4-neon-h 1797760800000 7;gemini-4-neon-h 1797760800000 7 ");
        Eq("不留文件", Directory.GetFiles(dir).Select(Path.GetFileName), new[] { "c.db" });
        // 关着的时候读过，再打开后新内容先写进 -wal，主文件没变。
        using (var w = Sql.Open(file))
        {
            w.Run($"INSERT INTO steps VALUES (4, x'{Convert.ToHexString([.. F(1, F(1, 1_797_760_900)), .. F(9, U("reopened"))])}')"); Scan();
            Eq("再打开的库", Ev().Count, 3);
        }
        File.Delete(file); foreach (var x in new[] { "-wal", "-shm" }) File.Delete(file + x);
        using (var w = MakeAgy(Path.Combine(dir, "live.db")))
        {
            Scan(); var n = Ev().Count; w.Run($"INSERT INTO steps VALUES (4, x'{Convert.ToHexString([.. F(1, F(1, 1_797_760_900)), .. F(9, U("new"))])}')"); Scan();
            Eq("开着的库写一次读一次", $"{n} {Ev().Count}", "3 4");
            foreach (var x in new[] { "", "-wal" }) { using var i = new FileStream(Path.Combine(dir, "live.db" + x), FileMode.Open, FileAccess.Read, FileShare.ReadWrite); using var u = File.Create(Path.Combine(dir, "half.db" + x)); i.CopyTo(u); }
            Eq("缺 shm 跳过", $"{Scan()["agy"].Failures} {File.Exists(Path.Combine(dir, "half.db-shm"))}", "1 False");
        }
    }
}
