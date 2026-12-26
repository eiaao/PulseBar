using System.Text.Json;

namespace PulseBar;

/// 逐行续读 JSONL：跨行、跨轮都要记住的东西放在 `TState` 里，存进续读状态。Copilot CLI、Kimi Code 用。
static class JsonlReader
{
    public delegate bool Filter(ReadOnlySpan<byte> line);

    /// 读上次之后新增的完整行。`line` 按行更新状态并交出用量；抛错的行只计数，其余照常统计。
    public static LogReadResult Read<TState>(UsageLog log, LogProgress? previous, Filter wanted, Func<JsonElement, TState, UsageEvent?> line) where TState : class, new()
    {
        using var file = new OpenLog(log.Path);
        var resume = file.CanResume(previous, log.Path, log.Source.ParserVersion) ? previous : null;
        var state = resume is null ? new() : JsonSerializer.Deserialize<TState>(resume.ResumeState!)!;
        var bad = resume?.BadLines ?? 0;
        List<UsageEvent> events = [];
        var end = file.ReadLines(resume?.Offset ?? 0, (bytes, _) =>
        {
            if (!wanted(bytes)) return;
            try
            {
                using var doc = Json.Parse(bytes);
                if (line(doc.RootElement, state) is { } e && e.Tokens != 0) events.Add(e);
            }
            catch (Exception x) when (x is JsonException or FormatException or InvalidOperationException) { bad++; }
        });
        return new(resume is null, events, new(log.Path, file.Signature, end, file.TailHash(end), JsonSerializer.Serialize(state), bad, log.Source.ParserVersion));
    }
}
