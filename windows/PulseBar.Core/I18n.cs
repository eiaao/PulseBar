using System.Globalization;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.RegularExpressions;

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
    public static Msg From(Exception e) => (e as MsgException)?.Msg ?? e.Message;

    public string Text => Key is null ? Verbatim : I18n.t(Key, [.. Args.Select(a => (a.Name, (object)a.Value.Text))]);
    public override string ToString() => Text;

    /// 存进数据库文本列的形式；旧版本存的是原文。
    public string Encoded => JsonSerializer.Serialize(this);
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

    public override void Write(Utf8JsonWriter w, Msg m, JsonSerializerOptions options)
    {
        if (m.Key is null) { w.WriteStringValue(m.Verbatim); return; }
        w.WriteStartObject();
        w.WriteString("key", m.Key);
        w.WriteStartObject("params");
        foreach (var (name, value) in m.Args) { w.WritePropertyName(name); Write(w, value, options); }
        w.WriteEndObject();
        w.WriteEndObject();
    }
}
