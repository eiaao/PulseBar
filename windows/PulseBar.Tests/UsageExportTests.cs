using System.Text.Json;
using static PulseBar.TestTools;

namespace PulseBar;

public sealed class UsageExportTests
{
    /// 两端共用的导出样例。
    [Fact]
    public void MatchesTheSharedSample()
    {
        var sample = J(File.ReadAllText(Path.Combine(Repository(), "Tests", "Fixtures", "export", "usage.json")));
        var zone = TimeZoneInfo.FindSystemTimeZoneById(sample.GetProperty("timeZone").GetString()!);
        var rows = sample.GetProperty("rows").EnumerateArray().Select(r =>
        {
            long N(string name) => r.GetProperty(name).GetInt64();
            string? S(string name) => r.GetProperty(name).GetString();
            var cost = r.GetProperty("cost") is { ValueKind: JsonValueKind.Number } c ? c.GetDouble() : (double?)null;
            var totals = new UsageTotals(N("input"), N("output"), N("cacheRead"), N("cacheWrite"), cost ?? 0, 0);
            return new UsageExportRow(TimeZoneInfo.ConvertTime(r.GetProperty("day").GetDateTimeOffset(), zone).DateTime, S("device")!, S("source")!, S("model"), S("project"),
                cost is null ? totals with { Unpriced = totals.Tokens } : totals);
        });
        var data = UsageExport.Csv(rows, sample.GetProperty("header").EnumerateArray().Select(h => h.GetString()!));
        Assert.Equal([0xEF, 0xBB, 0xBF], data[..3]);
        Assert.Equal(sample.GetProperty("csv").GetString(), System.Text.Encoding.UTF8.GetString(data[3..]));

        var projects = sample.GetProperty("projects").EnumerateObject().ToDictionary(p => p.Name, p => p.Value.GetString()!);
        Assert.Equal(projects, Names(projects.Keys, "/Users/me"));
    }

    /// Windows 的盘符路径和 WSL 里的路径：分不清的也不写出整条路径。
    [Fact]
    public void WindowsPathsStayOutOfTheFile()
    {
        Dictionary<string, string> projects = new()
        {
            [@"C:\Users\me"] = "~", [@"D:\work\shop\web"] = @"shop\web", [@"D:\work\blog\web"] = @"blog\web", [@"D:\api"] = "api (1)", [@"E:\api"] = "api (2)", [@"D:\"] = @"D:\", ["/home/me/tool"] = "tool", ["/srv"] = "srv",
        };
        Assert.Equal(projects, Names(projects.Keys, @"C:\Users\me"));
    }

    static Dictionary<string, string> Names(IEnumerable<string> paths, string home) => UsageProject.ExportNames(paths.Select(UsageProject.Folder), home).ToDictionary(p => p.Key.Path!, p => p.Value);
}
