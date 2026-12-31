using System.Globalization;
using System.Net;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace PulseBar;

public sealed record ProviderRegion(string Id, Msg Name, string Host);
/// 添加前逐条告诉用户“会做什么”。
public sealed record Disclosure(DisclosureKind Kind, Msg Title, Msg Detail);
public enum DisclosureKind { File, Key, Database, Command, Network }
/// `Previous` 是上一次成功的快照；`Manual` 表示用户手动刷新；`ProbeDirectory` 是跑官方 CLI 的专用目录。
/// `Syncing` 表示打开了和别的机器同步：要认出是不是同一个账号，重置卡没读到时留着上次的。
public sealed record ProviderContext(QuotaSource Source, string? Secret, ProviderSnapshot? Previous, bool Manual, string ProbeDirectory, bool Syncing = false)
{
    /// 账号读不到时标识为空，不能用别的值代替，否则会把两个账号当成一个。
    /// `site` 只在和来源选的站点不同时给。
    public string? AccountKey(string? account, string? site = null) => string.IsNullOrEmpty(account) ? null : SyncId.Account(Source.Provider, site ?? Source.Site?.Id ?? "", account);
}

/// 在添加页归到哪一类。
public enum ProviderCategory { CodingTool, ChinaPlan, ModelAPI }

/// 一家厂商。`Key` 不为空表示要用户填 API key，否则读本机登录，添加前先列出 `Disclosures`。
public sealed record ProviderInfo(string Id, string Name, string Brand, ProviderCategory Category, Func<ProviderContext, Task<ProviderSnapshot>> Fetch)
{
    public bool IsBalance { get; init; }
    /// 只查得到花了多少，没有余额和上限（OpenAI API、Claude API）。不画环，不算剩余，不提醒；
    /// 也不能填 `Amounts`，走势是按余额下降推算花费的。
    public bool IsSpending { get; init; }
    public (Msg Label, string Placeholder, string Help)? Key { get; init; }
    public ProviderRegion[] Regions { get; init; } = [];
    /// key 发往的网址；为空就是所选站点的。
    public string? ApiHost { get; init; }
    /// 要用哪种 key、权限有多大，写在 key 输入框下面。
    public Msg? KeyNote { get; init; }
    public Func<string, Disclosure[]> Disclosures { get; init; } = _ => [];
    /// 命令行工具的默认位置，和在 PATH 里找时用的文件名。
    public string[] Tools { get; init; } = [];
    public string[] Commands { get; init; } = [];
    /// 装了这个应用就会有的目录。能从登录目录、命令行工具看出来的不用写。
    public string[] Folders { get; init; } = [];
    /// 添加时预填的刷新间隔；为空就跟随通用设置。
    public int? SuggestedMinutes { get; init; }
    /// 搜索用的别名：公司名、产品名，和名称不同但用户会输入的。
    public string[] Keywords { get; init; } = [];
    public bool HasRoot => Id is "claude" or "codex";
    public string Summary => I18n.t($"provider.{Id}.summary");

    /// 这台电脑上有没有装：只看默认目录和程序文件在不在，不打开，也不运行。
    /// WSL 里的不看：访问没运行的发行版会把它启动。
    public bool IsInstalled
    {
        get
        {
            static bool Here(string path) => Wsl.DistroOf(path) is null;
            return Folders.Concat(HasRoot ? [DefaultRoot(Id)] : []).Where(Here).Any(Directory.Exists) || CommandLine.Places(this).Where(Here).Any(File.Exists);
        }
    }

    /// 按空格拆成几个词，每个词都要在名称、别名或站点里出现；不分大小写和全半角。没输入时都算匹配。
    public bool Matches(string query)
    {
        const CompareOptions loose = CompareOptions.IgnoreCase | CompareOptions.IgnoreNonSpace | CompareOptions.IgnoreWidth;
        string[] texts = [Name, .. Keywords, .. Regions.Select(r => r.Name.Text)];
        return query.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries).All(word => texts.Any(x => CultureInfo.InvariantCulture.CompareInfo.IndexOf(x, word, loose) >= 0));
    }

    static string Profile => Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
    static string AppData(string name) => Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), name);
    internal static string GrokBotHome => AppData("Grok Bot");
    /// Grok Build（原 Cursor）改名后数据目录没变，见 docs.grok.com 的 build/agents-window/enterprise/endpoint-security。
    internal static string GrokBuildHome => AppData("Cursor");

    public static string DefaultRoot(string provider) => provider switch
    {
        "claude" => Path.Combine(Profile, ".claude"),
        "codex" => ToolRoot(Environment.GetEnvironmentVariable("CODEX_HOME"), ".codex"),
        _ => "",
    };

    /// 工具允许用环境变量（例如 `CODEX_HOME`）换数据目录，额度和用量日志都从那里读。写法统一，才能按目录对上用量来源。
    public static string ToolRoot(string? custom, string folder) => string.IsNullOrEmpty(custom) ? Path.Combine(Profile, folder) : Path.TrimEndingDirectorySeparator(Path.GetFullPath(custom));

    static Disclosure D(DisclosureKind kind, Msg title, string detail) => new(kind, title, Msg.Of(detail));
    static ProviderRegion China(string host, string shown, string key = "provider.regionChina") => new("china", Msg.Of(key, ("host", shown)), host);
    static ProviderRegion International(string host, string shown) => new("international", Msg.Of("provider.regionInternational", ("host", shown)), host);

    /// 添加页每一类里按这个先后排。
    public static readonly ProviderInfo[] All =
    [
        new("claude", "Claude", "claude", ProviderCategory.CodingTool, ClaudeProvider.Fetch) { Keywords = ["Anthropic"], Disclosures = root => [
            D(DisclosureKind.File, Msg.Of("provider.claude.file.title", ("path", Path.Combine(root, ".credentials.json"))), "provider.claude.file.detail"),
            D(DisclosureKind.File, Msg.Of("provider.claude.file.title", ("path", ClaudeProvider.AccountPath(root))), "provider.claude.account.detail"),
            D(DisclosureKind.File, Msg.Of("provider.claude.version.title"), "provider.claude.version.detail"),
            D(DisclosureKind.Network, Msg.Of("provider.claude.network.title"), "provider.claude.network.detail")] },
        new("codex", "Codex", "codex", ProviderCategory.CodingTool, CodexProvider.Fetch) { Keywords = ["OpenAI", "ChatGPT"], Disclosures = root => [
            D(DisclosureKind.File, Msg.Of("provider.codex.file.title", ("path", Path.Combine(root, "auth.json"))), "provider.codex.file.detail"),
            D(DisclosureKind.Network, Msg.Of("provider.codex.usage.title"), "provider.codex.usage.detail"),
            D(DisclosureKind.Network, Msg.Of("provider.codex.resets.title"), "provider.codex.resets.detail")] },
        new("antigravity", "Antigravity", "antigravity", ProviderCategory.CodingTool, AntigravityProvider.Fetch)
        {
            Keywords = ["Google", "Gemini", "agy"], Tools = [@"%LOCALAPPDATA%\agy\bin\agy.exe", @"%USERPROFILE%\.local\bin\agy.exe"], Commands = ["agy.exe"],
            Disclosures = _ => [D(DisclosureKind.Command, Msg.Of("provider.antigravity.command.title"), "provider.antigravity.command.detail")],
        },
        new("grokbot", "Grok Build / Grok Bot", "cursor", ProviderCategory.CodingTool, GrokBotProvider.Fetch) { Folders = [GrokBotHome, GrokBuildHome], Keywords = ["Cursor", "xAI", "The X Subscription"], Disclosures = _ => [
            D(DisclosureKind.File, Msg.Of("win.readFile", ("path", Path.Combine(GrokBotHome, "sand-secrets.json"))), "provider.grokbot.file.detail"),
            D(DisclosureKind.Key, Msg.Of("provider.grokbot.keychain.title"), "provider.grokbot.keychain.detail"),
            D(DisclosureKind.Database, Msg.Of("provider.grokbot.database.title"), "provider.grokbot.database.detail"),
            D(DisclosureKind.Network, Msg.Of("provider.grokbot.network.title"), "provider.grokbot.network.detail")] },
        new("grokcli", "Grok CLI", "grok", ProviderCategory.CodingTool, GrokCliProvider.Fetch)
        {
            Keywords = ["xAI", "SuperGrok"], Tools = GrokCliProvider.Tools, Commands = ["grok.exe", "grok.cmd"], SuggestedMinutes = 10,
            Disclosures = _ => [D(DisclosureKind.Command, Msg.Of("provider.cli.title", ("command", "grok agent stdio")), "provider.grokcli.detail")],
        },
        new("copilot", "GitHub Copilot", "copilot", ProviderCategory.CodingTool, CopilotProvider.Fetch)
        {
            Tools = CopilotProvider.Tools, Commands = ["copilot.exe", "copilot.cmd"], SuggestedMinutes = 10, // 每次都要启动一个程序，额度又多是按月算的，不用跟着通用的间隔
            Disclosures = _ => [D(DisclosureKind.Command, Msg.Of("provider.copilot.command.title"), "provider.copilot.command.detail")],
        },
        new("factory", "Factory Droid", "factory", ProviderCategory.CodingTool, KeyProviders.Factory) { Keywords = ["Factory AI", "Droid Core"], Key = ("Factory API key", "fk-…", "https://app.factory.ai/settings/api-keys"), ApiHost = "api.factory.ai" },
        new("opencodego", "OpenCode Go", "opencode", ProviderCategory.CodingTool, KeyProviders.OpenCodeGo) { Keywords = ["Zen"], Key = ("OpenCode Go API key", "sk-…", "https://opencode.ai/docs/console/go/"), ApiHost = "opencode.ai" },
        new("commandcode", "Command Code", "commandcode", ProviderCategory.CodingTool, KeyProviders.CommandCode) { Key = ("Command Code API key", "user_…", "https://commandcode.ai/studio"), ApiHost = "api.commandcode.ai" },
        new("qoder", "Qoder", "qoder", ProviderCategory.CodingTool, QoderProvider.Fetch)
        {
            Keywords = ["qodercli"], Tools = QoderProvider.Tools, Commands = ["qodercli.cmd", "qodercli.exe"], SuggestedMinutes = 10,
            Disclosures = _ => [D(DisclosureKind.Command, Msg.Of("provider.cli.title", ("command", "qodercli --print --input-format stream-json")), "provider.qoder.detail")],
        },
        new("muse", "Muse Code", "muse", ProviderCategory.CodingTool, MuseProvider.Fetch)
        {
            Keywords = ["Meta"], Tools = MuseProvider.Tools, Commands = ["muse.cmd", "muse.exe"], SuggestedMinutes = 10,
            Disclosures = _ => [D(DisclosureKind.Command, Msg.Of("provider.cli.title", ("command", "muse usage --json")), "provider.muse.detail")],
        },
        new("kimi", "Kimi", "kimi", ProviderCategory.ChinaPlan, KeyProviders.Kimi)
        { Keywords = ["Moonshot", "月之暗面"], Key = ("Kimi Code API key", "sk-…", "https://www.kimi.com/code/console"), Regions = [China("api.kimi.com", "kimi.com", "provider.kimi.regionChina"), International("api.kimi.ai", "kimi.ai")] },
        new("glm", "GLM", "zai", ProviderCategory.ChinaPlan, KeyProviders.Glm)
        { Keywords = ["Z.ai", "Zhipu", "智谱"], Key = ("GLM Coding Plan API key", "xxxxxxxx.xxxxxxxx", "https://open.bigmodel.cn/usercenter/apikeys"), Regions = [China("open.bigmodel.cn", "open.bigmodel.cn"), International(KeyProviders.ZaiHost, KeyProviders.ZaiHost)] },
        new("minimax", "MiniMax", "minimax", ProviderCategory.ChinaPlan, KeyProviders.MiniMax)
        { Keywords = ["稀宇"], Key = (Msg.Of("provider.minimax.keyLabel"), "eyJ…", "https://platform.minimaxi.com/user-center/payment/token-plan"), Regions = [China("api.minimaxi.com", "minimaxi.com"), International("api.minimax.io", "minimax.io")] },
        new("mimo", "Xiaomi MiMo", "mimo", ProviderCategory.ChinaPlan, KeyProviders.MiMo)
        {
            Keywords = ["小米"], Key = (Msg.Of("provider.mimo.keyLabel"), "tp-… / sk-…", "https://mimo.mi.com/platform/console/plan-manage"),
            ApiHost = "xiaomimimo.com", // 按量付费的 key 不发给所选站点，写两种 key 共同的域名
            Regions = [China("token-plan-cn.xiaomimimo.com", "token-plan-cn"), new("singapore", Msg.Of("provider.mimo.regionSingapore", ("host", "token-plan-sgp")), "token-plan-sgp.xiaomimimo.com"),
                new("europe", Msg.Of("provider.mimo.regionEurope", ("host", "token-plan-ams")), "token-plan-ams.xiaomimimo.com")],
        },
        new("ark", "Volcengine Ark", "volcengine", ProviderCategory.ChinaPlan, ArkProvider.Fetch)
        {
            Keywords = ["火山方舟", "火山引擎", "豆包", "Doubao", "arkcli", "Coding Plan", "Agent Plan"], Tools = ArkProvider.Tools, Commands = ["arkcli.exe", "arkcli.cmd"],
            Disclosures = _ => [D(DisclosureKind.Command, Msg.Of("provider.ark.command.title"), "provider.ark.command.detail")],
        },
        new("stepfun", "StepFun", "stepfun", ProviderCategory.ChinaPlan, KeyProviders.StepFun) { Keywords = ["阶跃星辰", "Step Plan"], Key = ("Step API key", "", "https://platform.stepfun.com/interface-key"), ApiHost = "api.stepfun.com" },
        new("bailian", "Aliyun Bailian", "bailian", ProviderCategory.ChinaPlan, BailianProvider.Fetch)
        {
            Keywords = ["百炼", "阿里云", "Alibaba Cloud", "Model Studio", "Coding Plan", "Token Plan"], Tools = BailianProvider.Tools, Commands = ["bl.cmd", "bl.exe"], SuggestedMinutes = 10,
            Disclosures = _ => [D(DisclosureKind.Command, Msg.Of("provider.cli.title", ("command", "bl usage coding-plan / token-plan --output json")), "provider.bailian.detail")],
        },
        new("qwencloud", "Qwen Cloud", "qwen", ProviderCategory.ChinaPlan, QwenCloudProvider.Fetch)
        {
            Keywords = ["通义千问", "千问", "qwencloud"], Tools = QwenCloudProvider.Tools, Commands = ["qwencloud.cmd", "qwencloud.exe"], SuggestedMinutes = 10,
            Disclosures = _ => [D(DisclosureKind.Command, Msg.Of("provider.cli.title", ("command", "qwencloud subscription tokenplan status")), "provider.qwencloud.detail")],
        },
        new("openaiapi", "OpenAI API", "codex", ProviderCategory.ModelAPI, KeyProviders.OpenAIApi)
        {
            IsSpending = true, Key = (Msg.Of("provider.spending.keyLabel", ("provider", "OpenAI")), "sk-admin-…", "https://platform.openai.com/settings/organization/admin-keys"),
            ApiHost = "api.openai.com", KeyNote = Msg.Of("provider.openaiapi.keyNote"), SuggestedMinutes = 15, // 花费按天汇总，不用查得太勤
        },
        new("claudeapi", "Claude API", "claude", ProviderCategory.ModelAPI, KeyProviders.ClaudeApi)
        {
            IsSpending = true, Keywords = ["Anthropic"], Key = (Msg.Of("provider.spending.keyLabel", ("provider", "Claude")), "sk-ant-admin…", "https://platform.claude.com/settings/admin-keys"),
            ApiHost = "api.anthropic.com", KeyNote = Msg.Of("provider.claudeapi.keyNote"), SuggestedMinutes = 15, // 官方几个小时才更新一次
        },
        // 两个站的账号、key 和余额互不相通。
        new("moonshot", "Kimi Open Platform", "moonshot", ProviderCategory.ModelAPI, KeyProviders.Moonshot)
        {
            IsBalance = true, Keywords = ["Moonshot", "月之暗面", "Kimi 开放平台"], Key = (Msg.Of("provider.moonshot.keyLabel"), "sk-…", "https://platform.kimi.com/console/api-keys"),
            Regions = [China("api.moonshot.cn", "platform.kimi.com", "provider.kimi.regionChina"), International("api.moonshot.ai", "platform.kimi.ai")],
        },
        new("deepseek", "DeepSeek", "deepseek", ProviderCategory.ModelAPI, KeyProviders.DeepSeek)
        { IsBalance = true, Keywords = ["深度求索"], Key = ("DeepSeek API key", "sk-…", "https://platform.deepseek.com/api_keys"), ApiHost = "api.deepseek.com" },
        new("openrouter", "OpenRouter", "openrouter", ProviderCategory.ModelAPI, KeyProviders.OpenRouter) { IsBalance = true, Key = ("OpenRouter API key", "sk-or-v1-…", "https://openrouter.ai/settings/management-keys"), ApiHost = "openrouter.ai" },
        new("ollama", "Ollama Cloud", "ollama", ProviderCategory.ModelAPI, KeyProviders.Ollama) { Key = ("Ollama API key", "", "https://ollama.com/settings/keys"), ApiHost = "ollama.com" },
        new("mistral", "Mistral", "mistral", ProviderCategory.ModelAPI, KeyProviders.Mistral) { Keywords = ["Vibe", "Le Chat"], Key = ("Mistral API key", "", "https://console.mistral.ai/api-keys"), ApiHost = "api.mistral.ai" },
        new("xai", "xAI API", "xai", ProviderCategory.ModelAPI, KeyProviders.XAI) { IsBalance = true, Keywords = ["Grok API"], Key = (Msg.Of("provider.xai.keyLabel"), "", "https://docs.x.ai/developers/management-api-guide"), ApiHost = "management-api.x.ai" },
        new("sakana", "Sakana AI", "sakana", ProviderCategory.ModelAPI, KeyProviders.Sakana) { Keywords = ["SakanaCode"], Key = ("Sakana AI API key", "", "https://platform.sakana.ai"), ApiHost = "api.sakana.ai" },
    ];

    /// 统一入口：解析不了的返回算“格式变了”。登录凭据只读，不刷新、不写回。
    public static async Task<ProviderSnapshot> Load(ProviderContext context)
    {
        var name = context.Source.Info.Name;
        try { return await context.Source.Info.Fetch(context); }
        catch (Exception e) when (e is JsonException or FormatException or InvalidOperationException or OverflowException)
        { throw Changed(Msg.Of("error.payload", ("what", Msg.Of("provider.payload.usage", ("provider", name))), ("problem", Problem(e)))); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { throw new ProviderException(Msg.From(e)); }
    }

    /// 不联网就能读到的账号标识，没有就为空。刚打开同步时，补到以前的快照上。
    public static string? LocalAccountKey(ProviderContext context) => context.Source.Provider == "claude" ? ClaudeProvider.LocalAccountKey(context) : null;

    internal static Msg Problem(Exception e) => e is JsonException ? Msg.Of("error.decode.notJSON") : e is FormatException ? Msg.Of("error.decode.missingField", ("field", e.Message)) : Msg.Of("error.decode.unknown");

    /// 读凭据一类的小文件，读不了时说清楚是哪个。
    internal static byte[] ReadFile(string path)
    {
        try { return File.ReadAllBytes(path); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { throw new ProviderException(Msg.Of("error.file.unreadable", ("path", path), ("reason", Msg.Reason(e)))); }
    }

    internal static ProviderException Changed(Msg what) => new(Msg.Of("error.responseChanged", ("what", what)));
}

/// 一次请求的结果；非 2xx 也返回，由 `Ok` 统一转成错误。
readonly record struct HttpReply(int Status, byte[] Body, string Host, DateTimeOffset RetryAt)
{
    public System.Net.Http.Headers.HttpResponseHeaders? Headers { get; init; }

    static readonly HttpClient http = new(new SocketsHttpHandler { UseCookies = false, AutomaticDecompression = DecompressionMethods.All, AllowAutoRedirect = false })
    { Timeout = TimeSpan.FromSeconds(20) };

    public static Task<HttpReply> Get(string url, params (string, string)[] headers) => Send(HttpMethod.Get, url, null, headers);

    public static async Task<HttpReply> Send(HttpMethod method, string url, string? json, params (string, string)[] headers)
    {
        using var request = new HttpRequestMessage(method, url);
        if (json is not null) request.Content = new StringContent(json, Encoding.UTF8, "application/json");
        foreach (var (name, value) in headers) request.Headers.TryAddWithoutValidation(name, value);
        if (!request.Headers.Contains("Accept")) request.Headers.TryAddWithoutValidation("Accept", "application/json");
        if (!request.Headers.Contains("User-Agent")) request.Headers.TryAddWithoutValidation("User-Agent", "PulseBar");
        var host = request.RequestUri!.Host;
        try
        {
            using var response = await http.SendAsync(request);
            var after = response.Headers.RetryAfter;
            var now = DateTimeOffset.Now;
            var at = after?.Date is { } date && date > now ? date : now + (after?.Delta is { } d && d > TimeSpan.Zero ? d : TimeSpan.FromMinutes(5));
            return new((int)response.StatusCode, await response.Content.ReadAsByteArrayAsync(), host, at) { Headers = response.Headers };
        }
        catch (TaskCanceledException) { throw TimedOut(host); }
        catch (HttpRequestException e) { throw Failed(e.HttpRequestError, host); }
    }

    public static ProviderException TimedOut(string host) => new(Msg.Of("error.network.timeout", ("host", host)));
    public static ProviderException Failed(HttpRequestError error, string host)
    {
        var kind = error switch { HttpRequestError.NameResolutionError => "dns", HttpRequestError.ConnectionError or HttpRequestError.ResponseEnded => "refused", HttpRequestError.SecureConnectionError => "tls", _ => "other" };
        return new(Msg.Of("error.network." + kind, ("host", host), ("code", error)));
    }

    public static ProviderException Limited(DateTimeOffset retryAt) => new(Msg.Of("error.rateLimited", ("time", retryAt.Wall().ToString("HH:mm", CultureInfo.InvariantCulture))), retryAt);

    public JsonDocument Ok(Msg authHint) => Status switch
    {
        >= 200 and < 300 => JsonDocument.Parse(Body),
        401 or 403 => throw new ProviderException(authHint),
        429 => throw Limited(RetryAt),
        _ => throw new ProviderException(Msg.Of("error.http", ("host", Host), ("status", Status))),
    };
}

static partial class Parse
{
    /// 小数秒可以是任意位数（Kimi 会给到纳秒）。
    public static DateTimeOffset? Iso(string? text) => text is not null
        && DateTimeOffset.TryParse(Fraction().Replace(text, "$1"), CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal, out var d) && d.Year > 1970 ? d : null;
    public static DateTimeOffset? Epoch(double? seconds) => seconds is > 0 ? DateTimeOffset.FromUnixTimeMilliseconds((long)(seconds.Value * 1000)) : null;
    public static DateTimeOffset? Millis(double? ms) => Epoch(ms / 1000);
    public static IEnumerable<JsonElement> Items(this JsonElement e, string name) => e.Get(name) is { ValueKind: JsonValueKind.Array } a ? a.EnumerateArray() : [];

    /// 不能折成钱的点数，最多两位小数。
    public static string Credits(double value) => value.ToString("#,0.##", CultureInfo.InvariantCulture);

    public static string Money(decimal value, string? currency)
    {
        // 欠费时是负数，负号写在货币符号前面。
        var (sign, n) = (value < 0 ? "-" : "", Math.Abs(value).ToString("N2", CultureInfo.InvariantCulture));
        return sign + currency?.ToUpperInvariant() switch { "CNY" => "¥" + n, "USD" or null => "$" + n, var c => $"{n} {c}" };
    }

    [GeneratedRegex(@"(\.\d{7})\d+")] private static partial Regex Fraction();
}

static partial class ClaudeProvider
{
    /// 读不到本机版本时用的版本号。服务端会核对版本，太旧就不返回重置卡。
    const string FallbackVersion = "2.1.340";
    static readonly TimeSpan BackgroundReset = TimeSpan.FromMinutes(60), ManualReset = TimeSpan.FromMinutes(15);

    /// 重置卡查询限流很严：后台满 60 分钟、手动满 15 分钟才附带一次，其余时候沿用上次的结果。
    /// 例外：发现刚用了重置卡，旧的张数已经不对，马上补查一次，见 `RereadResets`。
    public static bool ShouldQueryResets(bool enabled, ProviderSnapshot? previous, bool manual, DateTimeOffset now) =>
        enabled && previous?.ResetsRetryAt is null && (previous?.ResetsFetchedAt is not { } last || now - last >= (manual ? ManualReset : BackgroundReset));

    /// 两次读数之间有没有用过重置卡，和周期历史用同一套判断。
    static bool UsedResetCard(ProviderSnapshot previous, ProviderSnapshot current) => current.Windows.Any(w =>
        previous.Windows.FirstOrDefault(o => o.Id == w.Id) is { } old
        && CycleProgress.Start(old.UsedPercent, old.ResetsAt, old.DurationSeconds, previous.FetchedAt) is var progress
        && progress.Contains(w.UsedPercent, w.ResetsAt, w.DurationSeconds, current.FetchedAt)
        && progress.Add(w.UsedPercent, w.ResetsAt, w.DurationSeconds).ResetUses > 0);

    /// 服务端不接受重置卡参数：400，或与权限无关的 403。
    static bool RejectsResets(HttpReply reply) => reply.Status == 400 || reply.Status == 403 && !Encoding.UTF8.GetString(reply.Body).Contains("user:profile");

    public static Task<ProviderSnapshot> Fetch(ProviderContext c) => Fetch(c, DateTimeOffset.Now, (token, resets) => HttpReply.Get("https://api.anthropic.com/api/oauth/usage" + (resets ? "?cedar_ember=1" : ""),
        ("Authorization", "Bearer " + token), ("anthropic-beta", "oauth-2025-04-20"), ("User-Agent", resets ? $"claude-cli/{Version(c.Source.Directory)} (external, cli)" : "PulseBar")));

    /// `request` 发一次请求：令牌、要不要带重置卡参数。测试里换成假的回复。
    internal static async Task<ProviderSnapshot> Fetch(ProviderContext c, DateTimeOffset now, Func<string, bool, Task<HttpReply>> request)
    {
        var root = c.Source.Directory;
        var path = Path.Combine(root, ".credentials.json");
        // WSL 里的 .claude 也是默认目录，不用设 CLAUDE_CONFIG_DIR。
        if (!File.Exists(path)) throw new ProviderException(IsDefault(root) ? Msg.Of("provider.claude.notFound") : Msg.Of("provider.claude.notFoundIn", ("path", root)));
        string token; string? plan;
        using (var file = JsonDocument.Parse(ProviderInfo.ReadFile(path)))
        {
            var oauth = file.RootElement.Get("claudeAiOauth") ?? throw new ProviderException(Msg.Of("provider.claude.noSubscription"));
            if (Parse.Millis(oauth.Num("expiresAt")) < DateTimeOffset.Now) throw new ProviderException(Msg.Of("provider.claude.tokenExpired"));
            token = oauth.Need("accessToken");
            plan = oauth.Str("subscriptionType")?.ToLowerInvariant() switch
            {
                null or "" => null,
                "max" => oauth.Str("rateLimitTier") == "default_claude_max_20x" ? "ULTRA" : "MAX",
                var other => other.ToUpperInvariant(),
            };
        }
        var query = ShouldQueryResets(c.Source.ReadResets, c.Previous, c.Manual, now);
        var reply = await request(token, query);
        var rejected = false;
        // 带重置卡参数被拒时去掉它重试一次，额度照样能拿到。
        if (query && RejectsResets(reply)) (reply, rejected) = (await request(token, false), true);
        using var doc = reply.Ok(Msg.Of("provider.claude.loginInvalid"));
        var snapshot = Build(doc.RootElement, plan, c.Source.ReadResets, query, rejected, c.Previous, DateTimeOffset.Now);
        if (c.Source.ReadResets && !query && c.Previous is { } previous && (previous.Resets.Count > 0 && UsedResetCard(previous, snapshot) || now >= previous.ResetsRetryAt))
            snapshot = await RereadResets(() => request(token, true), doc.RootElement, snapshot);
        return c.Syncing ? snapshot with { AccountKey = LocalAccountKey(c) } : snapshot;
    }

    /// 用了重置卡以后补查张数。没查到时不显示旧的张数，也不自己扣减：不知道用的是哪种、用了几张。
    /// 额度已经读到了，补查失败不影响它。被限流就等到服务端给的时间，其他失败等下次刷新。
    static async Task<ProviderSnapshot> RereadResets(Func<Task<HttpReply>> request, JsonElement usage, ProviderSnapshot snapshot)
    {
        var pending = snapshot with { Resets = [], Notes = [Msg.Of("provider.claude.resetsPending")] };
        try
        {
            var reply = await request();
            if (RejectsResets(reply)) return Build(usage, snapshot.Plan, true, true, true, pending, DateTimeOffset.Now);
            using var latest = reply.Ok(Msg.Of("provider.claude.loginInvalid"));
            return Build(latest.RootElement, snapshot.Plan, true, true, false, pending, DateTimeOffset.Now);
        }
        catch (Exception e) when (e is ProviderException or JsonException or FormatException or InvalidOperationException)
        { return pending with { ResetsRetryAt = (e as ProviderException)?.RetryAt ?? pending.FetchedAt }; }
    }

    static bool IsDefault(string root) => root.Equals(ProviderInfo.DefaultRoot("claude"), StringComparison.OrdinalIgnoreCase) || Wsl.DistroOf(root) is not null && Path.GetFileName(root) == ".claude";

    /// Claude Code 把登录的账号写在 `.claude.json` 里：默认目录时在主目录下，另设目录时在那个目录里。
    public static string AccountPath(string root) => IsDefault(root) ? root + ".json" : Path.Combine(root, ".claude.json");

    public static string? LocalAccountKey(ProviderContext c) => c.AccountKey(Account(c.Source.Directory));

    /// 只用来认出是不是同一个账号，读不到不影响额度。
    internal static string? Account(string root)
    {
        try
        {
            using var file = JsonDocument.Parse(File.ReadAllBytes(AccountPath(root)));
            return file.RootElement.Get("oauthAccount") is { } a && a.Str("accountUuid") is { Length: > 0 } user && a.Str("organizationUuid") is { Length: > 0 } organization ? $"{user}/{organization}".ToLowerInvariant() : null;
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or JsonException or InvalidOperationException) { return null; }
    }

    /// Claude Code 在每条日志里都写了自己的版本，取最近那份日志里的，不用启动它。
    static string Version(string root)
    {
        try
        {
            var projects = new DirectoryInfo(Path.Combine(root, "projects"));
            if (!projects.Exists || projects.EnumerateFiles("*.jsonl", new EnumerationOptions { RecurseSubdirectories = true }).MaxBy(f => f.LastWriteTimeUtc) is not { } latest) return FallbackVersion;
            using var file = new FileStream(latest.FullName, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
            file.Position = Math.Max(0, file.Length - 65536);
            using var reader = new StreamReader(file);
            return VersionField().Matches(reader.ReadToEnd()).LastOrDefault()?.Groups[1].Value ?? FallbackVersion;
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return FallbackVersion; }
    }

    [GeneratedRegex("\"version\":\"(\\d+\\.\\d+\\.\\d+)\"")] private static partial Regex VersionField();

    public static ProviderSnapshot Build(JsonElement usage, string? plan, bool withResets, bool queried, bool rejected, ProviderSnapshot? previous, DateTimeOffset now)
    {
        var snapshot = ParseUsage(usage, plan, now);
        if (!withResets) return snapshot;
        if (!queried) return previous is null ? snapshot : snapshot with { Resets = previous.Resets, Notes = previous.Notes, ResetsFetchedAt = previous.ResetsFetchedAt, ResetsReadAt = previous.ResetsReadAt, ResetsRetryAt = previous.ResetsRetryAt };
        List<ResetCredit> resets = previous?.Resets ?? [];
        List<Msg> notes = [];
        var readAt = previous?.ResetsReadAt;
        if (rejected) notes.Add(Msg.Of("provider.claude.resetsRejected"));
        else if (usage.Get("cedar_ember") is { } cedar && cedar.Bool("eligible") is { } eligible)
        {
            (resets, readAt) = (Resets(cedar, now), now);
            if (!eligible) notes.Add(Msg.Of("provider.claude.resetsIneligible", ("reason", cedar.Str("ineligible_reason") is { } r ? (Msg)r : Msg.Of("error.noReason"))));
        }
        else notes.Add(Msg.Of("provider.claude.resetsMissing"));
        return snapshot with { Resets = resets, Notes = notes, ResetsFetchedAt = now, ResetsReadAt = readAt };
    }

    /// 只数现在能用的：没暂停、已开始、没过期。Fable 重置单独一组。
    static List<ResetCredit> Resets(JsonElement cedar, DateTimeOffset now)
    {
        if (cedar.Bool("eligible") != true) return [];
        return [.. cedar.Items("grants")
            .Select(g => (Fable: g.Bool("gives_back_weekly") == true, Left: (int)(g.Num("resets_left") ?? 0), Paused: g.Bool("paused") == true, Start: Parse.Iso(g.Str("starts_at")), End: Parse.Iso(g.Str("ends_at"))))
            .Where(g => !g.Paused && g.Left > 0 && !(g.Start > now) && !(g.End <= now))
            .GroupBy(g => g.Fable).OrderBy(g => g.Key)
            .Select(g => new ResetCredit(g.Key ? "Fable Reset" : "Limit Reset", g.Sum(x => x.Left), g.Min(x => x.End), Msg.Of(g.Key ? "provider.credit.refillsFable" : "provider.credit.refillsBoth")))];
    }

    static ProviderSnapshot ParseUsage(JsonElement usage, string? plan, DateTimeOffset now)
    {
        var snapshot = new ProviderSnapshot(plan, now);
        var week = usage.Get("seven_day");
        var weekReset = Parse.Iso(week?.Str("resets_at"));
        // Ultra 没有 5 小时窗口，这是正常情况。
        if (usage.Get("five_hour") is { } five && five.Num("utilization") is { } used5) snapshot.Windows.Add(new("5h", Msg.Of("window.fiveHour"), used5, Parse.Iso(five.Str("resets_at")), 5 * 3600));
        if (week?.Num("utilization") is { } used7) snapshot.Windows.Add(new("weekly", Msg.Of("window.weekly"), used7, weekReset, 7 * 86400));
        foreach (var limit in usage.Items("limits"))
        {
            var name = limit.Get("scope")?.Get("model")?.Str("display_name")?.Split(' ')[0];
            if (limit.Str("kind") != "weekly_scoped" || limit.Num("percent") is not { } percent || string.IsNullOrEmpty(name)) continue;
            var id = "model:" + name.ToLowerInvariant();
            if (snapshot.Windows.All(w => w.Id != id)) snapshot.Windows.Add(new(id, Msg.Of("window.model.weekly", ("name", name)), percent, Parse.Iso(limit.Str("resets_at")) ?? weekReset, 7 * 86400));
        }
        if (snapshot.Windows.Count == 0) throw ProviderInfo.Changed(Msg.Of("provider.claude.noWindows"));

        static decimal? Minor(JsonElement? m) => m is { } v && v.Num("amount_minor") is >= 0 and var a ? Scale(a, v.Num("exponent")) : null;
        static decimal Scale(double minor, double? places) => (decimal)(minor / Math.Pow(10, places ?? 2));
        decimal? used = null, cap = null;
        string? currency = null;
        if (usage.Get("spend") is { } spend && spend.Bool("enabled") == true && Minor(spend.Get("used")) is { } s) (used, cap, currency) = (s, Minor(spend.Get("limit")), spend.Get("used")!.Value.Str("currency"));
        else if (usage.Get("extra_usage") is { } extra && extra.Bool("is_enabled") == true && extra.Num("used_credits") is { } credits)
            (used, cap, currency) = (Scale(credits, extra.Num("decimal_places")), extra.Num("monthly_limit") is { } l ? Scale(l, extra.Num("decimal_places")) : null, extra.Str("currency"));
        if (used is { } u)
            snapshot.Balances.Add(new(Msg.Of("provider.claude.extraUsage"), Parse.Money(u, currency), cap is { } limitAmount ? Msg.Of("provider.claude.extraLimit", ("amount", Parse.Money(limitAmount, currency))) : Msg.Of("provider.claude.extraUnlimited")));
        return snapshot;
    }
}

static class CodexProvider
{
    public static async Task<ProviderSnapshot> Fetch(ProviderContext c)
    {
        var path = Path.Combine(c.Source.Directory, "auth.json");
        if (!File.Exists(path)) throw new ProviderException(Msg.Of("provider.codex.notFound", ("path", path)));
        List<(string, string)> headers;
        string? account;
        using (var file = JsonDocument.Parse(ProviderInfo.ReadFile(path)))
        {
            var tokens = file.RootElement.Get("tokens") ?? throw new ProviderException(Msg.Of("provider.codex.noSubscription"));
            headers = [("Authorization", "Bearer " + tokens.Need("access_token"))];
            if (tokens.Str("account_id") is { Length: > 0 } workspace) headers.Add(("ChatGPT-Account-Id", workspace));
            account = Account(tokens.Str("id_token"), tokens.Str("account_id"));
        }
        using var doc = (await HttpReply.Get("https://chatgpt.com/backend-api/wham/usage", [.. headers])).Ok(Msg.Of("provider.codex.loginInvalid"));
        var snapshot = Usage(doc.RootElement) with { AccountKey = c.AccountKey(account) };
        var available = doc.RootElement.Get("rate_limit_reset_credits")?.Num("available_count");
        if (available is not null) snapshot = snapshot with { ResetsReadAt = snapshot.FetchedAt };
        else if (c.Syncing) snapshot = snapshot.KeepResets(c.Previous);
        if (available is not (> 0 and var count)) return snapshot;
        DateTimeOffset? expiry = null;
        try
        {
            using var list = (await HttpReply.Get("https://chatgpt.com/backend-api/wham/rate-limit-reset-credits", [.. headers, ("OpenAI-Beta", "codex-1"), ("originator", "Codex Desktop")])).Ok(Msg.Of("provider.codex.loginInvalidShort"));
            expiry = Expiry(list.RootElement);
        }
        catch (ProviderException e) { snapshot.Notes.Add(Msg.Of("provider.credit.expiryUnreadable", ("reason", e.Msg))); }
        snapshot.Resets.Add(new(Msg.Of("provider.credit.reset"), (int)count, expiry, Msg.Of("provider.credit.refillsAll")));
        return snapshot;
    }

    /// 用户加工作区：同一个人在两个工作区里的额度是分开的。
    internal static string? Account(string? idToken, string? workspace) =>
        Jwt.Payload(idToken ?? "")?.Get("https://api.openai.com/auth")?.Str("chatgpt_user_id") is { Length: > 0 } user && workspace is { Length: > 0 } ? $"{user}/{workspace}" : null;

    /// `expires_at` 可能是 ISO 文字，也可能是秒级时间戳。
    public static DateTimeOffset? Expiry(JsonElement list) => list.Items("credits").Where(x => x.Str("status") is null or "available")
        .Select(x => Parse.Epoch(x.Num("expires_at")) ?? (x.Get("expires_at") is { ValueKind: JsonValueKind.String } s ? Parse.Iso(s.GetString()) : null)).Min();

    public static ProviderSnapshot Usage(JsonElement usage, DateTimeOffset? readAt = null)
    {
        var plan = usage.Str("plan_type");
        var now = readAt ?? DateTimeOffset.Now;
        var snapshot = new ProviderSnapshot(plan?.ToUpperInvariant(), now);
        void Add(JsonElement? window, string id, Msg? pool, double fallback)
        {
            if (window is not { } w || w.Num("used_percent") is not { } used) return;
            var reset = Parse.Epoch(w.Num("reset_at")) ?? (w.Num("reset_after_seconds") is { } s ? now.AddSeconds(s) : null);
            var duration = w.Num("limit_window_seconds") ?? fallback;
            snapshot.Windows.Add(new(id, QuotaWindow.LabelFor(duration, pool), used, reset, duration));
        }
        // 主窗口通常是 5 小时，但 Pro 的主窗口就是每周，按接口给的长度命名。
        var main = usage.Get("rate_limit");
        Add(main?.Get("primary_window"), "primary", null, 5 * 3600);
        Add(main?.Get("secondary_window"), "secondary", null, 7 * 86400);
        foreach (var extra in usage.Items("additional_rate_limits"))
        {
            var name = extra.Str("limit_name")?.Replace('_', ' ');
            if (name?.Contains("spark", StringComparison.OrdinalIgnoreCase) == true) name = "Spark";
            // 没有名字时的“额外”是窗口 id 的一部分，和 Mac 版一致，不能跟着语言变。
            var (id, pool) = (name ?? "额外", name is null ? Msg.Of("provider.codex.extraName") : Msg.Quoted(name));
            Add(extra.Get("rate_limit")?.Get("primary_window"), id + "-p", pool, 5 * 3600);
            Add(extra.Get("rate_limit")?.Get("secondary_window"), id + "-s", pool, 7 * 86400);
        }
        if (snapshot.Windows.Count == 0 && plan?.ToLowerInvariant() != "free") throw ProviderInfo.Changed(Msg.Of("provider.codex.noWindows"));
        if (usage.Get("credits") is { } credits)
        {
            if (credits.Bool("unlimited") == true) snapshot.Balances.Add(new("Credits", Msg.Of("provider.codex.creditsUnlimited"), null));
            else if (credits.Bool("has_credits") == true && credits.DecimalValue("balance") is { } balance)
            {
                snapshot.QuotaBalances.Add(new("total", "credits", balance));
                snapshot.Balances.Add(new("Credits", Math.Floor(balance).ToString("N0", CultureInfo.InvariantCulture), Msg.Of("provider.codex.creditsDetail")));
            }
        }
        return snapshot;
    }
}

/// 只调用官方 CLI `agy usage --json`，不直接读私有接口。
static partial class AntigravityProvider
{
    public static async Task<ProviderSnapshot> Fetch(ProviderContext c)
    {
        var tool = CommandLine.Find(c.Source) ?? throw new ProviderException(Msg.Of("provider.antigravity.notFound"));
        Directory.CreateDirectory(c.ProbeDirectory);
        // 输出里没有账号，只有日志里有。让它写到单独的文件，读到的就一定是这次查询的账号。
        var log = Path.Combine(c.ProbeDirectory, $"agy-{Guid.NewGuid()}.log");
        try
        {
            var (code, output, errors) = await Run(tool, c.ProbeDirectory, "--log-file", log, "usage", "--json");
            if (code != 0 && errors.Contains("flags provided but not defined"))
                (code, output, errors) = await Run(tool, c.ProbeDirectory, "usage", "--json"); // 旧版 agy 没有 --log-file：只是不显示账号
            if (code == 0)
            {
                var account = Account(log);
                return Read(output, DateTimeOffset.Now) with { Account = account, AccountKey = c.AccountKey(account?.ToLowerInvariant()) };
            }
            var message = (errors + output).Trim();
            throw new ProviderException(Msg.Of("provider.antigravity.exitCode", ("code", code), ("output", message[..Math.Min(200, message.Length)])));
        }
        finally
        {
            try { File.Delete(log); } catch (Exception e) when (e is IOException or UnauthorizedAccessException) { } // 删不掉不影响额度
        }
    }

    /// 日志里的登录邮箱，读不到就不显示。这不是官方承诺的格式，以后可能变。
    static string? Account(string log)
    {
        try { return SignedInAs().Matches(File.ReadAllText(log)).LastOrDefault()?.Groups[1].Value; }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return null; }
    }

    static Task<(int Code, string Output, string Errors)> Run(string tool, string directory, params string[] arguments) => CommandLine.Run(tool, "agy", directory, 25, [("AGY_CLI_DISABLE_AUTO_UPDATE", "true")], arguments);

    static readonly (string Id, string Kind, string Name, double Seconds)[] known =
    [
        ("gemini-5h", "scoped.fiveHour", "Gemini", 5 * 3600), ("gemini-weekly", "scoped.weekly", "Gemini", 7 * 86400),
        ("3p-5h", "pool.fiveHour", "Claude", 5 * 3600), ("3p-weekly", "pool.weekly", "Claude", 7 * 86400),
        ("gemini-argon-wtu-weekly", "scoped.weekly", "Argon", 7 * 86400),
    ];

    /// 输出前面可能夹杂提示文字，取最后一行 JSON。
    public static ProviderSnapshot Read(string text, DateTimeOffset now)
    {
        var line = text.Split('\n', StringSplitOptions.TrimEntries).LastOrDefault(l => l.StartsWith('{')) ?? throw ProviderInfo.Changed(Msg.Of("provider.antigravity.noJSON"));
        using var doc = JsonDocument.Parse(line);
        var root = doc.RootElement;
        if (root.Str("status")?.ToUpperInvariant() == "ERROR")
        {
            var error = root.Str("error");
            throw new ProviderException(error is null ? Msg.Of("provider.antigravity.unknownError") : SignedOut().IsMatch(error) ? Msg.Of("provider.antigravity.signedOut") : error);
        }
        var groups = root.Get("command")?.Get("data") is { } data && data.Get("groups") is not null ? data.Items("groups") : root.Items("groups");
        var buckets = groups.SelectMany(g => g.Items("buckets")).Where(b => b.Bool("disabled") != true).ToList();
        var snapshot = new ProviderSnapshot(null, now);
        foreach (var (id, label, name, seconds) in known)
            // 没有剩余比例的直接丢掉，不当作 0%。
            if (buckets.FirstOrDefault(b => (b.Str("bucketId") ?? b.Str("id")) == id) is { ValueKind: JsonValueKind.Object } b && (b.Num("remainingFraction") ?? b.Num("remaining_fraction")) is { } left)
                snapshot.Windows.Add(new(id, Msg.Of("window." + label, ("name", name)), (1 - left) * 100, Parse.Iso(b.Str("resetTime") ?? b.Str("reset_time")), seconds));
        return snapshot.Windows.Count > 0 ? snapshot : throw ProviderInfo.Changed(Msg.Of("provider.antigravity.noKnownQuota"));
    }

    [GeneratedRegex("sign in|signed in|login|unauthenticated|expired", RegexOptions.IgnoreCase)] private static partial Regex SignedOut();
    [GeneratedRegex(@"OAuth: authenticated successfully as (\S+@\S+)")] private static partial Regex SignedInAs();
}

/// Grok Build（2026-11-30 之前叫 Cursor）和 Grok Bot 用同一个账号。改名后登录文件和接口都没变，仍叫 Cursor。额度有两种结构：
/// - 旧套餐：Grok Bot 每周，加上 Grok Build 每月。
/// - 合并进 The X Subscription 的账号：只有一个共用的每周额度，月度接口里剩下的是旧数字；超出的部分按月记在 `usage-status`。
/// 字段的依据见 macOS 版的 GrokBotProvider.swift。令牌只读：先找 Grok Bot，再找 Grok Build。
static class GrokBotProvider
{
    const string SealedPrefix = "cursor-safe-storage:v1:", GrokBuild = "Grok Build / Cursor", UnifiedPrefix = "unified_";

    /// 一个接口的读数。`IsUnified`：账号合并进了 The X Subscription。
    public sealed record Reading(ProviderSnapshot Snapshot, bool IsUnified);

    public static async Task<ProviderSnapshot> Fetch(ProviderContext c)
    {
        var (token, app) = LoadToken();
        var payload = Jwt.Payload(token);
        if (Parse.Epoch(payload?.Num("exp")) <= DateTimeOffset.Now) throw new ProviderException(Msg.Of("provider.grokbot.loginExpired", ("app", app)));
        Task<(Reading?, ProviderException?)> week = Try(Weekly(token, app)), month = Try(Monthly(token, payload, app));
        return Combine(await week, await month) with { AccountKey = c.AccountKey(User(payload)) };
    }

    static async Task<(T? Value, ProviderException? Error)> Try<T>(Task<T> work) where T : class
    {
        try { return (await work, null); }
        catch (ProviderException e) { return (null, e); }
        catch (Exception e) when (e is JsonException or FormatException or InvalidOperationException) { return (null, ProviderInfo.Changed(ProviderInfo.Problem(e))); }
    }

    /// 两个读数各自独立：一个失败只记备注，两个都失败才算失败。
    public static ProviderSnapshot Combine((Reading? Value, ProviderException? Error) weekly, (Reading? Value, ProviderException? Error) monthly)
    {
        static ProviderSnapshot Noted(ProviderSnapshot snapshot, string key, ProviderException error) => snapshot with { Notes = [.. snapshot.Notes, Msg.Of(key, ("reason", error.Msg))] };
        // 合并的账号只有每周额度，没读到就是没有额度可看。
        if (weekly.Value is not { } week) return monthly.Value is { IsUnified: false } only ? Noted(only.Snapshot, "provider.grokbot.weeklyUnreadable", weekly.Error!) : throw weekly.Error!;
        if (monthly.Value is not { } month) return Noted(week.Snapshot, week.IsUnified ? "provider.grokbot.extraUnreadable" : "provider.grokbot.monthlyUnreadable", monthly.Error!);
        return week.Snapshot with
        {
            Plan = week.Snapshot.Plan ?? month.Snapshot.Plan, Windows = week.IsUnified ? week.Snapshot.Windows : [.. week.Snapshot.Windows, .. month.Snapshot.Windows],
            Balances = month.Snapshot.Balances, Notes = month.Snapshot.Notes,
        };
    }

    /// 令牌里的 `sub` 形如 `auth0|user_01ABC`，取最后一段。
    internal static string? User(JsonElement? payload) => payload?.Str("sub")?.Split('|')[^1];

    static async Task<Reading> Weekly(string token, string app)
    {
        var reply = await HttpReply.Send(HttpMethod.Post, "https://api2.cursor.sh/aiserver.v1.DashboardService/GetSandUsageStatus", "{}", ("Authorization", "Bearer " + token), ("connect-protocol-version", "1"));
        using var doc = reply.Ok(Msg.Of("provider.grokbot.loginInvalid", ("app", app)));
        return ReadWeekly(doc.RootElement, DateTimeOffset.Now);
    }

    public static Reading ReadWeekly(JsonElement usage, DateTimeOffset now)
    {
        if (usage.Bool("usesPooledEnterpriseAllowance") == true) throw new ProviderException(Msg.Of("provider.grokbot.enterprise"));
        if (usage.Bool("hasNonZeroIncludedLimit") == false) throw new ProviderException(Msg.Of("provider.grokbot.notIncluded"));
        if (usage.Num("usagePercent") is not (>= 0 and var percent)) throw ProviderInfo.Changed(Msg.Of("provider.grokbot.noPercent"));
        // 时间可能是 ISO 文字，也可能是写成文字的毫秒数。
        var reset = usage.Num("nextResetTimestampUtc") is { } n ? (n > 1e11 ? Parse.Millis(n) : Parse.Epoch(n)) : Parse.Iso(usage.Str("nextResetTimestampUtc"));
        var plan = usage.Str("grokPlanLabel")?.Trim();
        var unified = usage.Bool("isUnified") == true;
        return new(new(string.IsNullOrEmpty(plan) ? null : plan.ToUpperInvariant(), now)
        { Windows = [new("grokbot-weekly", Msg.Of(unified ? "window.weekly" : "window.grokBot.weekly"), Math.Min(percent, 100), reset, 7 * 86400)] }, unified);
    }

    static async Task<Reading> Monthly(string token, JsonElement? payload, string app)
    {
        if (User(payload) is not { Length: > 0 } user) throw new ProviderException(Msg.Of("provider.grokbot.noUserID", ("app", app)));
        async Task<JsonDocument> Get(string path) => (await HttpReply.Get("https://cursor.com/api/" + path, ("Cookie", $"WorkosCursorSessionToken={user}%3A%3A{token}"))).Ok(Msg.Of("provider.grokbot.loginInvalid", ("app", app)));
        using var doc = await Get("usage-summary");
        if (!IsUnified(doc.RootElement)) return new(ReadMonthly(doc.RootElement, DateTimeOffset.Now), false);
        var snapshot = new ProviderSnapshot(doc.RootElement.Str("membershipType")![UnifiedPrefix.Length..].ToUpperInvariant(), DateTimeOffset.Now);
        // 合并后 usage-summary 里的按量付费一直是 0，要另外查。
        async Task<List<Balance>> Extra() { using var status = await Get("dashboard/v2/usage-status?scope=user"); return ReadExtra(status.RootElement); }
        var (extra, error) = await Try(Extra());
        return new(extra is not null ? snapshot with { Balances = extra } : snapshot with { Notes = [Msg.Of("provider.grokbot.extraUnreadable", ("reason", error!.Msg))] }, true);
    }

    public static bool IsUnified(JsonElement summary) => summary.Str("membershipType")?.StartsWith(UnifiedPrefix, StringComparison.OrdinalIgnoreCase) == true;

    /// 超出每周额度、从预付余额里扣的部分。没开通时没有这一项。
    public static List<Balance> ReadExtra(JsonElement status) =>
        status.Str("availability") == "available" && status.Get("monthlyUsage") is { } month && month.Bool("additionalUsageOff") != true && month.Num("limitCents") != 0
            ? [OnDemand(month.Num("usedCents") ?? throw new FormatException("usedCents"), month.Num("limitCents"))] : [];

    static Balance OnDemand(double cents, double? limit) => new(Msg.Of("provider.grokbot.onDemandUsed"), Parse.Money((decimal)cents / 100, "USD"),
        limit is { } cap ? Msg.Of("provider.grokbot.onDemandLimit", ("amount", Parse.Money((decimal)cap / 100, "USD"))) : null);

    public static ProviderSnapshot ReadMonthly(JsonElement summary, DateTimeOffset now)
    {
        var snapshot = new ProviderSnapshot(summary.Str("membershipType")?.ToUpperInvariant(), now);
        DateTimeOffset? start = Parse.Iso(summary.Str("billingCycleStart")), end = Parse.Iso(summary.Str("billingCycleEnd"));
        double? duration = end > start ? (end - start)!.Value.TotalSeconds : null;
        void Add(string id, Msg label, double? used) { if (used is >= 0 and var u) snapshot.Windows.Add(new(id, label, u, end, duration)); }
        static double? Ratio(JsonElement e) => e.Num("used") is { } used && e.Num("limit") is > 0 and var limit ? used / limit * 100 : null;
        var own = summary.Get("individualUsage");
        if (own?.Get("plan") is { } plan)
        {
            Add("monthly", Msg.Of("window.monthlyTotal"), plan.Num("totalPercentUsed") ?? Ratio(plan));
            Add("auto", "Auto", plan.Num("autoPercentUsed"));
            Add("api", "API", plan.Num("apiPercentUsed"));
        }
        else if (own?.Get("overall") is { } overall && overall.Bool("enabled") == true) Add("monthly", Msg.Of("window.monthlySpend"), Ratio(overall)); // 企业席位只有以美分计的花费和上限
        if (own?.Get("onDemand") is { } extra && extra.Bool("enabled") == true && extra.Num("used") is { } spent) snapshot.Balances.Add(OnDemand(spent, extra.Num("limit")));
        if (snapshot.Windows.Count == 0 && summary.Bool("isUnlimited") != true) throw ProviderInfo.Changed(Msg.Of("provider.grokbot.noMonthlyQuota"));
        return snapshot;
    }

    static (string Token, string App) LoadToken()
    {
        var secrets = Path.Combine(ProviderInfo.GrokBotHome, "sand-secrets.json");
        if (File.Exists(secrets)) return (SafeStorage.Decrypt(SealedToken(ProviderInfo.ReadFile(secrets)), ProviderInfo.GrokBotHome, "Grok Bot"), "Grok Bot");
        var database = Path.Combine(ProviderInfo.GrokBuildHome, "User", "globalStorage", "state.vscdb");
        if (!File.Exists(database)) throw new ProviderException(Msg.Of("provider.grokbot.notFound"));
        string? value;
        try
        {
            using var db = Sql.Open(database, readOnly: true);
            using var command = Sql.Command(db, "SELECT value FROM ItemTable WHERE key = ?1", "cursorAuth/accessToken");
            value = (command.ExecuteScalar() switch { string s => s, byte[] b => Encoding.UTF8.GetString(b), _ => null })?.Trim('"', ' ', '\n');
        }
        catch (Microsoft.Data.Sqlite.SqliteException e) { throw new ProviderException(Msg.Of("error.database.cannotOpen", ("path", database), ("reason", Msg.Reason(e)))); }
        if (string.IsNullOrEmpty(value)) throw new ProviderException(Msg.Of("provider.grokbot.signedOut", ("app", GrokBuild)));
        return (value.StartsWith(SealedPrefix) ? SafeStorage.Decrypt(value[SealedPrefix.Length..], ProviderInfo.GrokBuildHome, GrokBuild) : value, GrokBuild);
    }

    /// `cursor-accounts` 是一段 JSON 文字：`{"active": id, "accounts": {id: {"cursor-access-token": 密文}}}`。
    public static string SealedToken(byte[] raw)
    {
        using var file = JsonDocument.Parse(raw);
        if (file.RootElement.Str("cursor-accounts") is { } json)
        {
            using var accounts = JsonDocument.Parse(json);
            if (accounts.RootElement.Str("active") is { } active && accounts.RootElement.Get("accounts")?.Get(active)?.Str("cursor-access-token") is { Length: > 0 } token) return token;
        }
        throw new ProviderException(Msg.Of("provider.grokbot.signedOut", ("app", "Grok Bot")));
    }
}

static class Jwt
{
    /// 令牌的内容部分，只读字段，不校验签名。
    public static JsonElement? Payload(string token)
    {
        if (token.Split('.') is not [_, var body, ..]) return null;
        body = body.Replace('-', '+').Replace('_', '/');
        try { return JsonDocument.Parse(Convert.FromBase64String(body.PadRight((body.Length + 3) / 4 * 4, '='))).RootElement; }
        catch (Exception e) when (e is FormatException or JsonException) { return null; }
    }
}

/// 用户填 API key 的几家；后加的在 MoreProviders.cs。
static partial class KeyProviders
{
    public const string ZaiHost = "api.z.ai";

    static (string, string) Auth(ProviderContext c) => ("Authorization", "Bearer " + Key(c));
    static string Key(ProviderContext c) => c.Secret?.Trim() is { Length: > 0 } key ? key : throw new ProviderException(Msg.Of("error.missingKey", ("provider", c.Source.Info.Name)));
    /// 填 key 的几家，key 就是账号。
    static ProviderSnapshot Known(ProviderContext c, ProviderSnapshot snapshot) => snapshot with { AccountKey = c.AccountKey(c.Secret?.Trim()) };
    static Msg Rejected(string provider) => Msg.Of("provider.keyRejectedCheckRegion", ("provider", provider));
    static Msg Reply(string provider, Msg? reason) => Msg.Of("error.vendorReply", ("provider", provider), ("reason", reason ?? Msg.Of("error.noReason")));

    // MARK: Kimi

    public static async Task<ProviderSnapshot> Kimi(ProviderContext c)
    {
        using var doc = (await HttpReply.Get($"https://{c.Source.Site!.Host}/coding/v1/usages", Auth(c))).Ok(Rejected("Kimi"));
        return Known(c, ReadKimi(doc.RootElement, DateTimeOffset.Now));
    }

    public static ProviderSnapshot ReadKimi(JsonElement root, DateTimeOffset now)
    {
        // limit 为 0，或 used 和 remaining 都没有时，不算额度。
        static double? Used(JsonElement? d) => d?.Num("limit") is not (> 0 and var limit) ? null : d.Value.Num("used") is { } used ? used / limit * 100 : d.Value.Num("remaining") is { } left ? (limit - left) / limit * 100 : null;
        static double? Seconds(JsonElement? w) => w?.Num("duration") is not (> 0 and var n) ? null
            : w.Value.Str("timeUnit") switch { "TIME_UNIT_SECOND" => n, "TIME_UNIT_MINUTE" => n * 60, "TIME_UNIT_HOUR" => n * 3600, "TIME_UNIT_DAY" => n * 86400, _ => null };
        List<QuotaWindow> windows = [];
        foreach (var limit in root.Items("limits"))
        {
            if (Used(limit.Get("detail")) is not { } used) continue;
            var seconds = Seconds(limit.Get("window"));
            windows.Add(new($"limit-{(long)(seconds ?? 0)}", QuotaWindow.LabelFor(seconds), used, Parse.Iso(limit.Get("detail")!.Value.Str("resetTime")), seconds));
        }
        string? plan = null;
        if (root.Get("usage") is { } whole && Used(whole) is { } total)
        {
            // 这三档按 limit 推断是每周套餐；其他套餐不确定周期，不编造窗口长度。
            plan = whole.Num("limit") switch { 1024 => "Andante", 2048 => "Moderato", 7168 => "Allegretto", _ => null };
            windows.Add(new("plan", Msg.Of(plan is null ? "window.plan" : "window.weekly"), total, Parse.Iso(whole.Str("resetTime")), plan is null ? null : 7 * 86400));
        }
        return windows.Count > 0 ? new(plan, now) { Windows = windows } : throw ProviderInfo.Changed(Msg.Of("provider.kimi.noQuota"));
    }

    // MARK: GLM

    public static async Task<ProviderSnapshot> Glm(ProviderContext c)
    {
        var host = c.Source.Site!.Host;
        (string, string)[] headers = [Auth(c), ("Accept-Language", "en-US,en")];
        using var doc = (await HttpReply.Get($"https://{host}/api/monitor/usage/quota/limit", headers)).Ok(Rejected("GLM"));
        var snapshot = Known(c, ReadGlm(doc.RootElement, DateTimeOffset.Now));
        if (host != ZaiHost) return snapshot; // 重置卡接口只在国际站验证过
        try
        {
            using var resets = (await HttpReply.Get($"https://{host}/api/biz/customer-package-reset/list?targetType=PERSONAL", headers)).Ok(Msg.Of("provider.glm.resetsRejected"));
            return snapshot with { Resets = ReadGlmResets(resets.RootElement, DateTimeOffset.Now), ResetsReadAt = DateTimeOffset.Now };
        }
        catch (ProviderException e)
        {
            if (c.Syncing) snapshot = snapshot.KeepResets(c.Previous);
            snapshot.Notes.Add(Msg.Of("provider.credit.unreadable", ("reason", e.Msg)));
            return snapshot;
        }
    }

    public static ProviderSnapshot ReadGlm(JsonElement root, DateTimeOffset now)
    {
        if (root.Bool("success") == false || root.Get("data") is not { } data) throw new ProviderException(Reply("GLM", root.Str("msg") is { } m ? (Msg)m : null));
        var snapshot = new ProviderSnapshot(data.Str("level")?.ToUpperInvariant(), now);
        foreach (var limit in data.Items("limits"))
        {
            if (limit.Num("percentage") is not { } percent) continue;
            var reset = Parse.Millis(limit.Num("nextResetTime"));
            void Add(string id, Msg label, double? seconds) => snapshot.Windows.Add(new(id, label, Math.Clamp(percent, 0, 100), reset, seconds));
            if (limit.Str("type") == "TIME_LIMIT") Add("mcp", "MCP", null);
            else if (limit.Str("type") is "TOKENS_LIMIT" or "CREDIT_LIMIT")
                // 3 是 5 小时，6 是每周，7 是每月；没有 unit 的老返回按 5 小时算。
                switch (limit.Int("unit"))
                {
                    case 3 or null: Add("5h", Msg.Of("window.fiveHour"), 5 * 3600); break;
                    case 6: Add("weekly", Msg.Of("window.weekly"), 7 * 86400); break;
                    case 7: Add("monthly", Msg.Of("window.monthly"), null); break;
                    case { } other: Add($"unit{other}", Msg.Of("window.unit", ("unit", other)), null); break;
                }
        }
        return snapshot.Windows.Count > 0 ? snapshot : throw ProviderInfo.Changed(Msg.Of("provider.glm.unknownTypes"));
    }

    public static List<ResetCredit> ReadGlmResets(JsonElement root, DateTimeOffset now)
    {
        if (root.Bool("success") == false || root.Get("data") is not { } data) throw new ProviderException(Msg.Of("provider.glm.resetsFailed"));
        List<ResetCredit> credits = [];
        void Add(string field, string label, string refills)
        {
            // 时间是北京时间。
            var expiries = data.Items(field).Where(r => r.Bool("available") == true)
                .Select(r => DateTime.TryParseExact(r.Str("expireTime"), "yyyy-MM-dd HH:mm:ss", CultureInfo.InvariantCulture, DateTimeStyles.None, out var d) ? new DateTimeOffset(d, TimeSpan.FromHours(8)) : default).Where(d => d > now).ToList();
            if (expiries.Count > 0) credits.Add(new(Msg.Of("provider.credit." + label), expiries.Count, expiries.Min(), Msg.Of("provider.credit." + refills)));
        }
        Add("fiveHourResets", "fiveHourReset", "refillsFiveHour");
        Add("weekResets", "weeklyReset", "refillsWeekly");
        return credits;
    }

    // MARK: MiniMax

    /// 旧端点 coding_plan/remains 对新套餐的 key 全返回 0，不要用。
    public static async Task<ProviderSnapshot> MiniMax(ProviderContext c)
    {
        using var doc = (await HttpReply.Get($"https://{c.Source.Site!.Host}/v1/token_plan/remains", Auth(c))).Ok(Msg.Of("provider.minimax.keyRejected"));
        return Known(c, ReadMiniMax(doc.RootElement, DateTimeOffset.Now));
    }

    public static ProviderSnapshot ReadMiniMax(JsonElement root, DateTimeOffset now)
    {
        if (root.Get("base_resp") is { } status && status.Int("status_code") is { } code and not 0)
            throw new ProviderException(Reply("MiniMax", status.Str("status_msg") is { } m ? (Msg)m : Msg.Of("provider.minimax.statusCode", ("code", code))));
        var snapshot = new ProviderSnapshot(null, now);
        foreach (var model in root.Items("model_remains"))
        {
            // 没有名字时的“模型”是窗口 id 的一部分，和 Mac 版一致，不能跟着语言变。
            var name = model.Str("model_name") ?? "模型";
            double? Span(string from, string to) => model.Num(from) is > 0 and var a && model.Num(to) is { } b && b > a ? (b - a) / 1000 : null;
            double? used = model.Num("current_interval_remaining_percent") is { } left ? 100 - left
                // 旧版计数：名字叫 usage_count，实际是“剩余”次数。
                : model.Num("current_interval_total_count") is > 0 and var total && model.Num("current_interval_usage_count") is { } rest ? (total - Math.Clamp(rest, 0, total)) / total * 100 : null;
            var pool = model.Str("model_name") is null ? Msg.Of("provider.minimax.modelName") : Msg.Quoted(name);
            var length = Span("start_time", "end_time") ?? 5 * 3600;
            if (used is { } u) snapshot.Windows.Add(new($"{name}-5h", QuotaWindow.LabelFor(length, pool), u, Parse.Millis(model.Num("end_time")), length));
            if (model.Num("current_weekly_remaining_percent") is { } week)
                snapshot.Windows.Add(new($"{name}-weekly", Msg.Of("window.scoped.weekly", ("name", pool)), 100 - week, Parse.Millis(model.Num("weekly_end_time")), Span("weekly_start_time", "weekly_end_time") ?? 7 * 86400));
        }
        return snapshot.Windows.Count > 0 ? snapshot : throw ProviderInfo.Changed(Msg.Of("provider.minimax.noModels"));
    }

    // MARK: DeepSeek

    public static async Task<ProviderSnapshot> DeepSeek(ProviderContext c)
    {
        using var doc = (await HttpReply.Get("https://api.deepseek.com/user/balance", Auth(c))).Ok(Msg.Of("provider.deepseek.keyRejected"));
        return Known(c, ReadDeepSeek(doc.RootElement, DateTimeOffset.Now));
    }

    public static ProviderSnapshot ReadDeepSeek(JsonElement root, DateTimeOffset now)
    {
        static decimal? Number(JsonElement e, string field) => e.Str(field) is not { } s ? null
            : decimal.TryParse(s, NumberStyles.Number, CultureInfo.InvariantCulture, out var d) ? d : throw ProviderInfo.Changed(Msg.Of("provider.deepseek.notNumber", ("value", s)));
        var infos = root.Items("balance_infos").Select(i => (Currency: i.Need("currency"), Total: Number(i, "total_balance") ?? throw new FormatException("total_balance"), Paid: Number(i, "topped_up_balance"), Granted: Number(i, "granted_balance")))
            .OrderBy(i => i.Currency, StringComparer.Ordinal).ToList();
        if (infos.Count == 0) throw ProviderInfo.Changed(Msg.Of("provider.deepseek.noBalance"));
        // 按币种代码排序后取第一个有钱的，都没钱就取第一个。
        var pick = infos.FirstOrDefault(i => i.Total > 0, infos[0]);
        string Amount(decimal v) => Parse.Money(v, pick.Currency);
        Msg? detail = (pick.Paid, pick.Granted) switch
        {
            ({ } p, { } g) => Msg.Of("provider.deepseek.toppedUpAndGranted", ("toppedUp", Amount(p)), ("granted", Amount(g))),
            ({ } p, null) => Msg.Of("provider.deepseek.toppedUp", ("amount", Amount(p))),
            (null, { } g) => Msg.Of("provider.deepseek.granted", ("amount", Amount(g))),
            _ => null,
        };
        // 脚本可分别查询每个币种的总额和已知分项。缺项不倒算，也不把总额再记一遍花费。
        List<QuotaBalance> balances = [];
        foreach (var info in infos)
        {
            balances.Add(new("total", info.Currency, info.Total));
            if (info.Paid is { } paid) balances.Add(new("topped_up", info.Currency, paid));
            if (info.Granted is { } granted) balances.Add(new("granted", info.Currency, granted));
        }
        return new(null, now)
        {
            Balances = [new(Msg.Of("provider.deepseek.balance"), Amount(pick.Total), detail)],
            QuotaBalances = balances,
            // 充值和赠送分开记；接口没拆开时只记总额。
            Amounts = [.. infos.SelectMany(i => i is { Paid: { } p, Granted: { } g } ? new BalanceAmount[] { new(i.Currency, "topped_up", (double)p), new(i.Currency, "granted", (double)g) } : [new(i.Currency, "total", (double)i.Total)])],
            Notes = root.Bool("is_available") == false ? [Msg.Of("provider.deepseek.unavailable")] : [],
        };
    }
}
