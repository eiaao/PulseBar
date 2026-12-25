using System.IO;
using System.Net.Http;
using System.Net.Sockets;
using System.Reflection;
using System.Security.Cryptography;
using System.Text;
using Velopack;
using Velopack.Exceptions;
using Velopack.Logging;
using Velopack.Sources;

namespace PulseBar;

/// 用 Velopack 查和装。
sealed class VelopackEngine : IUpdateEngine
{
    /// 重启时带上要装的版本：打开后还是旧版，就是没换成。
    public const string UpdatedTo = "--updated-to";

    /// 查更新时才创建：它要求 `VelopackApp` 先跑过，自动测试里没有。
    readonly Lazy<UpdateManager?> created = new(Create);
    UpdateManager? manager => created.Value;
    UpdateInfo? found;

    static UpdateManager? Create()
    {
        var app = typeof(VelopackEngine).Assembly;
        using var key = app.GetManifestResourceStream("update-public-key.pem");
        if (key is null) return null;
        return new(new SignedFeed(new(app.GetCustomAttributes<AssemblyMetadataAttribute>().First(a => a.Key == "UpdateFeed").Value!), new StreamReader(key).ReadToEnd()));
    }

    public Task<AppVersion?> Find() => Explained(async () =>
    {
        // 没有公钥，或者不是安装程序装的。
        if (manager?.IsInstalled != true) throw new MsgException(Msg.Of("error.update.localBuild"));
        found = await manager.CheckForUpdatesAsync();
        return found is null ? null : AppVersion.Parse(found.TargetFullRelease.Version.ToString());
    });

    public Task Download(IProgress<int> progress) => Explained(async () => { await manager!.DownloadUpdatesAsync(found!, progress.Report); return true; });

    /// 不用 ApplyUpdatesAndRestart：它直接结束进程，走不到应用自己的退出步骤。
    public void InstallAfterExit() => manager!.WaitExitThenApplyUpdates(found!, silent: true, restart: true, [UpdatedTo, found!.TargetFullRelease.Version.ToString()]);

    static async Task<T> Explained<T>(Func<Task<T>> run)
    {
        try { return await run(); }
        catch (ChecksumFailedException) { throw SignedFeed.Rejected; }
        catch (AcquireLockFailedException) { throw new MsgException(Msg.Of("win.error.inUse")); }
    }
}

/// 更新源：清单、清单的签名、安装包放在同一个地址下。清单先验签再用；安装包的 SHA256 写在清单里，下载后由 Velopack 核对。
/// 不能等下载完再验：Velopack 一下载完就用新包里的 Update.exe 换掉旧的。也不用它自带的来源：不验签，还会把版本和系统信息带在网址里。
sealed class SignedFeed(Uri feed, string publicKey, TimeSpan? stall = null) : IUpdateSource
{
    public static MsgException Rejected => new(Msg.Of("error.update.signature"));

    static readonly HttpClient http = new(new SocketsHttpHandler { UseCookies = false, ConnectTimeout = TimeSpan.FromSeconds(20) }) { Timeout = Timeout.InfiniteTimeSpan };

    public async Task<VelopackAssetFeed> GetReleaseFeed(IVelopackLogger logger, string? appId, string channel, Guid? stagingId, VelopackAsset? latestLocalRelease)
    {
        var name = $"releases.{channel}.json";
        var (list, signature) = (await Read(name), await Read(name + ".sig"));
        using var key = ECDsa.Create();
        key.ImportFromPem(publicKey);
        try { if (!key.VerifyData(list, Convert.FromBase64String(Encoding.ASCII.GetString(signature)), HashAlgorithmName.SHA256)) throw Rejected; }
        catch (FormatException) { throw Rejected; }
        return VelopackAssetFeed.FromJson(Encoding.UTF8.GetString(list));
    }

    public async Task DownloadReleaseEntry(IVelopackLogger logger, VelopackAsset asset, string localFile, Action<int> progress, CancellationToken cancel)
    {
        await using var file = File.Create(localFile);
        await Copy(asset.FileName, file, progress);
    }

    async Task<byte[]> Read(string name)
    {
        using var buffer = new MemoryStream();
        await Copy(name, buffer, _ => { });
        return buffer.ToArray();
    }

    /// 一分钟没有新内容就算断了；网速慢但一直在下的不受影响。进度最多每四分之一秒报一次。
    async Task Copy(string name, Stream to, Action<int> progress)
    {
        var host = feed.Host;
        using var idle = new CancellationTokenSource();
        void Rearm() => idle.CancelAfter(stall ?? TimeSpan.FromMinutes(1));
        try
        {
            Rearm();
            using var request = new HttpRequestMessage(HttpMethod.Get, new Uri(feed, name)) { Headers = { { "User-Agent", "PulseBar" }, { "Accept-Language", "en" } } };
            using var reply = await http.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, idle.Token);
            host = reply.RequestMessage!.RequestUri!.Host; // 跳转以后的
            if (!reply.IsSuccessStatusCode) throw new MsgException(Msg.Of("error.http", ("host", host), ("status", (int)reply.StatusCode)));
            var total = reply.Content.Headers.ContentLength;
            using var from = await reply.Content.ReadAsStreamAsync(idle.Token);
            var buffer = new byte[128 * 1024];
            long done = 0, reported = 0;
            while (await from.ReadAsync(buffer, idle.Token) is > 0 and var count)
            {
                Rearm();
                await to.WriteAsync(buffer.AsMemory(0, count));
                done += count;
                if (total is null || Environment.TickCount64 - reported < 250) continue;
                reported = Environment.TickCount64;
                progress((int)(done * 100 / total));
            }
        }
        catch (OperationCanceledException) { throw HttpReply.TimedOut(host); }
        catch (HttpRequestException e) when (e.HttpRequestError != HttpRequestError.Unknown) { throw HttpReply.Failed(e.HttpRequestError, host); }
        catch (HttpIOException e) { throw HttpReply.Failed(e.HttpRequestError, host); }
        catch (Exception e) when (e.GetBaseException() is SocketException) { throw HttpReply.Failed(HttpRequestError.ConnectionError, host); } // 连接被对方断开
    }
}
