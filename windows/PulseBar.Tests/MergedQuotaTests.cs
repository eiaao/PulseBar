using static PulseBar.TestTools;

namespace PulseBar;

/// 合并以后界面看到的内容，和 macOS 版的 `MergedQuotaTests` 对应。
public sealed class MergedQuotaTests : ChineseTests
{
    static readonly string me = new('a', 32), other = new('b', 32);
    int count;

    static ProviderSnapshot Snap(double used, DateTimeOffset at, DateTimeOffset? resetsAt = null, string? account = "x") =>
        new("MAX", at) { Windows = [new("weekly", Msg.Of("window.weekly"), used, resetsAt, 604_800)], AccountKey = account };
    QuotaEntry Local(string provider, ProviderSnapshot? s, Msg? error = null) => new(new() { Id = $"{++count}", Provider = provider }, new() { Snapshot = s, Error = error });
    static SyncState.QuotaPart Remote(string source, string provider, ProviderSnapshot? s, string site = "", string? title = null, SyncFailure? error = null) =>
        new(source, provider, site, s?.AccountKey, title, ["claude"], error, s is null ? null : SyncState.Snapshot.From(s));

    static List<QuotaEntry> Merge(QuotaEntry[] locals, SyncState.QuotaPart[] remotes, Dictionary<SyncMember, string>? overrides = null, bool online = true) =>
        new QuotaMerger(me, "PC", [new(other, "Mac", null, "macos", "1", null, 0, null, new(null, [.. remotes], []))], online ? new() { [other] = new(SyncLinkState.Online) } : new Dictionary<string, SyncLink>(), overrides ?? [], now)
            .Entries(locals, locals.ToDictionary(l => l.Id, _ => new List<string> { "claude" }));

    /// 本机登录过期，另一台正常：显示另一台的结果，并说明本机读取失败。
    [Fact] public void TheNewerResultWinsAndTheLocalFailureIsMentioned()
    {
        var expired = Msg.Of("provider.claude.tokenExpired");
        var card = Merge([Local("claude", Snap(40, now.AddHours(-1)), expired)], [Remote("r1", "claude", Snap(55, now.AddMinutes(-1)), title: "工作")]).Single();
        Eq("用新的", (card.Id, card.Source.Title, card.State.Snapshot!.Windows[0].UsedPercent, card.State.Error), ("1", "工作", 55.0, (Msg?)null));
        Eq("说明", (card.Merged!.LocalProblem, card.Merged.ResultDevice?.Title), (expired, "Mac"));
        Eq("两台", card.Merged.Devices.Select(d => d.IsLocal), new[] { true, false });
        Eq("用量来源", card.Merged.Links.Order(), new[] { new SyncMember(me, "claude"), new SyncMember(other, "claude") });
        // 本机的更新时用本机的，本机的错误照常显示。
        var kept = Merge([Local("claude", Snap(56, now), expired)], [Remote("r1", "claude", Snap(55, now.AddMinutes(-1)))]).Single();
        Eq("用本机的", (kept.State.Error, kept.Merged!.ResultDevice, kept.Merged.LocalProblem), (expired, (MergedQuota.Device?)null, (Msg?)null));
    }

    [Fact] public void CardsFromOtherMachinesComeLast()
    {
        QuotaEntry[] mine = [Local("codex", Snap(1, now)), Local("claude", Snap(2, now, account: null))];
        var cards = Merge(mine, [Remote("r1", "glm", Snap(30, now), "international"), Remote("r2", "claude", Snap(3, now, account: null)), Remote("r3", "kimi", null, error: SyncFailure.Auth), Remote("r4", "未来的厂商", null)]);
        Eq("本机的在前", cards.Take(2).Select(c => c.Id), new[] { "1", "2" });
        Eq("认不出账号的不合并，不认识的厂商不显示", cards.Count, 5);
        var glm = cards.Single(c => c.Source.Provider == "glm");
        Eq("别处的", (glm.IsRemote, glm.Source.Site?.Id), (true, "international"));
        Eq("只传来种类的错误", cards.Single(c => c.Source.Provider == "kimi").State.Error, Msg.Of("sync.failure.auth"));
        Eq("编号不变，正在看的卡不会跳", Merge(mine, [Remote("r1", "glm", null)])[^1].Id, glm.Id);
    }

    /// 离线电脑的窗口已经重置过：旧的百分比不能再显示。
    [Fact] public void WindowsPastTheirResetAreHidden()
    {
        var card = Merge([], [Remote("r1", "claude", Snap(97, now.AddDays(-1), now.AddMinutes(-1)))]).Single();
        Eq("不显示，历史还在", (card.State.Snapshot!.Windows.Count, card.Merged!.Expired.Single().Id, card.HistoryWindows.Single().Id), (0, "weekly", "weekly"));
        Eq("额度旧，但电脑在线", (card.Merged.Devices[0].IsRecent, card.StaleAt), (true, (DateTimeOffset?)null));
        Eq("离线的", Merge([], [Remote("r1", "claude", Snap(30, now.AddHours(-2)))], online: false).Single().StaleAt, now.AddHours(-2));
    }

    /// 合好的卡不写电脑；只在别处的、离线的、和别的电脑上的卡重名的才写。
    [Fact] public void OnlyAmbiguousCardsSayWhereTheyAreFrom()
    {
        static List<bool> Labeled(IReadOnlyList<QuotaEntry> cards) => [.. cards.Select(c => c.NeedsOrigin(cards))];
        QuotaEntry codex = Local("codex", Snap(1, now.AddMinutes(-1), account: "c")), claude = Local("claude", Snap(2, now));
        Eq("没打开同步", Labeled([codex, claude]), new[] { false, false });
        Eq("合好的", Labeled(Merge([codex, claude], [Remote("r1", "codex", Snap(1, now.AddMinutes(-2), account: "c"))])), new[] { false, false });
        Eq("两个 Claude 账号分在两台：两张都写", Labeled(Merge([codex, claude], [Remote("r1", "claude", Snap(3, now, account: "y"))])), new[] { false, true, true });
        Eq("名字不同就分得清", Labeled(Merge([claude], [Remote("r1", "claude", Snap(3, now, account: "y"), title: "工作")])), new[] { false, true });
        Eq("同一台上的两个账号，写了也分不清", Labeled(Merge([claude, Local("claude", Snap(2, now, account: "z"))], [])), new[] { false, false });
        // 小图标：合卡才有；写了“几台电脑”时不重复，写的是离线那台的名字时仍然画。
        static List<bool> Marked(IReadOnlyList<QuotaEntry> cards) => [.. cards.Select(c => c.SharedOrigin(c.NeedsOrigin(cards)) is not null)];
        Eq("合好的画图标", Marked(Merge([codex, claude], [Remote("r1", "codex", Snap(1, now.AddMinutes(-2), account: "c"))])), new[] { true, false });
        Eq("重名的不重复", Marked(Merge([codex], [Remote("r1", "codex", Snap(1, now, account: "c")), Remote("r2", "codex", Snap(1, now, account: "d"))])), new[] { false, false });
        Eq("离线的仍然画", Marked(Merge([codex], [Remote("r1", "codex", Snap(1, now, account: "c"))], online: false)), new[] { true });
        Eq("结果来自离线的那台", Labeled(Merge([codex], [Remote("r1", "codex", Snap(1, now, account: "c"))], online: false)), new[] { true });
    }

    [Fact] public void CardsCanBeGroupedByHand()
    {
        QuotaEntry[] mine = [Local("glm", Snap(1, now, account: "k1"))];
        SyncState.QuotaPart[] remotes = [Remote("r1", "glm", Snap(1, now, account: "k2"))];
        var cards = Merge(mine, remotes);
        Eq("本来两张", cards.Count, 2);
        Eq("归到一张", Merge(mine, remotes, new() { [new(other, "r1")] = cards[0].Merged!.Key }).Count, 1);
        Assert.Contains("mine", Merge(mine, remotes, new() { [new(other, "r1")] = "mine" }).Select(c => c.Merged!.Key)); // 以后再合并时用手动定的键
    }

    /// 重置卡单独取最近一次读成功的那台，不跟着额度走。
    [Fact] public void ResetCreditsComeFromTheirOwnLatestReading()
    {
        static ProviderSnapshot Card(int count, double used, DateTimeOffset at, DateTimeOffset read) => Snap(used, at) with { Resets = [new(Msg.Of("window.weekly"), count, null, null)], ResetsReadAt = read };
        var card = Merge([Local("claude", Card(1, 40, now, now.AddHours(-2)))], [Remote("r1", "claude", Card(3, 30, now.AddMinutes(-1), now.AddMinutes(-1)))]).Single().State.Snapshot!;
        Eq("额度和重置卡", (card.Windows[0].UsedPercent, card.Resets.Single().Count), (40.0, 3));
    }

    /// 两台的用量：同一请求只算一次，按范围先筛再去重，总合计和独立算出的一致。
    [Fact] public void UsageAddsUpAcrossMachines()
    {
        var (usage, devices) = (Path.Combine(Temp(), "usage.sqlite"), Path.Combine(Temp(), "devices.sqlite"));
        var ts = DateTimeOffset.Now.AddHours(-1).ToUnixTimeMilliseconds();
        using (new UsageStore(usage)) { }
        void Add(string source, string log, string id, long at, long output) { using var db = Sql.Open(usage); db.Run("INSERT INTO usage_events VALUES (?1,?2,?3,?4,'s',NULL,'claude-opus-5-6',NULL,0,?5,NULL,0,0,0)", source, log, id, at, output); }
        Add("claude", "l", "1", ts, 10);
        Add("claude", "l", "2", ts, 20);
        const string custom = "0123456789abcdef";
        var batch = new SyncBatch(new(null, new(null, 0), new(null, 0)));
        batch.Add(new("h", new(ts, [], [.. new[] { "claude", custom }.Select(r => new SyncState.UsagePart(r, "claude", "GLM", "glm", true, r == "claude", false, ts))]),
            new("u", [.. new[] { ("claude", "2", 25), ("claude", "3", 30), (custom, "1", 40) }.Select(r => new SyncUsageRow(r.Item1, r.Item2, ts, "claude-opus-5-6", 0, r.Item3, 0, 0, 0))], [], 3, false), new("h", [], [], 0, false)));
        UsageSource[] builtIn = [new("claude", LogKind.Claude, "Claude Code", "claude", ""), new("codex", LogKind.Codex, "Codex", "codex", "")];
        UsageFleet fleet = new(me, builtIn) { IsSyncing = true };
        using (var store = new DeviceStore(devices))
        {
            store.Apply(batch, new(other, "Mac", "macos", "1", 0), 0, null, null, now, default);
            fleet.Add(store.Devices().Single(), builtIn);
        }
        UsageReader reader = new(usage, devices);
        long Tokens(UsageMerge.Scope scope) => reader.Summary(fleet, scope, null).Totals(2).Tokens;
        Eq("全部", Tokens(UsageMerge.Scope.All), 10 + 25 + 30 + 40);
        Eq("各台", (Tokens(new(me)), Tokens(new(other))), (30L, 95L));
        Eq("几个来源", Tokens(new(Members: new HashSet<SyncMember> { new(me, "claude"), new(other, "claude") })), 65);
        Eq("占比", reader.Shares(fleet, UsageMerge.Scope.All, 0, _ => true).OrderBy(s => s.Key).Select(s => s.Value), new[] { 10L, 95 });
        Eq("同一种内置来源归到一行", reader.Summary(fleet, UsageMerge.Scope.All, null).Groups(2).Select(g => g.Source.Name).Order(StringComparer.Ordinal), new[] { "Claude Code", "GLM · Mac" });

        // 本机两份日志里的同一请求，时间分在边界两边：先去重再按时间筛。
        Add("codex", "x", "dup", ts - 100, 10);
        Add("codex", "y", "dup", ts + 100, 20);
        UsageMerge.Scope codex = new(Members: new HashSet<SyncMember> { new(me, "codex") });
        Eq("两边", reader.Totals([new(0, ts, _ => true), new(ts, long.MaxValue, _ => true)], fleet, codex).Select(t => t.Tokens), new[] { 0L, 20 });
        Eq("只看前半", reader.Totals([new(0, ts, _ => true)], fleet, codex)[0].Tokens, 0L);
        // 不合规的请求：打开同步后本机也不算，设备页写明有几条。
        Add("claude", "l", new string('9', 201), ts, 1000);
        Eq("不合规的", (Tokens(new(me)) - 20, reader.Unsyncable(), reader.Summary(new(me, builtIn), UsageMerge.Scope.All, null).Totals(2).Tokens), (30L, 1, 1050L));
    }

    /// 对方发来这一版不认识的窗口名：按时长起名。
    [Fact] public void UnknownWindowsAreNamedByLength()
    {
        SyncCycle cycle = new("r1", 1, "new", Msg.Of("window.fromTheFuture"), 604_800, null, 0, 1, 1, 1, 0, 1, true);
        Eq("名字", HistoryMerge.Overview([new(new(other, "r1"), [], [cycle])], new Dictionary<string, List<QuotaSample>>(), "claude", [], now).Cycles.Single().Label, QuotaWindow.LabelFor(604_800));
    }
}
