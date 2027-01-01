using System.Globalization;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace PulseBar.QuotaCli;

// 只解码公开的 v1 字段。来源编号、显示名和错误原文不进入输出模型。
sealed record Snapshot(int Version, long WrittenAt, Source[] Sources, bool? ResultScoped = null);
sealed record Source(string Id, string Provider, string Name, Window[] Windows, long? ReadAt = null, string? Error = null,
    bool? LastKnown = null, bool? Partial = null, Balance[]? Balances = null, string? PartialReason = null, LocalCredits? LocalCredits = null,
    Machine? Machine = null);
sealed record LocalCredits(long ReadAt, decimal Value, Machine? Machine = null);
/// 匿名机器号：写出这份快照的本机标 `Local`，其余按系统前缀加设备 ID 的哈希。旧快照没有它。`Alias` 是用户设的脚本别名。
sealed record Machine(string Id, bool Local, [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Alias = null);
sealed record Window(string Id, string Name, int Remaining, long? ResetsAt = null, long? ExpiresAt = null, string? Period = null, bool? Measured = null);
sealed record Balance(string Kind, string Unit, decimal Value, long? ResetsAt = null, long? ExpiresAt = null);

[JsonSourceGenerationOptions(PropertyNamingPolicy = JsonKnownNamingPolicy.CamelCase, RespectRequiredConstructorParameters = true, RespectNullableAnnotations = true)]
[JsonSerializable(typeof(Snapshot))]
[JsonSerializable(typeof(QuotaReport))]
partial class QuotaJson : JsonSerializerContext;

sealed record Limit(string Name, int? RemainingPercent, string Status, DateTime? ResetsAt, DateTime? ExpiresAt)
{
    [JsonIgnore] public string Title { get; init; } = Name;
    [JsonIgnore] public string TextKey => Title.ToLowerInvariant().Replace(' ', '-');
}
sealed record Amount(string Kind, decimal? Value, string Unit, string Status, DateTime? ResetsAt, DateTime? ExpiresAt,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] DateTime? ReadAt = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] Machine? Machine = null);

// 这也是 JSON v1 的订阅行。两种文本只看已经匿名、屏蔽过期值的这一行。
sealed partial record Subscription(string Id, string Provider, DateTime? ReadAt, long? AgeSeconds, string Status, string? Error,
    List<Limit> Windows, List<Amount> Balances, Machine? Machine = null)
{
    [JsonIgnore] public string? Reason { get; init; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] public string? UnknownReason => Status == "unknown" ? Reason : null;
}

sealed record QuotaReport(int Version, DateTime AsOf, DateTime WrittenAt, long? AgeSeconds, string Status, List<Subscription> Subscriptions)
{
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

    /// 机器号是小写前缀加六个十六进制位；别名是 1–32 个标量、不含控制和换行。不合法按损坏快照处理。
    static void Check(Machine? machine)
    {
        if (machine is null) return;
        if (machine.Id.Split('-') is not [var prefix, var suffix] || prefix.Length == 0 ||
            !prefix.All(c => c is >= 'a' and <= 'z') || suffix.Length != 6 || !suffix.All(c => c is >= '0' and <= '9' or >= 'a' and <= 'f') ||
            machine.Alias is { } alias && !MachineAlias.Valid(alias)) throw new JsonException();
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
        long? Age(long? time) => time <= snapshot.WrittenAt && snapshot.WrittenAt <= now ? now - time : null;
        Dictionary<string, int> counts = [];
        List<Subscription> subscriptions = [];
        // 先验证所有来源（包括未匹配的），再给筛选结果编号。
        foreach (var source in snapshot.Sources)
        {
            if (source is null || source.Id.Length == 0 || source.Provider.Length == 0) throw new JsonException();
            Check(source.Machine);
            Check(source.LocalCredits?.Machine);
            var service = QuotaService.For(source.Provider);
            var provider = service.Id;
            var read = Time(source.ReadAt);
            var age = Age(source.ReadAt);
            var error = source.Error switch { null or "auth" or "setup" or "limited" or "network" or "changed" => source.Error, _ => "other" };
            string State(long? reset, long? expiry, bool unknown, long? creditRead = null)
            {
                if (error != null) return "error";
                if (Age(creditRead ?? source.ReadAt) is not { } itemAge) return "unknown";
                if ((creditRead == null && source.LastKnown == true) || itemAge > 1200 || reset <= now || expiry <= now) return "stale";
                return snapshot.ResultScoped != true || provider == "other" || unknown ? "unknown" : "ok";
            }

            List<Limit> windows = [];
            var names = new WindowNames(service);
            foreach (var w in source.Windows)
            {
                if (w is null || w.Remaining is < 0 or > 100) throw new JsonException();
                var (name, title) = names.Next(w.Id, WindowName(w));
                var status = State(w.ResetsAt, w.ExpiresAt, service.Unknown(w));
                windows.Add(new(name, status == "ok" ? w.Remaining : null,
                    status, Time(w.ResetsAt), Time(w.ExpiresAt)) { Title = title });
            }
            List<Amount> balances = [];
            foreach (var b in source.Balances ?? [])
            {
                if (b is null || b.Kind is not ("total" or "included" or "topped_up" or "granted") ||
                    b.Unit is not ("credits" or "USD" or "CNY" or "EUR")) throw new JsonException();
                var status = State(b.ResetsAt, b.ExpiresAt, service.Unknown(b));
                balances.Add(new(b.Kind, status == "ok" ? b.Value : null, b.Unit, status, Time(b.ResetsAt), Time(b.ExpiresAt)));
            }
            if (source.LocalCredits is { } credits)
            {
                if (provider != "codex" || balances.Count != 0) throw new JsonException();
                var status = State(null, null, false, credits.ReadAt);
                // 积分另有来源时才标机器，与 readAt 同规则。
                var machine = credits.Machine is { } m && source.Machine?.Id != m.Id ? m : null;
                balances.Add(new("total", status == "ok" ? credits.Value : null, "credits", status, null, null, Time(credits.ReadAt), machine));
            }
            if (filter != null && provider != filter) continue;
            var number = counts[provider] = counts.GetValueOrDefault(provider) + 1;
            var overall = error is not null ? "error" : Summary(windows.Select(w => w.Status).Concat(balances.Select(b => b.Status)), source.Partial != false);
            var reason = source.PartialReason is "remote_amounts" or "amount_scope" or "included" or "amount" or
                "reset_credits" or "reset_expiry" or "note" or "display" ? source.PartialReason : null;
            subscriptions.Add(new($"{provider}-{number}", provider, read, age, overall, error, windows, balances, source.Machine)
            {
                Reason = (overall, source.Partial) switch
                {
                    ("partial", null) => "unverified",
                    ("partial", true) => reason ?? "unspecified",
                    ("unknown", true) when windows.Count == 0 && balances.Count == 0 && provider is "codex" or "deepseek" => reason,
                    _ => null, // 失效原因已标在单项上。
                },
            });
        }
        return new(1, Time(now)!.Value, written, Age(snapshot.WrittenAt), Summary(subscriptions.Select(s => s.Status)), subscriptions);
    }
}
