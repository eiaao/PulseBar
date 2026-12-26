using static PulseBar.TestTools;

namespace PulseBar;

/// 后加的几家。样例和 macOS 版的 ProviderParsingTests 相同，取自各家官方文档。
public sealed class MoreProviderTests : ChineseTests
{
    static IEnumerable<string> Values(ProviderSnapshot s) => s.Balances.Select(b => b.Value.Text);
    static IEnumerable<string> Amounts(ProviderSnapshot s) => s.Amounts.Select(a => $"{a.Currency}:{a.Kind}:{a.Value}");

    [Fact] public void OpenCodeGo()
    {
        var s = KeyProviders.ReadOpenCodeGo(J("""
            {"usage":{"rolling":{"status":"ok","percent":30,"resetsAt":"2026-11-21T15:00:00.000Z"},"weekly":{"status":"rate-limited","percent":100,"resetsAt":"2026-11-23T00:00:00.000Z"},
             "monthly":{"status":"ok","percent":50,"resetsAt":"2026-12-01T00:00:00.000Z"}}}
            """), now);
        Eq("窗口", s.Windows.Select(w => $"{w.Id} {w.Remaining} {w.ResetsAt:MM-dd HH}"), new[] { "5h 70 11-21 15", "weekly 0 11-23 00", "monthly 50 12-01 00" });
        Assert.True(s.Windows[0].IsFiveHour && s.Windows[1].IsWeekly); // 接上 5 小时和周额度的提醒
        // key 有效但没有订阅，不能说成 key 失效。
        var error = KeyProviders.NotCovered(J("""{"type":"error","error":{"type":"EntitlementError","message":"OpenCode Go subscription required."}}"""));
        Assert.Contains("OpenCode Go subscription required.", error.Msg.Text);
        Assert.Equal(SyncFailure.Other, error.Failure);
    }

    [Fact] public void OpenRouter()
    {
        var s = KeyProviders.ReadOpenRouterCredits(J("""{"data":{"total_credits":100.5,"total_usage":25.75}}"""), now);
        Eq("余额", Values(s), new[] { "$74.75" });
        Eq("记账", Amounts(s), new[] { "USD:topped_up:74.75" });
        // 赠送的额度是另一池，不能加进账户余额。
        s = KeyProviders.ReadOpenRouterCredits(J("""{"data":{"total_credits":100.5,"total_usage":25.75,"grant_credits":250,"grant_usage":102.43}}"""), now);
        Eq("赠送", Values(s), new[] { "$74.75", "$147.57" });

        // 普通 key 只读得到自己的限额：要写明是 key 限额，也不能当成余额记每日花费。
        s = KeyProviders.ReadOpenRouterKey(J("""{"data":{"label":"sk-or-v1-au7...890","limit":100,"limit_remaining":74.5,"limit_reset":"monthly","usage":25.5}}"""), now);
        Eq("限额", s.Balances[0].Label.Text + s.Balances[0].Value.Text + s.Balances[0].Detail!.Text, "key 限额剩余$74.50key 限额，不是账户余额 · $100.00 每月重置");
        Assert.True(s.Amounts.Count == 0 && s.Notes.Count == 1);
        Eq("不限额", Values(KeyProviders.ReadOpenRouterKey(J("""{"data":{"limit":null,"limit_remaining":null,"limit_reset":null,"usage":25.5}}"""), now)), new[] { "不限额" });
    }

    static ProviderSnapshot Wallet(double cash = 0, double gift = 0, double frozen = 0, double credit = 0, bool available = true) => KeyProviders.ReadMiMoBalance(J($$"""
        {"object":"balance","is_available":{{(available ? "true" : "false")}},"balance_infos":[{"currency":"CNY","cash_balance":"{{cash}}","gift_balance":"{{gift}}","frozen_balance":"{{frozen}}","credit_limit":"500.00","credit_available":"{{credit}}","total_available":"{{cash + gift + credit}}"}]}
        """), now);

    [Fact] public void MiMo()
    {
        var s = KeyProviders.ReadMiMoPlan(J("""
            {"object":"token_plan","plan_code":"pro","period":{"start_at":"2026-09-21 23:59:59","end_at":"2027-09-21 23:59:59"},"quota":{"total_credits":10000000,"used_credits":1500000,"remaining_credits":8500000},"auto_renew":false,"claw_enabled":false}
            """), now);
        Eq("套餐", $"{s.Plan} {s.Windows[0].Remaining} {s.Windows[0].ResetsAt == Iso("2027-09-21T23:59:59Z")} {s.Windows[0].DurationSeconds} {s.Notes.Count}", $"Pro 85 True {365 * 86400} 1");

        // 官方的总额加回了冻结部分，能用的要减掉它。
        Eq("冻结", Values(Wallet(cash: 100, frozen: 40)), new[] { "¥60.00" });
        Eq("全冻结", Values(Wallet(cash: 100, frozen: 100, available: false)), new[] { "¥0.00" });
        s = Wallet(cash: 30, gift: 5.5, credit: 60);
        Eq("按量付费", Values(s), new[] { "¥95.50" });
        Eq("分项", Amounts(s), new[] { "CNY:topped_up:90", "CNY:granted:5.5" });
        Assert.Contains("¥60.00", s.Notes.Single().Text);
        Assert.True(new QuotaEntry(new() { Id = "a", Provider = "mimo" }, new() { Snapshot = s }).IsBalance);

        // 只花授信额度也是花钱。
        using var history = new QuotaHistory(Path.Combine(Temp(), "history.sqlite"));
        history.Record("a", "mimo", Wallet(credit: 380), now);
        history.Record("a", "mimo", Wallet(credit: 370), now.AddMinutes(2));
        var data = new QuotaDetails { Days = QuotaTrend.DayStarts(now.AddMinutes(2), TimeZoneInfo.Utc) };
        data.Fill(history.Load("a", now.AddMinutes(2)), now.AddMinutes(2), TimeZoneInfo.Utc, null);
        Eq("花费", (data.Money[0].Trend.Latest, data.Money[0].Trend.Days[^1].Amount), (370.0, 10.0));
    }

    [Fact] public void Ollama()
    {
        var s = KeyProviders.ReadOllama(J("""{"included":{"balance_usd":72.5,"allowance_usd":100,"period":{"from":"2026-09-15T09:30:00Z","until":"2026-10-15T09:30:00Z"}},"purchased":{"balance_usd":25}}"""), now);
        Eq("每月", s.Windows.Select(w => $"{w.Id} {w.Remaining:0.0} {w.ResetsAt == Iso("2026-10-15T09:30:00Z")} {w.DurationSeconds}"), new[] { $"monthly 72.5 True {30 * 86400}" });
        Eq("额度", Values(s), new[] { "$72.50", "$25.00" });
        s = KeyProviders.ReadOllama(J("""{"included":{"session":{"remaining_percent":75,"resets_at":"2026-10-01T07:00:00Z"},"weekly":{"remaining_percent":40,"resets_at":"2026-10-05T00:00:00Z"}},"purchased":{"balance_usd":25}}"""), now);
        Eq("旧套餐", s.Windows.Select(w => w.Remaining), new[] { 75.0, 40.0 });
        Assert.True(s.Windows[0].IsFiveHour && s.Windows[1].IsWeekly);
        Eq("另购", Values(s), new[] { "$25.00" });
    }

    const string viewer = """{"auth_method":"sso","is_root":false,"user_id":"12345","user_name":"alice","account_id":"210000","profile":"my-profile","tenant":"volc","region":"cn-beijing","project_name":"default"}""",
        agentPlan = """
            {"product":"agent-plan","edition":"personal","tier":"medium","subscribed":true,"periods":[
             {"label":"5h","used":250,"total":1000,"percent":25,"reset_at":"2024-05-30T05:26:40+08:00"},{"label":"weekly","used":12500,"total":50000,"percent":25,"reset_at":"2024-06-06T00:26:40+08:00"},
             {"label":"monthly","used":50000,"total":200000,"percent":25,"reset_at":"2024-06-29T05:06:40+08:00"}]}
            """,
        team = """{"product":"agent-plan-team","edition":"team","tier":"large","seat_id":"seat-001","subscribed":true,"periods":[]}""";
    static (ProviderSnapshot Snapshot, string? Account) Ark(params string[] items) => ArkProvider.Read(J($"{{\"viewer\":{viewer},\"items\":[{string.Join(",", items)}]}}"), now);

    [Fact] public void ArkPlans()
    {
        var (s, account) = Ark(agentPlan, team);
        Eq("个人版", s.Windows.Select(w => $"{w.Label.Text} {w.Remaining}"), new[] { "5 小时 75", "每周 75", "每月 75" });
        Eq("时间和账号", (s.Windows[0].ResetsAt == Iso("2024-05-29T21:26:40Z"), s.Plan, s.Notes.Count, account), (true, "Medium", 0, "210000/12345"));
        Assert.True(s.Windows[0].IsFiveHour && s.Windows[1].IsWeekly);
        // Coding Plan 只有百分比，5 小时那一项叫 session，还没用过的周期没有重置时间。
        s = Ark(agentPlan, """{"product":"coding-plan","edition":"personal","subscribed":true,"periods":[{"label":"session","percent":0},{"label":"weekly","percent":60,"reset_at":"2024-06-03T00:00:00+08:00"}]}""").Snapshot;
        Eq("两个池", QuotaLayout.Build(s.Windows).Pairs.Select(p => $"{p.Name} {p.Five.Remaining} {p.Week.Remaining}"), new[] { "Agent Plan 75 75", "Coding Plan 100 40" });
        // 没订阅、只有团队版、查询失败，都不能显示成“还有额度”。
        Throws("没有个人版", () => Ark("""{"product":"agent-plan","subscribed":false,"periods":[]}""", team), I18n.t("provider.ark.noPlan"));
        Throws("查询失败", () => Ark("""{"product":"coding-plan","subscribed":false,"error":"AccessDenied"}"""), "AccessDenied");
    }

    /// arkcli 1.0.106 在 Windows 上没登录时的真实输出：退出码 1，原因在 stderr。
    [Fact] public void ArkSignedOut()
    {
        var error = ArkProvider.Failure("", """{"ok":false,"error":{"type":"error","message":"not configured, run `arkcli config init --profile default` or `arkcli auth login`","trace_id":"0"}}""");
        Eq("未登录", (error.Msg.Key, error.Failure), ("provider.ark.signedOut", SyncFailure.Auth));
        Assert.Contains("boom", ArkProvider.Failure("", "boom").Msg.Text);
    }

    /// npm 装的入口要靠 node 启动，应用里不一定有：要找到包里的程序直接运行。目录结构是在 Windows 上实际安装后的样子。
    [Fact] public void ArkRunsTheProgramInsideTheNpmPackage()
    {
        var home = Temp();
        var shim = Path.Combine(home, "arkcli.cmd");
        Assert.Equal(shim, ArkProvider.Program(shim)); // 不是 npm 装的照原样运行
        var program = Path.Combine(home, @"node_modules\@volcengine\ark-cli\node_modules\@volcengine\ark-cli-win32-x64\bin\arkcli-windows-amd64.exe");
        Directory.CreateDirectory(Path.GetDirectoryName(program)!);
        File.WriteAllText(program, "");
        Assert.Equal(program, ArkProvider.Program(shim));
    }

    static ProviderSnapshot Moonshot(string available, string voucher, string cash, string region = "china") =>
        KeyProviders.ReadMoonshot(J($$$"""{"code":0,"data":{"available_balance":{{{available}}},"voucher_balance":{{{voucher}}},"cash_balance":{{{cash}}}},"scode":"0x0","status":true}"""), region, now);

    [Fact] public void MoonshotBalance()
    {
        // 返回里没有币种，按站点定。
        foreach (var (region, sign, currency) in new[] { ("china", "¥", "CNY"), ("international", "$", "USD") })
        {
            var s = Moonshot("49.58894", "46.58893", "3.00001", region);
            Eq(region, s.Balances[0].Value.Text + s.Balances[0].Detail!.Text, $"{sign}49.59现金 {sign}3.00 · 代金券 {sign}46.59");
            Eq("记账", (string.Join(",", Amounts(s)), s.Notes.Count), ($"{currency}:total:49.58894", 0));
        }
        // 现金是负数表示欠费，这时可用余额等于代金券；欠费不能算进余额走势。
        var covered = Moonshot("10", "10", "-1234.5");
        Eq("欠费", covered.Balances[0].Value.Text + covered.Balances[0].Detail!.Text, "¥10.00现金 -¥1,234.50 · 代金券 ¥10.00");
        Eq("欠费记账", (string.Join(",", Amounts(covered)), covered.Notes.Count), ("CNY:total:10", 0));
        Eq("用完", Moonshot("0", "0", "-3").Notes.Select(n => n.Key), new[] { "provider.moonshot.unavailable" });
        // 状态码 200 也可能是业务错误，不能当成没有余额。
        Throws("业务错误", () => KeyProviders.ReadMoonshot(J("""{"code":5,"data":null,"scode":"0x5","status":false}"""), "china", now), I18n.t("provider.minimax.statusCode", ("code", 5)));
    }

    static ProviderSnapshot Factory(string standard, string core, string extra = "") => KeyProviders.ReadFactory(J($$$"""{"usesTokenRateLimitsBilling":true,"hasActiveSubscription":true,"limits":{"standard":{{{standard}}},"core":{{{core}}}}{{{extra}}}}"""), now);

    /// 字段按官方接口定义写：https://docs.factory.com/openapi.json 的 GetBillingTokenLimits200ResponseBody
    [Fact] public void FactoryPools()
    {
        const string idle = """{"usedPercent":0,"windowEnd":null,"secondsRemaining":null}""", unlimited = """{"usedPercent":0,"windowEnd":null,"secondsRemaining":null,"unlimited":true}""";
        var s = Factory("""{"fiveHour":{"usedPercent":100,"windowEnd":"2027-01-15T10:00:00.000Z"},"weekly":{"usedPercent":40,"windowEnd":"2027-01-20T00:00:00.000Z"},"monthly":{"usedPercent":12,"windowEnd":"2027-02-01T00:00:00.000Z"}}""",
            $$$"""{"fiveHour":{{{idle}}},"weekly":{{{idle}}},"monthly":{"usedPercent":3,"windowEnd":"2027-02-01T00:00:00.000Z"}}""", ""","extraUsageBalanceCents":1234""");
        Eq("窗口", s.Windows.Select(w => $"{w.Id} {w.Label.Text} {w.UsedPercent}"), new[] { "standard-5h 标准模型 5 小时 100", "standard-weekly 标准模型 每周 40", "standard-monthly 标准模型 每月 12", "core-5h Droid Core 5 小时 0", "core-weekly Droid Core 每周 0", "core-monthly Droid Core 每月 3" });
        Eq("还没开始的没有重置时间", (s.Windows[0].ResetsAt, s.Windows[3].ResetsAt), (now.AddHours(2), (DateTimeOffset?)null));
        Eq("接上提醒", s.Windows.Select(w => w.IsFiveHour ? "5h" : w.IsWeekly ? "week" : ""), new[] { "5h", "week", "", "5h", "week", "" });
        Eq("两个池", QuotaLayout.Build(s.Windows).Pairs.Select(p => p.Name!.Text), new[] { "标准模型", "Droid Core" });
        Eq("额外用量", (string.Join(",", Values(s)), string.Join(",", Amounts(s))), ("$12.34", "USD:topped_up:12.34"));

        // 不限量的窗口接口也写 0%，不能画成满额。
        s = Factory($$$"""{"fiveHour":{{{unlimited}}},"weekly":{{{unlimited}}},"monthly":{{{unlimited}}}}""", $$$"""{"fiveHour":{{{idle}}},"weekly":{{{idle}}},"monthly":{{{unlimited}}}}""");
        Eq("只画有限的", s.Windows.Select(w => w.Id), new[] { "core-5h", "core-weekly" });
        Eq("不限量", s.Balances.Select(b => $"{b.Label} {b.Value}"), new[] { "标准模型 5 小时 不限", "标准模型 每周 不限", "标准模型 每月 不限", "Droid Core 每月 不限" });
        foreach (var (subscribed, key) in new[] { ("false", "provider.factory.noPlan"), ("true", "provider.factory.noLimits") })
            Throws(key, () => KeyProviders.ReadFactory(J($$"""{"hasActiveSubscription":{{subscribed}}}"""), now), I18n.t(key));
    }

    const string stepMonthly = """{"type":"subscription","total":"1600000000","remaining":"983000000","used_percent":38.5625,"resets_at_ms":null,"expires_at_ms":1769875200000}""";
    static (ProviderSnapshot Snapshot, string Account) StepFun(string buckets, string windows = "[]", string state = "known", string allowed = """true,"reason":null""", long ends = 1769875200000) => KeyProviders.ReadStepFun(J($$$"""
        {"schema_version":1,"account":{"id":"123456789012345678"},"plan":{"state":"known","family":"token","name":"Token-Plus-月付-官方原价","subscription":{"id":"123456","expires_at_ms":{{{ends}}}}},
         "quota":{"state":"{{{state}}}","allowed":{{{allowed}}},"windows":{{{windows}}},"credit_buckets":[{{{buckets}}}]}}
        """), now);

    /// 样例取自官方文档：https://platform.stepfun.com/docs/zh/step-plan/usage.md
    [Fact] public void StepFunBuckets()
    {
        var (s, account) = StepFun(stepMonthly);
        Eq("账号和套餐", (account, s.Plan, s.Notes.Count), ("123456789012345678", "Token-Plus", 0));
        // 到期时间不能当成重置时间；存进缓存再读回来，到期时间还在。
        var w = System.Text.Json.JsonSerializer.Deserialize<ProviderSnapshot>(System.Text.Json.JsonSerializer.Serialize(s))!.Windows[0];
        Eq("到期", (w.UsedPercent, w.ResetsAt, w.ExpiresAt), (38.5625, (DateTimeOffset?)null, DateTimeOffset.FromUnixTimeSeconds(1_769_875_200)));
        Eq("余量", s.Balances[0].Value.Text + s.Balances[0].Detail!.Text, "983M共 1,600M Credit · 2026-02-01 00:00（北京时间）到期");

        // 每个桶单独显示，先到期的在前；同类的名称不能重复。年付的订阅另写到期时间。
        string Pack(string remaining, string percent, long expires) => $$"""{"type":"addon","total":"400000000","remaining":"{{remaining}}","used_percent":{{percent}},"resets_at_ms":null,"expires_at_ms":{{expires}}}""";
        s = StepFun(string.Join(",", Pack("400000000", "0", 1771000000000), stepMonthly, Pack("500000", "99.875", 1769000000000)), ends: 1798732800000).Snapshot;
        Eq("分开", s.Windows.Select(x => $"{x.Id} {x.Label} {x.UsedPercent}"), new[] { "addon 其他额度 addon 99.875", "subscription 套餐额度 38.5625", "addon-2 其他额度 addon 2 0" });
        Eq("各自的余量", Values(s), new[] { "0.5M", "983M", "400M" });
        Eq("订阅到期", s.Notes.Select(n => n.Text), new[] { "订阅 2027-01-01 00:00（北京时间）到期，套餐额度在这之前按月发放" });

        // 读不到额度的几种情况都是错误；还有额度但不让调用、读不懂的时间窗口要写出来。
        Throws("没有套餐", () => StepFun(""), I18n.t("provider.stepfun.noPlan"));
        Throws("状态不明", () => StepFun(stepMonthly, state: "unknown"), I18n.t("provider.stepfun.unknownState", ("state", "unknown")));
        Throws("旧套餐", () => StepFun("", windows: """[{"any":1}]"""), I18n.t("provider.stepfun.windowsUnsupported"));
        Eq("备注", StepFun(stepMonthly, """[{"any":1}]""", allowed: "false,\"reason\":\"risk_control\"").Snapshot.Notes.Select(n => n.Key), new[] { "provider.stepfun.blocked", "provider.stepfun.windowsUnsupported" });
    }

    /// 到期作废的点数不是周期额度：首月、加油包到期后序号前移、跨月，都不能留下历史，详情页也不留空的趋势卡片。
    [Fact] public void ExpiringCreditsLeaveNoHistory()
    {
        using var history = new QuotaHistory(Path.Combine(Temp(), "history.sqlite"));
        var start = DateTimeOffset.FromUnixTimeSeconds(1_767_196_800);
        string Bucket(string type, double percent, double days, string resets = "null") => $$"""{"type":"{{type}}","total":"1000","remaining":"500","used_percent":{{percent}},"resets_at_ms":{{resets}},"expires_at_ms":{{start.AddDays(days).ToUnixTimeMilliseconds()}}}""";
        ProviderSnapshot See(double day, params string[] buckets)
        {
            var s = StepFun(string.Join(",", buckets)).Snapshot;
            history.Record("s", "stepfun", s, start.AddDays(day));
            return s;
        }
        List<QuotaWindow> Drawn(ProviderSnapshot s, double day)
        {
            var (cycles, brief) = history.Overview("s", s.Windows, start.AddDays(day));
            Eq("消耗记录", cycles.Count + brief.Count, s.Windows.Count(w => w.IsRecorded));
            QuotaDetails details = new() { Days = QuotaTrend.DayStarts(start.AddDays(day), TimeZoneInfo.Utc) };
            details.Fill(history.Load("s", start.AddDays(day)), start.AddDays(day), TimeZoneInfo.Utc, null);
            return details.TrendWindows(s.Windows, "stepfun");
        }
        See(0, Bucket("subscription", 0, 31), Bucket("addon", 100, 3), Bucket("addon", 0, 10));
        See(1.5, Bucket("subscription", 2, 31), Bucket("addon", 100, 3), Bucket("addon", 17, 10));
        See(3.5, Bucket("subscription", 85, 31), Bucket("addon", 17, 10)); // 先到期的没了，另一个的序号前移
        var s = See(32, Bucket("subscription", 17, 59));
        Assert.Empty(Drawn(s, 32));
        // 同步到别的电脑上，窗口没有到期时间。
        Assert.Empty(new QuotaDetails { Days = [] }.TrendWindows(SyncState.Snapshot.From(s).Local.Windows, "stepfun"));
        // 给了重置时间的，照常当周期额度。
        Eq("会重置的", Drawn(See(33, Bucket("subscription", 17, 59, "1772380800000")), 33).Select(w => w.Id), new[] { "subscription" });
    }

    static byte[] Frame(string body) => System.Text.Encoding.UTF8.GetBytes($"Content-Length: {System.Text.Encoding.UTF8.GetByteCount(body)}\r\n\r\n{body}");
    // 启动后它会先推一条带用户名的登录通知，中间夹着非 ASCII 的文字：长度按字节算。
    static readonly byte[] hello = [.. Frame("""{"jsonrpc":"2.0","method":"account.authChanged","params":{"name":"章鱼猫"}}"""), .. Frame("""{"jsonrpc":"2.0","id":1,"result":{"ok":true,"protocolVersion":4,"version":"1.0.130-12"}}""")];
    static readonly byte[] identity = Frame("""{"jsonrpc":"2.0","id":3,"result":{"authInfo":{"type":"user","host":"https://github.com","login":"OctoCat"}}}""");
    static byte[] CopilotSays(string body) => [.. hello, .. Frame($$$"""{"jsonrpc":"2.0","id":2,"{{{body}}}}""")]; // `body` 省掉开头的引号
    static byte[] Meters(string meters, string details = "") => CopilotSays($$""""result":{"quotaSnapshots":{"premium_interactions":{"remainingPercentage":0} },"meters":[{{meters}}]{{details}} }"""");

    /// 字段按官方 SDK 的类型定义写：https://github.com/microsoft/copilot-sdk 的 nodejs/src/generated/rpc.ts、session-events.ts
    [Fact] public void CopilotWindows()
    {
        var output = Meters("""
            {"id":"premium_interactions","percentRemaining":25.5,"resetsAt":"2027-01-15T10:00:00Z","unlimited":false,"windowDuration":"PT5H","windowDisplayName":"5-hour"},
            {"id":"premium_interactions","percentRemaining":80,"resetsAt":"2027-01-20T00:00:00Z","unlimited":false,"windowDuration":"P1W"},
            {"id":"premium_interactions","percentRemaining":0,"resetsAt":"2027-02-01T00:00:00Z","unlimited":false,"windowDuration":"P1M","windowDisplayName":"Monthly"},
            {"id":"chat","percentRemaining":null,"unlimited":true,"windowDuration":"P1M"},
            {"id":"completions","percentRemaining":null,"unlimited":false}
            """, ""","details":{"provider":"copilot","snapshots":{"premium_interactions":{"entitlementRequests":1500,"usedRequests":1512.5,"overage":12.5,"tokenBasedBilling":true}}}""");
        var (s, account) = CopilotProvider.Read([.. output, .. identity], now);
        Eq("账号", account, "https://github.com/octocat");
        Eq("窗口", s.Windows.Select(w => $"{w.Id} {w.Label} {w.UsedPercent} {(w.IsFiveHour ? "5h" : w.IsWeekly ? "week" : "")}"), new[] { "premium_interactions-PT5H AI Credits 5 小时 74.5 5h", "premium_interactions-P1W AI Credits 每周 20 week", "premium_interactions-P1M AI Credits 每月 100 " });
        Eq("从 2 月 1 日往前推一个月", s.Windows[2].DurationSeconds, 31 * 86400.0);
        // 不限量和不知道的都不画环。
        Eq("其余", s.Balances.Select(b => $"{b.Label}：{b.Value}"), new[] { "AI Credits 已用：1,512.5 / 1,500", "聊天 每月：不限", "代码补全 额度：剩余未知" });
        Eq("超出", s.Balances[0].Detail!.Text, "另有超出套餐的用量 12.5");
    }

    [Theory, InlineData("P1M", 720.0), InlineData("P1W", 168.0), InlineData("PT5H", 5.0), InlineData("P1DT12H", 36.0), InlineData("PT30M", 0.5), InlineData("weekly", null)]
    public void CopilotDurations(string text, double? hours) => Assert.Equal(hours * 3600, CopilotProvider.Seconds(text, null));

    /// 空的 meters 是不知道，没有 meters 是 CLI 太旧，都不能当成用完了；也不能退回已弃用的 quotaSnapshots。
    [Fact] public void CopilotFailures()
    {
        static (string?, SyncFailure) Of(ProviderException e) => (e.Msg.Key, e.Failure);
        (string?, SyncFailure) Read(byte[] output) => Of(Assert.Throws<ProviderException>(() => CopilotProvider.Read(output, now)));
        var outdated = ((string?)"provider.copilot.outdated", SyncFailure.Setup);
        Eq("不知道", Read(Meters("")), ("provider.copilot.noReading", SyncFailure.Other));
        Eq("旧版", Read(CopilotSays(""""result":{"quotaSnapshots":{"premium_interactions":{"remainingPercentage":40}}}"""")), outdated);
        Eq("没有这个方法", Read(CopilotSays(""""error":{"code":-32601,"message":"Unhandled method account.getQuota"}"""")), outdated);
        // 没登录的回答是 Copilot CLI 1.0.130-12 实际返回的。
        Eq("没登录", Read(CopilotSays(""""error":{"code":-32603,"message":"Request account.getQuota failed with message: Not authenticated. Please authenticate first."}"""")), ("provider.copilot.signedOut", SyncFailure.Auth));
        // 没回答就退出：标准输出里有用户名，不能写进错误。
        foreach (var stderr in new[] { "error: unknown option '--headless'", "Error: unknown flag: --headless" }) Eq(stderr, Of(CopilotProvider.Stopped(1, hello, stderr)), outdated);
        // VS Code 自带的 copilot.exe 在没装 CLI 时的真实输出。
        Eq("转发程序", Of(CopilotProvider.Stopped(1, [], "GitHub Copilot CLI was not found. Run copilot in a terminal to install it, or see https://docs.github.com/")), ("provider.copilot.notFound", SyncFailure.Setup));
        Eq("原因", CopilotProvider.Stopped(1, hello, "socket closed\n").Msg.Text, I18n.t("error.vendorReply", ("provider", "Copilot CLI"), ("reason", "socket closed")));
        Eq("没写原因", CopilotProvider.Stopped(1, hello, "").Msg.Text, I18n.t("error.vendorReply", ("provider", "Copilot CLI"), ("reason", "exit 1")));
    }

    /// 旧版的“登录的是谁”可能带着令牌：看到 meters 才能问。CLI 反过来发的请求编号可能重复，不算回答。
    [Fact] public void CopilotAsksWhoOnlyAfterSeeingMeters()
    {
        var progress = CopilotProvider.Questions.Progress;
        var full = Meters("""{"id":"chat","percentRemaining":1,"unlimited":false}""");
        Eq("进度", new[] { progress(0, full[..^1]), progress(0, CopilotSays(""""method":"ui.prompt","params":{}"""")), progress(0, full), progress(0, CopilotSays(""""result":{"quotaSnapshots":{}}"""")),
            progress(0, CopilotSays(""""error":{"code":-32603,"message":"x"}"""")), progress(1, full), progress(1, [.. full, .. identity]) },
            new[] { Progress.Waiting, Progress.Waiting, Progress.Next, Progress.Finished, Progress.Finished, Progress.Waiting, Progress.Finished });
    }

    /// npm 装的入口是 node 脚本；平台包可能在它里面，也可能在它旁边。
    [Theory, InlineData(@"copilot\node_modules\@github"), InlineData(".")] public void CopilotRunsTheProgramInsideTheNpmPackage(string parent)
    {
        var home = Temp();
        var shim = Path.Combine(home, "copilot.cmd");
        Assert.Equal(shim, CopilotProvider.Program(shim));
        var program = Path.GetFullPath(Path.Combine(home, @"node_modules\@github", parent, @"copilot-win32-x64\copilot.exe"));
        Directory.CreateDirectory(Path.GetDirectoryName(program)!);
        File.WriteAllText(program, "");
        Assert.Equal(program, CopilotProvider.Program(shim));
    }

    /// 填 key 的来源都要写明 key 发往哪里。
    [Fact] public void EveryKeySourceNamesItsHost() => Eq("没写网址的", ProviderInfo.All.Where(p => p.Key is not null && p.ApiHost is null && p.Regions.Length == 0).Select(p => p.Id), Array.Empty<string>());

    /// 账号标识两个平台要一样：站点不同的 key 不是同一个账号，按量付费的 MiMo 不分站点。
    [Theory, InlineData("mimo", "singapore", null, "singapore"), InlineData("mimo", "singapore", "", ""), InlineData("ollama", null, null, "")]
    public void AccountKeys(string provider, string? region, string? site, string expected)
    {
        var context = new ProviderContext(new() { Id = "a", Provider = provider, Region = region }, "k", null, false, "");
        Assert.Equal(SyncId.Account(provider, expected, "k"), context.AccountKey("k", site));
    }
}
