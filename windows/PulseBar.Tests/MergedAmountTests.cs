using System.Text.Json;
using static PulseBar.TestTools;
using static PulseBar.QuotaCommandTests;

namespace PulseBar;

public sealed class MergedAmountTests : ChineseTests
{
    static QuotaEntry Merge(string provider, ProviderSnapshot local, ProviderSnapshot remote,
        bool localFailed = false, SyncFailure? remoteError = null)
    {
        var mine = new QuotaEntry(new() { Id = "a", Provider = provider }, new()
        {
            Snapshot = local, Error = localFailed ? Msg.Quoted("private error") : null,
        });
        SyncState state = new(null, [new("b", provider, "", remote.AccountKey, "private", [], remoteError, SyncState.Snapshot.From(remote))], []);
        var peer = SyncJson.State(JsonSerializer.Serialize(state, SyncJson.Options));
        Assert.Empty(peer.Sources.Single().Snapshot!.Local.QuotaBalances);
        // 同卡不是同账号的证明，特意让手动归组也走这条路径。
        Dictionary<SyncMember, string> groups = new() { [new("me", SyncId.Source("me", "a"))] = "group", [new("peer", "b")] = "group" };
        return new QuotaMerger("me", "PC", [new("peer", "private", null, "macos", "1", null, 0, null, peer)],
            new Dictionary<string, SyncLink> { ["peer"] = new(SyncLinkState.Online) }, groups, now)
            .Entries([mine], new Dictionary<string, List<string>>()).Single();
    }

    static string Export(QuotaEntry card, bool allowed = true, int lag = 0) =>
        JsonSerializer.Serialize(StatusFile.Build("me", [card], UsageSummary.Empty, null, now.AddSeconds(-lag), allowed), StatusFile.Format);

    [SharedQuotaFact] public void KeepOneCompleteReadingAndItsTimeWhenThePanelSelectsThePeer()
    {
        foreach (var row in J(SharedQuotaFactAttribute.Load("merged-amounts.json")).EnumerateArray())
        {
            var provider = row.Need("provider");
            ProviderSnapshot Parse(string key, int seconds)
            {
                var response = J(row.Need(key));
                var at = now.AddSeconds(-seconds);
                var snapshot = provider == "codex" ? CodexProvider.Usage(response, at) : KeyProviders.ReadDeepSeek(response, at);
                return snapshot with { AccountKey = "same-private-account" };
            }
            var local = Parse("local", 180);
            foreach (var age in new[] { 30, 300 })
            {
                var card = Merge(provider, local, Parse("remote", age));
                var raw = Export(card);
                Assert.Equal(age == 30, card.Merged!.ResultDevice != null);
                Assert.DoesNotContain("private", raw);
                var json = Query(raw, "--json");
                Assert.Equal(0, json.Code);
                var sub = J(json.Output).Items("subscriptions").Single();
                Assert.Equal(180, sub.Int("ageSeconds"));
                Assert.Equal(row.Items("values").Select(v => v.GetString()), sub.Items("balances").Select(b => b.GetProperty("value").GetRawText()));
                Assert.Contains(row.Need("text"), Query(raw, "--text").Output);
                if (provider == "codex")
                {
                    Assert.Equal(age == 30 ? 53 : 75, card.State.Snapshot!.Windows.Single().Remaining);
                    Assert.Equal(75, sub.Items("windows").Single().Int("remainingPercent"));
                }
            }
        }
    }

    [Fact] public void DoNotSubstituteAcrossAccountsFailuresOrConsent()
    {
        var local = new ProviderSnapshot(null, now.AddSeconds(-1200)) { AccountKey = "same", QuotaBalances = [new("total", "USD", 3.45m)] };
        var peer = local with { FetchedAt = now.AddSeconds(-30) };
        var card = Merge("deepseek", local, peer);
        Assert.Contains("total=3.45 USD", Query(Export(card), "--text").Output);
        Assert.Equal((1, "deepseek-1 unknown=amount_scope age=30s machine=mac-531bf1"), Query(Export(card, false), "--text"));
        foreach (var blocked in new[] {
            Merge("deepseek", local with { AccountKey = "other" }, peer),
            Merge("deepseek", local with { AccountKey = null }, peer with { AccountKey = null }),
            Merge("deepseek", local with { FetchedAt = now.AddSeconds(-1201) }, peer),
            Merge("deepseek", local, peer, localFailed: true),
        })
        {
            var raw = Export(blocked);
            Assert.DoesNotContain("3.45", raw);
            Assert.Equal((1, "deepseek-1 unknown=remote_amounts age=30s machine=mac-531bf1"), Query(raw, "--text"));
            Assert.Contains("\"unknownReason\":\"remote_amounts\"", Query(raw, "--json").Output);
        }
        var failed = Merge("deepseek", local, peer, remoteError: SyncFailure.Network);
        Assert.Equal((1, "deepseek-1 error=network age=30s machine=mac-531bf1"), Query(Export(failed), "--text"));
    }

    [Fact] public void KeepSeparateClocksWhenOnlyThePeerHasTheWeeklyWindow()
    {
        var local = new ProviderSnapshot(null, now.AddSeconds(-220))
        {
            AccountKey = "same", Windows = [new("primary", Msg.Of("window.fiveHour"), 9, null, 18000)],
            QuotaBalances = [new("total", "credits", 0.003m)],
        };
        var peer = local with { FetchedAt = now.AddSeconds(-45), Windows = [new("primary", Msg.Of("window.weekly"), 72, null, 604800)] };
        string Split(ProviderSnapshot mine, ProviderSnapshot remote) => Export(Merge("codex", mine, remote), lag: 10);
        var raw = Split(local, peer);
        Assert.DoesNotContain("\"balances\"", raw);
        Assert.Equal((0, "codex-1 left week=28% credits=<0.01 credits_age=3m40s credits_machine=local age=45s machine=mac-531bf1"), Query(raw, "--text"));
        var sub = J(Query(raw, "--json").Output).Items("subscriptions").Single();
        var credit = sub.Items("balances").Single();
        Assert.Equal(0.003m, credit.GetProperty("value").GetDecimal());
        Assert.Equal(local.FetchedAt.UtcDateTime, credit.GetProperty("readAt").GetDateTime());
        Assert.Equal(peer.FetchedAt.UtcDateTime, sub.GetProperty("readAt").GetDateTime());
        var old = Split(local with { FetchedAt = now.AddSeconds(-1201) }, peer);
        Assert.Equal((1, "codex-1 partial left week=28% credits=stale credits_age=20m1s credits_machine=local age=45s machine=mac-531bf1"), Query(old, "--text"));
        Assert.Contains("\"value\":null", Query(old, "--json").Output);
        var reset = Split(local, peer with { Windows = [peer.Windows[0] with { ResetsAt = now }] });
        Assert.Equal((1, "codex-1 partial week=stale reset=passed credits=<0.01 credits_age=3m40s credits_machine=local age=45s machine=mac-531bf1"), Query(reset, "--text"));
        Assert.Contains("\"remainingPercent\":null", Query(reset, "--json").Output);
        Assert.DoesNotContain("localCredits", Export(Merge("codex", local, peer), false));
    }

    [Fact] public void MachineIdentityFollowsTheSelectedReading()
    {
        var (mine, mac) = (SyncId.Machine("windows", "me"), SyncId.Machine("macos", "peer"));
        JsonElement Source(string raw) => J(raw).Items("sources").Single();

        // 远端胜出：窗口来自远端，标那台；设备号和设备名都不进快照。
        var weekly = new ProviderSnapshot(null, now.AddSeconds(-220)) { AccountKey = "same",
            Windows = [new("weekly", Msg.Of("window.weekly"), 55, null, 604800)] };
        var remote = Export(Merge("claude", weekly, weekly with { FetchedAt = now.AddSeconds(-30) }));
        Assert.Equal(mac, Source(remote).GetProperty("machine").GetProperty("id").GetString());
        Assert.False(Source(remote).GetProperty("machine").GetProperty("local").GetBoolean());
        Assert.DoesNotContain("peer", remote);
        Assert.Equal((0, $"claude-1 left week=45% age=30s machine={mac}"), Query(remote, "--text"));
        Assert.Contains($"read 30s ago  on {mac}", Query(remote).Output);

        // 远端较新但整条改用本机金额：标本机。
        var amounts = new ProviderSnapshot(null, now.AddSeconds(-220)) { AccountKey = "same", QuotaBalances = [new("total", "USD", 3.45m)] };
        var local = Export(Merge("deepseek", amounts, amounts with { FetchedAt = now.AddSeconds(-30) }));
        Assert.Equal((mine, true), (Source(local).GetProperty("machine").GetProperty("id").GetString(),
            Source(local).GetProperty("machine").GetProperty("local").GetBoolean()));
        Assert.Equal((0, "deepseek-1 total=3.45 USD age=3m40s machine=local"), Query(local, "--text"));

        // 窗口用远端、积分用本机：订阅标远端，积分标本机。
        var fiveHours = new ProviderSnapshot(null, now.AddSeconds(-220)) { AccountKey = "same",
            Windows = [new("primary", Msg.Of("window.fiveHour"), 9, null, 18000)], QuotaBalances = [new("total", "credits", 0.003m)] };
        var split = Export(Merge("codex", fiveHours,
            fiveHours with { FetchedAt = now.AddSeconds(-45), Windows = [new("primary", Msg.Of("window.weekly"), 72, null, 604800)] }));
        Assert.Equal(mac, Source(split).GetProperty("machine").GetProperty("id").GetString());
        var credits = Source(split).GetProperty("localCredits").GetProperty("machine");
        Assert.Equal((mine, true), (credits.GetProperty("id").GetString(), credits.GetProperty("local").GetBoolean()));
        Assert.Equal((0, $"codex-1 left week=28% credits=<0.01 credits_age=3m40s credits_machine=local age=45s machine={mac}"),
            Query(split, "--text"));
        Assert.Contains("(3m40s ago on this machine)", Query(split).Output);

        // 都没有读数、只有远端报错：标远端。
        SyncState remoteState = new(null, [new("b", "codex", "", "same", null, [], SyncFailure.Auth, null)], []);
        var error = new QuotaMerger("me", "PC",
            [new("peer", "private", null, "macos", "1", null, 0, null, SyncJson.State(JsonSerializer.Serialize(remoteState, SyncJson.Options)))],
            new Dictionary<string, SyncLink> { ["peer"] = new(SyncLinkState.Online) }, new Dictionary<SyncMember, string>(), now)
            .Entries([], new Dictionary<string, List<string>>()).Single();
        var failing = Export(error);
        Assert.Equal(mac, Source(failing).GetProperty("machine").GetProperty("id").GetString());
        Assert.Equal((1, $"codex-1 error=auth age=unknown machine={mac}"), Query(failing, "--text"));
    }

    /// 窗口用远端、积分用本机时，两台的别名各归各的机器号；三种视图都显示。
    [Fact] public void AliasesFollowBothMachinesInSplitReadings()
    {
        var fiveHours = new ProviderSnapshot(null, now.AddSeconds(-220)) { AccountKey = "same",
            Windows = [new("primary", Msg.Of("window.fiveHour"), 9, null, 18000)], QuotaBalances = [new("total", "credits", 0.003m)] };
        var card = Merge("codex", fiveHours,
            fiveHours with { FetchedAt = now.AddSeconds(-45), Windows = [new("primary", Msg.Of("window.weekly"), 72, null, 604800)] });
        var raw = JsonSerializer.Serialize(StatusFile.Build("me", [card], UsageSummary.Empty, null, now.AddSeconds(-10), true,
            new Dictionary<string, string> { ["me"] = "mf", ["peer"] = "\u4e66\u623f \"PC\"" }), StatusFile.Format);
        var source = J(raw).Items("sources").Single();
        var machine = source.GetProperty("machine");
        Assert.Equal(("mac-531bf1", "\u4e66\u623f \"PC\""), (machine.GetProperty("id").GetString(), machine.GetProperty("alias").GetString()));
        var credits = source.GetProperty("localCredits").GetProperty("machine");
        Assert.Equal(("windows-d1bc04", "mf"), (credits.GetProperty("id").GetString(), credits.GetProperty("alias").GetString()));

        // --text 里安全的别名直接写，其余加引号并转义。
        Assert.Equal((0, "codex-1 left week=28% credits=<0.01 credits_age=3m40s credits_machine=local credits_machine_alias=mf age=45s machine=mac-531bf1 machine_alias=\"\u4e66\u623f \\\"PC\\\"\""),
            Query(raw, "--text"));
        var human = Query(raw).Output;
        Assert.Contains("(3m40s ago on mf)", human);
        Assert.Contains("on \u4e66\u623f \"PC\" (mac-531bf1)", human);
        var subscription = J(Query(raw, "--json").Output).Items("subscriptions").Single();
        Assert.Equal("\u4e66\u623f \"PC\"", subscription.GetProperty("machine").GetProperty("alias").GetString());
        Assert.Equal("mf", subscription.Items("balances").Single().GetProperty("machine").GetProperty("alias").GetString());
    }
}
