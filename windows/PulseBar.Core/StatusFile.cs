using System.Globalization;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace PulseBar;

/// 给状态栏脚本和命令读的 v1 快照。只列出允许导出的字段，缺值仍省略。
public sealed record StatusFile(int Version, long WrittenAt, List<StatusFile.Source> Sources, StatusFile.TodayUsage? Today)
{
    public bool ResultScoped => true;
    public sealed record Source(string Id, string Provider, string Name, long? ReadAt, SyncFailure? Error, List<Window> Windows,
        bool Partial, bool? LastKnown, List<Amount>? Balances, string? PartialReason = null, LocalCredits? LocalCredits = null,
        Machine? Machine = null);
    public sealed record LocalCredits(long ReadAt, decimal Value, Machine? Machine = null);
    /// 匿名机器号：`Id` 按系统前缀加设备 ID 的哈希得出，`Local` 是否为写出这份快照的本机；`Alias` 是用户给起的脚本别名。
    public sealed record Machine(string Id, bool Local, string? Alias = null);
    public sealed record Window(string Id, string Name, int Remaining, long? ResetsAt, string? Period, long? ExpiresAt, bool? Measured);
    public sealed record Amount(string Kind, string Unit, decimal Value, long? ResetsAt, long? ExpiresAt);
    public sealed record TodayUsage(string Date, long Tokens, long ReadAt);

    /// 中文写成转义序列，Windows PowerShell 5.1 默认不按 UTF-8 读文件。
    public static readonly JsonSerializerOptions Format = new()
    {
        WriteIndented = true, PropertyNamingPolicy = JsonNamingPolicy.CamelCase, DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
        Converters = { new JsonStringEnumConverter(JsonNamingPolicy.CamelCase) },
    };

    public static StatusFile Build(string me, IEnumerable<QuotaEntry> entries, UsageSummary usage, DateTimeOffset? usageReadAt, DateTimeOffset now, bool includeBalances = false,
        IReadOnlyDictionary<string, string>? machineAliases = null) =>
        new(1, now.ToUnixTimeSeconds(), [.. entries.Select(e => Export(me, e, now, includeBalances, machineAliases))],
            usageReadAt is { } at && usage.Today is { } today ? new(today.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture), usage.Totals(1).Tokens, at.ToUnixTimeSeconds()) : null);

    static Source Export(string me, QuotaEntry e, DateTimeOffset now, bool includeBalances, IReadOnlyDictionary<string, string>? aliases)
    {
        var s = e.State.Snapshot;
        var provider = e.Source.Info;
        var remote = e.Merged?.ResultDevice != null;
        bool unlimited = provider.Id == "codex" && s?.Balances is [{ Value.Key: "provider.codex.creditsUnlimited" }];
        var local = remote && !unlimited && e.State.Error == null ? LocalAmounts(e, now) : null;
        LocalCredits? credits = null;
        bool localReading = false;
        if (includeBalances && local != null && s != null)
        {
            // 尽量整条取本机结果。缺有效窗口时只另记积分，旧版命令不会误用远端时间。
            if (provider.Id == "codex" && !CoversWindows(local, s.Windows, now))
                credits = new(local.FetchedAt.ToUnixTimeSeconds(), local.QuotaBalances[0].Value, new(SyncId.Machine("windows", me), true, Alias(aliases, me)));
            else
            {
                s = local;
                remote = false;
                localReading = true;
            }
        }
        List<QuotaBalance> known = local?.QuotaBalances ?? (remote ? null : s?.QuotaBalances) ?? [];
        // 旧版 Ollama 只记录另购金额。月套餐的金额不能从百分比或显示文字倒算。
        if (!remote && provider.Id == "ollama" && s != null && known.Count == 0 && s.Amounts.FirstOrDefault(a => a is { Kind: "topped_up", Currency: "USD" }) is { } paid)
            known = [new("topped_up", "USD", (decimal)paid.Value)];
        List<Amount> amounts = !includeBalances ? [] :
            [.. known.Where(Exportable)
                .Select(a => new Amount(a.Kind, a.Unit, a.Value, a.ResetsAt?.ToUnixTimeSeconds(), a.ExpiresAt?.ToUnixTimeSeconds()))];
        // 保留原始顺序与期限，让离线命令在查询时重新判断时效。
        var windows = s?.Windows ?? [];
        var reason = Omission();
        // 来源机器：读数或所示错误来自哪台。本机读数是本机，远端的结果或错误用那台，都没有时纯远端卡用第一台成员。
        var origin = e.Merged is { } merged && !localReading
            ? merged.ResultDevice ?? merged.ErrorDevice ?? (s == null && merged.Devices.All(d => !d.IsLocal) ? merged.Devices[0] : null)
            : null;

        return new(SyncId.Source(me, e.Id), provider.Id, provider.Name, s?.FetchedAt.ToUnixTimeSeconds(),
            e.State.Error is null ? null : e.State.Failure ?? SyncFailure.Other, [.. windows.Select(w => ExportWindow(provider.Id, w))],
            reason != null, remote && e.Merged?.IsStale == true ? true : null, credits == null && amounts.Count > 0 ? amounts : null,
            e.State.Error == null ? reason : null, credits,
            origin is { } of ? new(SyncId.Machine(of.Os, of.Id), false, Alias(aliases, of.Id)) : new(SyncId.Machine("windows", me), true, Alias(aliases, me)));

        string? Omission()
        {
            if (s == null) return null;
            // 同步没有金额数值。只查窗口的服务和明确不限额的 Codex 无需等待本机补金额。
            if (!includeBalances && known.Count > 0) return "amount_scope";
            if (remote && local == null && provider.Id is not ("claude" or "minimax" or "antigravity") && !unlimited) return "remote_amounts";
            if (provider.Id == "ollama" && windows.Any(w => w.Id == "monthly") && !amounts.Any(a => a.Kind == "included")) return "included";
            if (amounts.Count < known.Count) return "amount";

            if (s.Notes.Any(n => n.Key is "provider.claude.resetsMissing" or "provider.claude.resetsRejected"
                or "provider.claude.resetsPending" or "provider.credit.unreadable")) return "reset_credits";
            if (s.Notes.Any(n => n.Key == "provider.credit.expiryUnreadable")) return "reset_expiry";
            if (s.Notes.Any(n => n.Key != "provider.claude.resetsIneligible")) return "note";
            // Claude 的额外消费不是可用余额，不能按展示行数推断缺少数值。
            if (!unlimited && amounts.Count < s.Balances.Count(b => provider.Id != "claude" || b.Label.Key != "provider.claude.extraUsage"))
                return "display";
            return null;
        }
    }

    static bool Exportable(QuotaBalance a) => a.Unit is "USD" or "CNY" or "EUR" or "credits" &&
        a.Kind is "total" or "included" or "topped_up" or "granted";

    /// 已规范化的脚本别名；没设过是 null。
    static string? Alias(IReadOnlyDictionary<string, string>? aliases, string device) =>
        aliases?.GetValueOrDefault(device) is { Length: > 0 } a ? a : null;

    static ProviderSnapshot? LocalAmounts(QuotaEntry entry, DateTimeOffset now)
    {
        if (entry.Merged?.LocalReading is not { } local) return null;
        var age = now.ToUnixTimeSeconds() - local.FetchedAt.ToUnixTimeSeconds();
        if (age < 0 || age > QuotaReadings.Fresh.TotalSeconds) return null;
        var amounts = local.QuotaBalances;
        if (amounts.Any(a => a.ResetsAt != null || a.ExpiresAt != null)) return null;
        return entry.Source.Provider switch
        {
            "codex" when amounts is [{ Kind: "total", Unit: "credits" }] => local,
            "deepseek" when amounts.Any(Exportable) => local,
            _ => null,
        };
    }

    static bool CoversWindows(ProviderSnapshot local, List<QuotaWindow> remote, DateTimeOffset now)
    {
        bool Active(QuotaWindow w) => QuotaReadings.LimitOf("codex", w, now) == ReadingLimit.None;
        return remote.Where(Active).All(w => local.Windows.Any(l => l.Id == w.Id && Period(l) == Period(w) && Active(l)));
    }

    static string? Period(QuotaWindow w) => w.Label.Key?.Split('.').Last() switch
    {
        "fiveHour" => "5h", "weekly" => "week", "monthly" => "month", "daily" => "day", "plan" => "plan",
        "hours" when w.DurationSeconds is > 0 and var seconds && Math.Round(seconds / 3600, MidpointRounding.AwayFromZero) is >= 1 and <= 23 and var h => $"{h}h",
        _ => null,
    };

    static Window ExportWindow(string provider, QuotaWindow w)
    {
        var period = Period(w);
        // 自定义额度池、对方机器传来的原文都不透传。固定窗口保留脚本所用的老编号及本地化短名。
        var id = w.Id switch
        {
            "5h" or "five_hour" or "weekly" or "week" or "monthly" or "month" or "daily" or "day" or "primary" or "secondary" or "plan" or "subscription" or "organization" or
            "credits" or "mcp" or "window" or "model:opus" or "model:sonnet" or "addon" => w.Id,
            _ when provider == "antigravity" && QuotaPools.Antigravity(w.Id) != null => w.Id,
            // 只哈希池名，保留同池两个窗口的关联。后缀标识接口字段，实际周期由 period 提供。
            _ when provider == "minimax" && QuotaPools.MiniMax(w.Id) is { } pool =>
                QuotaPools.Model(pool) != null ? w.Id : "pool-" + SyncId.Hash(pool)[..12] + w.Id[pool.Length..],
            _ => "pool-" + SyncId.Hash(w.Id)[..12],
        };
        var name = w.Label.Key?.StartsWith("window.", StringComparison.Ordinal) == true && w.Label.Short.IsKnown &&
            w.Label.Args.All(a => a.Name == "hours" && int.TryParse(a.Value.Text, out _)) ? w.Label.Short.Text : period ?? id;
        return new(id, name, (int)Math.Round(w.Remaining, MidpointRounding.AwayFromZero), w.ResetsAt?.ToUnixTimeSeconds(),
            period, w.ExpiresAt?.ToUnixTimeSeconds(), w.Measured);
    }
}
