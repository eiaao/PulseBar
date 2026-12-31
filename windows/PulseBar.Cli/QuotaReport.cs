using System.Globalization;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace PulseBar.QuotaCli;

// 只解码公开的 v1 字段。来源编号、显示名和错误原文不进入输出模型。
sealed record Snapshot(int Version, long WrittenAt, Source[] Sources, bool? ResultScoped = null);
sealed record Source(string Id, string Provider, string Name, Window[] Windows, long? ReadAt = null, string? Error = null,
    bool? LastKnown = null, bool? Partial = null, Balance[]? Balances = null);
sealed record Window(string Id, string Name, int Remaining, long? ResetsAt = null, long? ExpiresAt = null, string? Period = null, bool? Measured = null);
sealed record Balance(string Kind, string Unit, decimal Value, long? ResetsAt = null, long? ExpiresAt = null);

[JsonSourceGenerationOptions(PropertyNamingPolicy = JsonKnownNamingPolicy.CamelCase, RespectRequiredConstructorParameters = true, RespectNullableAnnotations = true)]
[JsonSerializable(typeof(Snapshot))]
[JsonSerializable(typeof(QuotaReport))]
partial class QuotaJson : JsonSerializerContext;

sealed record QuotaReport(int Version, DateTime AsOf, DateTime WrittenAt, long? AgeSeconds, string Status, List<QuotaReport.Subscription> Subscriptions)
{
    internal sealed record Subscription(string Id, string Provider, DateTime? ReadAt, long? AgeSeconds, string Status, string? Error, List<Limit> Windows, List<Amount> Balances);
    internal sealed record Limit(string Name, int? RemainingPercent, string Status, DateTime? ResetsAt, DateTime? ExpiresAt);
    internal sealed record Amount(string Kind, decimal? Value, string Unit, string Status, DateTime? ResetsAt, DateTime? ExpiresAt);

    // 不依赖 GUI 或 Core。测试和 ProviderInfo.All、两端的 providers.json 对照。
    internal static readonly string[] Providers = [
        "antigravity", "ark", "bailian", "claude", "claudeapi", "codex", "commandcode", "copilot",
        "deepseek", "factory", "glm", "grokbot", "grokcli", "kimi", "mimo", "minimax", "mistral",
        "moonshot", "muse", "ollama", "openaiapi", "opencodego", "openrouter", "qoder", "qwencloud", "sakana", "stepfun", "xai",
    ];

    static DateTime? Time(long? seconds) => seconds switch
    {
        null => null,
        < 0 or > 253402300799 => throw new JsonException(),
        _ => DateTimeOffset.FromUnixTimeSeconds(seconds.Value).UtcDateTime,
    };

    static string Summary(IEnumerable<string> items, bool incomplete = false)
    {
        var states = items.ToHashSet();
        if (states.Contains("partial")) return "partial";
        if (states.Contains("ok")) return incomplete || states.Count > 1 ? "partial" : "ok";
        return states.Contains("error") ? "error" : states.Contains("stale") ? "stale" : "unknown";
    }

    static string WindowName(Window w) => (w.Period ?? w.Id) switch
    {
        "5h" or "five_hour" => "5h",
        "weekly" or "week" => "week",
        "monthly" or "month" => "month",
        "daily" or "day" => "day",
        "plan" or "subscription" => "plan",
        "primary" or "secondary" => w.Period ?? w.Id,
        var p when w.Period != null && p.EndsWith('h') && int.TryParse(p.AsSpan(0, p.Length - 1), NumberStyles.None,
            CultureInfo.InvariantCulture, out var n) && n is >= 1 and <= 23 && p == $"{n}h" => p,
        _ => "window",
    };

    public static QuotaReport Read(byte[] bytes, long now, string? filter)
    {
        var snapshot = JsonSerializer.Deserialize(bytes, QuotaJson.Default.Snapshot);
        if (snapshot is not { Version: 1 }) throw new JsonException();
        var written = Time(snapshot.WrittenAt)!.Value;
        long? Age(long? time) => time <= now ? now - time : null;
        Dictionary<string, int> counts = [];
        List<Subscription> subscriptions = [];
        // 先验证所有来源（包括未匹配的），再给筛选结果编号。
        foreach (var source in snapshot.Sources)
        {
            if (source is null || source.Id.Length == 0 || source.Provider.Length == 0) throw new JsonException();
            var provider = Providers.Contains(source.Provider) ? source.Provider : "other";
            var read = Time(source.ReadAt);
            var age = Age(source.ReadAt);
            var error = source.Error switch { null or "auth" or "setup" or "limited" or "network" or "changed" => source.Error, _ => "other" };
            string State(long? reset, long? expiry, bool unknown)
            {
                if (error != null) return "error";
                if (read == null || source.ReadAt > snapshot.WrittenAt || snapshot.WrittenAt > now) return "unknown";
                if (source.LastKnown == true || age > 1200 || reset <= now || expiry <= now) return "stale";
                return snapshot.ResultScoped != true || provider == "other" || unknown ? "unknown" : "ok";
            }

            List<Limit> windows = [];
            Dictionary<string, int> names = [];
            foreach (var w in source.Windows)
            {
                if (w is null || w.Remaining is < 0 or > 100) throw new JsonException();
                var name = WindowName(w);
                var index = names[name] = names.GetValueOrDefault(name) + 1;
                var status = State(w.ResetsAt, w.ExpiresAt, w.Measured == false ||
                    provider == "mimo" && w.Remaining == 0 && w.Measured != true ||
                    w.ExpiresAt == null && (provider == "stepfun" || provider == "qoder" && w.Id == "plan"));
                windows.Add(new(index == 1 ? name : $"{name}-{index}", status == "ok" ? w.Remaining : null,
                    status, Time(w.ResetsAt), Time(w.ExpiresAt)));
            }
            List<Amount> balances = [];
            foreach (var b in source.Balances ?? [])
            {
                if (b is null || b.Kind is not ("total" or "included" or "topped_up" or "granted") ||
                    b.Unit is not ("credits" or "USD" or "CNY" or "EUR")) throw new JsonException();
                var status = State(b.ResetsAt, b.ExpiresAt, b.ExpiresAt == null && (provider == "stepfun" || provider == "qoder" && b.Kind == "included"));
                balances.Add(new(b.Kind, status == "ok" ? b.Value : null, b.Unit, status, Time(b.ResetsAt), Time(b.ExpiresAt)));
            }
            if (filter != null && provider != filter) continue;
            var number = counts[provider] = counts.GetValueOrDefault(provider) + 1;
            var overall = error is not null ? "error" : Summary(windows.Select(w => w.Status).Concat(balances.Select(b => b.Status)), source.Partial != false);
            subscriptions.Add(new($"{provider}-{number}", provider, read, age, overall, error, windows, balances));
        }
        return new(1, Time(now)!.Value, written, Age(snapshot.WrittenAt), Summary(subscriptions.Select(s => s.Status)), subscriptions);
    }
}
