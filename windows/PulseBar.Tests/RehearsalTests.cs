using System.Text.Json;
using static PulseBar.TestTools;

namespace PulseBar;

/// 自动更新的测试包（PulseBarUpdateTest、PulseBarRehearsal）按安装名隔离：不读这台电脑的日志，也不探测 WSL 的家目录。
/// 只打开内置的 Codex，用 CODEX_HOME 指到临时目录里的假日志。正式版对照也不探测本机 WSL。
public sealed class RehearsalTests : ChineseTests
{
    readonly string data = Temp(), logs = Temp();

    [Theory]
    [InlineData("PulseBarUpdateTest", true)]
    [InlineData("PulseBarRehearsal", true)]
    [InlineData("PulseBar", false)]
    public void Names(string name, bool rehearsal) => Assert.Equal(rehearsal, App.Rehearsal(name));

    /// 临时目录里放一份今天的 Codex 日志，装没装工具都像装了。
    string PrepareCodex()
    {
        var settings = JsonSerializer.Serialize(new Settings { DisabledUsage = ["claude", "agy", "copilot", "kimi", "opencode"] });
        File.WriteAllText(Path.Combine(data, "settings.json"), settings);
        var at = DateTimeOffset.UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'");
        Directory.CreateDirectory(Path.Combine(logs, "sessions", "2026"));
        File.WriteAllText(Path.Combine(logs, "sessions", "2026", "rollout-1.jsonl"),
            $$$"""{"timestamp":"{{{at}}}","type":"turn_context","payload":{"turn_id":"t","model":"gpt-6.2","cwd":"C:\\day"}}""" + "\n" +
            $$$$"""{"timestamp":"{{{{at}}}}","type":"token_usage_record","payload":{"response_id":"r","session_id":"s","turn_id":"t","usage":{"input_tokens":100,"cached_input_tokens":80,"output_tokens":9,"reasoning_output_tokens":4}}}""" + "\n");
        return settings;
    }

    [Fact]
    public async Task RehearsalBuildsReadNothingFromThisComputer()
    {
        var settings = PrepareCodex();
        var codexHome = Environment.GetEnvironmentVariable("CODEX_HOME");
        Environment.SetEnvironmentVariable("CODEX_HOME", logs);
        try
        {
            using var state = new AppState(data, rehearsal: true) { RunningWslForUsage = () => throw new InvalidOperationException("演练包不应探测 WSL") };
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
        PrepareCodex();
        var codexHome = Environment.GetEnvironmentVariable("CODEX_HOME");
        Environment.SetEnvironmentVariable("CODEX_HOME", logs);
        try
        {
            using var state = new AppState(data) { RunningWslForUsage = () => new HashSet<string>() };
            await state.RefreshUsage();
            Assert.True(File.Exists(Path.Combine(data, "usage.sqlite")));
            Assert.Equal(109, state.Usage.Totals(1).Tokens); // 只读到了临时目录里的用量
        }
        finally { Environment.SetEnvironmentVariable("CODEX_HOME", codexHome); }
    }
}
