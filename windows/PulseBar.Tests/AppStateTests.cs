using System.Text.Json;
using static PulseBar.TestTools;

namespace PulseBar;

/// 刷新用量的整个过程。数据目录和日志都在临时目录里；这台电脑上真实的日志来源全部关掉，不读。
public sealed class AppStateTests : ChineseTests
{
    readonly string data = Temp(), logs = Temp();

    AppState Open()
    {
        List<string> off = ["claude", "codex", "agy", "copilot", "kimi"];
        foreach (var distro in Wsl.Running())
            foreach (var home in Wsl.Homes(distro))
                off.AddRange(off[..5].Select(kind => $"{kind}@{distro}/{Path.GetFileName(home)}"));
        var settings = new Settings { CustomUsage = [new("mine", LogKind.Claude, "Mine", "claude", logs, Custom: true)], DisabledUsage = off };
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
