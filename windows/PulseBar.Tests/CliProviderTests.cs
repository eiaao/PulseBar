using System.Text;
using static PulseBar.TestTools;

namespace PulseBar;

/// 调用命令行的几家。样例和 macOS 版的 ProviderParsingTests 相同，出处写在那边。
public sealed class CliProviderTests : ChineseTests
{
    static string Values(ProviderSnapshot s) => string.Join("|", s.Balances.Select(b => b.Value.Text));
    static string Kinds(ProviderSnapshot s) => string.Join("|", s.Windows.Select(w => w.IsFiveHour ? "5h" : w.IsWeekly ? "week" : "-"));
    static string SignedOut(string provider, string command) => I18n.t("provider.cli.signedOut", ("provider", provider), ("command", command));

    [Fact] public void Bailian()
    {
        const string coding = """{"instanceType":"pro","per5Hour":{"usedQuota":38,"totalQuota":100,"percentage":0.38,"resetTime":1786000000000},"perWeek":{"usedQuota":1,"totalQuota":4,"percentage":0.25},"perBillMonth":{"totalQuota":100}}""",
            token = """{"per5HourPercentage":0.43,"per5HourResetTime":1785868560000,"per1WeekPercentage":0.13,"per1WeekResetTime":1786417680000,"hasQuotaData":true}""", nothing = """{"hasQuotaData":false}""";
        (int, string, string) Ok(string text) => (0, text, "");
        (int, string, string) Failed(int code, string message) => (code, "", $$$"""{"error":{"code":{{{code}}},"message":"{{{message}}}"}}""");

        var s = BailianProvider.Read(Ok(coding), Ok(nothing), now);
        Eq("只有 Coding Plan", s.Windows.Select(w => $"{w.Label} {w.UsedPercent}"), new[] { "5 小时 38", "每周 25" }); // 没有百分比的那一段不当作 0
        Eq("提醒、重置和套餐", (Kinds(s), s.Windows[0].ResetsAt, s.Plan), ("5h|week", DateTimeOffset.FromUnixTimeSeconds(1_786_000_000), "Pro"));
        s = BailianProvider.Read(Ok(coding), Ok(token), now);
        Eq("两个池", QuotaLayout.Build(s.Windows).Pairs.Select(p => $"{p.Name} {p.Five.UsedPercent} {p.Week.UsedPercent}"), new[] { "Coding Plan 38 25", "Token Plan 43 13" });
        s = BailianProvider.Read(Failed(6, "socket closed"), Ok(token), now);
        Eq("一个失败", (s.Windows.Count, s.Notes.Single().Text), (2, "Coding Plan 返回错误：socket closed"));
        Throws("没有套餐", () => BailianProvider.Read(Ok("{}"), Ok(nothing), now), I18n.t("provider.bailian.noPlan"));
        Throws("没登录", () => BailianProvider.Read(Failed(3, "No console access token found."), Failed(3, ""), now), SignedOut("bl", "bl auth login --oauth"));
    }

    [Fact] public void QwenCloud()
    {
        ProviderSnapshot Read(string status, string tiers = "[]", string diagnostics = "[]") => QwenCloudProvider.Read(J($$$"""
            {"product":"Token Plan","individual":{"edition":"individual","status":"{{{status}}}","name":"Lite","endAt":"2026-12-20T00:00:00.000Z","tiers":{{{tiers}}},"completeness":"complete","diagnostics":{{{diagnostics}}}},"diagnostics":[]}
            """), now);
        var s = Read("active", """[{"windowType":"monthly","usedPct":25,"remainingPct":75,"resetAt":null},{"windowType":"weekly","usedPct":0,"remainingPct":100,"resetAt":"2026-12-01T00:00:00.000Z"}]""");
        Eq("窗口", s.Windows.Select(w => $"{w.Label} {w.UsedPercent}"), new[] { "每月 25", "每周 0" });
        Eq("套餐到期不当作重置", (s.Windows[0].ResetsAt, s.Windows[1].ResetsAt, Kinds(s), s.Plan), ((DateTimeOffset?)null, Iso("2026-12-01T00:00:00Z"), "-|week", "Lite"));
        Throws("没有套餐", () => Read("not_subscribed"), I18n.t("provider.qwencloud.noPlan"));
        Throws("读不到不是 0", () => Read("active", """[{"windowType":"weekly","usedPct":null,"resetAt":null}]""", """[{"api":"usage","errorCode":"PROTOCOL_ERROR","errorMessage":"The response could not be verified."}]"""), "The response could not be verified.");
        Eq("没登录", QwenCloudProvider.Failure(2, """{"error":{"code":"AUTH_REQUIRED","message":"Not authenticated. Run: qwencloud login","exit_code":2}}""").Msg.Text, SignedOut("qwencloud", "qwencloud login"));
        Assert.Contains("could not be reached", QwenCloudProvider.Failure(3, """{"error":{"code":"NETWORK_ERROR","message":"The service could not be reached.","exit_code":3}}""").Msg.Text);
    }

    static byte[] Lines(params string[] lines) => Encoding.UTF8.GetBytes(string.Concat(lines.Select(l => l + "\n")));

    [Fact] public void GrokCli()
    {
        static ProviderSnapshot Read(string config, string tier = ""","subscription_tier":"SuperGrok" """) => GrokCliProvider.Read(J($$$"""{"jsonrpc":"2.0","id":2,"result":{"config":{{{config}}}{{{tier}}} } }"""), now);
        var noQuota = I18n.t("provider.cli.noQuota", ("provider", "Grok CLI"));
        var s = Read("""{"creditUsagePercent":37.5,"currentPeriod":{"type":"USAGE_PERIOD_TYPE_WEEKLY","start":"2027-01-11T00:00:00Z","end":"2027-01-18T00:00:00Z"},"prepaidBalance":{"val":1250},"onDemandCap":{"val":5000},"onDemandUsed":{}}""");
        Eq("每周", (s.Windows[0].UsedPercent, Kinds(s), s.Windows[0].ResetsAt, s.Plan), (37.5, "week", Iso("2027-01-18T00:00:00Z"), "SuperGrok"));
        Eq("金额", (Values(s), s.Amounts.Single().Value), ("$12.50|$0.00 / $50.00", 12.5));
        // 记账时余额是负数，`-453` 是还剩 $4.53。存成负的，花费和充值会反过来。
        s = Read("""{"creditUsagePercent":100,"prepaidBalance":{"val":-453}}""");
        Eq("负的预付", (Values(s), s.Amounts.Single().Value), ("$4.53", 4.53));
        // 上限是 0 就是没开按量付费，用没用过都不列，也不能单靠它就算查到了。
        foreach (var cap in new[] { "{}", """{"val":0}""" })
        {
            Eq("没开按量", Values(Read($$$"""{"prepaidBalance":{"val":750},"onDemandCap":{{{cap}}},"onDemandUsed":{"val":50}}""")), "$7.50");
            Throws("什么都没有", () => Read($$"""{"onDemandCap":{{cap}},"onDemandUsed":{{cap}} }"""), noQuota);
        }
        // 没给百分比是不知道，不能画成 0%。
        s = Read("""{"currentPeriod":{"type":"USAGE_PERIOD_TYPE_MONTHLY"},"prepaidBalance":{},"onDemandCap":{},"onDemandUsed":{}}""");
        Eq("不知道", (s.Windows.Count, Values(s)), (0, "$0.00"));
        Throws("没有 config", () => Read("null", ""), noQuota);
        Throws("没登录", () => GrokCliProvider.Read(J("""{"jsonrpc":"2.0","id":2,"error":{"code":-32000,"message":"Authentication required"}}"""), now), SignedOut("grok", "grok login"));

        // 通知、它反过来发的请求、还没收全的行，都不算回答。
        const string hello = """{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}""", notice = """{"jsonrpc":"2.0","method":"_x.ai/mcp/servers_updated","params":{"mcpServers":[]}}""", ask = """{"jsonrpc":"2.0","id":2,"method":"fs/read_text_file","params":{}}""", answer = """{"jsonrpc":"2.0","id":2,"result":{}}""";
        var progress = GrokCliProvider.Questions.Progress;
        Eq("进度", new[] { progress(0, []), progress(0, Lines(hello)), progress(1, Lines(hello, notice, ask)), progress(1, Lines(hello, notice, ask, answer)[..^4]), progress(1, Lines(hello, notice, ask, answer)) },
            new[] { Progress.Waiting, Progress.Next, Progress.Waiting, Progress.Waiting, Progress.Next });
    }

    static (ProviderSnapshot Snapshot, string? User) Qoder(string content) => QoderProvider.Read(J($$$"""{"type":"control_response","response":{"subtype":"success","request_id":"2","response":{{{content}}} } }"""), now);

    [Fact] public void QoderUsage()
    {
        var (s, user) = Qoder("""
            {"usage":{"userId":"u-1","userType":"pro","expiresAt":1800259200000,"userQuota":{"total":2000,"used":500,"remaining":1500,"unit":"credits"},"addOnQuota":{"total":1000,"used":1.5,"remaining":998.5,"unit":"credits"},
             "orgResourcePackage":{"cap":0,"used":0,"remaining":0,"available":false},"dedicatedResourcePackages":[{"id":"a","name":"Event","total":10,"used":5,"remaining":5,"available":true}]}}
            """);
        // 总量是 0 的不算，加量包这类一次买断的不画环；套餐到期不当成重置。
        Eq("窗口", (user, string.Join("|", s.Windows.Select(w => $"{w.Label} {w.UsedPercent} {w.ResetsAt}"))), ("u-1", "套餐额度 25 "));
        Eq("数字", Values(s), "500 / 2,000 Credits|1.5 / 1,000 Credits|5 / 10 Credits");
        // 服务器没给已用量时 CLI 补成 0，剩余量还是对的：不能把用完的显示成没用过。
        s = Qoder("""{"usage":{"userId":"u","userQuota":{"total":2000,"used":0,"remaining":200,"percentage":90}}}""").Snapshot;
        Eq("没给已用量", (s.Windows[0].UsedPercent, Values(s)), (90, "1,800 / 2,000 Credits"));
        // 团队的点数是共用的，个人上限没到也可能已经用完。
        foreach (var (left, available, text) in new[] { ("50", "true", "300 / 350 Credits"), ("0", "false", "300 / 300 Credits"), ("50", "false", "300 / 300 Credits") })
            Eq("团队", Values(Qoder($$$"""{"usage":{"userId":"u","orgResourcePackage":{"cap":1000,"used":300,"remaining":{{{left}}},"available":{{{available}}} } } }""").Snapshot), text);
        static string Pack(string name, int left) => $$"""{"name":"{{name}}","total":200,"used":{{200 - left}},"remaining":{{left}},"available":true}""";
        s = Qoder($$$"""{"usage":{"userId":"u","dedicatedResourcePackages":[{{{string.Join(",", Pack("Pack", 180), Pack("Pack", 80), Pack("", 10), Pack("", 20), Pack("Event", 30))}}}]}}""").Snapshot;
        Eq("每个包都列", s.Balances.Select(b => b.Label.Text), new[] { "Pack 1 已用", "Pack 2 已用", "专用资源包 3 已用", "专用资源包 4 已用", "Event 已用" });
    }

    /// 查不到时不能显示 0。
    [Fact] public void QoderFailures()
    {
        Throws("没有额度", () => Qoder("""{"usage":null,"session":{"total_credits":0}}"""), I18n.t("provider.cli.noQuota", ("provider", "Qoder")));
        Throws("服务不可用", () => Qoder("""{"usage":null,"usage_error":"service unavailable"}"""), "service unavailable");
        Throws("请求出错", () => QoderProvider.Read(J("""{"type":"control_response","response":{"subtype":"error","request_id":"2","error":"service unavailable"}}"""), now), "service unavailable");
        Eq("没登录", QoderProvider.Stopped(1, "Not logged in · Please run /login\n").Msg.Text, SignedOut("qodercli", "qodercli login"));

        const string hello = """{"type":"control_response","response":{"subtype":"success","request_id":"1","response":{"commands":[]}}}""", ask = """{"type":"control_request","request_id":"2","request":{"subtype":"can_use_tool"}}""", answer = """{"type":"control_response","response":{"request_id":"2","response":{}}}""";
        var progress = QoderProvider.Questions.Progress;
        Eq("进度", new[] { progress(0, Lines(hello)[..^5]), progress(0, Lines(hello)), progress(1, Lines(hello, ask)), progress(1, Lines(hello, ask, answer)) }, new[] { Progress.Waiting, Progress.Next, Progress.Waiting, Progress.Next });
    }

    [Fact] public void Muse()
    {
        var s = MuseProvider.Read(0, """{"schemaVersion":1,"allowance":{"tier":"Muse Code Max Usage","window":{"usedPercent":17.25,"resetsAtMs":1796452519000},"weekly":{"usedPercent":90,"resetsAtMs":1796601600000}},"reason":null,"hint":null}""", "", now);
        Eq("窗口", (string.Join("|", s.Windows.Select(w => w.UsedPercent)), Kinds(s), s.Windows[0].ResetsAt, s.Plan), ("17.25|90", "5h|week", DateTimeOffset.FromUnixTimeSeconds(1_796_452_519), "Muse Code Max Usage"));
        Throws("没有额度", () => MuseProvider.Read(0, """{"schemaVersion":1,"allowance":null,"reason":"no_allowance","hint":null}""", "", now), I18n.t("provider.muse.noAllowance", ("reason", "no_allowance")));
        Assert.Throws<FormatException>(() => MuseProvider.Read(0, """{"schemaVersion":2,"allowance":{"window":{"used":17}}}""", "", now)); // 格式变了，不能当成 0
        Throws("没登录", () => MuseProvider.Read(1, "", "muse usage: not logged in: run `muse login` first\n", now), SignedOut("muse", "muse login"));
        // 旧版会把不认识的 usage 当成提问，所以只看命令列表里有没有它。
        Assert.True(MuseProvider.HasUsageCommand("Commands:\r\n  logout           Remove stored provider credentials\r\n  usage            Show your subscription allowance\r\n"));
        Assert.False(MuseProvider.HasUsageCommand("Usage: muse [OPTIONS] [PROMPT]\n\nCommands:\n  login            Log in to a provider\n\nOptions:\n  --stats          Print token usage summary\n"));
    }
}
