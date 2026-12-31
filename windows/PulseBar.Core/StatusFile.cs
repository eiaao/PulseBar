using System.Globalization;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace PulseBar;

/// 给状态栏脚本读的 `status.json`，字段的定义见 docs/status-file.md，两端相同。
/// 只有这里列出的内容会写进文件：来源写产品名，不写用户起的名字；错误只写种类，原文里可能有路径。没有值的字段不写。
public sealed record StatusFile(int Version, long WrittenAt, List<StatusFile.Source> Sources, StatusFile.TodayUsage? Today)
{
    /// `ReadAt`：这些额度是什么时候读到的；从没读到过时没有。
    public sealed record Source(string Id, string Provider, string Name, long? ReadAt, SyncFailure? Error, List<Window> Windows);
    public sealed record Window(string Id, string Name, int Remaining, long? ResetsAt);
    public sealed record TodayUsage(string Date, long Tokens, long ReadAt);

    /// 中文写成 `\u` 转义：Windows PowerShell 5.1 默认不按 UTF-8 读文件，这样也不会读乱。
    public static readonly JsonSerializerOptions Format = new()
    {
        WriteIndented = true, PropertyNamingPolicy = JsonNamingPolicy.CamelCase, DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
        Converters = { new JsonStringEnumConverter(JsonNamingPolicy.CamelCase) },
    };

    /// 来源编号和同步时一样换成能外传的：早期版本添加的 WSL 来源，原来的编号里有用户名。
    /// 时间都是 UTC 秒。`usageReadAt`：用量统计到什么时候；这次启动还没读完一轮时为空，不写今日用量。
    public static StatusFile Build(string me, IEnumerable<QuotaEntry> entries, UsageSummary usage, DateTimeOffset? usageReadAt, DateTimeOffset now) => new(1, now.ToUnixTimeSeconds(),
        [.. entries.Select(e => new Source(SyncId.Source(me, e.Id), e.Source.Info.Id, e.Source.Info.Name, e.State.Snapshot?.FetchedAt.ToUnixTimeSeconds(),
            e.State.Error is null ? null : e.State.Failure ?? SyncFailure.Other,
            // 别的电脑的结果，过了重置时间的窗口不写：脚本不知道它要等那台更新。
            [.. (e.State.Snapshot?.Windows ?? []).Where(w => e.Merged?.ResultDevice is null || !(w.ResetsAt <= now)).Select(w => new Window(w.Id, w.Label.Short.Text, (int)Math.Round(w.Remaining, MidpointRounding.AwayFromZero), w.ResetsAt?.ToUnixTimeSeconds()))]))],
        usageReadAt is { } at && usage.Today is { } today ? new(today.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture), usage.Totals(1).Tokens, at.ToUnixTimeSeconds()) : null);
}
