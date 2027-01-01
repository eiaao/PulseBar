namespace PulseBar.QuotaCli;

// 只用本地的服务名。快照里的 name、昵称、原始编号都不用于显示。
readonly record struct QuotaService(string Id)
{
    static readonly Dictionary<string, string> Names = new()
    {
        ["antigravity"] = "Antigravity", ["ark"] = "Volcengine Ark", ["bailian"] = "Aliyun Bailian",
        ["claude"] = "Claude", ["claudeapi"] = "Claude API", ["codex"] = "Codex",
        ["commandcode"] = "Command Code", ["copilot"] = "GitHub Copilot", ["deepseek"] = "DeepSeek",
        ["factory"] = "Factory Droid", ["glm"] = "GLM", ["grokbot"] = "Grok Build / Grok Bot",
        ["grokcli"] = "Grok CLI", ["kimi"] = "Kimi", ["mimo"] = "Xiaomi MiMo",
        ["minimax"] = "MiniMax", ["mistral"] = "Mistral", ["moonshot"] = "Kimi Open Platform",
        ["muse"] = "Muse Code", ["ollama"] = "Ollama Cloud", ["openaiapi"] = "OpenAI API",
        ["opencodego"] = "OpenCode Go", ["openrouter"] = "OpenRouter", ["qoder"] = "Qoder",
        ["qwencloud"] = "Qwen Cloud", ["sakana"] = "Sakana AI", ["stepfun"] = "StepFun",
        ["xai"] = "xAI API",
    };

    public static IEnumerable<string> Ids => Names.Keys.Order(StringComparer.Ordinal);
    public static QuotaService For(string id) => new(Names.ContainsKey(id) ? id : "other");
    public string Title => Names.GetValueOrDefault(Id, "Other");

    public bool Unknown(Window w) => w.Measured == false ||
        Id == "mimo" && w.Remaining == 0 && w.Measured != true ||
        w.ExpiresAt == null && (Id == "stepfun" || Id == "qoder" && w.Id == "plan");

    public bool Unknown(Balance b) => b.ExpiresAt == null && (Id == "stepfun" || Id == "qoder" && b.Kind == "included");

    public string AmountKey(Amount amount) => (Id, amount.Kind, amount.Unit) switch
    {
        ("codex", "total", "credits") => "credits",
        ("deepseek", "total", _) => "total",
        (_, "total", _) => "balance",
        _ => amount.Kind,
    };
}

// 每条订阅单独编号。JSON v1 仍按周期去重，文字另按池名和周期去重。
sealed class WindowNames(QuotaService service)
{
    readonly Dictionary<string, int> periods = [];
    readonly Dictionary<string, int> titles = [];
    readonly Dictionary<string, string> pools = [];
    int unnamed;

    public (string Name, string Title) Next(string id, string period)
    {
        var name = Unique(periods, period);
        if (service.Id is not ("minimax" or "antigravity")) return (name, name);
        var pool = service.Id == "antigravity" ? QuotaPools.Antigravity(id) : MiniMax(id);
        pool ??= $"W{++unnamed}";
        return (name, Unique(titles, $"{pool} {period}"));
    }

    string? MiniMax(string id)
    {
        if (QuotaPools.MiniMax(id) is not { } key) return null;
        if (QuotaPools.Model(key) is { } title) return title;
        if (!pools.TryGetValue(key, out var label)) pools[key] = label = $"Pool{pools.Count + 1}";
        return label;
    }

    static string Unique(Dictionary<string, int> counts, string key)
    {
        var index = counts[key] = counts.GetValueOrDefault(key) + 1;
        return index == 1 ? key : $"{key}-{index}";
    }
}
