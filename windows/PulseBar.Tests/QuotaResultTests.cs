using System.Text.Json;
using System.Windows.Controls;
using static PulseBar.TestTools;

namespace PulseBar;

public sealed class QuotaResultTests : ChineseTests
{
    const string Me = "local";
    static readonly string[] ids = [.. new[] { "first", "second" }.OrderBy(id => SyncId.Source(Me, id), StringComparer.Ordinal)];

    static QuotaEntry Merge(string a, string b, SyncFailure? errorA, SyncFailure? errorB, int secondsA, int secondsB, bool offline = false)
    {
        List<QuotaEntry> locals = [];
        Dictionary<string, List<SyncState.QuotaPart>> remotes = [];
        void Add(int i, string device, int seconds, SyncFailure? failure)
        {
            var snapshot = new ProviderSnapshot("private", now.AddSeconds(-seconds))
            {
                Windows = [new("weekly", Msg.Of("window.weekly"), i == 0 ? 70 : 97, now.AddSeconds(6000), 604800)],
                AccountKey = "same", Account = "private",
            };
            if (device == Me)
                locals.Add(new(new() { Id = ids[i], Provider = "codex" }, new() { Snapshot = snapshot,
                    Error = failure == null ? null : Msg.Quoted("private error"), Failure = failure }));
            else
            {
                if (!remotes.ContainsKey(device)) remotes[device] = [];
                remotes[device].Add(new(i == 0 ? "a" : "b", "codex", "", "same", "private", [], failure, SyncState.Snapshot.From(snapshot)));
            }
        }
        Add(0, a, secondsA, errorA);
        Add(1, b, secondsB, errorB);
        var devices = remotes.Select(r => new SyncDevice(r.Key, "private", null, "macos", "1", null, 0, null, new(null, r.Value, []))).ToList();
        var links = devices.Where(_ => !offline).ToDictionary(d => d.Id, _ => new SyncLink(SyncLinkState.Online));
        return new QuotaMerger(Me, "PC", devices, links, new Dictionary<SyncMember, string>(), now)
            .Entries(locals, new Dictionary<string, List<string>>()).Single();
    }

    static void Check(QuotaEntry card, int left, int age, SyncFailure? error, string status, int code)
    {
        var file = StatusFile.Build(Me, [card], UsageSummary.Empty, null, now, true);
        var source = file.Sources.Single();
        Assert.Equal(error, source.Error);
        Assert.Equal(left, source.Windows.Single().Remaining);
        Assert.Equal(now.ToUnixTimeSeconds() - age, source.ReadAt);
        var raw = JsonSerializer.Serialize(file, StatusFile.Format);
        Assert.DoesNotContain("private", raw);
        var result = QuotaCommandTests.Query(raw, "--json");
        Assert.Equal(code, result.Code);
        var item = J(result.Output).Items("subscriptions").Single();
        Assert.Equal(status, item.Str("status"));
        Assert.Equal(error?.ToString().ToLowerInvariant(), item.Str("error"));
        Assert.Equal(status is "ok" or "partial" ? (long?)left : null, item.Items("windows").Single().Int("remainingPercent"));
    }

    [SharedQuotaFact] public void TenSharedSelections()
    {
        var cases = J(SharedQuotaFactAttribute.Load("merge.json"));
        Assert.Equal(10, cases.GetArrayLength());
        foreach (var row in cases.EnumerateArray())
        {
            SyncFailure? Failure(string key) => row.Str(key) is { } name ? Enum.Parse<SyncFailure>(name, true) : null;
            var b = Failure("errorB");
            Check(Merge(row.Need("a"), row.Need("b"), Failure("errorA"), b, 150, 75), 3, 75, b, row.Need("status"), (int)row.Int("exit")!);
        }
    }

    [Fact] public void SixtySelectionsIncludeTiesAndTwoSourcesOnOneRemote()
    {
        foreach (var (a, b) in new[] { (Me, Me), (Me, "r2"), ("r1", Me), ("r1", "r2"), ("r1", "r1") })
        foreach (var (ageA, ageB) in new[] { (75, 150), (150, 75), (75, 75) })
        foreach (var errorA in new SyncFailure?[] { null, SyncFailure.Network })
        foreach (var errorB in new SyncFailure?[] { null, SyncFailure.Auth })
        {
            var first = ageA < ageB || ageA == ageB && (a == Me || b != Me);
            var error = first ? errorA : errorB;
            var device = first ? a : b;
            var status = error != null ? "error" : device == Me ? "ok" : "partial";
            var card = Merge(a, b, errorA, errorB, ageA, ageB);
            Assert.Equal(device, card.Merged!.ResultDevice?.Id ?? Me);
            Assert.Equal(device == Me && error != null ? ids[first ? 0 : 1] : null, card.Merged.ErrorSource);
            Check(card, first ? 30 : 3, 75, error, status, status == "ok" ? 0 : 1);
        }
    }

    [Fact] public void HandleErrorEditsOnlyTheFailedLocalMember() => SettingsWindowTests.OnWindowThread(() =>
    {
        foreach (var i in new[] { 1, 0 })
        {
            var card = i == 1 ? Merge(Me, Me, null, SyncFailure.Auth, 150, 75) : Merge(Me, Me, SyncFailure.Auth, null, 75, 150);
            Assert.Equal(ids[0], card.Id);
            SettingsTarget? target = null;
            // 在同一个 STA 上搭好面板的滚动区、按钮和悬停提示，共享模板首次使用后才能跨线程复用。
            var detail = UI.Scroll(QuotasView.ErrorNotice(card, now, t => target = t)!);
            _ = new HoverTips(detail);
            detail.Measure(new(380, 500));
            SettingsWindowTests.Click(SettingsWindowTests.Named(detail, I18n.t("quota.handleError")));
            Assert.Equal(SettingsTarget.EditSubscription(ids[i]), target);
            Check(card, i == 1 ? 3 : 30, 75, SyncFailure.Auth, "error", 1);
        }
        Assert.Null(QuotasView.ErrorNotice(Merge(Me, Me, SyncFailure.Auth, null, 150, 75), now, _ => Assert.Fail()));

        var remote = Merge(Me, "r2", null, SyncFailure.Auth, 150, 75);
        Assert.Equal(ids[0], remote.Id);
        var notice = QuotasView.ErrorNotice(remote, now, _ => Assert.Fail());
        Assert.Empty(SettingsWindowTests.Find<Button>(notice!));
        var hint = SettingsWindowTests.Find<TextBlock>(notice!).Single().Text;
        Assert.Contains(remote.Merged!.ResultDevice!.Title, hint);
        Assert.Contains(I18n.t("sync.failure.auth"), hint);
        Check(remote, 3, 75, SyncFailure.Auth, "error", 1);
        return Task.CompletedTask;
    });

    [Fact] public void OfflineResultsAreStaleEvenWhenRecent() =>
        Check(Merge(Me, "r2", null, null, 150, 75, true), 3, 75, null, "stale", 1);

    [Fact] public void RemoteExpiryStaysInItsOriginalPositionInStatus()
    {
        var snapshot = new ProviderSnapshot(null, now.AddMinutes(-1))
        {
            Windows = [new("5h", Msg.Of("window.fiveHour"), 25, now, 18000),
                new("weekly", Msg.Of("window.weekly"), 50, now.AddHours(1), 604800)],
        };
        SyncState.QuotaPart remote = new("r", "codex", "", null, null, [], null, SyncState.Snapshot.From(snapshot));
        var card = new QuotaMerger(Me, "PC", [new("r1", "elsewhere", null, "macos", "1", null, 0, null, new(null, [remote], []))],
            new Dictionary<string, SyncLink> { ["r1"] = new(SyncLinkState.Online) }, new Dictionary<SyncMember, string>(), now)
            .Entries([], new Dictionary<string, List<string>>()).Single();
        Assert.Equal([ReadingState.Awaiting, ReadingState.Current], card.Readings(now).Select(w => w.Reading));
        Assert.Equal("weekly", card.Tightest(now)!.Id);
        var file = StatusFile.Build(Me, [card], UsageSummary.Empty, null, now);
        Assert.Equal(["5h", "weekly"], file.Sources.Single().Windows.Select(w => w.Id));
        var text = QuotaCommandTests.Query(JsonSerializer.Serialize(file, StatusFile.Format), "--text");
        Assert.Equal(1, text.Code);
        Assert.Contains("partial=remote_amounts left 5h=stale reset=passed week=50%", text.Output);
    }

    [Fact] public void ClarityFollowsTheWinningSnapshotThroughSync()
    {
        void CheckBoth(string provider, ProviderSnapshot snapshot, string text, string? reason = null)
        {
            var actual = JsonSerializer.Deserialize<ProviderSnapshot>(JsonSerializer.Serialize(snapshot with { AccountKey = "same" }))!;
            var old = new ProviderSnapshot(null, now.AddSeconds(-400))
            {
                AccountKey = "same", Windows = [new("weekly", Msg.Of("window.weekly"), 99, null, 604800)],
            };
            foreach (bool remote in new[] { false, true })
            {
                var local = new QuotaEntry(new() { Id = "a", Provider = provider }, new()
                {
                    Snapshot = remote ? old : actual, Failure = remote ? SyncFailure.Auth : null,
                    Error = remote ? Msg.Quoted("private") : null,
                });
                SyncState state = new(null, [new("b", provider, "", "same", null, [], remote ? null : SyncFailure.Auth,
                    SyncState.Snapshot.From(remote ? actual : old))], []);
                var peer = SyncJson.State(JsonSerializer.Serialize(state, SyncJson.Options));
                var card = new QuotaMerger(Me, "PC", [new("r", "private", null, "macos", "1", null, 0, null, peer)],
                    new Dictionary<string, SyncLink> { ["r"] = new(SyncLinkState.Online) }, new Dictionary<SyncMember, string>(), now)
                    .Entries([local], new Dictionary<string, List<string>>()).Single();
                Assert.Equal(remote, card.Merged!.ResultDevice != null);
                var status = StatusFile.Build(Me, [card], UsageSummary.Empty, null, now, true);
                Assert.Equal(reason, status.Sources.Single().PartialReason);
                var file = JsonSerializer.Serialize(status, StatusFile.Format);
                Assert.DoesNotContain("private", file);
                var result = QuotaCommandTests.Query(file, "--text");
                Assert.Equal(reason == null ? 0 : 1, result.Code);
                Assert.Contains(text, result.Output);
                Assert.DoesNotContain("partialReason", QuotaCommandTests.Query(file, "--json").Output);
            }
        }

        var at = now.AddSeconds(-38);
        foreach (var (card, query, rejected, missing) in new[]
        {
            ("", false, false, false), ("""{"eligible":true,"grants":[{"resets_left":3}]}""", true, false, false),
            ("""{"eligible":false,"ineligible_reason":"private"}""", true, false, false),
            ("{}", true, false, true), ("", true, false, true), ("", true, true, true),
        })
        {
            var usage = J("""{"five_hour":{"utilization":17},"spend":{"enabled":true,"used":{"amount_minor":73456,"currency":"USD"}}"""
                + (card == "" ? "" : ",\"cedar_ember\":" + card) + "}");
            var snapshot = ClaudeProvider.Build(usage, null, query, query, rejected, null, at);
            CheckBoth("claude", snapshot, missing ? "partial=reset_credits left 5h=83%" : "claude-1 left 5h=83%",
                missing ? "reset_credits" : null);
        }
        CheckBoth("codex", CodexProvider.Usage(J("""
            {"rate_limit":{"primary_window":{"used_percent":16}},"credits":{"unlimited":true}}
            """), at), "codex-1 left 5h=84%");
        CheckBoth("minimax", KeyProviders.ReadMiniMax(J("""
            {"model_remains":[{"model_name":"private","current_interval_remaining_percent":83,"current_weekly_remaining_percent":37}]}
            """), at), "pool1-5h=83% pool1-week=37%");
        CheckBoth("antigravity", AntigravityProvider.Read("""
            {"groups":[{"buckets":[{"bucketId":"3p-weekly","remainingFraction":0.31},{"bucketId":"gemini-weekly","remainingFraction":0.68}]}]}
            """, at), "gemini-week=68% claude-pool-week=31%");
    }
}
