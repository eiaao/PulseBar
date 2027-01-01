using System.Buffers;
using System.Security.Cryptography;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace PulseBar;

// 两台机器之间的消息，见 docs/sync-protocol.md 第四、六节。收到的内容只在这里检查一次，任何一项不对就整个拒绝；
// 发送方用同一套 `IsValid` 先滤掉不合规的，免得一条坏数据挡住整台机器。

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

    /// 收状态用：缺了字段、不该为空的是空、不认识的错误种类，都算格式不对。
    static readonly JsonSerializerOptions strict = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase, RespectRequiredConstructorParameters = true, RespectNullableAnnotations = true, Converters = { new JsonStringEnumConverter(JsonNamingPolicy.CamelCase, allowIntegerValues: false) },
    };

    public static SyncState State(string json) => Checked(() => JsonSerializer.Deserialize<SyncState>(json, strict)) is { IsValid: true } state ? state : throw SyncException.Invalid("state");

    public static byte[] Encode<T>(T value) => JsonSerializer.SerializeToUtf8Bytes(value, Options);

    static T Checked<T>(Func<T> read)
    {
        try { return read(); }
        catch (Exception e) when (e is JsonException or InvalidOperationException or FormatException) { throw SyncException.Invalid("JSON"); }
    }

    static JsonElement Field(this JsonElement e, string name) => e.TryGetProperty(name, out var value) ? value : throw SyncException.Invalid(name);
    static string Must(this JsonElement e, string name) => e.Field(name).GetString() ?? throw SyncException.Invalid(name);

    /// 对方发来的一条消息，拉取的回复除外。缺了字段就拒绝，不认识的忽略。
    public static SyncMessage Read(byte[] plain) => Checked(() =>
    {
        using var doc = JsonDocument.Parse(plain);
        var root = doc.RootElement;
        static SyncCursor Cursor(JsonElement e) => new(e.Field("store").GetString(), e.Field("after").GetInt64());
        return new SyncMessage
        {
            Hello = root.Get("hello") is { } h ? new(h.Must("id"), h.Must("name"), h.Must("os"), h.Must("app"), h.Field("now").GetInt64(), h.Field("v").GetInt32()) : null,
            Pull = root.Get("pull") is { } p ? new(p.Field("state").GetString(), Cursor(p.Field("usage")), Cursor(p.Field("history"))) : null,
            Error = root.Str("error"), V = (int?)root.Int("v"),
        };
    });

    /// 对方回的 `{"error":…}`。
    public static SyncException Refusal(string reason, int? version) => reason switch
    {
        "version" => new(Msg.Of("error.sync.version", ("version", version ?? 0))),
        "removed" => SyncException.Removed,
        _ => new(Msg.Of("error.sync.refused", ("reason", reason))),
    };

    /// 拉取的回复，每一行都检查过。
    public static SyncReply ReadReply(byte[] plain) => Checked(() =>
    {
        using var doc = JsonDocument.Parse(plain);
        var root = doc.RootElement;
        if (root.Str("error") is { } reason) throw Refusal(reason, (int?)root.Int("v"));
        return new SyncReply(root.Must("stateHash"), root.Get("state") is { } state ? State(state.GetRawText()) : null,
            Detailed(Page(root.Field("usage"), "usage", UsageRow, UsageKey), root.Get("usageDetails")), Page(root.Field("history"), "history", HistoryRow, HistoryKey));
    });

    static SyncPage Page(JsonElement e, string name, Func<JsonElement, ISyncRow?> row, Func<JsonElement, ISyncRow?> key)
    {
        List<ISyncRow> List(string part, Func<JsonElement, ISyncRow?> read) => [.. e.Field(part).EnumerateArray().Select(x => read(x) ?? throw SyncException.Invalid($"{name}.{part}"))];
        return new(e.Must("store"), List("rows", row), List("gone", key), e.Field("next").GetInt64(), e.Field("more").GetBoolean());
    }

    /// `usageDetails` 的一行：`rows` 里的第几行、渠道、生成毫秒数，后面多出来的不看。旧版的回复里没有这个字段。
    static SyncPage Detailed(SyncPage page, JsonElement? details)
    {
        foreach (var d in details?.EnumerateArray() ?? default)
        {
            var at = d.GetArrayLength() < 3 ? -1 : d[0].GetInt32();
            if (at < 0 || at >= page.Rows.Count || (SyncUsageRow)page.Rows[at] with { Channel = d[1].GetString(), GenerationMs = Whole(d[2]) } is not { IsValid: true } row) throw SyncException.Invalid("usageDetails");
            page.Rows[at] = row;
        }
        return page;
    }

    static string Text(JsonElement e) => e.GetString() ?? throw new FormatException();
    static long? Whole(JsonElement e) => e.ValueKind == JsonValueKind.Null ? null : e.GetInt64();
    static double? Real(JsonElement e) => e.ValueKind == JsonValueKind.Null ? null : e.GetDouble();

    static SyncUsageRow? UsageRow(JsonElement r) => r.GetArrayLength() == 9 && new SyncUsageRow(Text(r[0]), Text(r[1]), r[2].GetInt64(), r[3].GetString(),
        r[4].GetInt64(), r[5].GetInt64(), r[6].GetInt64(), r[7].GetInt64(), r[8].GetInt64()) is { IsValid: true } row ? row : null;

    static SyncUsageKey? UsageKey(JsonElement r) => r.GetArrayLength() == 2 && new SyncUsageKey(Text(r[0]), Text(r[1])) is var key && SyncLimits.Id(key.Source) && SyncLimits.Id(key.Id) ? key : null;

    static ISyncRow? HistoryRow(JsonElement r) => (Text(r[0]), r.GetArrayLength()) switch
    {
        ("s", 9) => new SyncSample(Text(r[1]), Text(r[2]), Text(r[3]), r[4].GetInt64(), r[5].GetInt64(), r[6].GetDouble(), Whole(r[7]), Real(r[8])) is { IsValid: true } s ? s : null,
        ("c", 14) => new SyncCycle(Text(r[1]), r[2].GetInt64(), Text(r[3]), r[4].Deserialize<Msg>() ?? throw new FormatException(), Real(r[5]), Whole(r[6]), r[7].GetInt64(), r[8].GetInt64(),
            r[9].GetDouble(), r[10].GetDouble(), r[11].GetInt64(), r[12].GetInt64(), r[13].GetBoolean()) is { IsValid: true } c ? c : null,
        _ => null,
    };

    static ISyncRow? HistoryKey(JsonElement r) => (Text(r[0]), r.GetArrayLength()) switch
    {
        ("s", 4) when SyncLimits.Id(r[1].GetString()) && SyncLimits.Id(r[2].GetString()) => new SyncSampleKey(Text(r[1]), Text(r[2]), r[3].GetInt64()),
        ("c", 3) when SyncLimits.Id(r[1].GetString()) => new SyncCycleKey(Text(r[1]), r[2].GetInt64()),
        _ => null,
    };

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
            WriteDetails(w, usage.Rows);
            history.Write(w, "history");
            w.WriteEndObject();
        }
        return buffer.WrittenSpan.ToArray();
    }

    /// 两项都没有的行不写；一行都没有时整个字段不写。
    static void WriteDetails(Utf8JsonWriter w, List<ISyncRow> rows)
    {
        var started = false;
        for (var i = 0; i < rows.Count; i++)
        {
            if (rows[i] is not SyncUsageRow { Channel: var channel, GenerationMs: var time } || channel is null && time is null) continue;
            if (!started) w.WriteStartArray("usageDetails");
            started = true;
            w.WriteStartArray();
            w.WriteNumberValue(i); w.Text(channel); w.Number(time);
            w.WriteEndArray();
        }
        if (started) w.WriteEndArray();
    }
}

// MARK: 一页变化

/// `rows` 或 `gone` 里的一行，写成 JSON 数组。
public interface ISyncRow { void Write(Utf8JsonWriter w); }

public sealed record SyncPage(string Store, List<ISyncRow> Rows, List<ISyncRow> Gone, long Next, bool More)
{
    /// `cursor` 是请求里带去的。换过库时是从头发的，不和旧游标比较。
    internal void Check(SyncCursor cursor, int limit)
    {
        var start = Store == cursor.Store ? cursor.After : 0;
        if (!SyncLimits.Id(Store) || Rows.Count + Gone.Count > limit || Next < start || More && Next == start) throw SyncException.Invalid("page");
    }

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

/// `State` 为空表示和已有的相同。
public sealed record SyncReply(string StateHash, SyncState? State, SyncPage Usage, SyncPage History);

/// 一次拉取收到的全部内容。收完所有页才写库，中途断线就整个丢掉。
public sealed class SyncBatch(SyncPull from)
{
    public sealed class Part(SyncCursor cursor)
    {
        public SyncCursor Cursor { get; private set; } = cursor;
        /// 对方换了库：用这次收到的整个换掉旧的。
        public bool Replaces { get; private set; }
        /// 按收到的次序，行和要删的键混在一起：同一个键出现几次时，以最后一次为准。
        public List<ISyncRow> Changes { get; } = [];

        internal void Add(SyncPage page)
        {
            // 中途又换了库，前面收的几页就不要了。
            if (page.Store != Cursor.Store) { Replaces = true; Changes.Clear(); }
            Changes.AddRange(page.Rows);
            Changes.AddRange(page.Gone);
            Cursor = new(page.Store, page.Next);
        }
    }

    public string? StateHash { get; private set; } = from.State;
    /// 没变时为空。
    public SyncState? State { get; private set; }
    public Part Usage { get; } = new(from.Usage);
    public Part History { get; } = new(from.History);
    /// 收到的内容和已有的不同，不只是又同步了一次。
    public bool HasNews => State is not null || Usage.Replaces || History.Replaces || Usage.Changes.Count + History.Changes.Count > 0;

    /// 接着要下一页时发的请求。
    public SyncPull Pull => new(StateHash, Usage.Cursor, History.Cursor);

    public void Add(SyncReply reply)
    {
        reply.Usage.Check(Usage.Cursor, SyncLimits.UsagePage);
        reply.History.Check(History.Cursor, SyncLimits.HistoryPage);
        if (reply.State is null && reply.StateHash != StateHash) throw SyncException.Invalid("stateHash");
        (StateHash, State) = (reply.StateHash, reply.State ?? State);
        Usage.Add(reply.Usage);
        History.Add(reply.History);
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

/// `Channel`、`GenerationMs` 不写在这一行里：旧版要求正好九项。它们放在回复的 `usageDetails` 里。
public sealed record SyncUsageRow(string Source, string Id, long Ts, string? Model, long Input, long Output, long CacheRead, long CacheWrite5m, long CacheWrite1h, string? Channel = null, long? GenerationMs = null) : ISyncRow
{
    public static SyncUsageRow Of(string source, UsageEvent e) => new(source, e.Id, e.Ts, e.Model, e.Input, e.Output, e.CacheRead, e.CacheWrite5m, e.CacheWrite1h, e.Channel, e.GenerationMs);
    public bool IsValid => SyncLimits.Id(Source) && SyncLimits.Id(Id) && SyncLimits.Id(Model) && SyncLimits.Time(Ts) && SyncLimits.Tokens(Input, Output, CacheRead, CacheWrite5m, CacheWrite1h)
        && SyncLimits.Id(Channel) && SyncLimits.Tokens(GenerationMs ?? 0);
    public long Tokens => Input + Output + CacheRead + CacheWrite5m + CacheWrite1h;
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
        /// 这两项可选：没有就不写，旧版也没有。含义见 `QuotaWindow`。
        [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] public long? ExpiresAt { get; init; }
        [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] public bool? Measured { get; init; }
        [JsonIgnore] public bool IsValid => SyncLimits.Id(Id) && SyncLimits.Label(Label) && SyncLimits.Number(Used) && SyncLimits.Time(ResetsAt) && SyncLimits.Time(ExpiresAt) && SyncLimits.Number(Duration);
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
        [JsonIgnore] public bool IsValid => SyncLimits.Time(At) && SyncLimits.Name(Plan) && SyncLimits.Time(ResetsAt) && Notes.All(n => n is not null && SyncLimits.Label(n))
            && Windows.All(w => w is { IsValid: true }) && Resets.All(r => r is { IsValid: true }) && Balances.All(b => b is { IsValid: true });

        public static Snapshot From(ProviderSnapshot s) => new(s.FetchedAt.Ms(), s.Plan,
            [.. s.Windows.Select(w => new Window(w.Id, w.Label, w.UsedPercent, w.ResetsAt.Ms(), w.DurationSeconds) { ExpiresAt = w.ExpiresAt.Ms() is { } end ? Math.Min(end, SyncLimits.MaxTime) : null, Measured = w.Measured })],
            [.. s.Resets.Select(r => new Reset(r.Label, r.Count, r.ExpiresAt.Ms(), r.Refills))], s.ResetsReadAt.Ms(),
            [.. s.Balances.Select(b => new Money(b.Label, b.Value, b.Detail))],
            [.. s.Notes.Where(n => n.Key is not null && n.Args.Length == 0)]); // 原文和参数里可能带着系统或厂商的文字

        /// 还原成本机的类型。余额的数值不在里面，历史另外同步。对方版本较新时，可能有这一版不认识的词条。
        [JsonIgnore] public ProviderSnapshot Local
        {
            get
            {
                static DateTimeOffset? Date(long? time) => time is { } ms ? DateTimeOffset.FromUnixTimeMilliseconds(ms) : null;
                static Msg Known(Msg m) => m.IsKnown ? m : Msg.Of("sync.unknownText");
                return new(Plan, Date(At)!.Value)
                {
                    Windows = [.. Windows.Select(w => new QuotaWindow(w.Id, w.Label.IsKnown ? w.Label : QuotaWindow.LabelFor(w.Duration), w.Used, Date(w.ResetsAt), w.Duration) { ExpiresAt = Date(w.ExpiresAt), Measured = w.Measured })],
                    Resets = [.. Resets.Select(r => new ResetCredit(Known(r.Label), r.Count, Date(r.ExpiresAt), r.Refills is null ? null : Known(r.Refills)))], ResetsReadAt = Date(ResetsAt),
                    Balances = [.. Balances.Select(b => new Balance(Known(b.Label), Known(b.Value), b.Detail is null ? null : Known(b.Detail)))],
                    Notes = [.. Notes.Select(Known)],
                };
            }
        }
    }
    /// 一个额度来源。
    public sealed record QuotaPart(string Ref, string Provider, string Site, string? Account, string? Title, List<string> Links, SyncFailure? Error, Snapshot? Snapshot)
    {
        /// `Links` 是用户明确选过的才写 true；默认的和旧版都没有。
        [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] public bool? LinksChosen { get; init; }
        [JsonIgnore] public bool IsValid => SyncLimits.Id(Ref) && SyncLimits.Id(Provider) && SyncLimits.Id(Site) && SyncLimits.Id(Account) && SyncLimits.Name(Title) && Links.All(l => l is not null && SyncLimits.Id(l)) && Snapshot?.IsValid != false;
    }
    /// 一个用量来源。
    public sealed record UsagePart(string Ref, string Kind, string Name, string Brand, bool Enabled, bool BuiltIn, bool Wsl, long? AsOf)
    {
        [JsonIgnore] public bool IsValid => SyncLimits.Id(Ref) && SyncLimits.Id(Kind) && SyncLimits.Id(Brand) && SyncLimits.Name(Name) && SyncLimits.Time(AsOf);
    }

    /// 列表里不能有空项：读 JSON 时只检查了字段本身。
    [JsonIgnore] public bool IsValid => SyncLimits.Time(ScannedAt) && Sources.All(s => s is { IsValid: true }) && Usage.All(u => u is { IsValid: true });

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
                s.Failure, s.Snapshot is null ? null : SyncState.Snapshot.From(s.Snapshot)) { LinksChosen = s.Source.UsageSources is null ? null : true }).Where(s => s.IsValid)],
            [.. usage.Select(u => new UsagePart(Ref(u.Source.Id), u.Source.Kind.ToString().ToLowerInvariant(), SyncLimits.Clipped(u.Source.Name), u.Source.BrandId, u.On, !u.Source.Custom,
                u.Source.Distro is not null, asOf.TryGetValue(u.Source.Id, out var at) ? at.Ms() : null)).Where(u => u.IsValid)]);
    }

    public (byte[] Json, string Hash) Encoded() => SyncJson.Encode(this) is var json ? (json, Convert.ToHexStringLower(SHA256.HashData(json))) : default;
}
