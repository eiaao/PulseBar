using System.Net;
using System.Runtime.Versioning;
using System.Security.Cryptography;
using System.Text;
using Microsoft.Win32;
using static PulseBar.TestTools;

namespace PulseBar;

/// 检查更新和登录时打开。前半和 macOS 版的 UpdateTests 对应。
public sealed class AppServiceTests : ChineseTests
{
    sealed class FakeEngine : IUpdateEngine
    {
        public AppVersion? Latest = AppVersion.Parse("0.2.0");
        public Exception? FindError, DownloadError;
        /// 按顺序记下做过什么：find、download、install、quit。
        public readonly List<string> Done = [];
        public Action WhileDownloading = () => { };
        public Task<AppVersion?> Find() { Done.Add("find"); return FindError is null ? Task.FromResult(Latest) : Task.FromException<AppVersion?>(FindError); }
        public Task Download(IProgress<int> progress) { Done.Add("download"); WhileDownloading(); return DownloadError is null ? Task.CompletedTask : Task.FromException(DownloadError); }
        public void InstallAfterExit() => Done.Add("install");
    }

    static readonly MsgException offline = new(Msg.Of("error.network.dns", ("host", "pulsebar.top")));
    readonly UpdateSettings settings = new();
    readonly FakeEngine engine = new();

    AppUpdater Updater(string current = "0.1.0", bool demo = false) => new(settings, AppVersion.Parse(current)!, engine, () => { }, () => { }, () => engine.Done.Add("quit")) { Demo = demo };

    [Theory, InlineData("0.1.0", "0.1.0", 0), InlineData("0.1.0", "v0.1.1", 1), InlineData("0.9.0", "0.10.0", 1), InlineData("1.0", "1.0.0", 0), InlineData("1.0.1", "1.0", -1), InlineData("2.0.0", "v1.9.9", -1)]
    public void Compares(string current, string latest, int order) => Assert.Equal(order, Math.Sign(AppVersion.Parse(latest)!.CompareTo(AppVersion.Parse(current))));

    [Theory, InlineData(""), InlineData("v"), InlineData("latest"), InlineData("1.2-beta"), InlineData("1..2"), InlineData("１.2"), InlineData("1. 2"), InlineData("+1.2")]
    public void RejectsOtherTags(string tag) => Assert.Null(AppVersion.Parse(tag));

    [Fact] public async Task CheckingNeverDownloads()
    {
        var updater = Updater();
        Assert.True(updater.CheckedAt is null && updater.Available is null);
        await updater.Check(now);
        Assert.Equal(("0.2.0", now, null, UpdatePhase.Idle), (updater.Available?.Text, updater.CheckedAt!.Value, updater.CheckFailure, updater.Phase));
        Assert.Equal(["find"], engine.Done);
        // 重启后还记得；装了新版就不再提示。
        Assert.Equal("0.2.0", Updater().Available?.Text);
        Assert.Null(Updater("0.2.0").Available);
        // 新版撤回了，提示跟着消失。
        engine.Latest = null;
        await updater.Check(now.AddMinutes(1));
        Assert.True(updater.Available is null && updater.CheckedAt == now.AddMinutes(1));
    }

    /// 没查成不能当成“已是最新”：上次查成的时间和结果不变，同时写明这次没查成。
    [Fact] public async Task FailuresAreNotUpToDate()
    {
        var updater = Updater();
        engine.FindError = offline;
        await updater.Check(now);
        Assert.Equal(("error.network.dns", null, UpdatePhase.Idle), (updater.CheckFailure?.Key, updater.CheckedAt, updater.Phase));
        engine.FindError = null;
        await updater.Check(now);
        engine.FindError = offline;
        await updater.Check(now.AddMinutes(1));
        Assert.Equal(("error.network.dns", now, "0.2.0"), (updater.CheckFailure?.Key, updater.CheckedAt!.Value, updater.Available?.Text));
    }

    [Fact] public async Task AutomaticChecks()
    {
        var updater = Updater();
        await updater.CheckIfDue(now);
        await updater.CheckIfDue(now.AddDays(1).AddSeconds(-1));
        Assert.Single(engine.Done);
        engine.FindError = offline;
        await updater.CheckIfDue(now.AddDays(1));
        await updater.CheckIfDue(now.AddDays(1).AddMinutes(59));
        Assert.Equal(2, engine.Done.Count);
        await updater.CheckIfDue(now.AddDays(1).AddHours(1));
        Assert.Equal(3, engine.Done.Count);
        await updater.SetAutomatic(false);
        await updater.CheckIfDue(now.AddDays(9));
        Assert.Equal((3, false), (engine.Done.Count, Updater().IsAutomatic));
    }

    /// 装之前重新查一次，装的是当时最新的；下载时再点不起作用。
    [Fact] public async Task InstallsTheNewestVersion()
    {
        var updater = Updater();
        await updater.Check(now);
        engine.Latest = AppVersion.Parse("0.3.0");
        engine.WhileDownloading = () =>
        {
            Assert.Equal((UpdatePhase.Downloading, "0.3.0"), (updater.Phase, updater.Available?.Text));
            Assert.True(updater.Install(now).IsCompleted && updater.Check(now).IsCompleted);
        };
        await updater.Install(now);
        Assert.Equal(["find", "find", "download", "install", "quit"], engine.Done);
        Assert.Equal(UpdatePhase.Installing, updater.Phase);
    }

    [Fact] public async Task FailedInstallsCanBeRetried()
    {
        var updater = Updater();
        engine.DownloadError = new MsgException(Msg.Of("error.update.signature"));
        await updater.Install(now);
        Assert.Equal(("error.update.signature", null, UpdatePhase.Idle, "0.2.0"), (updater.InstallFailure?.Key, updater.CheckFailure, updater.Phase, updater.Available?.Text));
        Assert.Equal(["find", "download"], engine.Done);
        engine.DownloadError = null;
        await updater.Install(now);
        Assert.True(updater.InstallFailure is null && engine.Done[^1] == "quit");
        // 点的时候新版已经撤回：不装，也不退出。
        (updater, engine.Latest) = (Updater(), null);
        engine.Done.Clear();
        await updater.Install(now);
        Assert.Equal((UpdatePhase.Idle, null), (updater.Phase, updater.Available));
        Assert.Equal(["find"], engine.Done);
    }

    /// 重启后还是旧版，要说没换成；换成了就不说。
    [Fact] public void SaysWhenTheOldVersionCameBack()
    {
        var (old, updated) = (Updater(), Updater("0.2.0"));
        old.NotReplaced(AppVersion.Parse("0.2.0")!);
        updated.NotReplaced(AppVersion.Parse("0.2.0")!);
        Assert.Equal(("win.update.notReplaced", null), (old.InstallFailure?.Key, updated.InstallFailure));
    }

    /// 演示模式不联网：怎么点都不查，开关照样能切。
    [Fact] public async Task DemoNeverAsks()
    {
        var updater = Updater(demo: true);
        await updater.SetAutomatic(false);
        await updater.SetAutomatic(true);
        await updater.Check(now);
        await updater.Install(now);
        Assert.Equal((0, true, UpdatePhase.Idle), (engine.Done.Count, updater.IsAutomatic, updater.Phase));
    }

    /// 清单被改过、签名用了别的密钥、签名不成样子，都不能用。请求里的内容都是固定的。
    [Fact] public async Task OnlyTrustsASignedFeed()
    {
        using ECDsa ours = ECDsa.Create(ECCurve.NamedCurves.nistP256), theirs = ECDsa.Create(ECCurve.NamedCurves.nistP256);
        var list = """{"Assets":[{"PackageId":"top.pulsebar.app","Version":"0.2.0","Type":"Full","FileName":"a.nupkg","SHA1":"","SHA256":"","Size":1}]}""";
        string Sign(ECDsa key) => Convert.ToBase64String(key.SignData(Encoding.UTF8.GetBytes(list), HashAlgorithmName.SHA256));
        async Task<(string? Version, List<string> Requests)> Read(string body, string signature)
        {
            using var server = new HttpListener();
            var port = Random.Shared.Next(20000, 40000);
            server.Prefixes.Add($"http://localhost:{port}/updates/");
            server.Start();
            List<string> requests = [];
            _ = Task.Run(async () =>
            {
                for (var i = 0; i < 2; i++)
                {
                    var context = await server.GetContextAsync();
                    lock (requests) requests.Add($"{context.Request.RawUrl} {context.Request.UserAgent} {context.Request.Headers["Accept-Language"]}");
                    context.Response.Close(Encoding.UTF8.GetBytes(context.Request.RawUrl!.EndsWith(".sig") ? signature : body), false);
                }
            });
            var feed = await new SignedFeed(new($"http://localhost:{port}/updates/"), ours.ExportSubjectPublicKeyInfoPem()).GetReleaseFeed(null!, null, "win", null, null);
            return (feed.Assets.Single().Version.ToString(), requests);
        }
        var (version, requests) = await Read(list, Sign(ours));
        Assert.Equal("0.2.0", version);
        Assert.Equal(["/updates/releases.win.json PulseBar en", "/updates/releases.win.json.sig PulseBar en"], requests);
        foreach (var (body, signature) in new[] { (list.Replace("0.2.0", "9.9.9"), Sign(ours)), (list, Sign(theirs)), (list, "<html>") })
            Assert.Equal("error.update.signature", (await Assert.ThrowsAsync<MsgException>(() => Read(body, signature))).Msg.Key);
    }

    /// 服务器一直没动静时要报超时，不能永远停在“正在下载”。
    [Fact] public async Task GivesUpWhenNothingArrives()
    {
        using var silent = new System.Net.Sockets.TcpListener(IPAddress.Loopback, 0);
        silent.Start();
        var feed = new SignedFeed(new($"http://127.0.0.1:{((IPEndPoint)silent.LocalEndpoint).Port}/"), "", stall: TimeSpan.FromMilliseconds(200));
        Assert.Equal("error.network.timeout", (await Assert.ThrowsAsync<ProviderException>(() => feed.GetReleaseFeed(null!, null, "win", null, null))).Msg.Key);
    }

    [Fact] public void ReleasePage() => Assert.Equal("https://github.com/eiaao/PulseBar/releases/tag/v0.2.0", AppUpdater.ReleasePage(AppVersion.Parse("0.2.0")!));

    // MARK: 登录时打开

    sealed class FakeService : ILoginService
    {
        public bool Refuses;
        public LoginStatus Status { get; set; }
        public void Register() { if (Refuses) throw new UnauthorizedAccessException(); Status = LoginStatus.On; }
        public void Unregister() => Status = LoginStatus.Off;
    }

    /// 显示的是系统里的实际状态，不是用户上次点了什么。
    [Fact] public void LoginItemFollowsTheSystem()
    {
        var service = new FakeService();
        var item = new LoginItem(service);
        Assert.Equal(LoginStatus.Off, item.Status);
        item.Set(true);
        Assert.True(item.Status == LoginStatus.On && item.Problem is null);
        service.Status = LoginStatus.Blocked; // 用户在 Windows 设置里关掉了
        Assert.True(item.Refresh() && item.Status == LoginStatus.Blocked && !item.Refresh());
        item.Set(false);
        Assert.Equal(LoginStatus.Off, item.Status);
        service.Refuses = true;
        item.Set(true);
        Assert.Equal((LoginStatus.Off, I18n.t("win.error.denied")), (item.Status, item.Problem?.Text));
    }

    /// 用测试专用的注册表位置，不碰真实的登录项。
    [Fact, SupportedOSPlatform("windows")] public void RunKey()
    {
        const string parent = @"Software\PulseBar.Tests";
        var root = $@"{parent}\{Guid.NewGuid():N}";
        try
        {
            var login = new RunKeyLogin(@"C:\Program Files\PulseBar\PulseBar.exe", root);
            login.Unregister(); // 从没登记过，关掉也不出错
            Assert.Equal(LoginStatus.Off, login.Status);
            login.Register();
            using var run = Registry.CurrentUser.OpenSubKey(root + @"\Run")!;
            Assert.Equal(("\"C:\\Program Files\\PulseBar\\PulseBar.exe\"", LoginStatus.On), ((string)run.GetValue("PulseBar")!, login.Status));
            Assert.Equal(LoginStatus.Off, new RunKeyLogin(@"D:\PulseBar\PulseBar.exe", root).Status); // 别处的另一份
            using var approved = Registry.CurrentUser.CreateSubKey(root + @"\Explorer\StartupApproved\Run");
            foreach (var (first, expected) in new[] { ((byte)3, LoginStatus.Blocked), ((byte)2, LoginStatus.On), ((byte)7, LoginStatus.Blocked), ((byte)6, LoginStatus.On) })
            {
                approved.SetValue("PulseBar", new byte[] { first, 0, 0, 0, 1, 2, 3, 4, 5, 6, 7, 8 });
                Assert.Equal(expected, login.Status);
            }
            login.Unregister();
            Assert.Equal(LoginStatus.Off, login.Status);
        }
        finally
        {
            Registry.CurrentUser.DeleteSubKeyTree(root, false);
            using var rest = Registry.CurrentUser.OpenSubKey(parent);
            if (rest is { SubKeyCount: 0, ValueCount: 0 }) Registry.CurrentUser.DeleteSubKey(parent, false);
        }
    }
}
