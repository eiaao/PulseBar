using System.Text.Json;

namespace PulseBar;

/// Kimi Code：`~/.kimi-code/sessions/<工作区>/<会话>/agents/<代理>/wire.jsonl`，每次请求一条 `usage.record`。
/// `usageScope` 只说明请求属于哪一类（一轮对话、压缩上下文、预测下一句），三种都是单次用量，不是累计。格式和依据见 docs/local-usage.md 第十六节。
static class KimiLogReader
{
    internal sealed record Usage(long Input, long Output, long CacheRead, long CacheWrite);
    internal sealed record Request(string Model, long Time, Usage Usage);

    sealed class State
    {
        /// 用量记录写的是用户配置里的名字（别名）。这里是认出来的型号；别名改指别的型号后，只影响以后的用量。
        public Dictionary<string, string> Models { get; set; } = [];
        /// 最近一次对话请求。它的型号和生成耗时写在后面的 `step.end` 里，可能要到下一轮才读到。
        public Request? Waiting { get; set; }
    }

    public static LogReadResult Read(UsageLog log, LogProgress? previous)
    {
        var session = Path.GetFullPath(Path.Combine(log.Path, "..", "..", ".."));
        var project = Project(Path.Combine(session, "state.json"));
        UsageEvent Event(Request r, State state, double? ms = null) => new(RequestId(r.Time, r.Usage), r.Time, Path.GetFileName(session), project,
            // 登录后自带的型号都以 kimi-code/ 开头。
            state.Models.GetValueOrDefault(r.Model) ?? (r.Model.StartsWith("kimi-code/") ? r.Model[10..] : r.Model), null,
            r.Usage.Input, r.Usage.Output, null, r.Usage.CacheRead, r.Usage.CacheWrite, 0, GenerationMs: GenerationTime.Checked(ms, r.Usage.Output));
        return JsonlReader.Read<State>(log, previous, line => line.IndexOf("\"usage.record\""u8) >= 0 || line.IndexOf("\"step.end\""u8) >= 0 || line.IndexOf("\"llm.request\""u8) >= 0, (row, state) =>
        {
            switch (row.Need("type"))
            {
                case "llm.request": // 旧版在请求之前写一条，2.6 起没有了
                    var model = row.Need("model");
                    if (row.Str("modelAlias") is { } alias) state.Models[alias] = model;
                    break;
                case "usage.record":
                    var request = new Request(row.Need("model"), Number(row, "time"), Tokens(row.Get("usage") ?? throw new FormatException("usage")));
                    if (row.Str("usageScope") == "turn") state.Waiting = request;
                    return Event(request, state);
                case "context.append_loop_event":
                    // 对话里的一步结束。2.10 起带型号；用量和这次请求的 `usage.record` 完全相同。
                    // 耗时取收到第一个 token 到收完的，不用 `llmServerDecodeMs`：它扣掉了本机处理的时间，会偏快。
                    var step = row.Get("event") ?? throw new FormatException("event");
                    if (step.Need("type") != "step.end" || step.Get("usage") is not { } used || state.Waiting is not { } last || Tokens(used) != last.Usage) break;
                    if (step.Str("model") is { } actual) state.Models[last.Model] = actual;
                    state.Waiting = null;
                    return Event(last, state, step.Num("llmStreamDurationMs")); // 同一个请求 ID，换掉刚才那条
            }
            return null;
        });
    }

    static long Number(JsonElement e, string name) => e.Int(name) ?? throw new FormatException(name);
    static Usage Tokens(JsonElement u) => new(Number(u, "inputOther"), Number(u, "output"), u.Int("inputCacheRead") ?? 0, Number(u, "inputCacheCreation"));

    /// 会话的 `state.json`；旧版写在 `workDir`。Kimi Code 随时会改写它，所以不能挡住它写和改名；正好写到一半时，下轮重读。
    static string? Project(string path)
    {
        if (!File.Exists(path)) return null;
        using var file = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
        try
        {
            using var doc = JsonDocument.Parse(file);
            return doc.RootElement.Str("cwd") ?? doc.RootElement.Str("workDir");
        }
        catch (Exception e) when (e is JsonException or InvalidOperationException) { throw new MsgException(Msg.Of("error.usage.malformed", ("what", "state.json"))); }
    }

    /// 日志里没有请求编号。分叉会话时记录连同毫秒时间原样抄过去，所以用时间加四项用量认出同一次请求。
    /// 不放会话、代理、模型名：前两样抄过去会变，也不许外传；模型名是用户自己起的。
    internal static string RequestId(long time, Usage u) => FormattableString.Invariant($"{time}:{u.Input}:{u.Output}:{u.CacheRead}:{u.CacheWrite}");
}
