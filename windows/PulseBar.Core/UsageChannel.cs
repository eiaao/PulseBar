namespace PulseBar;

/// 一条用量算不算进某个订阅。`None`：不是这家的模型；`Other`：是这家的模型，但经别的渠道付的钱；`Unknown`：看不出渠道，没算；
/// `Assigned`：看不出渠道，因为用户明确选了这个来源而算了进来。
public enum UsageShare { None, Counted, Assigned, Other, Unknown }

/// 判断归属要看的几项。`Chosen`：用户在这个订阅里明确选过这个来源。
public readonly record struct UsageItem(UsageSource Source, string? Channel, string? Model, bool Chosen = false);

/// 渠道：经谁付的钱，只存厂商代号或 other。目前只有 OpenCode 的日志写了供应商，规则见 docs/local-usage.md 第十八节。
public static class UsageChannel
{
    public const string Other = "other";

    /// OpenCode 的供应商编号，来自 models.dev。和 Tests/Fixtures/usage/channels.json 的 codes 相同，有测试对照。
    static readonly Dictionary<string, string> codes = Table(
        ("claude", "anthropic claude-agent"), ("codex", "openai"), ("glm", "zai zai-coding-plan zhipuai zhipuai-coding-plan"), ("kimi", "kimi-for-coding kimi-code-plan-cn kimi-code-plan-global"),
        ("moonshot", "moonshotai moonshotai-cn"), ("minimax", "minimax minimax-cn minimax-coding-plan minimax-cn-coding-plan"), ("deepseek", "deepseek"), ("xai", "xai"), ("mistral", "mistral"),
        ("stepfun", "stepfun stepfun-ai stepfun-step-plan stepfun-ai-step-plan"), ("mimo", "xiaomi xiaomi-token-plan-cn xiaomi-token-plan-sgp xiaomi-token-plan-ams"), ("sakana", "sakana"),
        (Other, """
            openrouter opencode opencode-go vercel github-copilot github-models gitlab poe kilo requesty helicone zenmux nano-gpt aihubmix 302ai llmgateway fastrouter cline-pass commandcode synthetic venice chutes
            ollama-cloud huggingface nvidia cloudflare-ai-gateway cloudflare-workers-ai amazon-bedrock azure azure-cognitive-services google google-vertex google-vertex-anthropic groq cerebras sambanova togetherai
            fireworks-ai deepinfra baseten novita-ai nebius friendli databricks perplexity cohere alibaba alibaba-cn alibaba-coding-plan alibaba-coding-plan-cn alibaba-token-plan alibaba-token-plan-cn
            volcengine volcengine-coding-plan byteplus tencent-coding-plan tencent-token-plan tencent-token-plan-intl tencent-tokenhub siliconflow siliconflow-cn modelscope qiniu-ai huawei-maas bailing qihang-ai jiekou
            """));

    static Dictionary<string, string> Table(params (string Code, string Ids)[] rows) =>
        rows.SelectMany(r => r.Ids.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries).Select(id => (id, r.Code))).ToDictionary(x => x.id, x => x.Code);

    static readonly HashSet<string> known = [.. codes.Values];
    internal static IReadOnlyDictionary<string, string> Codes => codes;

    /// 日志里的供应商记成什么。不认识的多半是用户自己起的名字，里面可能有公司名、代理地址：不存原文，当作看不出渠道。
    public static string? Of(string? provider) => provider is null ? null : codes.GetValueOrDefault(provider);

    /// 这一版不认识的代号（对方版本较新）也当作看不出渠道。
    public static UsageShare Share(UsageItem item, string provider, string? window)
    {
        if (!UsageLink.Includes(item.Model, provider, window)) return UsageShare.None;
        if (item.Source.Kind != LogKind.OpenCode || item.Channel == provider) return UsageShare.Counted;
        return item.Channel is { } code && known.Contains(code) ? UsageShare.Other : item.Chosen ? UsageShare.Assigned : UsageShare.Unknown;
    }

    public static bool Counts(this UsageShare share) => share is UsageShare.Counted or UsageShare.Assigned;
}

/// 生成耗时：从收到第一个输出 token 到收完，毫秒。规则见 docs/local-usage.md 第十九节。
public static class GenerationTime
{
    /// 每秒超过 3000 token 的是攒好了一次发过来的，不是边生成边传。
    const double MaxTokensPerMs = 3;

    /// 不可信的为空：没有输出、不到 1 毫秒、快得不像在生成。先按原值判断，再取整。
    public static long? Checked(double? ms, long output) =>
        ms is { } value && double.IsFinite(value) && output > 0 && value >= 1 && output / value <= MaxTokensPerMs ? (long)Math.Round(value, MidpointRounding.AwayFromZero) : null;
}
