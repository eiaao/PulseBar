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
}
