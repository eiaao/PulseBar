using System.ComponentModel;
using System.Globalization;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.RegularExpressions;
using Microsoft.Data.Sqlite;

namespace PulseBar;

/// 界面词条，和 macOS 版共用 Resources/i18n。strings.json 是 Windows 版专有的词条，同名时盖过共用的（例如“钥匙串”）。
public static partial class I18n
{
    /// 顺序就是 strings.json 里每条译文的顺序。
    public static readonly string[] Languages = ["zh-CN", "zh-TW", "en-US", "ja-JP", "ko-KR", "es-ES", "fr-FR", "de-DE", "pt-BR", "ru-RU", "it-IT"];
    public static string Language { get; private set; } = "";
    public static CultureInfo Culture { get; private set; } = CultureInfo.InvariantCulture;
    static Dictionary<string, string> table = [];

    static I18n() => Use(null);

    static readonly string system = CultureInfo.CurrentUICulture.Name;
    public static string SystemLanguage => Pick(system);

    static Stream Open(string name) => typeof(I18n).Assembly.GetManifestResourceStream(name) ?? throw new ArgumentException(name);

    /// null 或不认识的代码表示跟随系统。
    public static void Use(string? language)
    {
        if (!Languages.Contains(language)) language = SystemLanguage;
        if (language == Language) return;
        Language = language!;
        Culture = CultureInfo.GetCultureInfo(Language);
        table = Load(Language);
    }

    static Dictionary<string, string> Load(string language)
    {
        using var shared = Open($"i18n/{language}.json");
        var result = JsonSerializer.Deserialize<Dictionary<string, string>>(shared)!;
        using var own = Open("strings.json");
        var index = Array.IndexOf(Languages, language);
        foreach (var (key, texts) in JsonSerializer.Deserialize<Dictionary<string, string[]>>(own)!) result[key] = texts[index];
        return result;
    }

    /// 语种用自己的语言写的名字。
    public static string SelfName(string language)
    {
        using var stream = Open($"i18n/{language}.json");
        using var doc = JsonDocument.Parse(stream);
        return doc.RootElement.GetProperty("language.name").GetString()!;
    }

    static string Pick(string tag)
    {
        if (tag.StartsWith("zh")) return tag.Contains("Hant") || !tag.Contains("Hans") && (tag.EndsWith("TW") || tag.EndsWith("HK") || tag.EndsWith("MO")) ? "zh-TW" : "zh-CN";
        return Languages.FirstOrDefault(l => l[..2] == tag[..Math.Min(2, tag.Length)]) ?? "en-US";
    }

    public static bool Has(string key) => table.ContainsKey(key);

    public static string t(string key, params (string Name, object Value)[] args)
    {
        if (args.Any(a => a.Name == "count" && a.Value.ToString() == "1") && table.ContainsKey(key + ".one")) key += ".one";
        if (!table.TryGetValue(key, out var text)) return key;
        return args.Length == 0 ? text : Placeholder().Replace(text, m => args.FirstOrDefault(a => a.Name == m.Groups[1].Value).Value?.ToString() ?? m.Value);
    }

    [GeneratedRegex(@"\{(\w+)\}")] private static partial Regex Placeholder();
}

/// 一句还没定语种的话。错误和快照里都存它，显示时才翻译，所以切换语言后旧的内容也跟着变。
[JsonConverter(typeof(MsgConverter))]
public sealed record Msg(string? Key, string Verbatim, (string Name, Msg Value)[] Args)
{
    public static implicit operator Msg(string text) => new(null, text, []);
    /// 参数可以是数字、文字或另一句话。
    public static Msg Of(string key, params (string Name, object Value)[] args) =>
        new(key, "", [.. args.Select(a => (a.Name, a.Value as Msg ?? (Msg)Convert.ToString(a.Value, CultureInfo.InvariantCulture)!))]);
    public static Msg From(Exception e) => e switch
    {
        MsgException m => m.Msg,
        SqliteException => Of("error.usage.database", ("reason", Reason(e))),
        _ => Reason(e),
    };

    /// 系统错误的原因。.NET 和 SQLite 只有英文说明，常见的几种换成自己的词条，其余用 Windows 的说明。
    public static Msg Reason(Exception e)
    {
        var win32 = (e.HResult & 0xFFFF0000) == 0x80070000 ? e.HResult & 0xFFFF : 0;
        var known = e switch
        {
            SqliteException s => s.SqliteErrorCode switch { 5 or 6 => "inUse", 8 => "denied", 11 or 26 => "corrupted", 13 => "diskFull", _ => null },
            FileNotFoundException or DirectoryNotFoundException => "notFound",
            UnauthorizedAccessException => "denied",
            IOException => win32 switch { 2 or 3 => "notFound", 32 or 33 => "inUse", 39 or 112 => "diskFull", 51 or 53 or 59 or 64 or 67 => "unreachable", _ => null },
            _ => null,
        };
        return known is not null ? Of("win.error." + known) : win32 != 0 ? new Win32Exception(win32).Message : e.Message;
    }

    /// 窄的地方用的短名称：每个 `window.*` 词条都配了一条 `.short`。
    public Msg Short => Key?.StartsWith("window.") != true ? this
        : new(Key + ".short", "", [.. Args.Select(a => a.Name == "name" && a.Value.IsVerbatim ? (a.Name, (Msg)ShortPool(a.Value.Text)) : a)]);

    /// “MiniMax-M3”缩成“M3”，窄的地方才放得下。
    public static string ShortPool(string name) => name.StartsWith("minimax-", StringComparison.OrdinalIgnoreCase) && name.Length > 8 ? name[8..] : name;

    /// 收到的话可能是新版本才有的词条。
    public bool IsKnown => (Key is null || I18n.Has(Key)) && Args.All(a => a.Value.IsKnown);

    const string verbatimKey = "common.verbatim";
    /// 不翻译的文字：专有名词、金额、系统或厂商返回的原文。
    public bool IsVerbatim => Key is null or verbatimKey;
    /// 参数里的原文默认存成文字；Mac 版有几处存成一句话，用这个写出相同的内容。
    public static Msg Quoted(string text) => Of(verbatimKey, ("text", text));

    public string Text => Key is null ? Verbatim : I18n.t(Key, [.. Args.Select(a => (a.Name, (object)a.Value.Text))]);
    public override string ToString() => Text;

    static readonly JsonSerializerOptions storage = new() { Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping };
    /// 存进数据库文本列的形式，和 macOS 版的 `LocalizedMessage.encoded` 相同：键的顺序固定，相同的内容得到相同的文字。旧版本存的是原文。
    public string Encoded => JsonSerializer.Serialize(this, storage);
    public static Msg Decode(string text)
    {
        try { return text.StartsWith('{') || text.StartsWith('"') ? JsonSerializer.Deserialize<Msg>(text)! : text; }
        catch (JsonException) { return text; }
    }
}

public class MsgException(Msg msg) : Exception(msg.Text) { public Msg Msg => msg; }

sealed class MsgConverter : JsonConverter<Msg>
{
    public override Msg Read(ref Utf8JsonReader reader, Type type, JsonSerializerOptions options)
    {
        if (reader.TokenType == JsonTokenType.String) return reader.GetString()!;
        using var doc = JsonDocument.ParseValue(ref reader);
        return Parse(doc.RootElement);
    }

    static Msg Parse(JsonElement e) => e.ValueKind == JsonValueKind.String ? (Msg)e.GetString()!
        : e.Str("key") is { } key && e.Get("params") is { ValueKind: JsonValueKind.Object } p ? new Msg(key, "", [.. p.EnumerateObject().Select(x => (x.Name, Parse(x.Value)))])
        : throw new JsonException("Msg");

    /// 参数里的原文直接写成文字，单独一句的写成 common.verbatim。
    public override void Write(Utf8JsonWriter w, Msg m, JsonSerializerOptions options)
    {
        if (m.Key is null) m = Msg.Quoted(m.Verbatim);
        w.WriteStartObject();
        w.WriteString("key", m.Key);
        w.WriteStartObject("params");
        foreach (var (name, value) in m.Args.OrderBy(a => a.Name, StringComparer.Ordinal))
            if (value.Key is null) w.WriteString(name, value.Verbatim); else { w.WritePropertyName(name); Write(w, value, options); }
        w.WriteEndObject();
        w.WriteEndObject();
    }
}
