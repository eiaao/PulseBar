using System.Globalization;

namespace PulseBar;

/// GitHub Copilot CLI：`~/.copilot/session-state/<会话>/events.jsonl`，每次模型调用一条 `session.usage_record`。
/// 只有累计值的旧会话（`session.shutdown` 的 `modelMetrics`）分不出每次请求，不统计。格式和依据见 docs/local-usage.md 第十六节。
static class CopilotLogReader
{
    sealed class State
    {
        /// 用量记录里没有目录，取最近一次写明的。
        public string? Cwd { get; set; }
    }

    public static LogReadResult Read(UsageLog log, LogProgress? previous) => JsonlReader.Read<State>(log, previous, line => line.IndexOf("\"session."u8) >= 0, (row, state) =>
    {
        switch (row.Need("type"))
        {
            case "session.start" or "session.resume":
                if (Data(row).Get("context") is { } context) state.Cwd = context.Need("cwd");
                break;
            case "session.context_changed":
                state.Cwd = Data(row).Need("cwd");
                break;
            case "session.usage_record":
                var usage = Data(row).Get("usage") ?? throw new FormatException("usage");
                long read = usage.Int("cacheReadTokens") ?? 0, written = usage.Int("cacheWriteTokens") ?? 0;
                var id = row.Need("id");
                if (usage.Get("accounting") is { } a) id = RequestId(a.Need("sourceSessionId"), a.Int("sequence") ?? throw new FormatException("sequence"));
                // 看不出推理发没发回来，所以有推理的不算速度。
                var time = usage.Int("reasoningTokens") is null or 0 && usage.Num("duration") - usage.Num("outputTtftMs") is { } ms ? GenerationTime.Checked(ms, usage.Int("outputTokens") ?? 0) : null;
                // 日志里的 input 包含缓存读写，output 包含推理。
                return new(id, Json.Milliseconds(row.Need("timestamp")), log.Id, state.Cwd, usage.Need("model"), null,
                    (usage.Int("inputTokens") ?? 0) - read - written, usage.Int("outputTokens") ?? 0, usage.Int("reasoningTokens"), read, written, 0, GenerationMs: time);
        }
        return null;
    });

    static System.Text.Json.JsonElement Data(System.Text.Json.JsonElement row) => row.Get("data") ?? throw new FormatException("data");

    /// 官方用“哪个会话、第几条”标识一次调用，抄到别的会话里也不变。请求 ID 会同步给别的电脑，而会话 ID 不许外传，所以取哈希。
    internal static string RequestId(string session, long sequence) => SyncId.Hash("pulsebar-copilot-v1", session, sequence.ToString(CultureInfo.InvariantCulture))[..32];
}
