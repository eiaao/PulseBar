using System.Globalization;
using System.Text.Json;

namespace PulseBar;

/// 第三批填 key 的来源。额度、说明和账号都和 macOS 版相同。
static partial class KeyProviders
{
    // MARK: Mistral

    /// 官方账单接口（beta）：Vibe Code 和 API 各一份套餐额度，可能有 5 小时、每周、每月几个窗口。
    /// 文档：https://docs.mistral.ai/api/endpoint/beta/billing 。`included` 文档还没写，取自官方开源的 mistral-vibe（vibe/app_server/_billing.py）。
    public static async Task<ProviderSnapshot> Mistral(ProviderContext c)
    {
        var reply = await HttpReply.Get("https://api.mistral.ai/v1/billing/budget", Auth(c));
        // key 有效，但没有席位，也没有查看用量的权限。
        if (reply.Status == 403) throw new ProviderException(Msg.Of("provider.mistral.forbidden"));
        using var doc = reply.Ok(KeyRejected("Mistral"));
        return Known(c, ReadMistral(doc.RootElement, DateTimeOffset.Now));
    }

    public static ProviderSnapshot ReadMistral(JsonElement root, DateTimeOffset now)
    {
        var snapshot = new ProviderSnapshot(null, now);
        // 套餐里没有的额度也写 0%，不能画成满额。旧版没有 `included`，看 `initial_budget`；后者 2027-01-15 移除。
        var budgets = new[] { ("vibe", "Vibe"), ("api", "API") }.Select(b => (Id: b.Item1, Name: b.Item2, Budget: root.Get(b.Item1 + "_budget") ?? default))
            .Where(b => b.Budget.ValueKind == JsonValueKind.Object && (b.Budget.Bool("included") ?? b.Budget.Num("initial_budget") > 0)).ToList();
        foreach (var (id, name, budget) in budgets)
        {
            void Add(string window, double used, string? reset)
            {
                var (period, seconds) = window switch { "5h" => ("fiveHour", 5 * 3600), "week" => ("weekly", 7 * 86400), "month" => ("monthly", (double?)null), _ => ("generic", null) }; // 官方写明以后会有新的名字
                // 只有一份额度时不写产品名，卡片上放不下。
                var names = string.Join(" ", new[] { budgets.Count > 1 ? name : null, period == "generic" ? window : null }.OfType<string>());
                snapshot.Windows.Add(new($"{id}-{window}", names.Length == 0 ? Msg.Of("window." + period) : Msg.Of("window.scoped." + period, ("name", names)), used, Parse.Iso(reset), seconds));
            }
            var windows = budget.Items("windows").ToList();
            // 旧版没有 `windows`，只有外层按月的一份。
            if (windows.Count == 0) Add("month", budget.Number("usage_percentage"), budget.Str("reset_at"));
            foreach (var w in windows) Add(w.Need("name"), w.Number("usage_percentage"), w.Str("resets_at"));
        }
        return snapshot.Windows.Count > 0 ? snapshot : throw new ProviderException(Msg.Of("provider.mistral.noAllowance"));
    }

    // MARK: xAI API

    /// 预付余额，用管理 key（management key）查，普通的推理 key 不行。账单只能按团队查，所以先问 key 属于哪个团队。
    /// 文档：https://docs.x.ai/developers/rest-api-reference/management/billing 、 /management/auth
    public static async Task<ProviderSnapshot> XAI(ProviderContext c)
    {
        async Task<JsonDocument> Get(string path) => (await HttpReply.Get("https://management-api.x.ai/" + path, Auth(c))).Ok(Msg.Of("provider.xai.keyRejected"));
        using var key = await Get("auth/management-keys/validation");
        var team = ReadXAITeam(key.RootElement);
        var replies = await Task.WhenAll(Get($"v1/billing/teams/{team}/prepaid/balance"), Get($"v1/billing/teams/{team}/postpaid/invoice/preview"));
        using var balance = replies[0];
        using var invoice = replies[1];
        return ReadXAI(balance.RootElement, invoice.RootElement, DateTimeOffset.Now) with { AccountKey = c.AccountKey(team) };
    }

    public static string ReadXAITeam(JsonElement root) => root.Need("scope") == "SCOPE_TEAM" ? Guid.Parse(root.Need("scopeId")).ToString() : throw new ProviderException(Msg.Of("provider.xai.organizationKey"));

    /// 单位是美分。符号是反的：充值为负，花费为正，`-1000` 是还剩 $10。
    /// 花费月底才从 `total` 里扣，月中要减掉这个月已经花的。
    public static ProviderSnapshot ReadXAI(JsonElement balance, JsonElement invoice, DateTimeOffset now)
    {
        var core = invoice.Part("coreInvoice");
        var (booked, used) = (-balance.Part("total").AmountValue("val"), -core.Part("prepaidCreditsUsed").AmountValue("val"));
        // 预付余额之外、月底另外付的。
        var owed = core.AmountValue("amountAfterVat");
        static string Cents(decimal value) => Usd(value / 100);
        var snapshot = new ProviderSnapshot(null, now)
        {
            Balances = [new(Msg.Of("provider.xai.prepaid"), Cents(booked - used), Msg.Of("provider.xai.booked", ("booked", Cents(booked)), ("used", Cents(used))))],
            Amounts = [new("USD", "topped_up", (double)((booked - used) / 100))],
            QuotaBalances = [new("topped_up", "USD", (booked - used) / 100)],
        };
        if (owed > 0) snapshot.Balances.Add(new(Msg.Of("provider.xai.invoice"), Cents(owed), Msg.Of("provider.xai.invoiceDetail")));
        return snapshot;
    }

    // MARK: Sakana AI

    /// 短时段和每周两个额度，另有按量付费余额。
    /// 接口没写进公开文档，格式取自官方开源的 SakanaCode：https://github.com/SakanaAI/SakanaCode 的 core/src/providers.rs
    public static async Task<ProviderSnapshot> Sakana(ProviderContext c)
    {
        using var doc = (await HttpReply.Get("https://api.sakana.ai/v1/usage", Auth(c))).Ok(KeyRejected("Sakana AI"));
        return Known(c, ReadSakana(doc.RootElement, DateTimeOffset.Now));
    }

    public static ProviderSnapshot ReadSakana(JsonElement root, DateTimeOffset now)
    {
        // 没有订阅的账号也会带着窗口的数据，不能当成额度。
        var subscribed = root.Str("billing_mode") switch
        {
            "subscription" or "subscription_then_payasyougo" => true, "payasyougo" => false,
            null => throw new ProviderException(Msg.Of("provider.sakana.noQuota")), var mode => throw new ProviderException(Msg.Of("provider.sakana.otherBilling", ("mode", mode))),
        };
        var snapshot = new ProviderSnapshot(null, now);
        void Add(string id, string field, double? seconds)
        {
            // 这个周期还没用过时没有重置时间。
            if (subscribed && root.Get(field) is { } limit) snapshot.Windows.Add(new(id, QuotaWindow.LabelFor(seconds), limit.Number("usage_percent"), Parse.Iso(limit.Str("reset_at")), seconds));
        }
        Add("window", "window_usage", root.Num("window_seconds"));
        Add("weekly", "weekly_usage", 7 * 86400);
        if (root.Get("pay_as_you_go") is { } wallet)
        {
            var dollars = wallet.AmountValue("available_amount_micro_usd") / 1_000_000;
            snapshot.Balances.Add(new(Msg.Of("provider.sakana.payg"), Usd((decimal)dollars), null));
            snapshot.Amounts.Add(new("USD", "topped_up", (double)dollars));
            snapshot.QuotaBalances.Add(new("topped_up", "USD", dollars));
        }
        return snapshot.Windows.Count + snapshot.Balances.Count > 0 ? snapshot : throw new ProviderException(Msg.Of("provider.sakana.noQuota"));
    }

    // MARK: Command Code

    /// 5 小时、每周两个窗口，每月套餐 Credits，另购和赠送的 Credits。
    /// 接口没写进公开文档，格式取自官方 npm 包 command-code 1.100.3；规则见 https://commandcode.ai/docs/resources/usage-limits
    public static async Task<ProviderSnapshot> CommandCode(ProviderContext c)
    {
        async Task<JsonDocument> Get(string path) => (await HttpReply.Get("https://api.commandcode.ai/v1/" + path, Auth(c))).Ok(KeyRejected("Command Code"));
        // 团队账号要带上组织编号，否则查到的是个人的。官方客户端也是先问这个。
        using var identity = await Get("whoami");
        var query = identity.RootElement.Get("org") is { } org ? "?orgId=" + Uri.EscapeDataString(org.Need("id")) : "";
        var replies = await Task.WhenAll(Get("billing/credits" + query), Get("billing/subscriptions" + query));
        using var credits = replies[0];
        using var subscription = replies[1];
        return Known(c, ReadCommandCode(credits.RootElement, subscription.RootElement, DateTimeOffset.Now));
    }

    public static ProviderSnapshot ReadCommandCode(JsonElement usage, JsonElement subscription, DateTimeOffset now)
    {
        var (credits, plan) = (usage.Part("credits"), subscription.Get("data"));
        var snapshot = new ProviderSnapshot(null, now);
        // 没有订阅、只按量付费时 `limited` 是 false。
        if (usage.Get("windowLimits") is { } limits && limits.Bool("limited") != false)
            foreach (var (id, field, seconds) in new[] { ("5h", "fiveHour", 5 * 3600), ("weekly", "weekly", 7 * 86400) })
                if (limits.Get(field) is { } window && window.Number("cap") is > 0 and var cap)
                    snapshot.Windows.Add(new(id, Msg.Of("window." + field), window.Number("used") / cap * 100, Parse.Millis(window.Num("resetAt")), seconds));
        // 每月套餐里剩下的，不是用掉的。每月给多少只有第三方样例里有，没有就不画环。
        var left = credits.AmountValue("monthlyCredits");
        if (credits.DecimalValue("monthlyCreditsGranted") is > 0 and var granted)
            snapshot.Windows.Add(new("monthly", Msg.Of("window.monthly"), (double)((1 - left / granted) * 100), Parse.Iso(plan?.Str("currentPeriodEnd")), null));
        // 套餐里的不能写成美元：1 Credit 折成多少用量，随模型变化。另购和赠送的，官方客户端的 `/usage` 写成美元。
        if (plan is not null)
        {
            snapshot.Balances.Add(new(Msg.Of("provider.commandcode.monthly"), Parse.Credits((double)left) + " Credits", null));
            snapshot.QuotaBalances.Add(new("included", "credits", left, Parse.Iso(plan?.Str("currentPeriodEnd"))));
        }
        var (purchased, free) = (credits.DecimalValue("purchasedCredits") ?? 0, credits.DecimalValue("freeCredits") ?? 0);
        if (credits.Get("purchasedCredits") != null) snapshot.QuotaBalances.Add(new("topped_up", "USD", purchased));
        if (credits.Get("freeCredits") != null) snapshot.QuotaBalances.Add(new("granted", "USD", free));
        snapshot.Balances.Add(new(Msg.Of("provider.commandcode.purchased"), Usd((decimal)purchased), null));
        if (free > 0) snapshot.Balances.Add(new(Msg.Of("provider.commandcode.free"), Usd((decimal)free), null));
        snapshot.Amounts.AddRange([new("USD", "topped_up", (double)purchased), new("USD", "granted", (double)free)]);
        return snapshot;
    }

    // MARK: 花费：OpenAI API、Claude API

    /// 按 UTC 算的本月 1 日零点。
    public static DateTimeOffset MonthStart(DateTimeOffset now) => new(now.UtcDateTime.Year, now.UtcDateTime.Month, 1, 0, 0, 0, TimeSpan.Zero);

    /// 写明年月，不写“本月”：结果会留到下次查成功，也会传给别的电脑，过了月底还是对的。`month` 取发请求的时刻。
    static Balance Spent(double dollars, DateTimeOffset month) =>
        new(Msg.Of("provider.spending.month", ("year", month.UtcDateTime.Year), ("month", month.UtcDateTime.Month)), Usd((decimal)dollars), Msg.Of("provider.spending.utcMonth"));

    /// 整个组织本月的花费，按天返回，可能分几页。官方接口没有余额，也没有上限。
    /// 文档：https://developers.openai.com/api/reference/resources/admin/subresources/organization/subresources/usage/methods/costs/index.md
    public static async Task<ProviderSnapshot> OpenAIApi(ProviderContext c)
    {
        var now = DateTimeOffset.Now;
        var total = 0.0;
        string? page = null;
        do
        {
            using var doc = (await HttpReply.Get($"https://api.openai.com/v1/organization/costs?start_time={MonthStart(now).ToUnixTimeSeconds()}&bucket_width=1d&limit=31" + (page is null ? "" : "&page=" + Uri.EscapeDataString(page)), Auth(c)))
                .Ok(Msg.Of("provider.spending.keyRejected", ("provider", "OpenAI")));
            (var dollars, page) = ReadOpenAICosts(doc.RootElement);
            total += dollars;
        } while (page is not null);
        return Known(c, new(null, DateTimeOffset.Now) { Balances = [Spent(total, now)] });
    }

    /// 单位是美元，不是美分。最后一页的 `next_page` 是 null。
    public static (double Dollars, string? Next) ReadOpenAICosts(JsonElement root) =>
        (root.Part("data").EnumerateArray().SelectMany(day => day.Part("results").EnumerateArray()).Sum(row => row.Part("amount").Number("value")), root.Str("next_page"));

    /// 整个组织本月的花费。不写结束时间就是到现在；不分组、不分天，返回一行合计。
    /// 文档：https://platform.claude.com/docs/en/api/beta/organization/analytics/cost/list.md 、https://platform.claude.com/docs/en/manage-claude/usage-cost-analytics-api.md
    public static async Task<ProviderSnapshot> ClaudeApi(ProviderContext c)
    {
        var now = DateTimeOffset.Now;
        using var doc = (await HttpReply.Get(ClaudeCostUrl(now),
            ("x-api-key", Key(c)), ("anthropic-version", "2023-06-01"), ("anthropic-beta", "analytics-usage-cost-2026-08-24"))) // 文档写明测试期间必须带
            .Ok(Msg.Of("provider.spending.keyRejected", ("provider", "Claude")));
        return Known(c, ReadClaudeCost(doc.RootElement, now));
    }

    /// 日期写明用公历，不跟随系统区域：泰国、沙特、伊朗的默认历法年份不同。
    public static string ClaudeCostUrl(DateTimeOffset now) => "https://api.anthropic.com/v1/organizations/analytics/cost?starting_at=" + MonthStart(now).ToString("yyyy-MM-dd", CultureInfo.InvariantCulture) + "T00:00:00Z";

    public static ProviderSnapshot ReadClaudeCost(JsonElement root, DateTimeOffset month)
    {
        // 官方还没更新到本月，不是没花钱。
        if (root.Str("data_refreshed_at") is null) throw new ProviderException(Msg.Of("provider.claudeapi.notReady"));
        // 单位是美分，带小数的字符串：`"41280.000000"` 是 $412.80。
        var cents = root.Part("data").EnumerateArray().Sum(row => row.Part("cost").Number("amount"));
        return new(null, DateTimeOffset.Now) { Balances = [Spent(cents / 100, month)], Notes = [Msg.Of("provider.claudeapi.delay")] };
    }
}
