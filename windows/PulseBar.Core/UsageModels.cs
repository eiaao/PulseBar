using System.Text.Json;
using System.Text.RegularExpressions;

namespace PulseBar;

public enum LogKind { Claude, Codex, Agy, Copilot, Kimi, OpenCode }

/// 一个用量来源。`Distro` 不为空表示在 WSL 里，只在它已经运行时读。`Custom` 是用户自己添加的目录。
public sealed record UsageSource(string Id, LogKind Kind, string Name, string BrandId, string Root, bool Custom = false)
{
    [System.Text.Json.Serialization.JsonIgnore] public string? Distro { get; } = Wsl.DistroOf(Root);
    /// 解析规则改变时加一：现存日志会整份重读并替换旧结果。Codex 的目录和模型按各轮 `turn_context` 归属。
    public int ParserVersion => Kind == LogKind.Codex ? 3 : 1;
}

/// 一次模型请求。各项 token 互不重叠，相加就是总量；Reasoning 是 Output 的一部分。
public sealed record UsageEvent(
    string Id, long Ts, string SessionId, string? Project, string? Model, string? ServiceTier,
    long Input, long Output, long? Reasoning, long CacheRead, long CacheWrite5m, long CacheWrite1h)
{
    public long Tokens => Input + Output + CacheRead + CacheWrite5m + CacheWrite1h;
}

/// `Encoded` 用来判断要不要重读；`FileId` 用来确认续读的还是同一个文件，只有打开文件时才取。
public sealed record FileSignature(long Size, long Mtime, ulong FileId = 0)
{
    public string Encoded => $"{Size}:{Mtime}:{FileId}";
    public static FileSignature? Decode(string? text)
    {
        var p = text?.Split(':');
        return p?.Length == 3 ? new(long.Parse(p[0]), long.Parse(p[1]), ulong.Parse(p[2])) : null;
    }
    public static FileSignature Of(string path) => new FileInfo(path) is var f ? new(f.Length, f.LastWriteTimeUtc.Ticks) : null!;
    /// WAL 模式的库：开着时新内容先写进 -wal，主文件不变，所以有 -wal 就看它。
    public static FileSignature Database(string path) => new FileInfo(path + "-wal") is { Exists: true } wal ? new(wal.Length, wal.LastWriteTimeUtc.Ticks) : Of(path);
    public bool SameContent(FileSignature other) => Size == other.Size && Mtime == other.Mtime;
}

public sealed record UsageLog(UsageSource Source, string Id, string Path, FileSignature Signature);

public sealed record LogProgress(string Path, FileSignature? Signature, long Offset, string? TailHash, string? ResumeState, int BadLines, int ParserVersion);

public sealed record LogReadResult(bool ReplacesAll, List<UsageEvent> Events, LogProgress Progress);

public record struct UsageTotals(long Input, long Output, long CacheRead, long CacheWrite, double Cost, long Unpriced)
{
    public readonly long Tokens => Input + Output + CacheRead + CacheWrite;
    public static UsageTotals operator +(UsageTotals a, UsageTotals b) =>
        new(a.Input + b.Input, a.Output + b.Output, a.CacheRead + b.CacheRead, a.CacheWrite + b.CacheWrite, a.Cost + b.Cost, a.Unpriced + b.Unpriced);
    /// 用来从合计里扣掉重复的一份。
    public readonly UsageTotals Negate() => new(-Input, -Output, -CacheRead, -CacheWrite, -Cost, -Unpriced);
    public readonly UsageTotals DividedBy(double n)
    {
        long Part(long v) => (long)Math.Round(v / n, MidpointRounding.AwayFromZero);
        return new(Part(Input), Part(Output), Part(CacheRead), Part(CacheWrite), Cost / n, Part(Unpriced));
    }
}

/// 标准 API 价（美元 / 百万 token）。pricing.json 由 tools/export_pricing.py 从 macOS 版导出。
public static partial class UsagePricing
{
    sealed record Price(double input, double output, double read, double write5m, double write1h, double[]? @long, double[]? later, double peak = 1);

    static readonly Dictionary<string, Price> prices = Load();

    static Dictionary<string, Price> Load()
    {
        using var stream = typeof(UsagePricing).Assembly.GetManifestResourceStream("pricing.json")!;
        return JsonSerializer.Deserialize<Dictionary<string, Price>>(stream)!;
    }

    public static UsageTotals Totals(UsageEvent e)
    {
        var totals = new UsageTotals(e.Input, e.Output, e.CacheRead, e.CacheWrite5m + e.CacheWrite1h, 0, 0);
        if (e.Model is null || !prices.TryGetValue(BaseName(e.Model), out var p))
            return totals with { Unpriced = totals.Tokens };
        var (input, output, read) = p.later is { } l && e.Ts >= l[0] ? (l[1], l[2], l[3]) : (p.input, p.output, p.read);
        var big = p.@long is { } g && totals.Tokens - e.Output > g[0] ? p.@long : null;
        var side = e.Input * input + e.CacheRead * read + e.CacheWrite5m * p.write5m + e.CacheWrite1h * p.write1h;
        return totals with { Cost = (side * (big?[1] ?? 1) + e.Output * output * (big?[2] ?? 1)) / 1e6 * (IsPeak(e.Ts) ? p.peak : 1) };
    }

    /// 不分大小写（官方写 `MiniMax-M4`），去掉转发工具加的前缀、Claude Code 的 `[1m]`、日期后缀和 agy 的推理强度后缀：`claude-haiku-4-5-20251001`、`gemini-4-neon-h`。
    /// 转发工具会在末尾注明渠道，`-aliyun` 是阿里云，`-hs` 是火山引擎（高速版写作 `-highspeed`），是同一个型号：`kimi-k3.1-pro-aliyun`。
    /// Copilot 把 Claude 的版本号写成小数，长上下文版带 `-1m`：`claude-opus-4.6-1m`。
    static string BaseName(string model)
    {
        var name = Suffix().Replace(Channel().Replace(UsageLink.BaseName(model).Replace("[1m]", ""), ""), "");
        return name.StartsWith("claude-") ? name.Replace('.', '-') : name;
    }

    /// DeepSeek 的高峰：UTC 周一到周五 1–4 点、6–10 点，整次请求翻倍。官方把中国法定节假日整天算平峰，这里没有节假日表，那几天的高峰时段会算高一倍。
    static bool IsPeak(long ts)
    {
        var at = DateTimeOffset.FromUnixTimeMilliseconds(ts);
        return at.DayOfWeek is not (DayOfWeek.Saturday or DayOfWeek.Sunday) && at.Hour is >= 1 and < 4 or >= 6 and < 10;
    }

    [GeneratedRegex(@"-(1m(-internal)?|20\d{6}|(tiered-)?(low|medium|high|l|m|h))$")] private static partial Regex Suffix();
    [GeneratedRegex("-(aliyun|hs)$")] private static partial Regex Channel();
}
