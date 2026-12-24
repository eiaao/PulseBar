using System.Globalization;
using System.Net.Http.Headers;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace PulseBar;

/// 检查更新的开关和上次的结果，存在 settings.json。
public sealed class UpdateSettings
{
    /// 每天自动检查一次。
    public bool Automatic { get; set; } = true;
    /// 上次查成的时间，和当时的最新版。
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] public DateTimeOffset? CheckedAt { get; set; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] public string? Latest { get; set; }
}

/// 看 GitHub 上有没有更新的正式版。只提示，不下载、不安装。
public sealed class UpdateChecker
{
    /// 只打开这个固定地址，不用返回内容里的网址。
    public const string DownloadPage = "https://github.com/eiaao/PulseBar/releases/latest";
    const string Api = "https://api.github.com/repos/eiaao/PulseBar/releases/latest";

    readonly UpdateSettings settings;
    readonly Func<string, (string, string)[], Task<HttpReply>> fetch;
    /// 设置或界面要更新时调用。
    readonly Action changed;
    DateTimeOffset? attemptedAt;

    public AppVersion Current { get; }
    /// 演示：不联网，怎么触发都不查。
    public bool Demo { get; init; }
    public bool Checking { get; private set; }
    /// 最近一次没查成的原因；查成了就清掉。
    public Msg? Failure { get; private set; }
    public DateTimeOffset? CheckedAt => settings.CheckedAt;
    /// 比现在用的新才有值。
    public AppVersion? Available => settings.Latest is { } text && AppVersion.Parse(text) is { } latest && latest.CompareTo(Current) > 0 ? latest : null;
    public bool IsAutomatic => settings.Automatic;

    public UpdateChecker(UpdateSettings settings, AppVersion current, Action changed) : this(settings, current, changed, HttpReply.Get) { }
    internal UpdateChecker(UpdateSettings settings, AppVersion current, Action changed, Func<string, (string, string)[], Task<HttpReply>> fetch) => (this.settings, Current, this.changed, this.fetch) = (settings, current, changed, fetch);

    public Task SetAutomatic(bool on) { settings.Automatic = on; changed(); return CheckIfDue(DateTimeOffset.Now); }

    /// 巡检时调用：查成后隔一天再查，没查成隔一小时再试。
    public Task CheckIfDue(DateTimeOffset now) =>
        settings.Automatic && !(now - settings.CheckedAt < TimeSpan.FromDays(1)) && !(now - attemptedAt < TimeSpan.FromHours(1)) ? Check(now) : Task.CompletedTask;

    public async Task Check(DateTimeOffset now)
    {
        if (Checking || Demo) return;
        (Checking, attemptedAt) = (true, now);
        changed();
        try { (settings.Latest, settings.CheckedAt, Failure) = ((await LatestRelease()).Text, now, null); }
        catch (ProviderException e) { Failure = e.Msg; }
        finally { Checking = false; }
        changed();
    }

    async Task<AppVersion> LatestRelease()
    {
        // 请求里的内容都是固定的，不带应用版本和界面语言。
        var reply = await fetch(Api, [("Accept", "application/vnd.github+json"), ("Accept-Language", "en"), ("User-Agent", "PulseBar")]);
        if (reply.Status == 404) throw new ProviderException(Msg.Of("error.update.noRelease"));
        if (LimitedUntil(reply) is { } retryAt) throw HttpReply.Limited(retryAt);
        if (reply.Status != 200) throw new ProviderException(Msg.Of("error.http", ("host", reply.Host), ("status", reply.Status)));
        try
        {
            using var doc = JsonDocument.Parse(reply.Body);
            var (release, tag) = (doc.RootElement, doc.RootElement.Need("tag_name"));
            // 这个接口本来就只给正式版；真给了草稿或预发布版，也不提示。
            if (release.Bool("draft") == true || release.Bool("prerelease") == true) throw new ProviderException(Msg.Of("error.update.noRelease"));
            return AppVersion.Parse(tag) ?? throw ProviderInfo.Changed(tag);
        }
        catch (Exception e) when (e is JsonException or FormatException or InvalidOperationException) { throw ProviderInfo.Changed(Msg.Of("error.payload", ("what", "GitHub Releases"), ("problem", ProviderInfo.Problem(e)))); }
    }

    /// GitHub 限流时返回 429，也可能是 403；403 还可能是别的原因，要有限流的响应头才算。
    static DateTimeOffset? LimitedUntil(HttpReply reply)
    {
        if (reply.Status is not (403 or 429)) return null;
        string? Header(string name) => reply.Headers?.TryGetValues(name, out var values) == true ? values.First() : null;
        if (Header("Retry-After") is null && Header("X-RateLimit-Remaining") == "0" && long.TryParse(Header("X-RateLimit-Reset"), NumberStyles.None, CultureInfo.InvariantCulture, out var at)) return DateTimeOffset.FromUnixTimeSeconds(Math.Min(at, DateTimeOffset.MaxValue.ToUnixTimeSeconds()));
        return reply.Status == 429 || Header("Retry-After") is not null || Header("X-RateLimit-Remaining") == "0" ? reply.RetryAt : null;
    }
}

/// `1.2.3` 或 `v1.2.3`。
public sealed record AppVersion(string Text) : IComparable<AppVersion>
{
    int[] parts = [];

    /// 认不出来的写法返回空。
    public static AppVersion? Parse(string tag)
    {
        var text = tag.StartsWith('v') ? tag[1..] : tag;
        List<int> parts = [];
        foreach (var part in text.Split('.'))
            if (int.TryParse(part, NumberStyles.None, CultureInfo.InvariantCulture, out var number)) parts.Add(number); else return null;
        while (parts.Count > 0 && parts[^1] == 0) parts.RemoveAt(parts.Count - 1); // 1.2 和 1.2.0 是同一个版本
        return new(text) { parts = [.. parts] };
    }

    public int CompareTo(AppVersion? other) => other is null ? 1 : parts.AsSpan().SequenceCompareTo(other.parts);
}
