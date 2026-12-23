using System.Text.Json;
using static PulseBar.TestTools;

namespace PulseBar;

/// 八家返回内容的解析。样例和 macOS 版的 ProviderParsingTests 相同。
public sealed class ProviderTests : ChineseTests
{
    static ProviderSnapshot ReadClaude(string s, bool resets = false, bool queried = false, ProviderSnapshot? prev = null, DateTimeOffset? at = null) => ClaudeProvider.Build(J(s), "MAX", resets, queried, false, prev, at ?? now);

    [Fact] public void Claude()
    {
        var c = ReadClaude("""{"five_hour":{"utilization":42.0,"resets_at":"2027-01-15T10:00:00.123456+00:00"},"seven_day":{"utilization":10,"resets_at":"2027-01-20T00:00:00Z"},"limits":[{"kind":"weekly_scoped","percent":71,"scope":{"model":{"display_name":"Fable 5"}}},{"kind":"weekly_scoped","percent":5,"scope":{"model":{"display_name":"Fable 5.2"}}},{"kind":"other","percent":99}]}""");
        Eq("claude 窗口", c.Windows.Select(w => w.Id), new[] { "5h", "weekly", "model:fable" });
        Eq("claude 剩余", c.Windows[0].Remaining, 58.0);
        Eq("claude 名字", c.Windows[2].Label.Text, "Fable 周");
        Eq("claude 沿用重置", c.Windows[2].ResetsAt == c.Windows[1].ResetsAt, true);
        c = ReadClaude("""{"five_hour":{"utilization":20,"resets_at":null},"spend":{"enabled":true,"used":{"amount_minor":125,"currency":"USD","exponent":2},"limit":{"amount_minor":1000,"currency":"USD","exponent":2}},"extra_usage":{"is_enabled":true,"used_credits":541,"monthly_limit":2000,"decimal_places":2}}""");
        Eq("spend", c.Balances[0].Value.Text + c.Balances[0].Detail!.Text, "$1.25本月上限 $10.00");
        c = ReadClaude("""{"five_hour":{"utilization":20},"spend":{"enabled":true,"used":{"amount_minor":-1,"currency":"USD","exponent":2}},"extra_usage":{"is_enabled":true,"used_credits":541,"monthly_limit":null,"decimal_places":2}}""");
        Eq("extra", c.Balances[0].Value.Text + c.Balances[0].Detail!.Text, "$5.41本月不设上限");
        Eq("ultra", ReadClaude("""{"five_hour":null,"seven_day":{"utilization":3,"resets_at":null}}""").Windows.Select(w => w.Id), new[] { "weekly" });
        c = ReadClaude("""{"five_hour":{"utilization":20},"cedar_ember":{"eligible":true,"grants":[{"resets_left":2,"ends_at":"2027-01-25T00:00:00Z","starts_at":"2027-01-01T00:00:00Z"},{"resets_left":1,"ends_at":"2027-01-18T00:00:00Z"},{"resets_left":3,"paused":true},{"resets_left":1,"starts_at":"2027-02-01T00:00:00Z"},{"resets_left":1,"ends_at":"2027-01-01T00:00:00Z"},{"resets_left":1,"gives_back_weekly":true}]}}""", true, true);
        Eq("重置卡", c.Resets.Select(r => $"{r.Label.Text} {r.Count} {r.ExpiresAt?.ToUnixTimeSeconds()}"), new[] { $"Limit Reset 3 {Iso("2027-01-18T00:00:00Z")!.Value.ToUnixTimeSeconds()}", "Fable Reset 1 " });
        c = ReadClaude("""{"five_hour":{"utilization":20},"cedar_ember":{"eligible":false,"ineligible_reason":"plan","grants":[{"resets_left":2}]}}""", true, true);
        Eq("不符合", (c.Resets.Count, c.Notes.Count), (0, 1));
        Eq("首次查", ClaudeProvider.ShouldQueryResets(true, null, false, now), true);
        var first = ReadClaude("""{"five_hour":{"utilization":25},"cedar_ember":{"eligible":true,"grants":[{"resets_left":2}]}}""", true, true);
        bool Q(ProviderSnapshot? p, bool manual, int minutes, bool on = true) => ClaudeProvider.ShouldQueryResets(on, p, manual, now.AddMinutes(minutes));
        Eq("限频", new[] { Q(first, false, 5), Q(first, true, 5), Q(first, true, 15), Q(first, false, 15), Q(first, false, 60), Q(null, true, 60, false) }, new[] { false, false, true, false, true, false });
        var second = ReadClaude("""{"five_hour":{"utilization":40}}""", true, false, first, now.AddMinutes(5));
        Eq("沿用", (second.Windows[0].UsedPercent, second.Resets.Count, second.ResetsFetchedAt == now), (40.0, 1, true));
        var off = ReadClaude("""{"five_hour":{"utilization":40}}""", false, false, second);
        Eq("关掉", (off.Resets.Count, off.ResetsFetchedAt), (0, (DateTimeOffset?)null));
    }

    [Fact] public void Codex()
    {
        var x = CodexProvider.Usage(J("""{"plan_type":"pro","rate_limit":{"primary_window":{"used_percent":20,"limit_window_seconds":604800,"reset_at":1800086400},"secondary_window":null},"additional_rate_limits":[{"limit_name":"codex_spark","rate_limit":{"primary_window":{"used_percent":"55","reset_after_seconds":3600}}}],"rate_limit_reset_credits":{"available_count":2}}"""));
        Eq("codex", x.Windows.Select(w => w.Label.Text), new[] { "每周", "Spark 5 小时" });
        Eq("codex 重置", x.Windows[0].ResetsAt!.Value.ToUnixTimeSeconds(), 1800086400L);
        Eq("codex 文字数字", x.Windows[1].UsedPercent, 55.0);
        Eq("codex 到期", CodexProvider.Expiry(J("""{"credits":[{"status":"used","expires_at":1},{"status":"available","expires_at":"2027-01-20T00:00:00Z"},{"expires_at":1800086400}]}""")), DateTimeOffset.FromUnixTimeSeconds(1800086400));
    }

    [Fact] public void Antigravity()
    {
        var a = AntigravityProvider.Read("Checking for updates…\n" + """{"status":"OK","command":{"data":{"groups":[{"buckets":[{"bucketId":"gemini-5h","remainingFraction":0.25,"resetTime":"2027-01-15T12:00:00Z"},{"bucketId":"gemini-weekly","remainingFraction":0.9,"resetTime":"1970-01-01T00:00:00Z"},{"bucketId":"3p-5h","disabled":true,"remainingFraction":0.1},{"bucketId":"3p-weekly"},{"bucketId":"unknown","remainingFraction":0.5}]}]}}}""", now);
        Eq("agy", a.Windows.Select(w => w.Id), new[] { "gemini-5h", "gemini-weekly" });
        Eq("agy 剩余", a.Windows[0].Remaining, 25.0);
        Eq("agy 纪元0", a.Windows[1].ResetsAt, null);
        Throws("agy 未登录", () => AntigravityProvider.Read("""{"status":"ERROR","error":"You are not signed in"}""", now), I18n.t("provider.antigravity.signedOut"));
    }

    /// 用一个假的 agy 走完整个查询：账号来自这次运行的日志，日志读完就删；旧版没有 --log-file 时额度照常。
    [Theory, InlineData(true), InlineData(false)] public async Task AntigravityAccount(bool supportsLogFile)
    {
        var dir = Temp();
        var tool = Path.Combine(dir, "agy.cmd");
        File.WriteAllText(tool, $$$$"""
            @echo off
            if not "%~1"=="--log-file" goto usage
            {{{{(supportsLogFile ? "" : "echo flags provided but not defined: -log-file>&2& exit /b 2")}}}}
            echo %~2>"%~dp0seen"
            echo I1223 08:28:17.720365 1 server_oauth.go:408] OAuth: authenticated successfully as someone@example.com>"%~2"
            :usage
            echo {"status":"SUCCESS","command":{"data":{"groups":[{"buckets":[{"id":"gemini-weekly","remaining_fraction":0.75}]}]}}}
            """.ReplaceLineEndings("\r\n"));
        var probe = Path.Combine(dir, "probe");
        var s = await AntigravityProvider.Fetch(new(new() { Id = "a", Provider = "antigravity", ToolPath = tool }, null, null, false, probe));
        Eq("额度", s.Windows.Select(w => w.UsedPercent), new[] { 25.0 });
        Eq("账号", s.Account, supportsLogFile ? "someone@example.com" : null);
        Eq("用了日志", File.Exists(Path.Combine(dir, "seen")), supportsLogFile);
        Eq("日志已删", Directory.GetFiles(probe).Length, 0);
    }

    [Fact] public void GrokBotAndCursor()
    {
        var g = GrokBotProvider.ReadWeekly(J("""{"usagePercent":62.5,"nextResetTimestampUtc":"2027-01-19T00:00:00Z","hasNonZeroIncludedLimit":true,"grokPlanLabel":"SuperGrok"}"""), now);
        Eq("grok 周", $"{g.Plan} {g.Windows[0].Label} {g.Windows[0].Remaining} {g.Windows[0].ResetsAt == Iso("2027-01-19T00:00:00Z")}", "SUPERGROK Grok Bot 每周 37.5 True");
        Eq("grok 毫秒", GrokBotProvider.ReadWeekly(J("""{"usagePercent":10,"nextResetTimestampUtc":"1800086400000"}"""), now).Windows[0].ResetsAt!.Value.ToUnixTimeSeconds(), 1800086400L);
        foreach (var s in new[] { """{"usesPooledEnterpriseAllowance":true,"usagePercent":5}""", """{"hasNonZeroIncludedLimit":false}""", "{}" }) Throws("grok " + s, () => GrokBotProvider.ReadWeekly(J(s), now));
        byte[] File_(string accounts) => JsonSerializer.SerializeToUtf8Bytes(new Dictionary<string, object> { ["version"] = 1, ["cursor-accounts"] = accounts });
        Eq("grok 账号", GrokBotProvider.SealedToken(File_("""{"active":"b","accounts":{"a":{"cursor-access-token":"AAA"},"b":{"cursor-access-token":"BBB","cursor-refresh-token":"R"}}}""")), "BBB");
        Throws("grok 退出", () => GrokBotProvider.SealedToken(File_("""{"accounts":{}}""")));
        g = GrokBotProvider.ReadMonthly(J("""{"membershipType":"pro","billingCycleStart":"2027-01-01T00:00:00.000Z","billingCycleEnd":"2027-02-01T00:00:00.000Z","individualUsage":{"plan":{"totalPercentUsed":37.5,"autoPercentUsed":12,"apiPercentUsed":-1},"onDemand":{"enabled":true,"used":1234,"limit":5000}}}"""), now);
        Eq("cursor 月", $"{g.Plan} {string.Join(",", g.Windows.Select(w => w.Id))} {g.Windows[0].DurationSeconds} {g.Balances[0].Value.Text}", $"PRO monthly,auto {31 * 86400} $12.34");
        Eq("cursor 企业", GrokBotProvider.ReadMonthly(J("""{"individualUsage":{"overall":{"enabled":true,"used":2500,"limit":10000}}}"""), now).Windows[0].UsedPercent, 25.0);
        Eq("cursor 不限", GrokBotProvider.ReadMonthly(J("""{"membershipType":"ultra","isUnlimited":true,"individualUsage":{}}"""), now).Windows.Count, 0);
    }

    [Fact] public void Kimi()
    {
        var k = KeyProviders.ReadKimi(J("""{"usage":{"limit":"2048","used":"512","resetTime":"2027-01-20T00:00:00Z"},"limits":[{"window":{"duration":"300","timeUnit":"TIME_UNIT_MINUTE"},"detail":{"limit":"100","remaining":"30","resetTime":"2027-01-15T10:00:00Z"}},{"window":{"duration":"5","timeUnit":"TIME_UNIT_HOUR"},"detail":{"limit":"0","used":"0"}}]}"""), now);
        Eq("kimi", $"{k.Plan} {string.Join(",", k.Windows.Select(w => w.Label.Text + w.UsedPercent))}", "Moderato 5 小时70,每周25");
        Eq("kimi id", W(k, "plan") is not null, true);
        k = KeyProviders.ReadKimi(J("""{"usage":{"limit":"999","used":"1"}}"""), now);
        Eq("kimi 未知", $"{k.Windows[0].Label}{k.Windows[0].DurationSeconds}", "套餐额度");
    }

    [Fact] public void Glm()
    {
        var z = KeyProviders.ReadGlm(J("""{"success":true,"data":{"level":"pro","limits":[{"type":"TIME_LIMIT","percentage":12,"nextResetTime":1800003600000},{"type":"TOKENS_LIMIT","unit":3,"percentage":"64"},{"type":"TOKENS_LIMIT","unit":6,"percentage":20},{"type":"CREDIT_LIMIT","unit":7,"percentage":140},{"type":"OTHER","percentage":1}]}}"""), now);
        Eq("glm", $"{z.Plan} {string.Join(",", z.Windows.Select(w => w.Id))} {W(z, "monthly").UsedPercent} {W(z, "mcp").ResetsAt!.Value.ToUnixTimeSeconds()}", "PRO mcp,5h,weekly,monthly 100 1800003600");
        Throws("glm 失败", () => KeyProviders.ReadGlm(J("""{"success":false,"msg":"token expired"}"""), now), "token expired");
    }

    [Fact] public void MiniMax()
    {
        var m = KeyProviders.ReadMiniMax(J("""{"base_resp":{"status_code":0},"model_remains":[{"model_name":"MiniMax-M3","current_interval_remaining_percent":80,"current_weekly_remaining_percent":"40","start_time":1799990000000,"end_time":1800008000000},{"model_name":"Legacy","current_interval_total_count":200,"current_interval_usage_count":150}]}"""), now);
        Eq("minimax", new[] { W(m, "MiniMax-M3-5h").Remaining, W(m, "MiniMax-M3-5h").DurationSeconds, W(m, "MiniMax-M3-weekly").Remaining, W(m, "Legacy-5h").UsedPercent }, new double?[] { 80, 18000, 40, 25 });
        Throws("minimax 失败", () => KeyProviders.ReadMiniMax(J("""{"base_resp":{"status_code":1004,"status_msg":"invalid key"}}"""), now), "invalid key");
    }

    [Fact] public void DeepSeek()
    {
        var d = KeyProviders.ReadDeepSeek(J("""{"is_available":true,"balance_infos":[{"currency":"CNY","total_balance":"0.00","granted_balance":"0.00","topped_up_balance":"0.00"},{"currency":"USD","total_balance":"12.50","granted_balance":"2.50","topped_up_balance":"10.00"}]}"""), now);
        Eq("deepseek", d.Balances[0].Value.Text + d.Notes.Count, "$12.500");
        d = KeyProviders.ReadDeepSeek(J("""{"is_available":false,"balance_infos":[{"currency":"CNY","total_balance":"0"}]}"""), now);
        Eq("deepseek 不可用", d.Balances[0].Value.Text + d.Notes.Count, "¥0.001");
        try { KeyProviders.ReadDeepSeek(J("""{"balance_infos":[{"currency":"CNY"}]}"""), now); Eq("deepseek 缺字段", "没报错", ""); } catch (FormatException e) { Eq("deepseek 缺字段", e.Message, "total_balance"); }
        d = KeyProviders.ReadDeepSeek(J("""{"balance_infos":[{"currency":"USD","total_balance":"12.50","granted_balance":"2.50","topped_up_balance":"10.00"},{"currency":"CNY","total_balance":"3.00"}]}"""), now);
        Eq("deepseek 分项", d.Amounts.Select(v => $"{v.Currency}:{v.Kind}:{v.Value}").Order(), new[] { "CNY:total:3", "USD:granted:2.5", "USD:topped_up:10" });
    }

    /// 编号是历史记录的键，两个平台要一样。
    [Fact] public void UnnamedPoolsUseTheSameIdsAsMac()
    {
        var x = CodexProvider.Usage(J("""{"rate_limit":{"primary_window":{"used_percent":1}},"additional_rate_limits":[{"rate_limit":{"primary_window":{"used_percent":2},"secondary_window":{"used_percent":3}}}]}"""));
        Eq("codex", x.Windows.Select(w => w.Id), new[] { "primary", "额外-p", "额外-s" });
        var m = KeyProviders.ReadMiniMax(J("""{"model_remains":[{"current_interval_remaining_percent":80,"current_weekly_remaining_percent":40}]}"""), now);
        Eq("minimax", m.Windows.Select(w => w.Id), new[] { "模型-5h", "模型-weekly" });
        I18n.Use("en-US");
        Eq("名字跟着语言变", m.Windows[1].Label.Text, I18n.t("window.scoped.weekly", ("name", I18n.t("provider.minimax.modelName"))));
    }

    [Theory, InlineData("", 8), InlineData("  ", 8), InlineData("claude", 1), InlineData("CLAUDE", 1), InlineData("ｃｌａｕｄｅ", 1), InlineData("anthropic", 1), InlineData("chatgpt", 1), InlineData("gemini", 1), InlineData("cursor", 1),
     InlineData("智谱", 1), InlineData("z.ai", 1), InlineData("grok cursor", 1), InlineData("claude openai", 0), InlineData("nothing", 0)]
    public void SearchByNameAndAlias(string query, int count) => Assert.Equal(count, ProviderInfo.All.Count(p => p.Matches(query)));

    [Fact] public void AddedSourcesAlsoMatchTheirNickname()
    {
        var claude = ProviderInfo.All.First(p => p.Id == "claude");
        Assert.True(claude.Matches("work anthropic", "Work"));
        Assert.False(claude.Matches("work"));
    }

    /// 授权说明里写的就是实际要读的位置。
    [Theory, InlineData("claude", @"D:\work\.claude\.credentials.json"), InlineData("codex", @"D:\work\.claude\auth.json")]
    public void ConsentNamesTheChosenDirectory(string id, string path) => Assert.Equal("读取 " + path, ProviderInfo.All.First(p => p.Id == id).Disclosures(@"D:\work\.claude")[0].Title.Text);

    [Fact] public void CodexHomeIsNormalised()
    {
        var home = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".codex");
        Eq("目录", new[] { null, "", @"D:\data\codex\", "D:/data/codex" }.Select(ProviderInfo.CodexRoot), new[] { home, home, @"D:\data\codex", @"D:\data\codex" });
    }

    /// 另选的目录里没有登录时，要说是哪个目录。
    [Fact] public async Task MissingLoginNamesTheDirectory()
    {
        var root = Temp();
        var source = new QuotaSource { Id = "a", Provider = "claude", Root = root };
        var error = await Assert.ThrowsAsync<ProviderException>(() => ProviderInfo.Load(new(source, null, null, false, root)));
        Assert.Contains(root, error.Msg.Text);
    }

    [Fact] public void Layouts()
    {
        var l = QuotaLayout.Build(KeyProviders.ReadGlm(J("""{"success":true,"data":{"limits":[{"type":"TIME_LIMIT","percentage":12},{"type":"TOKENS_LIMIT","unit":3,"percentage":38},{"type":"TOKENS_LIMIT","unit":6,"percentage":71},{"type":"CREDIT_LIMIT","unit":7,"percentage":90}]}}"""), now).Windows);
        Eq("glm 布局", $"{l.Pairs.Count} {string.Join(",", l.Primary.Select(w => w.Id))} {string.Join(",", l.Extras.Select(w => w.Id))} {string.Join(",", l.Rings.Select(w => w.Id))}", "1 5h,weekly monthly,mcp 5h,weekly,monthly");
        l = QuotaLayout.Build(AntigravityProvider.Read("""{"status":"OK","command":{"data":{"groups":[{"buckets":[{"bucketId":"gemini-5h","remainingFraction":0.75},{"bucketId":"gemini-weekly","remainingFraction":0.90},{"bucketId":"3p-5h","remainingFraction":0.45},{"bucketId":"3p-weekly","remainingFraction":0.68},{"bucketId":"gemini-argon-wtu-weekly","remainingFraction":0.80}]}]}}}""", now).Windows);
        Eq("agy 布局", string.Join(",", l.Pairs.Select(p => $"{p.Name}{p.Five.Remaining:0}/{p.Week.Remaining:0}")) + l.Extras[0].Label.Text, "Gemini75/90,Claude45/68Argon 每周");
        l = QuotaLayout.Build(KeyProviders.ReadMiniMax(J("""{"base_resp":{"status_code":0},"model_remains":[{"model_name":"MiniMax-M3","current_interval_remaining_percent":80,"current_weekly_remaining_percent":40},{"model_name":"MiniMax-M2.5","current_interval_remaining_percent":95,"current_weekly_remaining_percent":70}]}"""), now).Windows);
        Eq("minimax 布局", l.Pairs.Select(p => p.Name?.Text), new[] { "M3", "M2.5" });
        l = QuotaLayout.Build(CodexProvider.Usage(J("""{"plan_type":"pro","rate_limit":{"primary_window":{"used_percent":20,"limit_window_seconds":604800}},"additional_rate_limits":[{"limit_name":"codex_spark","rate_limit":{"primary_window":{"used_percent":55}}}]}""")).Windows);
        Eq("codex 不误配", $"{l.Pairs.Count} {string.Join(",", l.Primary.Select(w => w.Label.Text))}", "0 每周,Spark 5 小时");
    }
}
