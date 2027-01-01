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
        foreach (var name in new[] { "current", "mixed", "legacy", "edges", "clarity" })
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
        Assert.Equal(JsonSerializer.Deserialize<string[]>(SharedQuotaFactAttribute.Load("providers.json")), QuotaService.Ids);
    }

    [Fact] public void KnownProvidersAgreeWithTheApp()
    {
        Assert.Equal(ProviderInfo.All.Select(p => p.Id).Order(StringComparer.Ordinal), QuotaService.Ids);
        foreach (var provider in ProviderInfo.All) Assert.Equal(provider.Name, QuotaService.For(provider.Id).Title);
    }

    [Fact] public void ValidateBeforeReading()
    {
        static (int Code, string Output) Run(params string[] args) => QuotaCommand.Run(args, () => throw new Exception("unexpected I/O"), 0, "1.2.3", false);
        foreach (var help in new[] { Run("--help"), Run("quota", "--help") })
        {
            Assert.Equal(0, help.Code);
            Assert.Contains("Agents: prefer --text to reduce token use", help.Output);
            Assert.Contains("pulsebar quota codex --text", help.Output);
            Assert.Contains("--json", help.Output);
            Assert.Contains("Write status.json", help.Output);
            Assert.Contains("About & updates > Data for Scripts", help.Output);
            Assert.Contains("age=38s", help.Output);
            Assert.Contains("last read successfully 38 seconds ago", help.Output);
            Assert.Contains("reset=4h32m", help.Output);
            Assert.Contains("resets in 4 hours 32 minutes", help.Output);
            Assert.Contains("expires=2d0h", help.Output);
            Assert.Contains("snapshot 5s ago", help.Output);
        }
        foreach (var reason in new[] { "reset_credits", "remote_amounts", "amount_scope", "unspecified" })
            Assert.Contains("partial=" + reason, Run("quota", "--help").Output);
        Assert.Contains("credits_age", Run("quota", "--help").Output);
        Assert.Contains("unknown=remote_amounts", Run("quota", "--help").Output);
        Assert.Equal((0, "pulsebar 1.2.3"), Run("--version"));
        foreach (var args in new string[][] { [], ["--refresh"], ["quota", "CODEX"], ["quota", ""], ["quota", "new-service"],
            ["quota", "--text", "--text"], ["quota", "--json", "--text"], ["quota", "a", "b"], ["quota", "--refresh"], ["quota", "中文"] })
            Assert.Equal(2, Run(args).Code);
    }

    const string Prefix = """{"version":1,"writtenAt":1800000000,"resultScoped":true,"sources":[""";
    const string Item = """{"provider":"codex","id":"private","name":"private","partial":false,"readAt":1799998800,"windows":[{"id":"weekly","name":"private","remaining":0}]}""";
    const string FileText = Prefix + Item + "]}";

    [Theory]
    [InlineData("12345.2229399995", "12,345.22", "12345.22")]
    [InlineData("1.005", "1.01", "1.01")]
    [InlineData("0.000041", "<0.01", "<0.01")]
    [InlineData("0", "0", "0")]
    public void OnlyRoundAvailableCodexCreditsInText(string raw, string human, string compact)
    {
        var file = FileText.Replace("\"windows\":", $$$"""
            "balances":[{"kind":"total","unit":"credits","value":{{{raw}}}}],"windows":
            """);
        Assert.Contains(human + " credits", Query(file).Output);
        Assert.Contains($"credits={compact} age=", Query(file, "--text").Output);
        Assert.Contains("\"value\":" + raw + ",", Query(file, "--json").Output);
        Assert.Contains($"balance={raw} credits", Query(file.Replace("codex", "qoder"), "--text").Output);
        Assert.Contains($"topped_up={raw} credits", Query(file.Replace("total", "topped_up"), "--text").Output);
        var stale = file.Replace("1799998800", "1799998799");
        Assert.Contains("credits=stale", Query(stale, "--text").Output);
        Assert.Contains("\"value\":null", Query(stale, "--json").Output);
    }

    [Fact] public void TrustOnlyKnownReasonsForExplicitPartialResults()
    {
        string With(string flag) => FileText.Replace("\"partial\":false,", flag);
        foreach (var (flag, expected) in new[]
        {
            ("", "unverified"), ("\"partial\":true,", "unspecified"),
            ("\"partial\":true,\"partialReason\":\"private\\n\",", "unspecified"),
            ("\"partial\":true,\"partialReason\":\"remote_amounts\",", "remote_amounts"),
        })
        {
            Assert.Equal((1, $"codex-1 partial={expected} left week=0% age=20m0s machine=unknown"), Query(With(flag), "--text"));
            Assert.DoesNotContain("private", Query(With(flag)).Output);
            Assert.DoesNotContain("partialReason", Query(With(flag), "--json").Output);
        }
        Assert.Equal(Query(FileText, "--text"), Query(With("\"partial\":false,\"partialReason\":\"amount_scope\","), "--text"));
        Assert.Equal(4, Query(With("\"partial\":true,\"partialReason\":1,")).Code);
    }

    [Fact] public void NeverPairPoolsByLabelPositionOrResetTime()
    {
        const string file = Prefix + """
            {"provider":"minimax","id":"a","name":"private","partial":false,"readAt":1799999962,"windows":[
              {"id":"private-A-5h","period":"5h","name":"private","remaining":83},
              {"id":"private-B-5h","period":"day","name":"private","remaining":61},
              {"id":"private-B-weekly","period":"week","name":"private","remaining":19,"resetsAt":1800374400},
              {"id":"private-A-weekly","period":"week","name":"private","remaining":37,"resetsAt":1800374400},
              {"id":"模型-weekly","period":"week","name":"private","remaining":72},
              {"id":"模型-5h","period":"5h","name":"private","remaining":8},
              {"id":"private-A-weekly","period":"week","name":"private","remaining":6}]}]}
            """;
        var text = Query(file, "--text").Output;
        Assert.Contains("pool1-5h=83% pool2-day=61% pool2-week=19% reset=4d8h pool1-week=37%", text);
        Assert.Contains("w1-week=72% w2-5h=8% pool1-week-2=6%", text);
        var human = Query(file).Output;
        Assert.Matches(@"Pool2 week\s+19% left", human);
        Assert.Matches(@"Pool1 week\s+37% left", human);
        var json = Query(file, "--json").Output;
        Assert.DoesNotContain("private", text + human + json);
        Assert.DoesNotContain("pool", json);
        Assert.Equal(["5h", "day", "week", "week-2", "week-3", "5h-2", "week-4"],
            J(json).Items("subscriptions").Single().Items("windows").Select(w => w.Str("name")));
    }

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

    [Fact] public void ValidateSeparateCreditsBeforeFiltering()
    {
        var file = FileText.Replace("\"windows\":", """
            "localCredits":{"readAt":1799999980,"value":0},"windows":
            """);
        Assert.Equal((0, "codex-1 left week=0% credits=0 credits_age=20s age=20m0s machine=unknown"), Query(file, "--text"));
        foreach (var bad in new[] { file.Replace("codex", "deepseek"), file.Replace("\"readAt\":1799999980,", ""),
            file.Replace("\"windows\":", """
                "balances":[{"kind":"total","unit":"credits","value":1}],"windows":
                """) })
            Assert.Equal(4, Query(bad, "claude").Code);
        Assert.Contains("week=stale credits=0", Query(file.Replace("\"partial\":", "\"lastKnown\":true,\"partial\":"), "--text").Output);
        Assert.Contains("week=unknown credits=unknown", Query(file.Replace("\"resultScoped\":true,", ""), "--text").Output);
    }

    [Fact] public void MachineIdentityMarksTheOriginInEveryView()
    {
        string On(string machine) => FileText.Replace("\"partial\":false,", $"\"machine\":{machine},\"partial\":false,");
        var remote = On("""{"id":"mac-9abb8e","local":false}""");
        Assert.Equal((0, "codex-1 left week=0% age=20m0s machine=mac-9abb8e"), Query(remote, "--text"));
        Assert.Equal("""{"id":"mac-9abb8e","local":false}""",
            J(Query(remote, "--json").Output).Items("subscriptions").Single().GetProperty("machine").GetRawText());
        Assert.Contains("read 20m0s ago  on mac-9abb8e", Query(remote).Output);
        Assert.Contains("machine=local", Query(On("""{"id":"windows-d1bc04","local":true}"""), "--text").Output);
        Assert.Contains("read 20m0s ago  on this machine", Query(On("""{"id":"windows-d1bc04","local":true}""")).Output);
        // 旧快照没有 machine：三种视图都写明来源未知。
        Assert.Contains("machine=unknown", Query(FileText, "--text").Output);
        Assert.Equal("null", J(Query(FileText, "--json").Output).Items("subscriptions").Single().GetProperty("machine").GetRawText());
        Assert.Contains("on unknown machine", Query(FileText).Output);
        // 机器号格式不对按损坏快照处理。
        foreach (var bad in new[] { """{"id":"mac-9abb8e8","local":false}""", """{"id":"Mac-9abb8e","local":false}""",
            """{"id":"mac-9ABBEF","local":false}""", """{"id":"mac_9abb8e","local":false}""", """{"id":"-9abb8e","local":false}""",
            """{"id":"mac-9abb8e-extra","local":false}""", """{"id":"mac-9abb8g","local":false}""" })
            Assert.Equal(4, Query(On(bad)).Code);
    }

    [Fact] public void SeparateCreditsCarryTheirOwnMachine()
    {
        var split = FileText
            .Replace("\"partial\":false,", "\"machine\":{\"id\":\"mac-9abb8e\",\"local\":false},\"partial\":false,")
            .Replace("\"windows\":", """
                "localCredits":{"readAt":1799999980,"value":0,"machine":{"id":"windows-d1bc04","local":true}},"windows":
                """);
        Assert.Equal((0, "codex-1 left week=0% credits=0 credits_age=20s credits_machine=local age=20m0s machine=mac-9abb8e"),
            Query(split, "--text"));
        Assert.Contains("(20s ago on this machine)", Query(split).Output);
        var subscription = J(Query(split, "--json").Output).Items("subscriptions").Single();
        Assert.Equal("mac-9abb8e", subscription.GetProperty("machine").GetProperty("id").GetString());
        var credit = subscription.Items("balances").Single();
        Assert.Equal("windows-d1bc04", credit.GetProperty("machine").GetProperty("id").GetString());
        Assert.True(credit.GetProperty("machine").GetProperty("local").GetBoolean());
        // 与订阅同一台机器时不标，和 readAt 的单独出现规则对齐。
        var same = split.Replace("\"id\":\"mac-9abb8e\",\"local\":false", "\"id\":\"windows-d1bc04\",\"local\":true");
        Assert.DoesNotContain("credits_machine", Query(same, "--text").Output);
        Assert.False(J(Query(same, "--json").Output).Items("subscriptions").Single().Items("balances").Single().TryGetProperty("machine", out _));
        // 积分的机器号也校验。
        Assert.Equal(4, Query(split.Replace("windows-d1bc04", "Windows-d1bc04")).Code);
    }

    [Fact] public void AliasesNameMachinesInEveryView()
    {
        string On(string machine) => FileText.Replace("\"partial\":false,", $"\"machine\":{machine},\"partial\":false,");
        // --text 里安全字符直接写，其余加引号并转义 \ 和 "。
        Assert.Equal((0, "codex-1 left week=0% age=20m0s machine=mac-9abb8e machine_alias=mf"),
            Query(On("""{"id":"mac-9abb8e","local":false,"alias":"mf"}"""), "--text"));
        Assert.Equal((0, "codex-1 left week=0% age=20m0s machine=local machine_alias=mf"),
            Query(On("""{"id":"windows-d1bc04","local":true,"alias":"mf"}"""), "--text"));
        Assert.Contains("machine_alias=书房", Query(On("""{"id":"mac-9abb8e","local":false,"alias":"书房"}"""), "--text").Output); // 汉字是文字，直接写
        Assert.Contains("machine=mac-9abb8e machine_alias=\"书房 \\\"PC\\\"\"",
            Query(On("""{"id":"mac-9abb8e","local":false,"alias":"书房 \"PC\""}"""), "--text").Output);
        Assert.Contains("machine_alias=\"book-2.a b\"", Query(On("""{"id":"mac-9abb8e","local":false,"alias":"book-2.a b"}"""), "--text").Output);
        // 默认视图：本机、远端和旧快照的写法。
        Assert.Contains("read 20m0s ago  on mf (this machine)", Query(On("""{"id":"windows-d1bc04","local":true,"alias":"mf"}""")).Output);
        Assert.Contains("read 20m0s ago  on 书房 \"PC\" (mac-9abb8e)", Query(On("""{"id":"mac-9abb8e","local":false,"alias":"书房 \"PC\""}""")).Output);
        Assert.Contains("read 20m0s ago  on unknown machine", Query(FileText).Output);
        // --json 原样带上；旧快照的 machine 不变。
        var machine = J(Query(On("""{"id":"mac-9abb8e","local":false,"alias":"书房 \"PC\""}"""), "--json").Output).Items("subscriptions").Single().GetProperty("machine");
        Assert.Equal("书房 \"PC\"", machine.GetProperty("alias").GetString());
        Assert.DoesNotContain("alias", J(Query(FileText, "--json").Output).Items("subscriptions").Single().GetProperty("machine").GetRawText());
        // 非法别名按损坏快照处理：空、超 32 标量、换行、零宽、段落符、数字类型。
        foreach (var bad in new[] { "\"\"", "\"" + new string('书', 33) + "\"", "\"a\\nb\"", "\"a\\u2028b\"", "\"a\\u200Bb\"", "42" })
            Assert.Equal(4, Query(On($"{{\"id\":\"mac-9abb8e\",\"local\":false,\"alias\":{bad}}}")).Code);
    }

    [Fact] public void UnknownAndStaleAreDistinct()
    {
        Assert.Equal((0, "codex-1 left week=0% age=20m0s machine=unknown"), Query(FileText, "--text", "codex"));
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

    [Theory, InlineData(80), InlineData(32), InlineData(24)]
    public void KeepCreditsAndAmountsTogether(int width)
    {
        const string codex = """
            {"id":"a","name":"private","provider":"codex","readAt":1799999962,"partial":false,
             "windows":[{"id":"5h","name":"private","remaining":86,"resetsAt":1800016320}],
             "balances":[{"kind":"total","value":10.25,"unit":"credits"}]}
            """;
        const string deepseek = """
            {"id":"b","name":"private","provider":"deepseek","readAt":1799999962,"partial":false,
             "windows":[],"balances":[{"kind":"total","value":63.42,"unit":"CNY"},
             {"kind":"topped_up","value":60,"unit":"CNY"},{"kind":"granted","value":3.42,"unit":"CNY"}]}
            """;
        var second = codex.Replace("10.25", "0").Replace("\"a\"", "\"c\"");
        var bytes = Encoding.UTF8.GetBytes(Prefix + codex + "," + deepseek + "," + second + "]}");
        string Show(bool color) => QuotaCommand.Run(["quota"], () => bytes, now.ToUnixTimeSeconds(), "1", color, width).Output;
        var text = Show(false);
        Assert.Equal(text, System.Text.RegularExpressions.Regex.Replace(Show(true), @"\x1B\[[0-9;]*m", ""));
        Assert.All(text.Split('\n'), line => Assert.True(line.Length <= width, line));
        Assert.DoesNotContain("private", text);
        Assert.Contains("Codex #1  10.25 credits", text);
        Assert.Contains("Codex #2  0 credits", text);
        Assert.Contains("reset in 4h32m", text);
        Assert.Contains("  Total      63.42 CNY\n  Topped Up  60 CNY\n  Granted    3.42 CNY", text);
    }

    [Fact] public void ColorOnlyInAnInteractiveHumanReport()
    {
        foreach (var mode in new string[][] { [], ["--text"], ["--json"] })
        {
            var report = QuotaCommand.Run(["quota", .. mode], () => Encoding.UTF8.GetBytes(FileText), now.ToUnixTimeSeconds(), "1", true);
            Assert.Equal(mode.Length == 0, report.Output.Contains('\x1b'));
            Assert.DoesNotContain('\x1b', Query(FileText, mode).Output);
        }
    }
}
