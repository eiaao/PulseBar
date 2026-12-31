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
        Assert.Equal((1, "deepseek-1 unknown=amount_scope age=30s"), Query(Export(card, false), "--text"));
        foreach (var blocked in new[] {
            Merge("deepseek", local with { AccountKey = "other" }, peer),
            Merge("deepseek", local with { AccountKey = null }, peer with { AccountKey = null }),
            Merge("deepseek", local with { FetchedAt = now.AddSeconds(-1201) }, peer),
            Merge("deepseek", local, peer, localFailed: true),
        })
        {
            var raw = Export(blocked);
            Assert.DoesNotContain("3.45", raw);
            Assert.Equal((1, "deepseek-1 unknown=remote_amounts age=30s"), Query(raw, "--text"));
            Assert.Contains("\"unknownReason\":\"remote_amounts\"", Query(raw, "--json").Output);
        }
        var failed = Merge("deepseek", local, peer, remoteError: SyncFailure.Network);
        Assert.Equal((1, "deepseek-1 error=network age=30s"), Query(Export(failed), "--text"));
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
        Assert.Equal((0, "codex-1 left week=28% credits=<0.01 credits_age=3m40s age=45s"), Query(raw, "--text"));
        var sub = J(Query(raw, "--json").Output).Items("subscriptions").Single();
        var credit = sub.Items("balances").Single();
        Assert.Equal(0.003m, credit.GetProperty("value").GetDecimal());
        Assert.Equal(local.FetchedAt.UtcDateTime, credit.GetProperty("readAt").GetDateTime());
        Assert.Equal(peer.FetchedAt.UtcDateTime, sub.GetProperty("readAt").GetDateTime());
        var old = Split(local with { FetchedAt = now.AddSeconds(-1201) }, peer);
        Assert.Equal((1, "codex-1 partial left week=28% credits=stale credits_age=20m1s age=45s"), Query(old, "--text"));
        Assert.Contains("\"value\":null", Query(old, "--json").Output);
        var reset = Split(local, peer with { Windows = [peer.Windows[0] with { ResetsAt = now }] });
        Assert.Equal((1, "codex-1 partial week=stale reset=passed credits=<0.01 credits_age=3m40s age=45s"), Query(reset, "--text"));
        Assert.Contains("\"remainingPercent\":null", Query(reset, "--json").Output);
        Assert.DoesNotContain("localCredits", Export(Merge("codex", local, peer), false));
    }
}
