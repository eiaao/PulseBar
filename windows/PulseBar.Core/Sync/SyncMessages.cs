using System.Buffers;
using System.Security.Cryptography;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace PulseBar;

// 两台机器之间的消息，见 docs/sync-protocol.md 第四、六节。发送方先用 `IsValid` 滤掉不合规的，免得一条坏数据挡住整台机器。

public static class SyncLimits
{
    public const int Version = 1, UsagePage = 5000, HistoryPage = 2000;
    public const long MaxTokens = 1_000_000_000_000, MaxTime = 4_102_444_800_000;

    public static bool Time(long? value) => value is null or >= 0 and <= MaxTime;
    public static bool Id(string? value) => Length(value, 200);
    public static bool Name(string? value) => Length(value, 100);
    public static bool Label(Msg? value) => Length(value?.Encoded, 4000);
    public static bool Number(double? value) => value is null || double.IsFinite(value.Value);
    public static bool Tokens(params ReadOnlySpan<long> values) { foreach (var v in values) if (v is < 0 or > MaxTokens) return false; return true; }
    /// 长度按 Unicode 标量计。
    static bool Length(string? value, int limit) => value is null || value.Length <= limit || value.EnumerateRunes().Count() <= limit;
    /// 太长的名字由发送方截短。
    public static string Clipped(string name) => string.Concat(name.EnumerateRunes().Take(100));
}

public sealed record SyncHello(string Id, string Name, string Os, string App, long Now, int V = SyncLimits.Version)
{
    [JsonIgnore] public bool IsValid => Id.Length == 32 && Id.All(char.IsAsciiHexDigitLower) && SyncLimits.Name(Name) && SyncLimits.Name(Os) && SyncLimits.Name(App) && SyncLimits.Time(Now);
}

/// 上次收到哪里。
public sealed record SyncCursor(string? Store, long After);
public sealed record SyncPull(string? State, SyncCursor Usage, SyncCursor History);

/// 除了拉取的回复，每条消息都是这几项里的一项。
public sealed record SyncMessage
{
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] public SyncHello? Hello { get; init; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] public SyncPull? Pull { get; init; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] public string? Error { get; init; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] public int? V { get; init; }
}

public static class SyncJson
{
    /// 可以为空的字段也要写出 null，协议不允许省略。
    public static readonly JsonSerializerOptions Options = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase, Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping, Converters = { new JsonStringEnumConverter(JsonNamingPolicy.CamelCase) },
    };

    public static byte[] Encode<T>(T value) => JsonSerializer.SerializeToUtf8Bytes(value, Options);

    /// 对方发来的一条消息。缺了字段就拒绝，不认识的忽略。
    public static SyncMessage Read(byte[] plain)
    {
        try
        {
            using var doc = JsonDocument.Parse(plain);
            var root = doc.RootElement;
            static JsonElement Need(JsonElement e, string name) => e.TryGetProperty(name, out var value) ? value : throw SyncException.Invalid(name);
            static string? Text(JsonElement e, string name) => Need(e, name).GetString();
            static string Must(JsonElement e, string name) => Text(e, name) ?? throw SyncException.Invalid(name);
            static SyncCursor Cursor(JsonElement e) => new(Text(e, "store"), Need(e, "after").GetInt64());
            return new()
            {
                Hello = root.Get("hello") is { } h ? new(Must(h, "id"), Must(h, "name"), Must(h, "os"), Must(h, "app"), Need(h, "now").GetInt64(), Need(h, "v").GetInt32()) : null,
                Pull = root.Get("pull") is { } p ? new(Text(p, "state"), Cursor(Need(p, "usage")), Cursor(Need(p, "history"))) : null,
                Error = root.Str("error"), V = (int?)root.Int("v"),
            };
        }
        catch (Exception e) when (e is JsonException or InvalidOperationException or FormatException) { throw SyncException.Invalid("JSON"); }
    }

    /// 拉取的回复。`state` 为空表示和对方已有的相同，省略。
    public static byte[] Reply(string hash, byte[]? state, SyncPage usage, SyncPage history)
    {
        var buffer = new ArrayBufferWriter<byte>(1 << 16);
        using (var w = new Utf8JsonWriter(buffer, new() { Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping }))
        {
            w.WriteStartObject();
            w.WriteString("stateHash", hash);
            if (state is not null) { w.WritePropertyName("state"); w.WriteRawValue(state); }
            usage.Write(w, "usage");
            history.Write(w, "history");
            w.WriteEndObject();
        }
        return buffer.WrittenSpan.ToArray();
    }
}

// MARK: 一页变化

/// `rows` 或 `gone` 里的一行，写成 JSON 数组。
public interface ISyncRow { void Write(Utf8JsonWriter w); }

public sealed record SyncPage(string Store, List<ISyncRow> Rows, List<ISyncRow> Gone, long Next, bool More)
{
    internal void Write(Utf8JsonWriter w, string name)
    {
        void List(string key, List<ISyncRow> rows)
        {
            w.WriteStartArray(key);
            foreach (var row in rows) { w.WriteStartArray(); row.Write(w); w.WriteEndArray(); }
            w.WriteEndArray();
        }
        w.WriteStartObject(name);
        w.WriteString("store", Store);
        List("rows", Rows);
        List("gone", Gone);
        w.WriteNumber("next", Next);
        w.WriteBoolean("more", More);
        w.WriteEndObject();
    }
}

static class RowWriter
{
    public static void Text(this Utf8JsonWriter w, string? value) { if (value is null) w.WriteNullValue(); else w.WriteStringValue(value); }
    public static void Number(this Utf8JsonWriter w, long? value) { if (value is { } v) w.WriteNumberValue(v); else w.WriteNullValue(); }
    public static void Number(this Utf8JsonWriter w, double? value) { if (value is { } v) w.WriteNumberValue(v); else w.WriteNullValue(); }
}

public sealed record SyncUsageKey(string Source, string Id) : ISyncRow
{
    public void Write(Utf8JsonWriter w) { w.Text(Source); w.Text(Id); }
}

public sealed record SyncUsageRow(string Source, string Id, long Ts, string? Model, long Input, long Output, long CacheRead, long CacheWrite5m, long CacheWrite1h) : ISyncRow
{
    public bool IsValid => SyncLimits.Id(Source) && SyncLimits.Id(Id) && SyncLimits.Id(Model) && SyncLimits.Time(Ts) && SyncLimits.Tokens(Input, Output, CacheRead, CacheWrite5m, CacheWrite1h);
    public void Write(Utf8JsonWriter w)
    {
        w.Text(Source); w.Text(Id); w.Number(Ts); w.Text(Model);
        foreach (var n in (ReadOnlySpan<long>)[Input, Output, CacheRead, CacheWrite5m, CacheWrite1h]) w.WriteNumberValue(n);
    }
}

public sealed record SyncSampleKey(string Source, string Series, long First) : ISyncRow
{
    public void Write(Utf8JsonWriter w) { w.Text("s"); w.Text(Source); w.Text(Series); w.Number(First); }
}

/// 一个变化点，对应 `quota_samples` 的一行。
public sealed record SyncSample(string Source, string Series, string Unit, long First, long Last, double Value, long? ResetsAt, double? Duration) : ISyncRow
{
    public bool IsValid => SyncLimits.Id(Source) && SyncLimits.Id(Series) && SyncLimits.Id(Unit) && SyncLimits.Time(First) && SyncLimits.Time(Last) && SyncLimits.Time(ResetsAt) && First <= Last
        && SyncLimits.Number(Value) && SyncLimits.Number(Duration);
    public void Write(Utf8JsonWriter w) { w.Text("s"); w.Text(Source); w.Text(Series); w.Text(Unit); w.Number(First); w.Number(Last); w.Number((double?)Value); w.Number(ResetsAt); w.Number(Duration); }
}

public sealed record SyncCycleKey(string Source, long Id) : ISyncRow
{
    public void Write(Utf8JsonWriter w) { w.Text("c"); w.Text(Source); w.Number(Id); }
}

/// 一个重置周期，对应 `quota_cycles` 的一行。
public sealed record SyncCycle(string Source, long Id, string Window, Msg Label, double? Duration, long? ResetsAt, long First, long Last, double Total, double Peak, long Resets, long Samples, bool Closed) : ISyncRow
{
    public bool IsValid => SyncLimits.Id(Source) && SyncLimits.Id(Window) && SyncLimits.Label(Label) && SyncLimits.Time(First) && SyncLimits.Time(Last) && SyncLimits.Time(ResetsAt) && First <= Last
        && SyncLimits.Number(Duration) && SyncLimits.Number(Total) && SyncLimits.Number(Peak) && Resets >= 0 && Samples >= 0;
    public void Write(Utf8JsonWriter w)
    {
        w.Text("c"); w.Text(Source); w.Number(Id); w.Text(Window);
        JsonSerializer.Serialize(w, Label, SyncJson.Options);
        w.Number(Duration); w.Number(ResetsAt); w.Number(First); w.Number(Last); w.Number((double?)Total); w.Number((double?)Peak); w.Number(Resets); w.Number(Samples);
        w.WriteBooleanValue(Closed);
    }
}

// MARK: 状态

/// 协议里的错误种类；原文里有目录名和 WSL 用户名，不外传。
public enum SyncFailure { Auth, Setup, Limited, Network, Changed, Other }

public sealed record SyncState(long? ScannedAt, List<SyncState.QuotaPart> Sources, List<SyncState.UsagePart> Usage)
{
    public sealed record Window(string Id, Msg Label, double Used, long? ResetsAt, double? Duration)
    {
        [JsonIgnore] public bool IsValid => SyncLimits.Id(Id) && SyncLimits.Label(Label) && SyncLimits.Number(Used) && SyncLimits.Time(ResetsAt) && SyncLimits.Number(Duration);
    }
    public sealed record Reset(Msg Label, int Count, long? ExpiresAt, Msg? Refills)
    {
        [JsonIgnore] public bool IsValid => SyncLimits.Label(Label) && Count >= 0 && SyncLimits.Time(ExpiresAt) && SyncLimits.Label(Refills);
    }
    public sealed record Money(Msg Label, Msg Value, Msg? Detail)
    {
        [JsonIgnore] public bool IsValid => SyncLimits.Label(Label) && SyncLimits.Label(Value) && SyncLimits.Label(Detail);
    }
    public sealed record Snapshot(long At, string? Plan, List<Window> Windows, List<Reset> Resets, long? ResetsAt, List<Money> Balances, List<Msg> Notes)
    {
        [JsonIgnore] public bool IsValid => SyncLimits.Time(At) && SyncLimits.Name(Plan) && SyncLimits.Time(ResetsAt) && Notes.All(SyncLimits.Label)
            && Windows.All(w => w.IsValid) && Resets.All(r => r.IsValid) && Balances.All(b => b.IsValid);

        public static Snapshot From(ProviderSnapshot s) => new(s.FetchedAt.Ms(), s.Plan,
            [.. s.Windows.Select(w => new Window(w.Id, w.Label, w.UsedPercent, w.ResetsAt.Ms(), w.DurationSeconds))],
            [.. s.Resets.Select(r => new Reset(r.Label, r.Count, r.ExpiresAt.Ms(), r.Refills))], s.ResetsReadAt.Ms(),
            [.. s.Balances.Select(b => new Money(b.Label, b.Value, b.Detail))],
            [.. s.Notes.Where(n => n.Key is not null && n.Args.Length == 0)]); // 原文和参数里可能带着系统或厂商的文字
    }
    /// 一个额度来源。
    public sealed record QuotaPart(string Ref, string Provider, string Site, string? Account, string? Title, List<string> Links, SyncFailure? Error, Snapshot? Snapshot)
    {
        [JsonIgnore] public bool IsValid => SyncLimits.Id(Ref) && SyncLimits.Id(Provider) && SyncLimits.Id(Site) && SyncLimits.Id(Account) && SyncLimits.Name(Title) && Links.All(SyncLimits.Id) && Snapshot?.IsValid != false;
    }
    /// 一个用量来源。
    public sealed record UsagePart(string Ref, string Kind, string Name, string Brand, bool Enabled, bool BuiltIn, bool Wsl, long? AsOf)
    {
        [JsonIgnore] public bool IsValid => SyncLimits.Id(Ref) && SyncLimits.Id(Kind) && SyncLimits.Id(Brand) && SyncLimits.Name(Name) && SyncLimits.Time(AsOf);
    }

    /// 本机的一个额度来源现在是什么情况。
    public sealed record Local(QuotaSource Source, ProviderSnapshot? Snapshot, SyncFailure? Failure);

    /// `links`：每个额度来源实际关联的用量来源；`asOf`：每个用量来源统计完整到什么时候。都用本机的来源 ID。
    public static SyncState Build(string me, DateTimeOffset? scannedAt, IEnumerable<Local> sources, IReadOnlyDictionary<string, List<string>> links,
        IEnumerable<(UsageSource Source, bool On)> usage, IReadOnlyDictionary<string, DateTimeOffset> asOf)
    {
        string Ref(string local) => SyncId.Source(me, local);
        return new(scannedAt.Ms(),
            [.. sources.Select(s => new QuotaPart(Ref(s.Source.Id), s.Source.Provider, s.Source.Site?.Id ?? "", s.Snapshot?.AccountKey,
                string.IsNullOrEmpty(s.Source.Nickname) ? null : SyncLimits.Clipped(s.Source.Nickname), [.. (links.GetValueOrDefault(s.Source.Id) ?? []).Select(Ref)],
                s.Failure, s.Snapshot is null ? null : SyncState.Snapshot.From(s.Snapshot))).Where(s => s.IsValid)],
            [.. usage.Select(u => new UsagePart(Ref(u.Source.Id), u.Source.Kind.ToString().ToLowerInvariant(), SyncLimits.Clipped(u.Source.Name), u.Source.BrandId, u.On, !u.Source.Custom,
                u.Source.Distro is not null, asOf.TryGetValue(u.Source.Id, out var at) ? at.Ms() : null)).Where(u => u.IsValid)]);
    }

    public (byte[] Json, string Hash) Encoded() => SyncJson.Encode(this) is var json ? (json, Convert.ToHexStringLower(SHA256.HashData(json))) : default;
}
