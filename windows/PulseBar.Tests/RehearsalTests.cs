using System.Text.Json;
using static PulseBar.TestTools;

namespace PulseBar;

/// 自动更新的测试包（PulseBarUpdateTest、PulseBarRehearsal）按安装名隔离：不读这台电脑的日志，也不探测 WSL 的家目录。
/// 内置来源和 WSL 里能找到的全关着，只有内置的 Codex 用 CODEX_HOME 指到临时目录里的假日志：
/// 隔离失效时也只会读到那份假的；正式版照常扫描，另有一条对照。
public sealed class RehearsalTests : ChineseTests
{
    readonly string data = Temp(), logs = Temp();

    [Theory]
    [InlineData("PulseBarUpdateTest", true)]
    [InlineData("PulseBarRehearsal", true)]
    [InlineData("PulseBar", false)]
    public void Names(string name, bool rehearsal) => Assert.Equal(rehearsal, App.Rehearsal(name));

    /// 内置来源和探测得到的 WSL 来源全关，留 `on` 开着。
    static Settings Off(params string[] on)
    {
        List<string> off = ["claude", "codex", "agy", "copilot", "kimi", "opencode"];
        foreach (var distro in Wsl.Running())
            foreach (var home in Wsl.Homes(distro))
                off.AddRange(off[..6].Select(kind => $"{kind}@{distro}/{Path.GetFileName(home)}"));
        return new Settings { DisabledUsage = [.. off.Except(on)] };
    }

    /// 临时目录里放一份今天的 Codex 日志，装没装工具都像装了。
    void FakeCodexLog()
    {
        var at = DateTimeOffset.UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'");
        Directory.CreateDirectory(Path.Combine(logs, "sessions", "2026"));
        File.WriteAllText(Path.Combine(logs, "sessions", "2026", "rollout-1.jsonl"),
            $$$"""{"timestamp":"{{{at}}}","type":"turn_context","payload":{"turn_id":"t","model":"gpt-6.2","cwd":"C:\\day"}}""" + "\n" +
            $$$$"""{"timestamp":"{{{{at}}}}","type":"token_usage_record","payload":{"response_id":"r","session_id":"s","turn_id":"t","usage":{"input_tokens":100,"cached_input_tokens":80,"output_tokens":9,"reasoning_output_tokens":4}}}""" + "\n");
    }

    [Fact]
    public async Task RehearsalBuildsReadNothingFromThisComputer()
    {
        FakeCodexLog();
        var settings = JsonSerializer.Serialize(Off("codex"));
        File.WriteAllText(Path.Combine(data, "settings.json"), settings);
        var codexHome = Environment.GetEnvironmentVariable("CODEX_HOME");
        Environment.SetEnvironmentVariable("CODEX_HOME", logs);
        try
        {
            using var state = new AppState(data, rehearsal: true);
            await state.RefreshUsage();
            Assert.Equal(0, state.Usage.Totals(1).Tokens); // 没读到临时目录里的假日志
            Assert.False(File.Exists(Path.Combine(data, "usage.sqlite"))); // 没扫描，连库都没建
            Assert.Equal(settings, File.ReadAllText(Path.Combine(data, "settings.json"))); // 没探测 WSL，设置没被改
        }
        finally { Environment.SetEnvironmentVariable("CODEX_HOME", codexHome); }
    }

    [Fact]
    public async Task NormalBuildsStillReadInstalledTools()
    {
        FakeCodexLog();
        File.WriteAllText(Path.Combine(data, "settings.json"), JsonSerializer.Serialize(Off("codex")));
        var codexHome = Environment.GetEnvironmentVariable("CODEX_HOME");
        Environment.SetEnvironmentVariable("CODEX_HOME", logs);
        try
        {
            using var state = new AppState(data);
            await state.RefreshUsage();
            Assert.True(File.Exists(Path.Combine(data, "usage.sqlite")));
            Assert.NotEqual(0, state.Usage.Totals(1).Tokens); // 读到了临时目录里的用量
        }
        finally { Environment.SetEnvironmentVariable("CODEX_HOME", codexHome); }
    }
}
