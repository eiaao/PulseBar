using System.Collections.Immutable;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text.Json;
using Microsoft.Win32.SafeHandles;

namespace PulseBar;

/// 打开那一刻的日志。只读到当时的大小；允许别的程序同时读、写、删除，不挡住 Claude 和 Codex。
sealed class OpenLog : IDisposable
{
    const int TailLength = 1024;
    readonly FileStream file;
    public FileSignature Signature { get; }

    public OpenLog(string path)
    {
        try { file = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete, 0, FileOptions.SequentialScan); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { throw new MsgException(Msg.Of("error.usage.openLog", ("reason", Msg.Reason(e)))); }
        Signature = new(file.Length, File.GetLastWriteTimeUtc(file.SafeFileHandle).Ticks, FileId(file.SafeFileHandle));
    }

    public void Dispose() => file.Dispose();

    /// 续读：同一个文件、只变长、续读点前 1 KB 没变。
    public bool CanResume(LogProgress? old, string path, int parserVersion) =>
        old is { Offset: > 0, Signature: { } before, TailHash: { } tail } && old.ParserVersion == parserVersion && old.Path == path
        && before.FileId == Signature.FileId && Signature.Size > before.Size && TailHash(old.Offset) == tail;

    public string TailHash(long offset)
    {
        var start = Math.Max(0, offset - TailLength);
        var bytes = new byte[offset - start];
        file.Position = start;
        file.ReadExactly(bytes);
        return Convert.ToHexStringLower(SHA256.HashData(bytes));
    }

    public delegate void LineHandler(ReadOnlySpan<byte> line, long offset);

    /// 从 start 逐行读，返回最后一个完整行的结尾；末尾的半行不交出去。
    public long ReadLines(long start, LineHandler handler)
    {
        file.Position = start;
        return Split(new Bounded(file, Signature.Size - start), start, handler);
    }

    /// 没有完整解压到结尾会抛 EndOfStreamException。
    public void ReadZstdLines(LineHandler handler)
    {
        file.Position = 0;
        using var zstd = new ZstdSharp.DecompressionStream(new Bounded(file, Signature.Size), checkEndOfStream: true);
        Split(zstd, 0, handler);
    }

    static long Split(Stream stream, long offset, LineHandler handler)
    {
        var buffer = new byte[1 << 18];
        int filled = 0, scanned = 0;
        while (true)
        {
            if (filled == buffer.Length) Array.Resize(ref buffer, buffer.Length * 2);
            var got = stream.Read(buffer, filled, buffer.Length - filled);
            if (got == 0) return offset;
            filled += got;
            var lineStart = 0;
            for (int hit; (hit = buffer.AsSpan(scanned, filled - scanned).IndexOf((byte)'\n')) >= 0;)
            {
                var end = scanned + hit;
                handler(buffer.AsSpan(lineStart, end - lineStart), offset);
                offset += end - lineStart + 1;
                scanned = lineStart = end + 1;
            }
            buffer.AsSpan(lineStart, filled - lineStart).CopyTo(buffer);
            filled -= lineStart;
            scanned = filled;
        }
    }

    sealed class Bounded(Stream inner, long left) : Stream
    {
        public override int Read(byte[] b, int o, int c) => Read(b.AsSpan(o, c));
        public override int Read(Span<byte> span)
        {
            if (left == 0) return 0;
            var got = inner.Read(span[..(int)Math.Min(span.Length, left)]);
            if (got == 0) throw new IOException(Msg.Of("error.usage.changedWhileReading").Encoded);
            left -= got;
            return got;
        }
        public override bool CanRead => true;
        public override bool CanSeek => false;
        public override bool CanWrite => false;
        public override long Length => throw new NotSupportedException();
        public override long Position { get => throw new NotSupportedException(); set => throw new NotSupportedException(); }
        public override void Flush() { }
        public override long Seek(long o, SeekOrigin s) => throw new NotSupportedException();
        public override void SetLength(long v) => throw new NotSupportedException();
        public override void Write(byte[] b, int o, int c) => throw new NotSupportedException();
    }

    /// 取不到时为 0，此时只靠 tail hash 判断。
    static ulong FileId(SafeFileHandle handle)
    {
        if (!OperatingSystem.IsWindows()) return 0;
        var info = new uint[13];
        return GetFileInformationByHandle(handle, info) ? (ulong)info[11] << 32 | info[12] : 0;
    }

    /// BY_HANDLE_FILE_INFORMATION 是 13 个连续的 DWORD，最后两个是文件 ID。
    [DllImport("kernel32", SetLastError = true)] static extern bool GetFileInformationByHandle(SafeFileHandle handle, [Out] uint[] info);
}

static class Json
{
    public static JsonElement? Get(this JsonElement e, string name) =>
        e.ValueKind == JsonValueKind.Object && e.TryGetProperty(name, out var v) && v.ValueKind != JsonValueKind.Null ? v : null;
    public static string? Str(this JsonElement e, string name) => e.Get(name)?.GetString();
    public static long? Int(this JsonElement e, string name) => e.Get(name)?.GetInt64();
    public static string Need(this JsonElement e, string name) => e.Str(name) ?? throw new FormatException(name);
    /// 有的接口把数字写成字符串。
    public static double? Num(this JsonElement e, string name) => e.Get(name) switch
    {
        { ValueKind: JsonValueKind.Number } v => v.GetDouble(),
        { ValueKind: JsonValueKind.String } v when double.TryParse(v.GetString(), System.Globalization.CultureInfo.InvariantCulture, out var d) => d,
        _ => null,
    };
    public static bool? Bool(this JsonElement e, string name) => e.Get(name) switch { { ValueKind: JsonValueKind.True } => true, { ValueKind: JsonValueKind.False } => false, _ => null };
    public static JsonDocument Parse(ReadOnlySpan<byte> line)
    {
        var reader = new Utf8JsonReader(line);
        return JsonDocument.ParseValue(ref reader);
    }
    public static long Milliseconds(string iso) => DateTimeOffset.Parse(iso, System.Globalization.CultureInfo.InvariantCulture).ToUnixTimeMilliseconds();
}

/// `projects/**/*.jsonl`，每条 assistant 消息带一份用量。一次回复拆成多行时 ID 相同，由 UsageStore 合并。
static class ClaudeLogReader
{
    public static LogReadResult Read(UsageLog log, LogProgress? previous)
    {
        using var file = new OpenLog(log.Path);
        var resume = file.CanResume(previous, log.Path, log.Source.ParserVersion) ? previous : null;
        var bad = resume?.BadLines ?? 0;
        List<UsageEvent> events = [];
        var end = file.ReadLines(resume?.Offset ?? 0, (line, _) =>
        {
            if (line.IndexOf("\"usage\""u8) < 0 || line.IndexOf("\"assistant\""u8) < 0) return;
            try { if (Parse(line) is { Tokens: > 0 } e) events.Add(e); }
            catch (Exception x) when (x is JsonException or FormatException or InvalidOperationException) { bad++; }
        });
        return new(resume is null, events, new(log.Path, file.Signature, end, file.TailHash(end), null, bad, log.Source.ParserVersion));
    }

    static UsageEvent? Parse(ReadOnlySpan<byte> line)
    {
        using var doc = Json.Parse(line);
        var row = doc.RootElement;
        if (row.Str("type") != "assistant" || row.Get("message") is not { } message) return null;
        if (message.Get("usage") is not { } u) return null;
        var detail = u.Get("cache_creation");
        var hour = detail?.Int("ephemeral_1h_input_tokens") ?? 0;
        var five = detail?.Int("ephemeral_5m_input_tokens") ?? 0;
        // 总数和明细是同一批 token；明细没覆盖到的归入 5 分钟档。
        var unlabeled = Math.Max(0, (u.Int("cache_creation_input_tokens") ?? 0) - hour - five);
        return new(message.Need("id"), Json.Milliseconds(row.Need("timestamp")), row.Need("sessionId"), row.Str("cwd"), message.Need("model"), null,
            u.Int("input_tokens") ?? 0, u.Int("output_tokens") ?? 0, null, u.Int("cache_read_input_tokens") ?? 0, five + unlabeled, hour);
    }
}

/// `token_usage_record` 每次请求一条。目录不在记录里，模型也常常不在，要按各自的 `turn_id` 找 `turn_context`。
/// 几轮可能交错着写，续读状态里留着这份日志见过的每一轮。
static class CodexLogReader
{
    /// 续读时需要恢复的上下文。
    /// 不可变：`Waiting` 要记住读到那一行之前的样子，后面读到的不能改到它。
    sealed record State(State.Turn Latest, ImmutableDictionary<string, State.Turn> Turns, string? ServiceTier)
    {
        public sealed record Turn(string? Model, string? Cwd);
        /// `Latest`：最近一次写明的，本轮的 `turn_context` 还没到时先用它。`Turns`：见过的每一轮，几轮可能交错着写，不能只留最近的。
        public static readonly State Empty = new(new(null, null), ImmutableDictionary<string, Turn>.Empty, null);
    }

    /// 用量先于这一轮的 `turn_context` 出现时，下轮要退回到的位置。
    sealed record Waiting(long Offset, State State, int BadLines, string TurnId, int Index, bool NeedsModel);

    sealed class Parser(State state, int bad)
    {
        public State State = state;
        public int Bad = bad;
        public readonly List<UsageEvent> Events = [];
        public readonly List<Waiting> Waiting = [];

        public void Line(ReadOnlySpan<byte> line, long offset)
        {
            // 类型写在行首；正文里的同名文字带转义符，不会匹配。
            var head = line[..Math.Min(400, line.Length)];
            if (head.IndexOf("\"token_usage_record\""u8) < 0 && head.IndexOf("\"turn_context\""u8) < 0
                && head.IndexOf("\"thread_settings_applied\""u8) < 0 && head.IndexOf("\"session_meta\""u8) < 0) return;
            try { Parse(line, offset); }
            catch (Exception x) when (x is JsonException or FormatException or InvalidOperationException) { Bad++; }
        }

        void Parse(ReadOnlySpan<byte> line, long offset)
        {
            using var doc = Json.Parse(line);
            var row = doc.RootElement;
            var p = row.Get("payload") ?? throw new FormatException("payload");
            switch (row.Str("type"))
            {
                case "session_meta": State = State with { Latest = State.Latest with { Cwd = p.Str("cwd") } }; break;
                case "turn_context":
                    var turn = p.Need("turn_id");
                    var latest = new State.Turn(p.Need("model"), p.Str("cwd") ?? State.Latest.Cwd);
                    State = State with { Latest = latest, Turns = State.Turns.SetItem(turn, latest) };
                    foreach (var w in Waiting.Where(w => w.TurnId == turn))
                        Events[w.Index] = Events[w.Index] with { Project = latest.Cwd, Model = w.NeedsModel ? latest.Model : Events[w.Index].Model };
                    Waiting.RemoveAll(w => w.TurnId == turn);
                    break;
                case "event_msg" when p.Str("type") == "thread_settings_applied":
                    State = State with { ServiceTier = (p.Get("thread_settings") ?? throw new FormatException("thread_settings")).Str("service_tier") };
                    break;
                case "token_usage_record":
                    var u = p.Get("usage") ?? throw new FormatException("usage");
                    long cached = u.Int("cached_input_tokens") ?? 0, written = u.Int("cache_write_input_tokens") ?? 0;
                    // 日志里的 input 包含缓存读写，output 包含推理。
                    var input = (u.Int("input_tokens") ?? throw new FormatException("input_tokens")) - cached - written;
                    var output = u.Int("output_tokens") ?? throw new FormatException("output_tokens");
                    var model = p.Str("model");
                    var turnId = p.Need("turn_id");
                    var known = State.Turns.GetValueOrDefault(turnId) ?? State.Latest;
                    var e = new UsageEvent(p.Need("response_id"), Json.Milliseconds(row.Need("timestamp")), p.Need("session_id"), known.Cwd,
                        model ?? known.Model, State.ServiceTier, input, output, u.Int("reasoning_output_tokens"), cached, written, 0);
                    if (e.Tokens == 0) return;
                    if (!State.Turns.ContainsKey(turnId)) Waiting.Add(new(offset, State, Bad, turnId, Events.Count, model is null));
                    Events.Add(e);
                    break;
            }
        }
    }

    public static LogReadResult Read(UsageLog log, LogProgress? previous)
    {
        using var file = new OpenLog(log.Path);
        if (log.Path.EndsWith(".zst"))
        {
            var whole = new Parser(State.Empty, 0);
            file.ReadZstdLines(whole.Line);
            return new(true, whole.Events, new(log.Path, file.Signature, 0, null, null, whole.Bad, log.Source.ParserVersion));
        }
        var resume = file.CanResume(previous, log.Path, log.Source.ParserVersion) ? previous : null;
        var parser = new Parser(resume?.ResumeState is { } s ? JsonSerializer.Deserialize<State>(s) ?? State.Empty : State.Empty, resume?.BadLines ?? 0);
        var end = file.ReadLines(resume?.Offset ?? 0, parser.Line);
        // 还在等 `turn_context` 的用量先记在上一轮的目录和模型名下，下轮从第一条这样的记录重读更正。
        var (offset, state, bad) = parser.Waiting is [var first, ..] ? (first.Offset, first.State, first.BadLines) : (end, parser.State, parser.Bad);
        return new(resume is null, parser.Events,
            new(log.Path, file.Signature, offset, file.TailHash(offset), JsonSerializer.Serialize(state), bad, log.Source.ParserVersion));
    }
}
