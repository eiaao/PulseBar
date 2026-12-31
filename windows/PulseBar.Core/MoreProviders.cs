using System.Diagnostics;
using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace PulseBar;

/// 额度、说明和账号都和 macOS 版相同。
static partial class KeyProviders
{
    static Msg KeyRejected(string provider) => Msg.Of("provider.keyRejected", ("provider", provider));
    internal static double Number(this JsonElement e, string field) => e.Num(field) ?? throw new FormatException(field);
    /// 金额和积分从 JSON 数值或十进制字符串直接读，不经过 double 或界面格式。
    internal static decimal? DecimalValue(this JsonElement e, string field) => e.Get(field) switch
    {
        null => null,
        { ValueKind: JsonValueKind.Number } v when v.TryGetDecimal(out var d) => d,
        { ValueKind: JsonValueKind.String } v when decimal.TryParse(v.GetString(), NumberStyles.Float, CultureInfo.InvariantCulture, out var d) => d,
        _ => throw new FormatException(field),
    };
    internal static decimal AmountValue(this JsonElement e, string field) => e.DecimalValue(field) ?? throw new FormatException(field);
    static JsonElement Part(this JsonElement e, string field) => e.Get(field) ?? throw new FormatException(field);
    static string Usd(decimal value) => Parse.Money(value, "USD");
    /// `medium` 写成 `Medium`。
    internal static string? PlanName(string? code) => code is null ? null : CultureInfo.InvariantCulture.TextInfo.ToTitleCase(code.ToLowerInvariant());

    // MARK: Kimi 开放平台

    /// 按量付费的余额，和 Kimi Code 套餐是两种 key。
    /// 文档：https://platform.kimi.com/docs/api/balance 、https://platform.kimi.ai/docs/api/balance
    public static async Task<ProviderSnapshot> Moonshot(ProviderContext c)
    {
        var site = c.Source.Site!;
        using var doc = (await HttpReply.Get($"https://{site.Host}/v1/users/me/balance", Auth(c))).Ok(Msg.Of("provider.moonshot.keyRejected"));
        return Known(c, ReadMoonshot(doc.RootElement, site.Id, DateTimeOffset.Now));
    }

    /// 返回里没有币种，按站点定。可用余额 = 现金 + 代金券；现金欠费时是负数，这时可用余额等于代金券。
    public static ProviderSnapshot ReadMoonshot(JsonElement root, string region, DateTimeOffset now)
    {
        if (root.Number("code") is var code && code != 0 || root.Get("data") is not { } data)
            throw new ProviderException(Reply("Kimi Open Platform", Msg.Of("provider.minimax.statusCode", ("code", code))));
        var currency = region == "china" ? "CNY" : "USD";
        string Amount(string field) => Parse.Money(data.AmountValue(field), currency);
        var available = data.AmountValue("available_balance");
        return new(null, now)
        {
            Balances = [new(Msg.Of("provider.mimo.available"), Amount("available_balance"), Msg.Of("provider.moonshot.cashAndVoucher", ("cash", Amount("cash_balance")), ("voucher", Amount("voucher_balance"))))],
            Notes = available > 0 ? [] : [Msg.Of("provider.moonshot.unavailable")],
            // 欠费的现金不能和代金券相加，所以只记可用余额一笔。
            Amounts = [new(currency, "total", (double)available)],
            QuotaBalances = [new("total", currency, available)],
        };
    }

    // MARK: OpenCode Go

    /// 文档：https://opencode.ai/docs/console/go/ 的 Usage 一节。
    public static async Task<ProviderSnapshot> OpenCodeGo(ProviderContext c)
    {
        var reply = await HttpReply.Get("https://opencode.ai/inference/go/v1/usage", Auth(c));
        if (reply.Status == 403) { using var refused = JsonDocument.Parse(reply.Body); throw NotCovered(refused.RootElement); }
        using var doc = reply.Ok(KeyRejected("OpenCode Go"));
        return Known(c, ReadOpenCodeGo(doc.RootElement, DateTimeOffset.Now));
    }

    public static ProviderSnapshot ReadOpenCodeGo(JsonElement root, DateTimeOffset now)
    {
        var usage = root.Part("usage");
        QuotaWindow Window(string id, string label, string meter, double? seconds) => new(id, Msg.Of(label), usage.Part(meter).Number("percent"), Parse.Iso(usage.Part(meter).Str("resetsAt")), seconds);
        return new(null, now) { Windows = [Window("5h", "window.fiveHour", "rolling", 5 * 3600), Window("weekly", "window.weekly", "weekly", 7 * 86400), Window("monthly", "window.monthly", "monthly", null)] };
    }

    /// 403：key 有效，但 Go 不管它，例如没有订阅。原因在返回的文字里。
    public static ProviderException NotCovered(JsonElement root) => new(Reply("OpenCode Go", root.Part("error").Need("message")));

    // MARK: OpenRouter

    /// 账户余额只有管理 key（management key）能读，普通 key 只能读到这个 key 自己的限额。
    /// 文档：https://openrouter.ai/docs/api/api-reference/credits/get-credits 、 /api-keys/get-current-key
    public static async Task<ProviderSnapshot> OpenRouter(ProviderContext c)
    {
        var credits = await HttpReply.Get("https://openrouter.ai/api/v1/credits", Auth(c));
        if (credits.Status == 403) // 不是管理 key
        {
            using var key = (await HttpReply.Get("https://openrouter.ai/api/v1/key", Auth(c))).Ok(KeyRejected("OpenRouter"));
            return Known(c, ReadOpenRouterKey(key.RootElement, DateTimeOffset.Now));
        }
        using var doc = credits.Ok(KeyRejected("OpenRouter"));
        return Known(c, ReadOpenRouterCredits(doc.RootElement, DateTimeOffset.Now));
    }

    public static ProviderSnapshot ReadOpenRouterCredits(JsonElement root, DateTimeOffset now)
    {
        var data = root.Part("data");
        var snapshot = new ProviderSnapshot(null, now);
        void Add(string kind, string label, string total, string used)
        {
            var (all, spent) = (data.AmountValue(total), data.AmountValue(used));
            snapshot.Balances.Add(new(Msg.Of(label), Usd(all - spent), Msg.Of("provider.openrouter.totalAndUsed", ("total", Usd(all)), ("used", Usd(spent)))));
            snapshot.Amounts.Add(new("USD", kind, (double)(all - spent)));
            snapshot.QuotaBalances.Add(new(kind, "USD", all - spent));
        }
        Add("topped_up", "provider.openrouter.balance", "total_credits", "total_usage");
        // 赠送的额度，单独一池；没有就不返回。
        if (data.Get("grant_credits") is not null && data.Get("grant_usage") is not null) Add("granted", "provider.openrouter.grants", "grant_credits", "grant_usage");
        return snapshot;
    }

    /// 限额不是余额：不写进 `Amounts`，免得当成账户余额去算每日花费。
    public static ProviderSnapshot ReadOpenRouterKey(JsonElement root, DateTimeOffset now)
    {
        var data = root.Part("data");
        var label = Msg.Of("provider.openrouter.keyLimit");
        // 没设限额时，这两项都是 null；重置周期为 null 是不重置。
        var reset = data.Str("limit_reset") switch { null => "never", "daily" => "daily", "weekly" => "weekly", "monthly" => "monthly", _ => throw new FormatException("limit_reset") };
        var balance = data.Num("limit") is { } limit && data.Num("limit_remaining") is { } left
            ? new Balance(label, Usd((decimal)left), Msg.Of("provider.openrouter.keyLimit." + reset, ("limit", Usd((decimal)limit))))
            : new Balance(label, Msg.Of("provider.openrouter.unlimited"), Msg.Of("provider.openrouter.keyUsed", ("used", Usd((decimal)data.Number("usage")))));
        return new(null, now) { Balances = [balance], Notes = [Msg.Of("provider.openrouter.keyOnly")] };
    }

    // MARK: 小米 MiMo

    /// `tp-`、`ttp-` 开头的 key 查 Token Plan 套餐额度，其余的（`sk-`）查按量付费余额，不分站点。
    /// 文档：https://mimo.mi.com/docs/en-US/api/asset/credits-get 、 /balance-get
    public static async Task<ProviderSnapshot> MiMo(ProviderContext c)
    {
        var auth = Auth(c);
        var key = c.Secret!.Trim();
        if (key.StartsWith("tp-") || key.StartsWith("ttp-"))
        {
            using var plan = (await HttpReply.Get($"https://{c.Source.Site!.Host}/v1/platform/token_plan", auth)).Ok(Rejected("Xiaomi MiMo"));
            return Known(c, ReadMiMoPlan(plan.RootElement, DateTimeOffset.Now));
        }
        using var doc = (await HttpReply.Get("https://api.xiaomimimo.com/v1/platform/balance", auth)).Ok(KeyRejected("Xiaomi MiMo"));
        return ReadMiMoBalance(doc.RootElement, DateTimeOffset.Now) with { AccountKey = c.AccountKey(key, site: "") };
    }

    public static ProviderSnapshot ReadMiMoPlan(JsonElement root, DateTimeOffset now)
    {
        // 文档写明是 UTC。
        DateTimeOffset Time(string field) => DateTimeOffset.TryParseExact(root.Part("period").Str(field), "yyyy-MM-dd HH:mm:ss", CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal, out var at) ? at : throw new FormatException(field);
        var (start, end, quota) = (Time("start_at"), Time("end_at"), root.Part("quota"));
        var (total, used) = (quota.Number("total_credits"), quota.Number("used_credits"));
        return new(PlanName(root.Need("plan_code")), now)
        {
            Windows = [new("plan", Msg.Of("window.plan"), total > 0 ? used / total * 100 : 100, end, (end - start).TotalSeconds) { Measured = total > 0 }],
            Notes = root.Bool("auto_renew") == true ? [] : [Msg.Of("provider.mimo.noAutoRenew")],
        };
    }

    public static ProviderSnapshot ReadMiMoBalance(JsonElement root, DateTimeOffset now)
    {
        var snapshot = new ProviderSnapshot(null, now);
        foreach (var info in root.Part("balance_infos").EnumerateArray())
        {
            var currency = info.Need("currency");
            decimal N(string field) => info.AmountValue(field);
            string Amount(decimal value) => Parse.Money(value, currency);
            var (cash, gift, frozen, credit) = (N("cash_balance"), N("gift_balance"), N("frozen_balance"), N("credit_available"));
            // 官方的总额加回了冻结部分，能用的要减掉它。
            var available = N("total_available") - frozen;
            snapshot.QuotaBalances.Add(new("total", currency, available));
            snapshot.Balances.Add(new(Msg.Of("provider.mimo.available"), Amount(available), Msg.Of("provider.mimo.cashAndGift", ("cash", Amount(cash)), ("gift", Amount(gift)))));
            // 授信和现金记在一起：只花授信额度也算花费。冻结不算花费，所以这里不减。
            snapshot.Amounts.AddRange([new(currency, "topped_up", (double)(cash + credit)), new(currency, "granted", (double)gift)]);
            // 可用余额还受这两项影响，不写明就和上面两笔对不上。
            if (credit > 0) snapshot.Notes.Add(Msg.Of("provider.mimo.credit", ("amount", Amount(credit))));
            if (frozen > 0) snapshot.Notes.Add(Msg.Of("provider.mimo.frozen", ("amount", Amount(frozen))));
        }
        if (root.Bool("is_available") == false) snapshot.Notes.Add(Msg.Of("provider.mimo.unavailable"));
        return snapshot;
    }

    // MARK: Ollama Cloud

    /// 新套餐给每月美元额度，旧套餐给 session 和每周的剩余比例；另有单独购买的额度。
    /// 文档：https://docs.ollama.com/api/balance 。每个用户每分钟最多 10 次，刷新间隔最短 1 分钟，不会超。
    public static async Task<ProviderSnapshot> Ollama(ProviderContext c)
    {
        var reply = await HttpReply.Get("https://ollama.com/api/balance", Auth(c));
        if (reply.Status == 403) throw new ProviderException(Msg.Of("provider.ollama.suspended"));
        using var doc = reply.Ok(KeyRejected("Ollama Cloud"));
        return Known(c, ReadOllama(doc.RootElement, DateTimeOffset.Now));
    }

    public static ProviderSnapshot ReadOllama(JsonElement root, DateTimeOffset now)
    {
        var (included, purchased) = (root.Part("included"), root.Part("purchased").AmountValue("balance_usd"));
        var snapshot = new ProviderSnapshot(null, now) { Amounts = [new("USD", "topped_up", (double)purchased)] };
        if (included.Get("session") is { } session)
        {
            // 接口文档没写长度；官方定价页对旧套餐写的是：session 每 5 小时重置，每周额度每 7 天重置。
            var weekly = included.Part("weekly");
            snapshot.Windows.AddRange([new("5h", Msg.Of("window.fiveHour"), 100 - session.Number("remaining_percent"), Parse.Iso(session.Str("resets_at")), 5 * 3600),
                new("weekly", Msg.Of("window.weekly"), 100 - weekly.Number("remaining_percent"), Parse.Iso(weekly.Str("resets_at")), 7 * 86400)]);
        }
        else if (included.AmountValue("allowance_usd") is > 0 and var allowance) // 没有套餐额度的账号，额度是 0，不画环
        {
            var (left, period) = (included.AmountValue("balance_usd"), included.Part("period"));
            DateTimeOffset? from = Parse.Iso(period.Str("from")), until = Parse.Iso(period.Str("until"));
            snapshot.Windows.Add(new("monthly", Msg.Of("window.monthly"), (double)((1 - left / allowance) * 100), until, (until - from)?.TotalSeconds));
            snapshot.QuotaBalances.Add(new("included", "USD", left, until));
            snapshot.Balances.Add(new(Msg.Of("provider.ollama.included"), Usd(left), Msg.Of("provider.ollama.allowance", ("amount", Usd(allowance)))));
        }
        snapshot.QuotaBalances.Add(new("topped_up", "USD", purchased));
        snapshot.Balances.Add(new(Msg.Of("provider.ollama.purchased"), Usd(purchased), null));
        return snapshot;
    }

    // MARK: Factory Droid

    /// 标准模型和 Droid Core 两组额度，各有 5 小时、7 天、30 天三个窗口。
    /// 文档：https://docs.factory.com/api-reference/organization.md 的 `GET /api/billing/limits`；窗口规则见 https://docs.factory.com/pricing/individuals.md
    public static async Task<ProviderSnapshot> Factory(ProviderContext c)
    {
        using var doc = (await HttpReply.Get("https://api.factory.ai/api/billing/limits", Auth(c))).Ok(KeyRejected("Factory Droid"));
        return Known(c, ReadFactory(doc.RootElement, DateTimeOffset.Now));
    }

    public static ProviderSnapshot ReadFactory(JsonElement root, DateTimeOffset now)
    {
        var subscribed = root.Bool("hasActiveSubscription") ?? throw new FormatException("hasActiveSubscription");
        if (root.Get("limits") is not { } limits) throw new ProviderException(Msg.Of(subscribed ? "provider.factory.noLimits" : "provider.factory.noPlan"));
        var snapshot = new ProviderSnapshot(null, now);
        foreach (var (id, name) in new[] { ("standard", Msg.Of("provider.factory.standardPool")), ("core", Msg.Quoted("Droid Core")) })
            foreach (var (period, field, seconds) in new[] { ("5h", "fiveHour", 5 * 3600), ("weekly", "weekly", 7 * 86400), ("monthly", "monthly", 30 * 86400) })
            {
                var (window, label) = (limits.Part(id).Part(field), QuotaWindow.LabelFor(seconds, name));
                // 不限量的窗口也写 0%，不能画成满额。窗口从第一次使用才开始算，没开始时没有结束时间。
                if (window.Bool("unlimited") == true) snapshot.Balances.Add(new(label, Msg.Of("provider.codex.creditsUnlimited"), null));
                else snapshot.Windows.Add(new($"{id}-{period}", label, window.Number("usedPercent"), Parse.Iso(window.Str("windowEnd")), seconds));
            }
        // 只有组织的管理员能看到。
        if (root.DecimalValue("extraUsageBalanceCents") is { } cents)
        {
            snapshot.Balances.Add(new(Msg.Of("provider.factory.extraUsage"), Usd((decimal)cents / 100), null));
            snapshot.Amounts.Add(new("USD", "topped_up", (double)(cents / 100)));
            snapshot.QuotaBalances.Add(new("topped_up", "USD", cents / 100));
        }
        return snapshot;
    }

    // MARK: 阶跃 Step Plan

    /// 按月发放的套餐额度和另购的加油包各是一个额度桶，用完或到期就没有了，不会重置。只有国内地址。
    /// 文档：https://platform.stepfun.com/docs/zh/step-plan/usage.md
    public static async Task<ProviderSnapshot> StepFun(ProviderContext c)
    {
        using var doc = (await HttpReply.Get("https://api.stepfun.com/step_plan/v1/usage", Auth(c))).Ok(KeyRejected("StepFun"));
        var (snapshot, account) = ReadStepFun(doc.RootElement, DateTimeOffset.Now);
        return snapshot with { AccountKey = c.AccountKey(account) };
    }

    public static (ProviderSnapshot Snapshot, string Account) ReadStepFun(JsonElement root, DateTimeOffset now)
    {
        var (account, plan, quota) = (root.Part("account").Need("id"), root.Part("plan"), root.Part("quota"));
        if (quota.Need("state") is var state && state != "known") throw new ProviderException(Msg.Of("provider.stepfun.unknownState", ("state", state)));
        // 官方先扣先到期的，也按这个顺序列。
        var buckets = quota.Items("credit_buckets").OrderBy(b => b.Number("expires_at_ms")).ToList();
        // 官方没写时间窗口里有什么，只看有没有。
        var hasWindows = quota.Items("windows").Any();
        if (buckets.Count == 0) throw new ProviderException(Msg.Of(hasWindows ? "provider.stepfun.windowsUnsupported" : "provider.stepfun.noPlan"));

        // 只有中国站，和控制台一样按北京时间写。官方价格页用 M（百万）写 Credit。
        static string Beijing(double ms) => DateTimeOffset.FromUnixTimeMilliseconds((long)ms).ToOffset(TimeSpan.FromHours(8)).ToString("yyyy-MM-dd HH:mm", CultureInfo.InvariantCulture);
        static string Credits(double value) => Parse.Credits(value / 1_000_000) + "M";
        var snapshot = new ProviderSnapshot(plan.Str("name") is { } name ? ShortPlan(name) : null, now);
        Dictionary<string, int> seen = [];
        foreach (var bucket in buckets)
        {
            // 加油包可以买几个，同类的从第二个起加序号。
            var (type, expires) = (bucket.Need("type"), bucket.Number("expires_at_ms"));
            var number = seen[type] = seen.GetValueOrDefault(type) + 1;
            var label = type == "subscription" ? Msg.Of("window.plan") : Msg.Of("provider.stepfun.otherBucket", ("type", type));
            if (number > 1) label = Msg.Of("provider.stepfun.numbered", ("name", label), ("number", number));
            snapshot.Windows.Add(new(number == 1 ? type : $"{type}-{number}", label, bucket.Number("used_percent"), Parse.Millis(bucket.Num("resets_at_ms")), null) { ExpiresAt = Parse.Millis(expires) });
            snapshot.QuotaBalances.Add(new("total", "credits", bucket.AmountValue("remaining"), Parse.Millis(bucket.Num("resets_at_ms")), Parse.Millis(expires)));
            snapshot.Balances.Add(new(label, Credits(bucket.Number("remaining")), Msg.Of("provider.stepfun.totalAndExpiry", ("total", Credits(bucket.Number("total"))), ("date", Beijing(expires)))));
        }
        if (quota.Bool("allowed") == false) snapshot.Notes.Add(Msg.Of("provider.stepfun.blocked", ("reason", quota.Str("reason") ?? "—")));
        if (hasWindows) snapshot.Notes.Add(Msg.Of("provider.stepfun.windowsUnsupported"));
        // 季付、年付按月发额度：订阅比当月额度晚到期。
        if (plan.Get("subscription")?.Number("expires_at_ms") is { } end && !buckets.Any(b => b.Str("type") == "subscription" && b.Num("expires_at_ms") == end))
            snapshot.Notes.Add(Msg.Of("provider.stepfun.subscriptionEnds", ("date", Beijing(end))));
        return (snapshot, account);
    }

    /// `Token-Plus-月付-官方原价` 太长，标签里只留付费方式之前的 `Token-Plus`。
    static string ShortPlan(string name) => string.Join("-", name.Split('-', StringSplitOptions.RemoveEmptyEntries).TakeWhile(p => p.All(char.IsAscii))) is { Length: > 0 } code ? code : name;
}

/// 火山方舟个人版 Agent Plan、Coding Plan：只调用官方 CLI `arkcli usage plan`，登录由 arkcli 自己管。
/// 文档：https://github.com/volcengine/ark-cli 的 skills/arkcli-usage/references/arkcli-usage-plan.md
static partial class ArkProvider
{
    /// 官方安装脚本的两个位置（有没有 npm），和直接 `npm install -g` 的位置。
    public static readonly string[] Tools = [@"%USERPROFILE%\.local\share\arkcli-npm\volc\arkcli.cmd", @"%USERPROFILE%\.local\share\arkcli\bin\arkcli.exe", @"%APPDATA%\npm\arkcli.cmd"];
    /// 只做个人版；团队版的席位额度不显示。
    static readonly (string Product, string Name)[] plans = [("agent-plan", "Agent Plan"), ("coding-plan", "Coding Plan")];

    public static async Task<ProviderSnapshot> Fetch(ProviderContext c)
    {
        var tool = CommandLine.Find(c.Source) ?? throw new ProviderException(Msg.Of("provider.ark.notFound"));
        var (code, output, errors) = await CommandLine.Run(Program(tool), "arkcli", c.ProbeDirectory, 30, [("ARKCLI_NO_UPDATE_NOTIFIER", "1")], "usage", "plan", "--format", "json");
        if (code != 0) throw Failure(output, errors);
        using var doc = JsonDocument.Parse(output);
        var (snapshot, account) = Read(doc.RootElement, DateTimeOffset.Now);
        return snapshot with { AccountKey = c.AccountKey(account) };
    }

    /// npm 装的 arkcli.cmd 要靠 node 去启动包里的程序，应用的 PATH 里不一定有 node，所以直接运行那个程序。
    public static string Program(string tool)
    {
        var packages = Path.Combine(Path.GetDirectoryName(tool)!, @"node_modules\@volcengine\ark-cli\node_modules\@volcengine");
        return new[] { @"ark-cli-win32-x64\bin\arkcli-windows-amd64.exe", @"ark-cli-win32-arm64\bin\arkcli-windows-arm64.exe" }.Select(p => Path.Combine(packages, p)).FirstOrDefault(File.Exists) ?? tool;
    }

    /// 出错时原因是 stderr 里的 JSON。
    public static ProviderException Failure(string output, string errors)
    {
        string? reason = null;
        try { using var doc = JsonDocument.Parse(errors); reason = doc.RootElement.Get("error")?.Str("message"); }
        catch (JsonException) { } // 不是 JSON 就显示原文
        if (reason is null) { var text = (errors + output).Trim(); reason = text[..Math.Min(200, text.Length)]; }
        return new(SignedOut().IsMatch(reason) ? Msg.Of("provider.ark.signedOut") : Msg.Of("error.vendorReply", ("provider", "arkcli"), ("reason", reason)));
    }

    [GeneratedRegex("not configured|auth login|unauthorized|not logged in|expired", RegexOptions.IgnoreCase)] private static partial Regex SignedOut();

    /// 第二项是账号：主账号编号 / 子用户编号。
    public static (ProviderSnapshot Snapshot, string? Account) Read(JsonElement root, DateTimeOffset now)
    {
        var items = root.Items("items").ToList();
        var mine = plans.Select(p => (Item: items.FirstOrDefault(i => i.Str("product") == p.Product && (i.Bool("subscribed") == true || i.Str("error") is not null)), p.Name)).Where(p => p.Item.ValueKind == JsonValueKind.Object).ToList();
        var active = mine.Where(p => p.Item.Items("periods").Any()).ToList();
        List<QuotaWindow> windows = [];
        foreach (var (item, name) in active)
            foreach (var period in item.Items("periods"))
            {
                // Coding Plan 的 session 就是控制台里的“每 5 小时限额”。
                var (id, label, seconds) = period.Need("label") switch
                {
                    "5h" or "session" => ("5h", "fiveHour", 5 * 3600), "weekly" => ("weekly", "weekly", 7 * 86400), "monthly" => ("monthly", "monthly", (double?)null), var other => (other, "generic", null),
                };
                // 这个周期还没用过时不给重置时间。
                windows.Add(new($"{item.Str("product")}-{id}", active.Count > 1 ? Msg.Of("window.scoped." + label, ("name", name)) : Msg.Of("window." + label),
                    period.Num("percent") ?? throw new FormatException("percent"), Parse.Iso(period.Str("reset_at")), seconds));
            }
        // 两个套餐分别查，其中一个失败时另一个照常显示。
        List<Msg> errors = [.. mine.Where(p => p.Item.Str("error") is not null).Select(p => Msg.Of("error.vendorReply", ("provider", p.Name), ("reason", p.Item.Str("error")!)))];
        if (windows.Count == 0) throw new ProviderException(errors.Count > 0 ? errors[0] : Msg.Of("provider.ark.noPlan"));
        var viewer = root.Get("viewer") ?? throw new FormatException("viewer");
        return (new(active.Count == 1 ? KeyProviders.PlanName(active[0].Item.Str("tier")) : null, now) { Windows = windows, Notes = errors },
            viewer.Str("account_id") is { Length: > 0 } account ? $"{account}/{viewer.Str("user_id")}" : null);
    }
}

/// GitHub Copilot：启动用户装的 Copilot CLI，用官方 SDK 的本机协议问一次账户额度就退出。不建会话，不发提问，登录由 CLI 自己管。
/// 文档：https://github.com/microsoft/copilot-sdk/blob/main/docs/features/usage-and-billing.md 的 “Account quota and premium interactions”。接口标着实验性。
static partial class CopilotProvider
{
    /// 官方 MSI、WinGet 和 `npm install -g` 的位置。
    public static readonly string[] Tools = [@"%LOCALAPPDATA%\GitHubCopilotCLI\copilot.exe", @"%LOCALAPPDATA%\Microsoft\WinGet\Links\copilot.exe", @"%APPDATA%\npm\copilot.cmd"];
    const int QuotaId = 2, AccountId = 3;

    /// 从 1.0.130 起才返回 `meters`（最早是预发布的 1.0.130-4；1.0.129 没有）。
    static ProviderException Outdated => new(Msg.Of("provider.copilot.outdated", ("version", "1.0.130")));

    public static async Task<ProviderSnapshot> Fetch(ProviderContext c)
    {
        var tool = CommandLine.Find(c.Source) ?? throw new ProviderException(Msg.Of("provider.copilot.notFound"));
        // 每次运行都会写一个日志文件，关掉日志也会留下空文件：写到临时目录，用完删掉。
        var logs = Directory.CreateTempSubdirectory("pulsebar-copilot-").FullName;
        try
        {
            var (code, output, errors) = await CommandLine.Converse(Program(tool), "copilot", c.ProbeDirectory, 30, Questions, [], "--headless", "--no-auto-update", "--log-level", "none", "--log-dir", logs, "--stdio");
            if (Answer(QuotaId, output) is null) throw Stopped(code, output, errors);
            var (snapshot, account) = Read(output, DateTimeOffset.Now);
            return snapshot with { AccountKey = c.AccountKey(account) };
        }
        finally
        {
            try { Directory.Delete(logs, true); } catch (Exception e) when (e is IOException or UnauthorizedAccessException) { } // 删不掉不影响额度
        }
    }

    /// npm 装的 copilot.cmd 要靠 node 转去运行同时装好的平台包，应用的 PATH 里不一定有 node，所以直接运行包里的程序。
    public static string Program(string tool)
    {
        var scope = Path.Combine(Path.GetDirectoryName(tool)!, @"node_modules\@github");
        return new[] { @"copilot\node_modules\@github\copilot-win32-x64", @"copilot\node_modules\@github\copilot-win32-arm64", "copilot-win32-x64", "copilot-win32-arm64" }
            .Select(p => Path.Combine(scope, p, "copilot.exe")).FirstOrDefault(File.Exists) ?? tool;
    }

    // MARK: 对话

    /// 握手、问额度，再问登录的是谁。旧版回答“是谁”时可能带着 gh 的令牌，所以先看到额度里有 `meters`（新版才有）再问。
    public static readonly Dialogue Questions = new([[.. Request(1, "connect"), .. Request(QuotaId, "account.getQuota", """{"cachePolicy":"refresh"}""")], Request(AccountId, "account.getCurrentAuth")],
        (index, output) => Answer(index == 0 ? QuotaId : AccountId, output) is not { } answer ? Progress.Waiting
            // 没有额度可看时不必再问；第二条的回答里也没有 `meters`，到这里就结束。
            : answer.Get("result")?.Items("meters").Any() == true ? Progress.Next : Progress.Finished);

    /// 每条消息是 `Content-Length: 字节数`、空行、JSON。
    static byte[] Request(int id, string method, string parameters = "{}")
    {
        var body = $$"""{"jsonrpc":"2.0","id":{{id}},"method":"{{method}}","params":{{parameters}}}""";
        return Encoding.UTF8.GetBytes($"Content-Length: {Encoding.UTF8.GetByteCount(body)}\r\n\r\n{body}");
    }

    /// 找出对某个请求的回答；还没收全时为空。中间会夹着通知，CLI 也可能反过来发请求，编号和我们的重复，但带着 `method`。
    static JsonElement? Answer(int id, byte[] output)
    {
        var rest = output.AsMemory();
        while (rest.Span.IndexOf("\r\n\r\n"u8) is >= 0 and var end)
        {
            if (!int.TryParse(Length().Match(Encoding.UTF8.GetString(rest.Span[..end])).Groups[1].Value, out var length) || rest.Length < end + 4 + length) return null;
            using var message = JsonDocument.Parse(rest.Slice(end + 4, length));
            if (message.RootElement.Get("method") is null && message.RootElement.Get("id") is { ValueKind: JsonValueKind.Number } number && number.GetInt64() == id) return message.RootElement.Clone();
            rest = rest[(end + 4 + length)..];
        }
        return null;
    }

    [GeneratedRegex(@"^content-length:\s*([0-9]+)", RegexOptions.IgnoreCase | RegexOptions.Multiline)] private static partial Regex Length();

    // MARK: 解析

    /// 第二项是账号：GitHub 网址 / 用户名。
    public static (ProviderSnapshot Snapshot, string? Account) Read(byte[] output, DateTimeOffset now)
    {
        var reply = Answer(QuotaId, output)!.Value;
        if (reply.Get("error") is { } error) throw Failure(error);
        if (reply.Get("result") is not { } result || result.Get("meters") is null) throw Outdated;
        var meters = result.Items("meters").ToList();
        // 官方写明：空的表示不知道，不是用完了。
        if (meters.Count == 0) throw new ProviderException(Msg.Of("provider.copilot.noReading"));

        var snapshot = new ProviderSnapshot(null, now);
        HashSet<string> counted = [];
        foreach (var meter in meters)
        {
            var (id, window) = (meter.Need("id"), meter.Str("windowDuration"));
            var detail = result.Get("details")?.Get("snapshots")?.Get(id);
            var name = id switch
            {
                "premium_interactions" => detail?.Bool("tokenBasedBilling") == true ? Msg.Quoted("AI Credits") : Msg.Of("provider.copilot.premium"), // 按 AI Credits 计费的不是按次数
                "chat" => Msg.Of("provider.copilot.chat"), "completions" => Msg.Of("provider.copilot.completions"), _ => Msg.Quoted(id),
            };
            var reset = Parse.Iso(meter.Str("resetsAt"));
            var seconds = Seconds(window, reset);
            var label = QuotaWindow.LabelFor(seconds, name);
            var unlimited = meter.Bool("unlimited") ?? throw new FormatException("unlimited");
            // 不限量和不知道的都不画环。
            if (unlimited || meter.Num("percentRemaining") is not { } remaining)
            {
                snapshot.Balances.Add(new(label, Msg.Of(unlimited ? "provider.codex.creditsUnlimited" : "provider.copilot.unknown"), null));
                continue;
            }
            snapshot.Windows.Add(new(window is null ? id : $"{id}-{window}", label, 100 - remaining, reset, seconds));
            // 同一种额度有几个窗口时，用量只写一次。
            if (detail is { } d && d.Number("entitlementRequests") is > 0 and var total && counted.Add(id))
                snapshot.Balances.Add(new(Msg.Of("provider.copilot.used", ("name", name)), $"{Parse.Credits(d.Number("usedRequests"))} / {Parse.Credits(total)}",
                    d.Number("overage") is > 0 and var over ? Msg.Of("provider.copilot.overage", ("amount", Parse.Credits(over))) : null));
        }
        var user = Answer(AccountId, output)?.Get("result")?.Get("authInfo");
        return (snapshot, user?.Str("login") is { } login ? $"{user.Value.Need("host")}/{login}".ToLowerInvariant() : null);
    }

    /// ISO 8601 时长：`PT5H`、`P1W`、`P1M`。月的长度不固定，从重置时间往前推；没有重置时间时按 30 天。
    public static double? Seconds(string? duration, DateTimeOffset? end)
    {
        if (duration is null || Duration().Match(duration) is not { Success: true } match) return null;
        int N(int group) => match.Groups[group].Success ? int.Parse(match.Groups[group].Value, CultureInfo.InvariantCulture) : 0;
        var months = end is { } at ? (at - at.ToUniversalTime().AddMonths(-N(1))).TotalSeconds : N(1) * 30 * 86400.0;
        return months + N(2) * 7 * 86400.0 + N(3) * 86400.0 + N(4) * 3600.0 + N(5) * 60.0;
    }

    [GeneratedRegex("^P(?:([0-9]+)M)?(?:([0-9]+)W)?(?:([0-9]+)D)?(?:T(?:([0-9]+)H)?(?:([0-9]+)M)?)?$")] private static partial Regex Duration();

    // MARK: 出错

    static ProviderException Failure(JsonElement error)
    {
        if (error.Num("code") == -32601) return Outdated; // 没有这个方法
        var message = error.Need("message");
        return new(message.Contains("not authenticated", StringComparison.OrdinalIgnoreCase) ? Msg.Of("provider.copilot.signedOut") : Msg.Of("error.vendorReply", ("provider", "Copilot CLI"), ("reason", message)));
    }

    /// 没回答就退出了。不认识启动参数的是太旧，或者是另一个也叫 copilot 的程序。
    public static ProviderException Stopped(int code, byte[] output, string errors)
    {
        if (Unknown().IsMatch(errors + Encoding.UTF8.GetString(output))) return Outdated;
        // VS Code 在 PATH 里放了一个同名的转发程序，没装 CLI 时它这样说。
        if (errors.Contains("Copilot CLI was not found")) return new(Msg.Of("provider.copilot.notFound"));
        // 标准输出是协议正文，里面可能有用户名，不能写进错误。
        return new(Msg.Of("error.vendorReply", ("provider", "Copilot CLI"), ("reason", CommandLine.Reason(code, errors))));
    }

    [GeneratedRegex("unknown (option|flag|argument|command)|unexpected argument", RegexOptions.IgnoreCase)] private static partial Regex Unknown();
}

/// 对话进行到哪里：还在等、可以发下一条、答完了。
public enum Progress { Waiting, Next, Finished }
/// 启动后还要在标准输入上问答的程序：逐条发 `Requests`，答完就关掉标准输入，让程序自己退出。
/// `Progress` 的参数是正在等第几条的回答，和到目前为止的全部标准输出。
public sealed record Dialogue(byte[][] Requests, Func<int, byte[], Progress> Progress);

/// 找到并运行厂商的官方 CLI。
static class CommandLine
{
    /// 用户指定的路径优先。
    public static string? Find(QuotaSource source) =>
        (source.ToolPath is { } chosen ? Places(source.Info).Prepend(Environment.ExpandEnvironmentVariables(chosen)) : Places(source.Info)).FirstOrDefault(File.Exists);

    /// 可能在哪里：先是默认位置，再是 PATH。
    public static IEnumerable<string> Places(ProviderInfo info) => info.Tools.Select(Environment.ExpandEnvironmentVariables)
        .Concat((Environment.GetEnvironmentVariable("PATH") ?? "").Split(';', StringSplitOptions.RemoveEmptyEntries).SelectMany(d => info.Commands.Select(n => Path.Combine(d.Trim('"'), n))));

    /// 在 `directory` 里运行，超时就结束整个进程树。
    public static async Task<(int Code, string Output, string Errors)> Run(string tool, string name, string directory, int seconds, (string Name, string Value)[] variables, params string[] arguments)
    {
        var (code, output, errors) = await Run(tool, name, directory, seconds, null, variables, arguments);
        using var text = new StreamReader(new MemoryStream(output), Encoding.UTF8);
        return (code, text.ReadToEnd(), errors);
    }

    /// 运行并按 `dialogue` 问答。答完 3 秒还没退出也结束整个进程树，答案照用。
    public static Task<(int Code, byte[] Output, string Errors)> Converse(string tool, string name, string directory, int seconds, Dialogue dialogue, (string Name, string Value)[] variables, params string[] arguments) =>
        Run(tool, name, directory, seconds, dialogue, variables, arguments);

    /// 没有能认的错误时，拿标准错误里的原话当原因。标准输出里可能有账号，不带。
    public static string Reason(int code, string errors) => errors.Trim() is { Length: > 0 } text ? text[..Math.Min(200, text.Length)] : $"exit {code}";

    static async Task<(int Code, byte[] Output, string Errors)> Run(string tool, string name, string directory, int seconds, Dialogue? dialogue, (string Name, string Value)[] variables, string[] arguments)
    {
        Directory.CreateDirectory(directory);
        // npm 装的命令是 .cmd，由 cmd 运行：带 /d，免得用户给 cmd 设的自动运行命令（如 `chcp 65001`）往标准输出里加字。
        var start = Path.GetExtension(tool).Equals(".cmd", StringComparison.OrdinalIgnoreCase)
            ? new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, "cmd.exe"), $"/d /s /c \"{string.Join(' ', arguments.Prepend(tool).Select(a => $"\"{a}\""))}\"")
            : new ProcessStartInfo(tool, arguments);
        (start.WorkingDirectory, start.UseShellExecute, start.CreateNoWindow) = (directory, false, true);
        (start.RedirectStandardInput, start.RedirectStandardOutput, start.RedirectStandardError, start.StandardErrorEncoding) = (true, true, true, Encoding.UTF8);
        foreach (var (key, value) in variables) start.Environment[key] = value;
        Process process;
        try { process = Process.Start(start)!; }
        catch (System.ComponentModel.Win32Exception e) { throw new ProviderException(Msg.Of("error.tool.cannotStart", ("tool", tool), ("reason", e.Message))); }
        using (process)
        {
            using var limit = new CancellationTokenSource(TimeSpan.FromSeconds(seconds));
            var output = new MemoryStream();
            byte[]? answered = null;

            async Task Talk()
            {
                var index = 0;
                async Task Ask()
                {
                    try { await process.StandardInput.BaseStream.WriteAsync(dialogue!.Requests[index]); }
                    catch (IOException) { } // 程序不再读了：原因在它的退出码和 stderr 里，由调用方看有没有回答来判断
                }
                if (dialogue is null) process.StandardInput.Close(); else await Ask();
                var buffer = new byte[16384];
                while (await process.StandardOutput.BaseStream.ReadAsync(buffer) is > 0 and var count)
                {
                    output.Write(buffer, 0, count);
                    if (dialogue is null || answered is not null || dialogue.Progress(index, output.ToArray()) is var progress && progress == Progress.Waiting) continue;
                    if (progress == Progress.Next && ++index < dialogue.Requests.Length) { await Ask(); continue; }
                    answered = output.ToArray();
                    limit.CancelAfter(TimeSpan.FromSeconds(3));
                    process.StandardInput.Close();
                }
            }

            var errors = process.StandardError.ReadToEndAsync();
            try { await Task.WhenAll(Talk(), errors, process.WaitForExitAsync()).WaitAsync(limit.Token); }
            catch (OperationCanceledException)
            {
                process.Kill(entireProcessTree: true);
                await process.WaitForExitAsync(); // 退出后才删得掉它写的文件
                return answered is null ? throw new ProviderException(Msg.Of("error.tool.timeout", ("tool", name), ("seconds", seconds))) : (process.ExitCode, answered, "");
            }
            return (process.ExitCode, output.ToArray(), await errors);
        }
    }
}
