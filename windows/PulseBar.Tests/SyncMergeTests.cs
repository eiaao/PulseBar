using System.Text.Json;
using static PulseBar.TestTools;

namespace PulseBar;

/// 四份合并样本，和 macOS 版共用；输入次序不同，结果也要一样。
public sealed class SyncMergeTests : ChineseTests
{
    static IEnumerable<JsonElement> Cases(string name) => J(File.ReadAllText(Path.Combine(Repository(), "Tests", "Fixtures", "sync", name + ".json"))).EnumerateArray();
    static SyncMember Member(JsonElement e) => new(e.Need("device"), e.Need("ref"));
    static SyncMember Member(string text) => text.Split(' ') is [var device, var source] ? new(device, source) : throw new FormatException(text);
    static SyncMember? Pair(JsonElement e, string name) => e.Get(name) is { ValueKind: JsonValueKind.Array } p ? new(p[0].GetString()!, p[1].GetString()!) : null;
    static DateTimeOffset Date(long ms) => DateTimeOffset.FromUnixTimeMilliseconds(ms);

    [Fact] public void UsageMatchesTheSamples()
    {
        foreach (var sample in Cases("usage-merge"))
        {
            var limits = sample.GetProperty("scope");
            var scope = new UsageMerge.Scope(limits.Str("device"), limits.Get("links") is null ? null : limits.Items("links").Select(l => Member(l.GetString()!)).ToHashSet());
            var items = sample.Items("devices").SelectMany(d => d.Items("events").Where(e => d.Items("disabled").All(x => x.GetString() != e.Need("source")))
                .Select(e => new UsageMerge.Item(new(d.Need("device"), e.Need("source")), d.GetProperty("builtIn").Str(e.Need("source")),
                    new(e.Need("source"), e.Need("id"), e.Int("ts")!.Value, null, e.Int("input")!.Value, e.Int("output")!.Value, e.Int("cacheRead")!.Value, e.Int("write5m")!.Value, e.Int("write1h")!.Value))))
                .Where(i => scope.Contains(i.Member)).ToList();
            var want = sample.GetProperty("merged");
            foreach (var order in new[] { items, items.AsEnumerable().Reverse().ToList() })
            {
                var kept = UsageMerge.Deduplicated(order).Where(i => i.Row.Ts < (limits.Int("until") ?? long.MaxValue)).ToList();
                Eq(sample.Need("name"), (kept.Count, kept.Sum(i => i.Row.Tokens)), (want.Int("requests"), want.Int("tokens")));
                Eq(sample.Need("name"), kept.GroupBy(i => i.Member.Device).OrderBy(g => g.Key, StringComparer.Ordinal).Select(g => $"{g.Key}={g.Sum(i => i.Row.Tokens)}"),
                    want.GetProperty("share").EnumerateObject().OrderBy(p => p.Name, StringComparer.Ordinal).Select(p => $"{p.Name}={p.Value}"));
            }
        }
    }

    [Fact] public void AccountsMatchTheSamples()
    {
        static string Show(IEnumerable<SyncMember> members) => string.Join(",", members.Select(m => $"{m.Device} {m.Ref}"));
        foreach (var sample in Cases("accounts-merge"))
        {
            var sources = sample.Items("sources").Select(s => new AccountMerge.Source(Member(s), s.Need("provider"), s.Str("account"), s.Int("at"), s.Int("resetsAt"), s.Str("title"), [.. s.Items("links").Select(l => l.GetString()!)])).ToList();
            var want = sample.Items("cards").Select(c => (Show(c.Items("members").Select(m => new SyncMember(m[0].GetString()!, m[1].GetString()!))), Pair(c, "result"), Pair(c, "resets"), c.Str("title"), string.Join(",", c.Items("links").Select(l => l.GetString()).Order(StringComparer.Ordinal))));
            foreach (var order in new[] { sources, sources.AsEnumerable().Reverse() })
                Eq(sample.Need("name"), AccountMerge.Cards(order, sample.Need("local")).Select(c => (Show(c.Members), c.Result, c.Resets, c.Title, Show(c.Links.Order()))), want);
        }
    }

    [Fact] public void ManualGroupsWinOverAccounts()
    {
        AccountMerge.Source S(string id, string? account) => new(new("a", id), "glm", account, null, null, null, []);
        AccountMerge.Source[] sources = [S("1", "x"), S("2", "x"), S("3", null)];
        var cards = AccountMerge.Cards(sources, "a", new Dictionary<SyncMember, string> { [new("a", "2")] = "alone", [new("a", "3")] = "glm x" });
        Eq("手动归卡", cards.Select(c => string.Join("+", c.Members.Select(m => m.Ref))), new[] { "1+3", "2" });
    }

    // MARK: 历史

    static QuotaSample Sample(JsonElement r) => new(r.Need("series"), r.Need("series") is var s && s.StartsWith("balance:") ? s.Split(':')[1] : QuotaSample.Percent,
        Date(r.Int("first")!.Value), Date(r.Int("last")!.Value), r.Num("value")!.Value, r.Int("resetsAt") is { } at ? Date(at) : null, r.Num("duration"));

    static List<HistoryMerge.Source> Sources(IEnumerable<JsonElement> samples, IEnumerable<JsonElement> cycles)
    {
        Dictionary<SyncMember, HistoryMerge.Source> result = [];
        HistoryMerge.Source Of(JsonElement r) => result.TryGetValue(Member(r), out var s) ? s : result[Member(r)] = new(Member(r), [], []);
        foreach (var r in samples) Of(r).Samples.Add(Sample(r));
        foreach (var r in cycles) Of(r).Cycles.Add(new(r.Need("ref"), r.Int("id")!.Value, r.Need("window"), Msg.Of("window.weekly"), r.Num("duration"), r.Int("resetsAt"), r.Int("first")!.Value, r.Int("last")!.Value,
            r.Num("total")!.Value, r.Num("peak")!.Value, r.Int("resets")!.Value, r.Int("samples")!.Value, r.Bool("closed")!.Value));
        return [.. result.Values];
    }

    [Fact] public void HistorySamplesMatchTheSamples()
    {
        foreach (var sample in Cases("samples-merge"))
        {
            static IEnumerable<string> Show(IEnumerable<QuotaSample> rows) => rows.OrderBy(r => r.Series, StringComparer.Ordinal).ThenBy(r => r.FirstAt).Select(r => $"{r.Series} {r.Unit} {r.FirstAt.Ms()}-{r.LastAt.Ms()} {r.Value:R} {r.ResetsAt.Ms()} {r.Duration:R}");
            var sources = Sources(sample.Items("rows"), []);
            foreach (var order in new[] { sources, sources.AsEnumerable().Reverse() })
                Eq(sample.Need("name"), Show(HistoryMerge.Samples(order, sample.Int("now") is { } now ? Date(now) : null).Values.SelectMany(r => r)), Show(sample.Items("merged").Select(Sample)));
        }
    }

    [Fact] public void HistoryCyclesMatchTheSamples()
    {
        foreach (var sample in Cases("cycles-merge"))
        {
            var sources = Sources(sample.Items("samples"), sample.Items("rows"));
            foreach (var order in new[] { sources, sources.AsEnumerable().Reverse().ToList() })
            {
                var curves = HistoryMerge.Samples(order);
                foreach (var window in sample.Items("rows").Select(r => r.Need("window")).Distinct())
                    Eq($"{sample.Need("name")} {window}", new[] { false, true }.SelectMany(s => HistoryMerge.Cycles(window, s, order, curves.GetValueOrDefault(window) ?? []))
                            .Select(c => $"{c.ResetsAt.Ms()} {c.Duration:R} {c.First.Ms()}-{c.Last.Ms()} {c.Total:R} {c.Peak:R} {c.Resets} {c.Closed} {c.Incomplete} {c.Tokens.From.Ms()}-{c.Tokens.To.Ms()}"),
                        sample.Items("merged").Where(r => r.Need("window") == window).Select(r => $"{r.Int("resetsAt")} {r.Num("duration"):R} {r.Int("first")}-{r.Int("last")} {r.Num("total"):R} {r.Num("peak"):R} {r.Int("resets")} {r.Bool("closed")} {r.Bool("incomplete")} {r.GetProperty("tokens")[0]}-{r.GetProperty("tokens")[1]}"));
            }
        }
    }
}
