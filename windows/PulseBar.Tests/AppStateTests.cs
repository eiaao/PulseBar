using System.Security.AccessControl;
using System.Security.Principal;
using System.Text.Json;
using static PulseBar.TestTools;

namespace PulseBar;

/// 刷新用量的整个过程。数据目录和日志都在临时目录里；这台电脑上真实的日志来源全部关掉，不读。
public sealed class AppStateTests : ChineseTests
{
    readonly string data = Temp(), logs = Temp();

    /// `on`：留着不关的内置来源，数据目录要先用环境变量指到临时目录。
    AppState Open(params string[] on)
    {
        List<string> off = ["claude", "codex", "agy", "copilot", "kimi", "opencode"];
        foreach (var distro in Wsl.Running())
            foreach (var home in Wsl.Homes(distro))
                off.AddRange(off[..6].Select(kind => $"{kind}@{distro}/{Path.GetFileName(home)}"));
        var settings = new Settings { CustomUsage = [new("mine", LogKind.Claude, "Mine", "claude", logs, Custom: true)], DisabledUsage = [.. off.Except(on)] };
        File.WriteAllText(Path.Combine(data, "settings.json"), JsonSerializer.Serialize(settings));
        return new(data);
    }

    void Log(string name, string cwd, int output)
    {
        var folder = Directory.CreateDirectory(Path.Combine(logs, "projects", "p")).FullName;
        File.WriteAllText(Path.Combine(folder, name + ".jsonl"), JsonSerializer.Serialize(new
        {
            type = "assistant", sessionId = "s", cwd, timestamp = DateTimeOffset.UtcNow, requestId = "r-" + name,
            message = new { id = "m-" + name, model = "claude-opus-5-6", usage = new { input_tokens = 0, output_tokens = output } },
        }) + "\n");
    }

    /// 别处一直占着写锁（升级后第一次重算时就会），这一轮写不进去：要写明原因，下一轮照常补上，不能停到重启。
    [Fact] public async Task ScanGoesOnAfterAFailedRound()
    {
        using var state = Open();
        Log("a", @"C:\one", 10);
        await state.RefreshUsage();
        Assert.Equal(10, state.Usage.Totals(1).Tokens);

        Log("b", @"C:\two", 7);
        using (var db = Sql.Open(Path.Combine(data, "usage.sqlite")))
        using (db.BeginTransaction())
            Assert.Null(await Record.ExceptionAsync(() => state.RefreshUsage()));
        Assert.Equal("usage.updateFailed", state.Error?.Key);
        Assert.Equal(10, state.Usage.Totals(1).Tokens);

        await state.RefreshUsage();
        Assert.Null(state.Error);
        Assert.Equal(17, state.Usage.Totals(1).Tokens);
    }

    /// 刷新失败时沿用的旧额度要带着原来的读取时间；WSL 用户名、用户起的名字、账号、目录、错误原文、项目名都不能出现。
    [Fact] public void StatusFileLeavesPrivateTextOut()
    {
        var source = new QuotaSource { Id = "claude@Ubuntu/someone", Provider = "claude", Nickname = "nick@example.com", Root = @"\\wsl.localhost\Ubuntu\home\someone\.claude" };
        var snapshot = new ProviderSnapshot("MAX", DateTimeOffset.FromUnixTimeSeconds(1_797_000_000))
        {
            Account = "me@example.com", AccountKey = "secret-key", Notes = [Msg.Of("error.file.unreadable", ("path", @"C:\Users\someone"), ("reason", "x"))],
            Windows = [new("5h", Msg.Of("window.fiveHour"), 37.5, DateTimeOffset.FromUnixTimeSeconds(1_797_007_200), 18_000)],
        };
        var entry = new QuotaEntry(source, new() { Snapshot = snapshot, Error = Msg.Of("provider.claude.notFoundIn", ("path", source.Root)), Failure = SyncFailure.Setup });
        var (day, claude) = (new DateTime(2026, 12, 21), new UsageSource("claude", LogKind.Claude, "C", "claude", ""));
        var usage = new UsageSummary([day.AddDays(-1), day], new() { [new(0, claude, "old")] = new(1000, 0, 0, 0, 0, 0), [new(1, claude, "m")] = new(7, 0, 5, 0, 0, 0) },
            new() { [new(1, UsageProject.Folder(@"C:\Users\someone\project"))] = new(7, 0, 0, 0, 0, 0) });
        string Text(DateTimeOffset? readAt) => JsonSerializer.Serialize(StatusFile.Build("me", [entry], usage, readAt, DateTimeOffset.FromUnixTimeSeconds(1_797_830_000)), StatusFile.Format);

        var text = Text(DateTimeOffset.FromUnixTimeSeconds(1_797_829_990));
        foreach (var secret in new[] { "someone", "example.com", "secret-key", "MAX" }) Assert.DoesNotContain(secret, text);
        Assert.True(JsonElement.DeepEquals(J($$"""
            {"version":1,"writtenAt":1797830000,"today":{"date":"2026-12-21","tokens":12,"readAt":1797829990},
             "sources":[{"id":"{{SyncId.Source("me", source.Id)}}","provider":"claude","name":"Claude","readAt":1797000000,"error":"setup","windows":[{"id":"5h","name":"5h","remaining":63,"resetsAt":1797007200}]}]}
            """), J(text)), text);
        // 这次启动还没统计完，不能把不完整的数当成今日用量。
        Assert.DoesNotContain("today", Text(null));
    }

    /// 没有日志的内置工具读完一轮才折叠；读不了的要留在上面，不能藏起来。
    [Fact] public async Task OnlyToolsWithoutLogsAreFolded()
    {
        var (home, closed) = (Temp(), Directory.CreateDirectory(Path.Combine(Temp(), "sessions")));
        var (copilot, kimi) = (Environment.GetEnvironmentVariable("COPILOT_HOME"), Environment.GetEnvironmentVariable("KIMI_CODE_HOME"));
        Environment.SetEnvironmentVariable("COPILOT_HOME", home);
        Environment.SetEnvironmentVariable("KIMI_CODE_HOME", closed.Parent!.FullName);
        var (rules, denied) = (closed.GetAccessControl(), new FileSystemAccessRule(WindowsIdentity.GetCurrent().User!, FileSystemRights.ListDirectory, AccessControlType.Deny));
        rules.AddAccessRule(denied);
        closed.SetAccessControl(rules);
        try
        {
            using var state = Open("copilot", "kimi");
            string[] Folded() => [.. state.EmptyUsage.Select(s => s.Id).Intersect(["claude", "copilot", "kimi"])];
            Assert.Equal(["claude"], Folded()); // 关着的不用等
            await state.RefreshUsage();
            Assert.Equal("error.usage.readDirectory", state.Problem(state.BuiltInUsage().First(s => s.Id == "kimi"))?.Key);
            Assert.Equal(["claude", "copilot"], Folded());
        }
        finally
        {
            rules.RemoveAccessRule(denied);
            closed.SetAccessControl(rules);
            Environment.SetEnvironmentVariable("COPILOT_HOME", copilot);
            Environment.SetEnvironmentVariable("KIMI_CODE_HOME", kimi);
        }
    }

    /// 默认不写；打开后每轮统计完更新；关掉就删。
    [Fact] public async Task StatusFileFollowsTheSwitch()
    {
        var path = Path.Combine(data, "status.json");
        using var state = Open();
        Log("a", @"C:\one", 10);
        await state.RefreshUsage();
        Assert.False(File.Exists(path));
        state.WritesStatusFile = true;
        Assert.Equal(10, J(File.ReadAllText(path)).Get("today")?.Int("tokens"));
        Log("b", @"C:\one", 7);
        await state.RefreshUsage();
        Assert.Equal(17, J(File.ReadAllText(path)).Get("today")?.Int("tokens"));
        state.WritesStatusFile = false;
        Assert.False(File.Exists(path));
        Assert.Null(state.StatusFileError);
    }

    /// 导出读的是用量库：演示模式的数据目录里可能是这台电脑真实的用量，不能写进文件。
    [Fact] public async Task DemoCannotExportRealUsage()
    {
        Log("a", @"C:\real", 10);
        using (var state = Open()) { await state.RefreshUsage(); Assert.True(state.CanExport(7)); }
        using var demo = AppState.CreateDemo(data, shared: false);
        Assert.NotEqual(0, demo.Usage.Totals(7).Tokens);
        Assert.False(demo.CanExport(7));
    }

    /// 别的电脑版本较新时，同步来的图标这一版可能没有：不能让界面打不开。
    [Fact] public void UnknownIconIsEmpty() => Assert.Null(Theme.Logo("from-a-newer-version"));

    /// 换项目时，界面每次重画，写着的项目和数字都是同一个范围的。
    [Fact] public async Task ProjectAndNumbersChangeTogether()
    {
        using var state = Open();
        Log("a", @"C:\one", 10);
        Log("b", @"C:\two", 7);
        await state.RefreshUsage();
        List<string> seen = [];
        void See() => seen.Add($"{state.UsageProject?.Path ?? "全部"} {state.Usage.Totals(1).Tokens}");
        state.Changed += See;
        async Task Show(UsageProject? project, string last)
        {
            state.ShowProject(project);
            for (var i = 0; i < 500 && (seen.Count == 0 || seen[^1] != last || state.UsagePending); i++) await Task.Delay(10);
        }
        await Show(UsageProject.Folder(@"C:\two"), @"C:\two 7");
        await Show(null, "全部 17");
        Assert.All(seen, s => Assert.True(s is @"C:\two 7" or "全部 17", $"对不上：{s}"));
        Assert.Contains(@"C:\two 7", seen);
        Assert.Equal("全部 17", seen[^1]);
    }

    /// 刚换了电脑、数字还没到时，页面上还是上一台的项目：点了不算，否则会一直显示“只看”那个项目、0 token。
    [Fact] public async Task ClickingAnOldProjectWhileSwitchingDeviceIsIgnored()
    {
        using var state = Open();
        Log("a", @"C:\one", 10);
        await state.RefreshUsage();
        UsageMerge.Scope other = new("other");
        var old = state.Usage.Projects(1)[0].Project; // 先取好：换电脑只要几毫秒，换完再点就不是这个场景了
        state.ShowUsage(other);
        state.ShowProject(old);
        for (var i = 0; i < 500 && (state.UsageScope != other || state.UsagePending); i++) await Task.Delay(10);
        Assert.Equal((other, null), (state.UsageScope, state.UsageProject));
    }

    /// 演示数据也能按项目、按电脑看：各部分加起来是总计。
    [Fact] public void DemoCanBeFiltered()
    {
        using var state = AppState.CreateDemo(data, shared: true);
        var all = state.Usage.Totals(7).Tokens;
        var projects = state.Usage.Projects(7);
        foreach (var row in projects)
        {
            state.ShowProject(row.Project);
            Assert.Equal((row.Project, row.Totals.Tokens), (state.UsageProject, state.Usage.Totals(7).Tokens));
        }
        state.ShowProject(null);
        long sum = 0;
        foreach (var id in state.Devices.Select(d => d.Id).Append(state.Sync.Me)) { state.ShowUsage(new(id)); sum += state.Usage.Totals(7).Tokens; }
        Assert.InRange(sum, all - 1000, all + 1000); // 几台平分时有取整
    }
}
