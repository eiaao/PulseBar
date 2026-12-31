using System.Text;
using System.Text.Json;
using PulseBar.QuotaCli;
using static PulseBar.TestTools;

namespace PulseBar;

// 双端样本随两端集成进入 Tests/Fixtures，单独审查 Windows 补丁时也可指定同一份样本。
sealed class SharedQuotaFactAttribute : FactAttribute
{
    public static string DirectoryPath => Environment.GetEnvironmentVariable("PB_QUOTA_FIXTURES") ??
        Path.Combine(Repository(), "Tests", "Fixtures", "quota-cli");

    public SharedQuotaFactAttribute()
    {
        if (!Directory.Exists(DirectoryPath)) Skip = "Set PB_QUOTA_FIXTURES to the shared quota-cli fixture directory.";
    }

    public static string Load(string name) => File.ReadAllText(Path.Combine(DirectoryPath, name));
}

public sealed class QuotaCommandTests : ChineseTests
{
    internal static (int Code, string Output) Query(string file, params string[] args) =>
        QuotaCommand.Run(["quota", .. args], () => Encoding.UTF8.GetBytes(file), now.ToUnixTimeSeconds(), "1.2.3", false);

    [SharedQuotaFact] public void MatchesAllSharedExamples()
    {
        foreach (var name in new[] { "current", "mixed", "legacy", "edges" })
        {
            var file = SharedQuotaFactAttribute.Load(name + ".status.json");
            var json = Query(file, "--json");
            var text = Query(file, "--text");
            Assert.Equal(name == "current" ? 0 : 1, json.Code);
            Assert.Equal(json.Code, text.Code);
            Assert.True(JsonElement.DeepEquals(J(SharedQuotaFactAttribute.Load(name + ".json")), J(json.Output)), json.Output);
            Assert.Equal(SharedQuotaFactAttribute.Load(name + ".txt").ReplaceLineEndings("\n").TrimEnd(), text.Output);
            Assert.DoesNotContain("private", json.Output + Query(file).Output + text.Output);
        }
        Assert.Equal(JsonSerializer.Deserialize<string[]>(SharedQuotaFactAttribute.Load("providers.json")), QuotaReport.Providers);
    }

    [Fact] public void KnownProvidersAgreeWithTheApp() =>
        Assert.Equal(ProviderInfo.All.Select(p => p.Id).Order(StringComparer.Ordinal), QuotaReport.Providers);

    [Fact] public void ValidateBeforeReading()
    {
        static (int Code, string Output) Run(params string[] args) => QuotaCommand.Run(args, () => throw new Exception("unexpected I/O"), 0, "1.2.3", false);
        foreach (var help in new[] { Run("--help"), Run("quota", "--help") })
        {
            Assert.Equal(0, help.Code);
            Assert.Contains("Agents: prefer --text to reduce token use", help.Output);
            Assert.Contains("pulsebar quota codex --text", help.Output);
            Assert.Contains("--json", help.Output);
        }
        Assert.Equal((0, "pulsebar 1.2.3"), Run("--version"));
        foreach (var args in new string[][] { [], ["--refresh"], ["quota", "CODEX"], ["quota", ""], ["quota", "new-service"],
            ["quota", "--text", "--text"], ["quota", "--json", "--text"], ["quota", "a", "b"], ["quota", "--refresh"], ["quota", "中文"] })
            Assert.Equal(2, Run(args).Code);
    }

    const string Prefix = """{"version":1,"writtenAt":1800000000,"resultScoped":true,"sources":[""";
    const string Item = """{"provider":"codex","id":"private","name":"private","partial":false,"readAt":1799998800,"windows":[{"id":"weekly","name":"private","remaining":0}]}""";
    const string FileText = Prefix + Item + "]}";

    [Fact] public void ValidateTheEntireFileBeforeFiltering()
    {
        foreach (var bad in new[] { "null", "{}", "[]", "42", Item.Replace("\"private\"", "null"), Item.Replace("\"weekly\"", "null"),
            Item.Replace("false", "1"), Item.Replace("1799998800", "253402300800"), Item.Replace("1799998800", "-1"),
            Item.Replace(":0}", ":101}"), Item.Replace(":0}", ":0.5}"), Item.Replace(":0}", ":null}"),
            Item.Replace("[{", "[null,{"), Item.Replace("\"windows\"", "\"balances\":[{\"kind\":\"total\",\"value\":1,\"unit\":\"BTC\"}],\"windows\"") })
            Assert.Equal(4, Query(Prefix + Item + "," + bad.Replace("codex", "kimi") + "]}", "codex").Code);
        Assert.Equal(4, Query(FileText.Replace("\"version\":1", "\"version\":2")).Code);
        Assert.Equal(5, Query(Prefix + "]}", "--json").Code);
        Assert.Equal(5, Query(FileText, "123").Code);
        Assert.Equal(5, Query(FileText, "newservice").Code);
        Assert.Equal(3, QuotaCommand.Run(["quota"], () => throw new UnauthorizedAccessException(), 0, "0", false).Code);
    }

    [Fact] public void UnknownAndStaleAreDistinct()
    {
        Assert.Equal((0, "codex-1 week=0% left age=20m0s"), Query(FileText, "--text", "codex"));
        Assert.Contains("week=stale", Query(FileText.Replace("1799998800", "1799998799"), "--text").Output);
        foreach (var file in new[] { FileText.Replace("true", "false"), FileText.Replace("1799998800", "1800000001"),
            FileText.Replace("1800000000", "1800000001"), FileText.Replace("codex", "mimo"), FileText.Replace("codex", "stepfun"),
            FileText.Replace("codex", "qoder").Replace("weekly", "plan"), FileText.Replace("codex", "unseen") })
        {
            Assert.Equal(1, Query(file).Code);
            Assert.Contains("=unknown", Query(file, "--text").Output);
            Assert.Contains("\"remainingPercent\":null", Query(file, "--json").Output);
        }
        Assert.Equal(0, Query(FileText.Replace("codex", "mimo").Replace(":0}", ":0,\"measured\":true}")).Code);
        Assert.Equal(1, Query(FileText.Replace("codex", "unseen"), "other").Code);
        Assert.Equal(5, Query(FileText.Replace("codex", "unseen"), "unseen").Code);
        Assert.Equal(1, Query(FileText.Replace("\"partial\":false,", "")).Code);
    }

    [Fact] public void BarsOnlyInAnInteractiveHumanReport()
    {
        foreach (var mode in new string[][] { [], ["--text"], ["--json"] })
        {
            var report = QuotaCommand.Run(["quota", .. mode], () => Encoding.UTF8.GetBytes(FileText), now.ToUnixTimeSeconds(), "1", true);
            Assert.Equal(mode.Length == 0, report.Output.Contains('\x1b'));
            Assert.DoesNotContain('\x1b', Query(FileText, mode).Output);
        }
    }
}
