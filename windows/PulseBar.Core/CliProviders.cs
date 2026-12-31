using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace PulseBar;

/// 几家命令行来源共用的提示和错误。登录都由各自的 CLI 管，这里只读它输出的额度。
static class Cli
{
    public static ProviderException NotFound(string tool, string install, string login) => new(Msg.Of("provider.cli.notFound", ("tool", tool), ("install", install), ("login", login)));
    public static ProviderException SignedOut(string provider, string login) => new(Msg.Of("provider.cli.signedOut", ("provider", provider), ("command", login)));
    public static ProviderException NoQuota(string provider) => new(Msg.Of("provider.cli.noQuota", ("provider", provider)));
    public static Msg Reply(string provider, string reason) => Msg.Of("error.vendorReply", ("provider", provider), ("reason", reason));

    /// 出错的原因是 stderr 里的 JSON（bl、qwencloud）；不是 JSON 就用原话。
    public static string Reason(int code, string errors)
    {
        try { using var doc = JsonDocument.Parse(errors); if (doc.RootElement.Get("error")?.Str("message") is { } message) return message; }
        catch (JsonException) { }
        return CommandLine.Reason(code, errors);
    }

    /// 每行一个 JSON 的输出里，第一行符合条件的。别的消息和还没收全的行解不出来，跳过。
    public static JsonElement? Line(byte[] output, Func<JsonElement, bool> matches)
    {
        foreach (var line in Encoding.UTF8.GetString(output).Split('\n', StringSplitOptions.RemoveEmptyEntries))
            try { using var doc = JsonDocument.Parse(line); if (matches(doc.RootElement)) return doc.RootElement.Clone(); }
            catch (JsonException) { }
        return null;
    }
}

/// 阿里云百炼的 Coding Plan 和 Token Plan 个人版：只调用官方 CLI `bl`。
/// 输出格式见 https://github.com/modelstudioai/cli 的 packages/commands/src/commands/usage/coding-plan.ts 和 token-plan.ts
static partial class BailianProvider
{
    /// 官方安装脚本的位置，和 `npm install -g` 的位置。
    public static readonly string[] Tools = [@"%LOCALAPPDATA%\bailian-cli\bin\bl.exe", @"%APPDATA%\npm\bl.cmd"];
    const string Login = "bl auth login --oauth";

    public static async Task<ProviderSnapshot> Fetch(ProviderContext c)
    {
        var tool = CommandLine.Find(c.Source) ?? throw Cli.NotFound("bl", "npm install -g bailian-cli", Login);
        // 不设 NO_UPDATE_NOTIFIER 的话，bl 会顺便把自己升级。
        Task<(int, string, string)> Run(string plan) => CommandLine.Run(tool, "bl", c.ProbeDirectory, 30, [("DO_NOT_TRACK", "1"), ("NO_UPDATE_NOTIFIER", "1")], "usage", plan, "--output", "json");
        // 先后运行，免得两个 bl 同时续期登录。
        var coding = await Run("coding-plan");
        return Read(coding, await Run("token-plan"), DateTimeOffset.Now);
    }

    /// 比例是 0–1，时间是毫秒。两个套餐分别查，其中一个失败时另一个照常显示。
    public static ProviderSnapshot Read((int Code, string Output, string Errors) coding, (int Code, string Output, string Errors) token, DateTimeOffset now)
    {
        List<(string Plan, string Id, double Seconds, double Used, double? Reset)> items = [];
        List<Msg> notes = [];
        string? tier = null;
        // 没登录时直接报错，因为两个套餐共用一个登录；其他错误只影响这一个套餐。
        bool Succeeded((int Code, string Output, string Errors) result, string plan)
        {
            if (result.Code == 3) throw Cli.SignedOut("bl", Login);
            if (result.Code != 0) notes.Add(Cli.Reply(plan, Cli.Reason(result.Code, result.Errors)));
            return result.Code == 0;
        }
        if (Succeeded(coding, "Coding Plan"))
        {
            // 没有生效的套餐时是 `{}`；某个周期没有数据时，那一段里没有 `percentage`。
            using var doc = JsonDocument.Parse(coding.Output);
            tier = KeyProviders.PlanName(doc.RootElement.Str("instanceType"));
            foreach (var (id, field, seconds) in new[] { ("5h", "per5Hour", 5 * 3600.0), ("weekly", "perWeek", 7 * 86400), ("monthly", "perBillMonth", 30 * 86400) })
                if (doc.RootElement.Get(field) is { } window && window.Num("percentage") is { } used) items.Add(("Coding Plan", id, seconds, used, window.Num("resetTime")));
        }
        if (Succeeded(token, "Token Plan"))
        {
            // 字段名按周期拼出来，如 `per5HourPercentage`、`per1WeekResetTime`；没有数据时只有 `hasQuotaData: false`。
            using var doc = JsonDocument.Parse(token.Output);
            List<(string, string, double, double, double?)> found = [];
            foreach (var field in doc.RootElement.EnumerateObject())
                if (Period().Match(field.Name) is { Success: true } match && doc.RootElement.Num(field.Name) is { } used)
                    found.Add(("Token Plan", match.Groups[1].Value, int.Parse(match.Groups[2].Value) * 3600.0 * match.Groups[3].Value switch { "Hour" => 1, "Day" => 24, "Week" => 24 * 7, _ => 24 * 30 }, used, doc.RootElement.Num(match.Groups[1].Value + "ResetTime")));
            items.AddRange(found.OrderBy(f => f.Item3));
        }
        if (items.Count == 0) throw new ProviderException(notes.FirstOrDefault() ?? Msg.Of("provider.bailian.noPlan"));
        var plans = items.Select(i => i.Plan).Distinct().ToList();
        return new(plans is ["Coding Plan"] ? tier : null, now)
        {
            Notes = notes,
            // 月的长度不固定，不用来算是否超速。
            Windows = [.. items.Select(i => new QuotaWindow($"{i.Plan}-{i.Id}", QuotaWindow.LabelFor(i.Seconds, plans.Count > 1 ? Msg.Quoted(i.Plan) : null), i.Used * 100, Parse.Millis(i.Reset), i.Seconds < 27 * 86400 ? i.Seconds : null))],
        };
    }

    [GeneratedRegex("^(per([0-9]+)(Hour|Day|Week|Month))Percentage$")] private static partial Regex Period();
}

/// Qwen Cloud 的 Token Plan 个人版：只调用官方 CLI `qwencloud`。
/// 文档：https://docs.qwencloud.com/api-reference/preparation/cli.md ；输出格式见 https://github.com/QwenCloud/qwencloud-cli 的 src/types/tokenplan-subscription.ts
static class QwenCloudProvider
{
    public static readonly string[] Tools = [@"%APPDATA%\npm\qwencloud.cmd"];
    const string Login = "qwencloud login";

    public static async Task<ProviderSnapshot> Fetch(ProviderContext c)
    {
        var tool = CommandLine.Find(c.Source) ?? throw Cli.NotFound("qwencloud", "npm install -g @qwencloud/qwencloud-cli", Login);
        var (code, output, errors) = await CommandLine.Run(tool, "qwencloud", c.ProbeDirectory, 30, [], "subscription", "tokenplan", "status", "--edition", "individual", "--format", "json");
        if (code != 0) throw Failure(code, errors);
        using var doc = JsonDocument.Parse(output);
        return Read(doc.RootElement, DateTimeOffset.Now);
    }

    /// 退出码 2 是没登录或登录过期。
    public static ProviderException Failure(int code, string errors) => code == 2 ? Cli.SignedOut("qwencloud", Login) : new(Cli.Reply("qwencloud", Cli.Reason(code, errors)));

    public static ProviderSnapshot Read(JsonElement root, DateTimeOffset now)
    {
        var plan = root.Get("individual") ?? throw new FormatException("individual");
        if (plan.Need("status") == "not_subscribed") throw new ProviderException(Msg.Of("provider.qwencloud.noPlan"));
        var snapshot = new ProviderSnapshot(plan.Str("name"), now);
        foreach (var tier in plan.Items("tiers"))
        {
            if (tier.Num("usedPct") is not { } used) continue; // 0–100；读不到时是 null，不是 0
            var type = tier.Need("windowType");
            var (label, seconds) = type switch { "five_hour" => ("fiveHour", 5 * 3600), "weekly" => ("weekly", 7 * 86400), "monthly" => ("monthly", (double?)null), _ => ("generic", null) };
            snapshot.Windows.Add(new(type, Msg.Of("window." + label), used, Parse.Iso(tier.Str("resetAt")), seconds));
        }
        if (snapshot.Windows.Count > 0) return snapshot;
        throw plan.Items("diagnostics").Select(d => d.Need("errorMessage")).FirstOrDefault() is { } reason ? new(Cli.Reply("qwencloud", reason)) : Cli.NoQuota("Qwen Cloud");
    }
}

/// 终端里的 Grok（SuperGrok 等订阅）：启动用户装的 `grok`，用它给编辑器用的本机协议问一次额度就退出。不建会话，不发提问。
/// 方法没写进公开文档，格式取自官方开源代码：https://github.com/xai-org/grok-build 的 crates/codegen/xai-grok-shell/src/extensions/billing.rs
static class GrokCliProvider
{
    /// 官方安装脚本和 npm 包都装到第一个位置；用不了时 npm 的入口还在第二个位置。
    public static readonly string[] Tools = [@"%USERPROFILE%\.grok\bin\grok.exe", @"%APPDATA%\npm\grok.cmd"];
    const string Login = "grok login";
    const int BillingId = 2;

    public static async Task<ProviderSnapshot> Fetch(ProviderContext c)
    {
        var tool = CommandLine.Find(c.Source) ?? throw Cli.NotFound("grok", "npm install -g @xai-official/grok", Login);
        var (code, output, errors) = await CommandLine.Converse(tool, "grok", c.ProbeDirectory, 30, Questions, [], "--no-auto-update", "agent", "stdio");
        return Read(Answer(BillingId, output) ?? throw new ProviderException(Cli.Reply("Grok CLI", CommandLine.Reason(code, errors))), DateTimeOffset.Now);
    }

    public static readonly Dialogue Questions = new([
        [.. """{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1,"clientCapabilities":{"fs":{"readTextFile":false,"writeTextFile":false},"terminal":false}}}"""u8, (byte)'\n'],
        [.. """{"jsonrpc":"2.0","id":2,"method":"_x.ai/billing","params":{}}"""u8, (byte)'\n']], (index, output) => Answer(index + 1, output) is null ? Progress.Waiting : Progress.Next);

    /// 中间会夹着通知，它也可能反过来发请求，那些都带着 `method`。
    static JsonElement? Answer(int id, byte[] output) => Cli.Line(output, m => m.Get("method") is null && m.Get("id") is { ValueKind: JsonValueKind.Number } n && n.GetInt64() == id);

    public static ProviderSnapshot Read(JsonElement reply, DateTimeOffset now)
    {
        if (reply.Get("error") is { } error) throw error.Num("code") == -32000 ? Cli.SignedOut("grok", Login) : new(Cli.Reply("Grok CLI", error.Need("message")));
        var billing = reply.Get("result");
        var config = billing?.Get("config");
        var snapshot = new ProviderSnapshot(billing?.Str("subscription_tier"), now);
        // 0–100；没有就是不知道，不是 0。
        if (config?.Num("creditUsagePercent") is { } used)
        {
            var period = config.Value.Get("currentPeriod");
            var (start, end) = (Parse.Iso(period?.Str("start")), Parse.Iso(period?.Str("end")));
            var seconds = (end - start)?.TotalSeconds;
            snapshot.Windows.Add(new("credits", period?.Str("type") switch { "USAGE_PERIOD_TYPE_WEEKLY" => Msg.Of("window.weekly"), "USAGE_PERIOD_TYPE_MONTHLY" => Msg.Of("window.monthly"), _ => QuotaWindow.LabelFor(seconds) }, used, end, seconds));
        }
        // 美分；是 0 时整个对象可能写成 `{}`。预付余额按记账习惯可能是负数，官方客户端显示时都取绝对值。
        decimal? Dollars(string field) => config?.Get(field) is { } cents ? Math.Abs(cents.DecimalValue("val") ?? 0) / 100 : null;
        static string Usd(decimal value) => Parse.Money(value, "USD");
        if (Dollars("prepaidBalance") is { } prepaid)
        {
            snapshot.Balances.Add(new(Msg.Of("provider.xai.prepaid"), Usd(prepaid), null));
            snapshot.Amounts.Add(new("USD", "topped_up", (double)prepaid));
            snapshot.QuotaBalances.Add(new("topped_up", "USD", prepaid));
        }
        // 上限是 0 就是没开按量付费。
        if (Dollars("onDemandCap") is > 0 and var cap && Dollars("onDemandUsed") is { } spent) snapshot.Balances.Add(new(Msg.Of("provider.grokcli.onDemand"), $"{Usd(spent)} / {Usd(cap)}", null));
        return snapshot.Windows.Count + snapshot.Balances.Count > 0 ? snapshot : throw Cli.NoQuota("Grok CLI");
    }
}

/// Qoder：启动用户装的 `qodercli`，照官方 SDK 的 `getUsageInfo()` 用本机协议问一次额度就退出。不保存会话，不发提问。
/// 文档：https://docs.qoder.com/cli/sdk/cost-usage.md ；消息格式见 npm 包 @qoder-ai/qoder-agent-sdk 的 dist/protocol
static class QoderProvider
{
    /// 官方安装脚本的位置，和 `npm install -g` 的位置。
    public static readonly string[] Tools = [@"%USERPROFILE%\.qoder\bin\qodercli\qodercli.exe", @"%APPDATA%\npm\qodercli.cmd"];
    const string Login = "qodercli login", UsageId = "2";

    public static async Task<ProviderSnapshot> Fetch(ProviderContext c)
    {
        var tool = CommandLine.Find(c.Source) ?? throw Cli.NotFound("qodercli", "npm install -g @qoder-ai/qodercli", Login);
        // 它每次启动都往全局的 Git 忽略文件（`$XDG_CONFIG_HOME/git/ignore`，默认在用户目录的 .config）里加规则：让它写到临时目录，用完删掉。登录在 .qoder，不受影响。
        var config = Directory.CreateTempSubdirectory("pulsebar-qoder-").FullName;
        try
        {
            var (code, output, errors) = await CommandLine.Converse(tool, "qodercli", c.ProbeDirectory, 30, Questions, [("XDG_CONFIG_HOME", config)], "--print", "--output-format", "stream-json", "--input-format", "stream-json", "--no-session-persistence");
            var (snapshot, user) = Read(Answer(UsageId, output) ?? throw Stopped(code, errors), DateTimeOffset.Now);
            return snapshot with { AccountKey = c.AccountKey(user) };
        }
        finally
        {
            try { Directory.Delete(config, true); } catch (Exception e) when (e is IOException or UnauthorizedAccessException) { } // 删不掉不影响额度
        }
    }

    public static readonly Dialogue Questions = new([
        [.. """{"type":"control_request","request_id":"1","request":{"type":"initialize","subtype":"initialize"}}"""u8, (byte)'\n'],
        [.. """{"type":"control_request","request_id":"2","request":{"type":"get_usage_info","subtype":"get_usage_info"}}"""u8, (byte)'\n']], (index, output) => Answer($"{index + 1}", output) is null ? Progress.Waiting : Progress.Next);

    /// 只有回答才有 `response` 这一层，它反过来发的请求没有。
    static JsonElement? Answer(string id, byte[] output) => Cli.Line(output, m => m.Get("response")?.Str("request_id") == id);

    /// 没登录时它一启动就退出，原因在 stderr。
    public static ProviderException Stopped(int code, string errors) =>
        errors.Contains("not logged in", StringComparison.OrdinalIgnoreCase) ? Cli.SignedOut("qodercli", Login) : new(Cli.Reply("qodercli", CommandLine.Reason(code, errors)));

    /// 第二项是用户编号。单位是 Credits。没有重置时间，`expiresAt` 是套餐到期，不能当成重置。
    public static (ProviderSnapshot Snapshot, string? User) Read(JsonElement message, DateTimeOffset now)
    {
        var reply = message.Get("response") ?? throw new FormatException("response");
        if ((reply.Str("error") ?? reply.Get("response")?.Str("usage_error")) is { } reason) throw new ProviderException(Cli.Reply("Qoder", reason));
        // 没登录、版本太旧或服务不可用时是 null。
        var usage = reply.Get("response")?.Get("usage");
        var snapshot = new ProviderSnapshot(null, now);
        // `ring` 为空的不画环，也就不记历史：加量包和专用资源包是一次买断的点数，不按周期重置，只列数字。
        void Add(string? ring, Msg name, decimal total, decimal left)
        {
            if (total <= 0) return;
            var used = total - left;
            var expires = ring == "plan" ? Parse.Millis(usage?.Num("expiresAt")) : null;
            if (ring is not null) snapshot.Windows.Add(new(ring, name, (double)(used / total * 100), null, null) { ExpiresAt = expires });
            snapshot.QuotaBalances.Add(new(ring == "plan" ? "included" : "total", "credits", left, ExpiresAt: expires));
            snapshot.Balances.Add(new(Msg.Of("provider.copilot.used", ("name", name)), $"{Parse.Credits((double)used)} / {Parse.Credits((double)total)} Credits", null));
        }
        // 服务器没给 `used` 时 CLI 会补成 0，所以看 `remaining`。
        if (usage?.Get("userQuota") is { } plan) Add("plan", Msg.Of("window.plan"), plan.AmountValue("total"), plan.AmountValue("remaining"));
        // 团队共用的。`cap` 是个人上限，剩余看共用的还剩多少；总量和官方面板一样算。
        if (usage?.Get("orgResourcePackage") is { } shared)
        {
            var left = Available(shared) ? shared.AmountValue("remaining") : 0;
            Add("organization", Msg.Of("provider.qoder.organization"), shared.AmountValue("used") + left, left);
        }
        if (usage?.Get("addOnQuota") is { } addOn) Add(null, Msg.Of("provider.qoder.addOn"), addOn.AmountValue("total"), addOn.AmountValue("remaining"));
        var packages = usage?.Items("dedicatedResourcePackages").Where(Available).Select(p => (Name: p.Need("name"), Item: p)).ToList() ?? [];
        foreach (var (i, (name, item)) in packages.Index())
            Add(null, name.Length == 0 ? Msg.Of("provider.qoder.package", ("number", i + 1)) : Msg.Quoted(packages.Count(p => p.Name == name) > 1 ? $"{name} {i + 1}" : name), item.AmountValue("total"), item.AmountValue("remaining"));
        return snapshot.Balances.Count > 0 ? (snapshot, usage?.Str("userId")) : throw Cli.NoQuota("Qoder");
        static bool Available(JsonElement e) => e.Bool("available") ?? throw new FormatException("available");
    }
}

/// Muse Code：只调用官方 CLI `muse usage`。
/// 命令见 https://dev.meta.ai/docs/muse-code/subscriptions.md ；`--json` 没写进文档，格式取自第三方样例，字段对不上就报错。
static partial class MuseProvider
{
    /// 官方安装脚本的位置。
    public static readonly string[] Tools = [@"%LOCALAPPDATA%\Programs\muse\muse.cmd"];

    public static async Task<ProviderSnapshot> Fetch(ProviderContext c)
    {
        var tool = CommandLine.Find(c.Source) ?? throw new ProviderException(Msg.Of("provider.muse.notFound"));
        Task<(int Code, string Output, string Errors)> Run(params string[] arguments) => CommandLine.Run(tool, "muse", c.ProbeDirectory, 30, [("MUSE_NO_AUTO_UPDATE", "1"), ("MUSE_LOGIN", "0"), ("NO_COLOR", "1")], arguments);
        // 旧版没有 usage 命令，会把它当成一句提问发出去：先看命令列表。
        if (!HasUsageCommand((await Run("--help")).Output)) throw new ProviderException(Msg.Of("provider.muse.outdated"));
        var (code, output, errors) = await Run("usage", "--json");
        return Read(code, output, errors, DateTimeOffset.Now);
    }

    public static bool HasUsageCommand(string help) => Usage().IsMatch(help);
    [GeneratedRegex(@"^ +usage +\S", RegexOptions.Multiline)] private static partial Regex Usage();

    public static ProviderSnapshot Read(int code, string output, string errors, DateTimeOffset now)
    {
        if (errors.Contains("not logged in", StringComparison.OrdinalIgnoreCase)) throw Cli.SignedOut("muse", "muse login");
        if (string.IsNullOrWhiteSpace(output)) throw new ProviderException(Cli.Reply("muse", CommandLine.Reason(code, errors)));
        using var doc = JsonDocument.Parse(output);
        var allowance = doc.RootElement.Get("allowance");
        var snapshot = new ProviderSnapshot(allowance?.Str("tier"), now);
        // `window` 是 5 小时那一个。0–100，超额时可能更大。
        foreach (var (id, field, label, seconds) in new[] { ("5h", "window", "window.fiveHour", 5 * 3600), ("weekly", "weekly", "window.weekly", 7 * 86400) })
            if (allowance?.Get(field) is { } window) snapshot.Windows.Add(new(id, Msg.Of(label), window.Number("usedPercent"), Parse.Millis(window.Num("resetsAtMs")), seconds));
        if (snapshot.Windows.Count > 0) return snapshot;
        // 没有额度时的原因，如 `no_allowance`。
        throw doc.RootElement.Str("reason") is { } reason ? new(Msg.Of("provider.muse.noAllowance", ("reason", reason))) : Cli.NoQuota("Muse Code");
    }
}
