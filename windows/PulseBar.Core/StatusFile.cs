using System.Globalization;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace PulseBar;

/// 给状态栏脚本和命令读的 v1 快照。只列出允许导出的字段，缺值仍省略。
public sealed record StatusFile(int Version, long WrittenAt, List<StatusFile.Source> Sources, StatusFile.TodayUsage? Today)
{
    public bool ResultScoped => true;
    public sealed record Source(string Id, string Provider, string Name, long? ReadAt, SyncFailure? Error, List<Window> Windows,
        bool Partial, bool? LastKnown, List<Amount>? Balances);
    public sealed record Window(string Id, string Name, int Remaining, long? ResetsAt, string? Period, long? ExpiresAt, bool? Measured);
    public sealed record Amount(string Kind, string Unit, decimal Value, long? ResetsAt, long? ExpiresAt);
    public sealed record TodayUsage(string Date, long Tokens, long ReadAt);

    /// 中文写成转义序列，Windows PowerShell 5.1 默认不按 UTF-8 读文件。
    public static readonly JsonSerializerOptions Format = new()
    {
        WriteIndented = true, PropertyNamingPolicy = JsonNamingPolicy.CamelCase, DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
        Converters = { new JsonStringEnumConverter(JsonNamingPolicy.CamelCase) },
    };

    public static StatusFile Build(string me, IEnumerable<QuotaEntry> entries, UsageSummary usage, DateTimeOffset? usageReadAt, DateTimeOffset now, bool includeBalances = false) =>
        new(1, now.ToUnixTimeSeconds(), [.. entries.Select(e => Export(me, e, now, includeBalances))],
            usageReadAt is { } at && usage.Today is { } today ? new(today.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture), usage.Totals(1).Tokens, at.ToUnixTimeSeconds()) : null);

    static Source Export(string me, QuotaEntry e, DateTimeOffset now, bool includeBalances)
    {
        var s = e.State.Snapshot;
        var provider = e.Source.Info;
        var remote = e.Merged?.ResultDevice != null;
        List<QuotaBalance> known = s?.QuotaBalances ?? [];
        // 旧版 Ollama 只记录另购金额。月套餐的金额不能从百分比或显示文字倒算。
        if (provider.Id == "ollama" && s != null && known.Count == 0 && s.Amounts.FirstOrDefault(a => a is { Kind: "topped_up", Currency: "USD" }) is { } paid)
            known = [new("topped_up", "USD", (decimal)paid.Value)];
        List<Amount> amounts = !includeBalances || remote ? [] :
            [.. known.Where(a => a.Unit is "USD" or "CNY" or "EUR" or "credits" && a.Kind is "total" or "included" or "topped_up" or "granted")
                .Select(a => new Amount(a.Kind, a.Unit, a.Value, a.ResetsAt?.ToUnixTimeSeconds(), a.ExpiresAt?.ToUnixTimeSeconds()))];
        // 读数和详情同源。保留待刷新窗口的原始位置与期限，让离线命令在查询时重新判断时效。
        var windows = e.Readings(now);
        var partial = remote || s?.Notes.Count > 0 || amounts.Count < known.Count || amounts.Count < s?.Balances.Count ||
            provider.Id == "ollama" && windows.Any(w => w.Id == "monthly") && !amounts.Any(a => a.Kind == "included");

        return new(SyncId.Source(me, e.Id), provider.Id, provider.Name, s?.FetchedAt.ToUnixTimeSeconds(),
            e.State.Error is null ? null : e.State.Failure ?? SyncFailure.Other, [.. windows.Select(ExportWindow)],
            partial, e.Merged?.IsStale == true ? true : null, amounts.Count > 0 ? amounts : null);
    }

    static Window ExportWindow(QuotaWindow w)
    {
        var period = w.Label.Key?.Split('.').Last() switch
        {
            "fiveHour" => "5h", "weekly" => "week", "monthly" => "month", "daily" => "day", "plan" => "plan",
            "hours" when w.DurationSeconds is > 0 and var seconds && Math.Round(seconds / 3600, MidpointRounding.AwayFromZero) is >= 1 and <= 23 and var h => $"{h}h",
            _ => null,
        };
        // 自定义额度池、对方机器传来的原文都不透传。固定窗口保留脚本所用的老编号及本地化短名。
        var id = w.Id switch
        {
            "5h" or "five_hour" or "weekly" or "week" or "monthly" or "month" or "daily" or "day" or "primary" or "secondary" or "plan" or "subscription" or "organization" or
            "credits" or "mcp" or "window" or "model:opus" or "model:sonnet" or "addon" => w.Id,
            _ => "pool-" + SyncId.Hash(w.Id)[..12],
        };
        var name = w.Label.Key?.StartsWith("window.", StringComparison.Ordinal) == true && w.Label.Short.IsKnown &&
            w.Label.Args.All(a => a.Name == "hours" && int.TryParse(a.Value.Text, out _)) ? w.Label.Short.Text : period ?? id;
        return new(id, name, (int)Math.Round(w.Remaining, MidpointRounding.AwayFromZero), w.ResetsAt?.ToUnixTimeSeconds(),
            period, w.ExpiresAt?.ToUnixTimeSeconds(), w.Measured);
    }
}
