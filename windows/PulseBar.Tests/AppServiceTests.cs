using System.Runtime.Versioning;
using System.Text;
using Microsoft.Win32;
using static PulseBar.TestTools;

namespace PulseBar;

/// 检查更新和登录时打开。前半和 macOS 版的 UpdateTests 对应。
public sealed class AppServiceTests : ChineseTests
{
    readonly UpdateSettings settings = new();
    readonly List<(string Url, (string, string)[] Headers)> requests = [];
    int status = 200;
    string body = """{"tag_name":"v0.2.0","draft":false,"prerelease":false}""";
    ProviderException? error;
    (string, string)[] headers = [];

    UpdateChecker Checker(string current = "0.1.0") => new(settings, AppVersion.Parse(current)!, () => { }, (url, sent) =>
    {
        requests.Add((url, sent));
        if (error is not null) throw error;
        var response = new HttpResponseMessage();
        foreach (var (name, value) in headers) response.Headers.TryAddWithoutValidation(name, value);
        return Task.FromResult(new HttpReply(status, Encoding.UTF8.GetBytes(body), "api.github.com", now.AddMinutes(5)) { Headers = response.Headers });
    });

    [Theory, InlineData("0.1.0", "0.1.0", 0), InlineData("0.1.0", "v0.1.1", 1), InlineData("0.9.0", "0.10.0", 1), InlineData("1.0", "1.0.0", 0), InlineData("1.0.1", "1.0", -1), InlineData("2.0.0", "v1.9.9", -1)]
    public void Compares(string current, string latest, int order) => Assert.Equal(order, Math.Sign(AppVersion.Parse(latest)!.CompareTo(AppVersion.Parse(current))));

    [Theory, InlineData(""), InlineData("v"), InlineData("latest"), InlineData("1.2-beta"), InlineData("1..2"), InlineData("１.2"), InlineData("1. 2"), InlineData("+1.2")]
    public void RejectsOtherTags(string tag) => Assert.Null(AppVersion.Parse(tag));

    [Fact] public async Task FindsANewerVersion()
    {
        var checker = Checker();
        Assert.True(checker.CheckedAt is null && checker.Available is null);
        await checker.Check(now);
        Assert.Equal(("0.2.0", now, null), (checker.Available?.Text, checker.CheckedAt!.Value, checker.Failure));
        // 重启后还记得；装了新版就不再提示。
        Assert.Equal("0.2.0", Checker().Available?.Text);
        Assert.Null(Checker("0.2.0").Available);
    }

    /// 断网、没有发布、草稿和预发布版、内容不对：都要说没查成，不能当成“已是最新”。
    [Fact] public async Task FailuresAreNotUpToDate()
    {
        var checker = Checker();
        var offline = new ProviderException(Msg.Of("error.network.dns", ("host", "api.github.com")));
        error = offline;
        await checker.Check(now);
        Assert.Equal(("error.network.dns", null), (checker.Failure?.Key, checker.CheckedAt));
        error = null;
        foreach (var (code, text, key) in new[]
        {
            (403, "{}", "error.http"), (404, "{}", "error.update.noRelease"), (500, "{}", "error.http"), (302, "", "error.http"), (200, "<html>", "error.responseChanged"), (200, "[]", "error.responseChanged"), (200, "{}", "error.responseChanged"),
            (200, """{"tag_name":"nightly"}""", "error.responseChanged"), (200, """{"tag_name":"v9.0.0","draft":true}""", "error.update.noRelease"), (200, """{"tag_name":"v9.0.0","prerelease":true}""", "error.update.noRelease"),
        })
        {
            (status, body) = (code, text);
            await checker.Check(now);
            Assert.Equal((key, null, null), (checker.Failure?.Key, checker.CheckedAt, checker.Available));
        }
        (status, body) = (200, """{"tag_name":"v0.1.0"}""");
        await checker.Check(now);
        Assert.True(checker.Failure is null && checker.CheckedAt == now && checker.Available is null);
        // 之后又断网：上次查成的时间不变，同时写明这次没查成。
        error = offline;
        await checker.Check(now.AddMinutes(1));
        Assert.True(checker.Failure is not null && checker.CheckedAt == now && !checker.Checking);
    }

    /// 限流要写明原因和什么时候可以再试；普通的 403 照原样写。`HttpReply.RetryAt` 在这里固定是 5 分钟后。
    [Fact] public async Task RateLimits()
    {
        var reset = now.AddMinutes(30).ToUnixTimeSeconds().ToString();
        DateTimeOffset soon = now.AddMinutes(5), later = now.AddMinutes(30);
        foreach (var (code, sent, until) in new (int, (string, string)[], DateTimeOffset?)[]
        {
            (429, [], soon), (429, [("Retry-After", "300")], soon), (403, [("Retry-After", "300")], soon), (403, [("X-RateLimit-Remaining", "0"), ("X-RateLimit-Reset", reset)], later), (429, [("X-RateLimit-Remaining", "0"), ("X-RateLimit-Reset", reset)], later),
            (403, [("X-RateLimit-Remaining", "12")], null), (403, [], null), (403, [("X-RateLimit-Remaining", "0"), ("X-RateLimit-Reset", "99999999999999")], DateTimeOffset.FromUnixTimeSeconds(DateTimeOffset.MaxValue.ToUnixTimeSeconds())),
        })
        {
            (status, headers) = (code, sent);
            var checker = Checker();
            await checker.Check(now);
            Assert.Equal((until is { } at ? HttpReply.Limited(at).Msg : Msg.Of("error.http", ("host", "api.github.com"), ("status", 403))).Encoded, checker.Failure!.Encoded);
        }
    }

    [Fact] public async Task AutomaticChecks()
    {
        var checker = Checker();
        await checker.CheckIfDue(now);
        await checker.CheckIfDue(now.AddDays(1).AddSeconds(-1));
        Assert.Single(requests);
        status = 500;
        await checker.CheckIfDue(now.AddDays(1));
        await checker.CheckIfDue(now.AddDays(1).AddMinutes(59));
        Assert.Equal(2, requests.Count);
        await checker.CheckIfDue(now.AddDays(1).AddHours(1));
        Assert.Equal(3, requests.Count);
        await checker.SetAutomatic(false);
        await checker.CheckIfDue(now.AddDays(9));
        Assert.Equal((3, false), (requests.Count, Checker().IsAutomatic));
    }

    /// 演示模式不联网：打开自动检查、手动检查都不发请求，开关照样能切。
    [Fact] public async Task DemoNeverAsks()
    {
        var checker = new UpdateChecker(settings, AppVersion.Parse("0.1.0")!, () => { }, (url, sent) => { requests.Add((url, sent)); throw new InvalidOperationException(); }) { Demo = true };
        await checker.SetAutomatic(false);
        await checker.SetAutomatic(true);
        await checker.Check(now);
        Assert.Equal((0, true, false), (requests.Count, checker.IsAutomatic, checker.Checking));
    }

    /// 请求里的内容都是固定的；打开的也只有这一个网页，不管服务端返回什么。
    [Fact] public async Task RequestSaysNothingAboutTheUser()
    {
        await Checker().Check(now);
        var (url, sent) = Assert.Single(requests);
        Assert.Equal("https://api.github.com/repos/eiaao/PulseBar/releases/latest", url);
        Assert.Equal([("Accept", "application/vnd.github+json"), ("Accept-Language", "en"), ("User-Agent", "PulseBar")], sent);
        Assert.Equal("https://github.com/eiaao/PulseBar/releases/latest", UpdateChecker.DownloadPage);
    }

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
            Assert.Equal(LoginStatus.Off, new RunKeyLogin(@"D:\PulseBar\PulseBar.exe", root).Status); // 解压到了别处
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
