using System.IO;
using System.Net.Http;
using System.Security.Cryptography;
using System.Text;
using Velopack;
using Velopack.Logging;
using Velopack.Sources;

namespace PulseBar.UpdateLab;

/// GitHub Releases 上的更新源。清单先验签再用；清单里有安装包的 SHA256，下载后由 Velopack 核对。
/// 验签必须在这里做：Velopack 一下载完就用新包里的 Update.exe 换掉旧的，之后再验就晚了。
/// 不用自带的 GithubSource：它要调有限流的接口，也不验签。不用 SimpleWebSource：它会把版本和系统信息带在网址里。
sealed class SignedReleases(string releases, string publicKey) : IUpdateSource
{
    static readonly HttpClient http = new() { DefaultRequestHeaders = { { "User-Agent", "PulseBar" } } };

    public async Task<VelopackAssetFeed> GetReleaseFeed(IVelopackLogger logger, string? appId, string channel, Guid? stagingId, VelopackAsset? latestLocalRelease)
    {
        // latest 只指向正式版，不含草稿和预发布版。
        var feed = await http.GetByteArrayAsync($"{releases}/latest/download/releases.{channel}.json");
        var signature = await http.GetStringAsync($"{releases}/latest/download/releases.{channel}.json.sig");
        using var key = ECDsa.Create();
        key.ImportFromPem(publicKey);
        if (!key.VerifyData(feed, Convert.FromBase64String(signature), HashAlgorithmName.SHA256)) throw new CryptographicException("the update feed is not signed by PulseBar");
        var assets = VelopackAssetFeed.FromJson(Encoding.UTF8.GetString(feed)).Assets;
        // 清单里只有从上一版到这一版的增量，上一版的完整包也列在里面。装着更早版本的不能用它：
        // Velopack 遇到“没变”的文件不核对底包，会把更早版本的文件留下来。
        if (!assets.Any(a => a.Type == VelopackAssetType.Full && a.Version == latestLocalRelease?.Version)) assets = [.. assets.Where(a => a.Type == VelopackAssetType.Full)];
        return new() { Assets = assets };
    }

    public async Task DownloadReleaseEntry(IVelopackLogger logger, VelopackAsset asset, string localFile, Action<int> progress, CancellationToken cancel)
    {
        // 按版本号取，不用 latest：查完到下载之间可能又发了新版。
        using var reply = await http.GetAsync($"{releases}/download/v{asset.Version}/{asset.FileName}", HttpCompletionOption.ResponseHeadersRead, cancel);
        reply.EnsureSuccessStatusCode();
        await using var file = File.Create(localFile);
        await reply.Content.CopyToAsync(file, cancel);
    }
}
