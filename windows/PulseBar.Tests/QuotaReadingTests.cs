using System.Text.Json;
using static PulseBar.TestTools;

namespace PulseBar;

/// 读数算不算现在的、信息条放谁、重名怎么称呼。样例和 macOS 版共用，规则见 docs/status-bar-quota.md。
public sealed class QuotaReadingTests : ChineseTests
{
    static readonly string me = new('a', 32), near = new('b', 32), far = new('c', 32);

    // MARK: 几个来源合成一张卡

    static ProviderSnapshot Snap(double left, int age, string account) => new("P", now.AddSeconds(-age)) { Windows = [new("weekly", Msg.Of("window.weekly"), 100 - left, now.AddDays(2), 604_800)], AccountKey = account };
    static Msg? Failed(SyncFailure? e) => e is { } kind ? Msg.Of("sync.failure." + kind.ToString().ToLowerInvariant()) : null;
    static QuotaEntry Local(string id, double left, int age, SyncFailure? e, string account = "x", string provider = "claude") => new(new() { Id = id, Provider = provider }, new() { Snapshot = Snap(left, age, account), Error = Failed(e), Failure = e });
    static SyncDevice Desk(string id, string name, params SyncState.QuotaPart[] parts) => new(id, name, null, "windows", "1", null, 0, null, new(null, [.. parts], []));
    static SyncState.QuotaPart Part(string source, double left, int age, SyncFailure? e) => new(source, "claude", "", "x", null, [], e, SyncState.Snapshot.From(Snap(left, age, "x")));
    static List<QuotaEntry> Merge(List<QuotaEntry> locals, List<SyncDevice> devices) =>
        new QuotaMerger(me, "PC", devices, devices.ToDictionary(d => d.Id, _ => new SyncLink(SyncLinkState.Online)), new Dictionary<SyncMember, string>(), now).Entries(locals, new Dictionary<string, List<string>>());

    /// 同一账号的两个来源 A、B 在本机或别的电脑上，先选用谁的结果，再看它自己成没成功。另有一张现在剩 40% 的卡，信息条放两格。
    /// 每行：情况，A 的剩余、多少秒前读到、错误，B 的同样三项，应该用谁的。同时读到的取排在前面的。
    [Theory]
    [InlineData("auth", 30, 150, null, 3, 75, SyncFailure.Auth, "B")]
    [InlineData("network", 30, 150, null, 3, 75, SyncFailure.Network, "B")]
    [InlineData("reverse", 3, 150, SyncFailure.Network, 30, 75, null, "B")]
    [InlineData("both", 30, 150, SyncFailure.Network, 3, 75, SyncFailure.Auth, "B")]
    [InlineData("fresh", 7, 160, SyncFailure.Network, 3, 10, null, "B")]
    [InlineData("swap", 3, 75, SyncFailure.Auth, 30, 150, null, "A")]
    [InlineData("olderFail", 30, 75, null, 3, 150, SyncFailure.Auth, "A")]
    [InlineData("equal", 30, 75, null, 3, 75, SyncFailure.Auth, "A")]
    public void TheChosenResultBringsItsOwnError(string name, double aLeft, int aAge, SyncFailure? aError, double bLeft, int bAge, SyncFailure? bError, string winner)
    {
        // 本机的来源编号由 ID 算出，A 要排在 B 前面。
        string[] ids = [.. new[] { "1", "2" }.OrderBy(id => SyncId.Source(me, id), StringComparer.Ordinal)];
        foreach (var place in new[] { "LL", "LR", "RL", "RR" })
        {
            List<QuotaEntry> locals = [Local("other", 40, 60, null, "z", "codex")];
            List<SyncDevice> devices = [];
            void Add(char where, string id, string device, double left, int age, SyncFailure? e)
            {
                if (where == 'L') locals.Add(Local(id, left, age, e)); else devices.Add(Desk(device, device == near ? "近" : "远", Part("r", left, age, e)));
            }
            Add(place[0], ids[0], near, aLeft, aAge, aError);
            Add(place[1], ids[1], far, bLeft, bAge, bError);
            var cards = Merge(locals, devices);
            var card = cards.Single(c => c.Source.Provider == "claude");
            var a = place == "RL" && name == "equal" ? false : winner == "A"; // 同时读到的，本机的优先
            var (left, age, error) = a ? (aLeft, aAge, aError) : (bLeft, bAge, bError);
            var window = card.Readings(now).Single();
            Eq($"{place} {name} 值、时间、错误同一个来源", (window.Remaining, card.State.Snapshot!.FetchedAt, card.State.Error, card.State.Failure), (left, now.AddSeconds(-age), Failed(error), error));
            Eq($"{place} {name} 状态", window.Reading, error is null ? ReadingState.Current : ReadingState.LastKnown);
            Eq($"{place} {name} 信息条", new QuotaSlots(cards, [], now).Shown(2).Select(s => s.Remaining), error is null && left < 40 ? new double?[] { left, 40 } : new double?[] { 40, left });
            // 没选上的失败了也要写明，但不影响这个数。
            var other = a ? bError : aError;
            var told = card.Merged!.Problems.Select(p => p.Reason).Append(card.Merged.LocalProblem).OfType<Msg>().ToList();
            Eq($"{place} {name} 另一个的原因", told, other is null ? [] : new[] { Failed(other)! });
            Eq($"{place} {name} 去处理哪个", (card.Merged.ErrorSource, card.Merged.ErrorDevice?.Id),
                error is null ? (null, null) : place[a ? 0 : 1] == 'L' ? (ids[a ? 0 : 1], (string?)null) : ((string?)null, a ? near : far));
        }
    }

    // MARK: 信息条的额度位

    static JsonElement[] Cases() => [.. J(File.ReadAllText(Path.Combine(Repository(), "Tests", "Fixtures", "status-bar", "slots.json"))).Items("cases")];

    [Fact] public void SlotsMatchTheSamples()
    {
        var cases = Cases();
        Assert.True(cases.Length >= 31);
        foreach (var c in cases)
        {
            DateTimeOffset? At(JsonElement e, string name) => e.Num(name) is { } s ? now.AddSeconds(s) : null;
            List<QuotaEntry> entries = [.. c.Items("sources").Select(s =>
            {
                var error = s.Str("error") is { } e ? Enum.Parse<SyncFailure>(e, ignoreCase: true) : (SyncFailure?)null;
                ProviderSnapshot snapshot = new(null, now.AddSeconds(-s.Num("readAgo")!.Value))
                {
                    AccountKey = s.Str("account"),
                    Windows = [.. s.Items("windows").Select(w => new QuotaWindow(w.Need("id"), Msg.Of(w.Need("label")), w.Num("used")!.Value, At(w, "resetsIn"), w.Num("duration")))],
                };
                return new QuotaEntry(new() { Id = s.Need("id"), Provider = s.Need("provider") }, new() { Snapshot = snapshot, Error = Failed(error), Failure = error });
            })];
            List<QuotaPin> pins = c.Get("pins") is null ? [] : [.. c.Items("pins").Select(p => new QuotaPin(p.Need("source"), p.Need("window"), Msg.Of(p.Need("label")), p.Num("duration"), p.Str("account"), "claude", "旧名"))];
            var shown = new QuotaSlots(entries, pins, now).Shown((int)c.Int("slots")!.Value, (int)(c.Int("turn") ?? 0));
            static string Lower(object value) => value.ToString() is { } s ? char.ToLowerInvariant(s[0]) + s[1..] : "";
            Eq(c.Need("name"), shown.Select(s => $"{s.Entry?.Id ?? s.Pin!.Source} {s.Window?.Id ?? s.Pin!.Window} {Lower(s.Window is { } w ? w.Reading : s.Problem!)} {s.Remaining?.ToString() ?? "—"}"),
                c.Items("expect").Select(e => $"{e.Need("source")} {e.Need("window")} {e.Need("state")} {e.Num("remaining")?.ToString() ?? "—"}"));
        }
    }

    /// 边上的时刻：正好 20 分钟就不算现在的；到期不重置的额度过了到期时间也要等刷新。
    [Fact] public void ReadingsChangeAtTheirLimits()
    {
        ReadingState Of(TimeSpan age, DateTimeOffset? resets, DateTimeOffset? expires = null, Msg? error = null)
        {
            var window = new QuotaWindow("w", Msg.Of("window.weekly"), 97, resets, null) { ExpiresAt = expires };
            return new QuotaEntry(new() { Id = "1", Provider = "claude" }, new() { Snapshot = new(null, now - age) { Windows = [window] }, Error = error }).Readings(now).Single().Reading;
        }
        Eq("差一秒 20 分钟", Of(TimeSpan.FromSeconds(1199), null), ReadingState.Current);
        Eq("正好 20 分钟", Of(TimeSpan.FromMinutes(20), null), ReadingState.LastKnown);
        Eq("正好到重置时间", Of(default, now), ReadingState.Awaiting);
        Eq("到期了", Of(default, null, now.AddSeconds(-1)), ReadingState.Awaiting);
        Eq("失败了也是待刷新", Of(default, now.AddSeconds(-1), error: Msg.Of("sync.failure.network")), ReadingState.Awaiting);
    }

    // MARK: 固定

    static QuotaEntry Codex(double five, double? week, string? account = "x", string id = "B", string? title = null) => new(new() { Id = id, Provider = "codex", Nickname = title }, new() { Snapshot = new(null, now)
    {
        AccountKey = account,
        Windows = [new("primary", Msg.Of("window.fiveHour"), 100 - five, now.AddHours(2), 18_000), .. week is { } w ? new[] { new QuotaWindow("secondary", Msg.Of("window.weekly"), 100 - w, now.AddDays(3), 604_800) } : []],
    } });

    /// 固定、取消、窗口没了又回来、换了账号：位置不动，不换成别的窗口；换号以后可以另外固定新账号的。
    [Fact] public void PinsKeepTheirPlaceAndIdentity()
    {
        var entry = Codex(80, 40);
        var pins = QuotaPin.Toggled([], entry, entry.State.Snapshot!.Windows[1]);
        QuotaSlot First(QuotaEntry e) => new QuotaSlots([e], pins, now).All.First();
        Eq("固定的", (First(entry).Window!.Id, First(entry).Remaining), ("secondary", 40.0));
        Eq("窗口没了", (First(Codex(80, null)).Problem, First(Codex(80, null)).Remaining), (PinProblem.WindowMissing, (double?)null));
        Eq("回来了", First(Codex(80, 39)).Remaining, 39.0);
        var changed = Codex(80, 70, account: "y");
        Eq("换了账号", First(changed).Problem, PinProblem.AccountChanged);
        Eq("新账号的可以另外固定", QuotaPin.Toggled(pins, changed, changed.State.Snapshot!.Windows[1]).Count, 2);
        Eq("再点就取消", QuotaPin.Toggled(pins, entry, entry.State.Snapshot.Windows[1]).Count, 0);
        // 固定时还没读到账号的，第一次读到时补记，之后再变才算换。
        List<QuotaPin> late = [QuotaPin.Of(Codex(80, 40, account: null), entry.State.Snapshot.Windows[1]).Updated([Codex(80, 40, title: "工作")])];
        Eq("补记账号和名字", (late[0].Account, late[0].Title), ("x", "工作"));
        Eq("之后再变", new QuotaSlots([changed], late, now).All.First().Problem, PinProblem.AccountChanged);
        Eq("删掉以后用最近的名字", new QuotaSlots([], late, now).All.Single() is var gone ? (gone.Title, gone.Problem) : default, ("工作", PinProblem.Removed));
    }

    /// 合成一张卡时换成另一台的结果不算换账号；固定的那个来源自己登录了别的才算。
    [Fact] public void PinsFollowTheirOwnSourceInsideAMergedCard()
    {
        List<QuotaEntry> mine = [Local("1", 30, 150, null)];
        var pin = QuotaPin.Of(mine[0], mine[0].State.Snapshot!.Windows[0]);
        var card = Merge(mine, [Desk(near, "近", Part("r", 20, 10, null))]).Single();
        Eq("用另一台的结果", new QuotaSlots([card], [pin], now).All.Single() is var slot ? (slot.Problem, slot.Remaining) : default, ((PinProblem?)null, 20.0));
        var moved = Merge([Local("1", 30, 150, null, account: "y")], [Desk(near, "近", Part("r", 20, 10, null))]);
        Eq("自己换了账号", new QuotaSlots(moved, [pin], now).All.First().Problem, PinProblem.AccountChanged);
    }

    [Fact] public void PinnedSlotsSayWhichAccount()
    {
        QuotaEntry[] entries = [Codex(1, 2, id: "1", title: "工作账号甲乙丙丁一号"), Codex(1, 3, id: "2", title: "工作账号甲乙丙丁二号"), Codex(1, 4, id: "3", title: "家里")];
        List<string?> Captions(params (int Entry, int Window)[] pins)
        {
            var slots = new QuotaSlots(entries, [.. pins.Select(p => QuotaPin.Of(entries[p.Entry], entries[p.Entry].State.Snapshot!.Windows[p.Window]))], now);
            return [.. slots.All.Take(slots.Pinned).Select(slots.Caption)];
        }
        Eq("分得清就只写窗口", Captions((0, 0), (1, 1)), new[] { "5h", "周" });
        Eq("同一种窗口写来源名", Captions((0, 1), (2, 1)), new[] { "工作账号甲乙丙丁 周", "家里 周" });
        Eq("前 8 个字一样时留头尾", Captions((0, 1), (1, 1)), new[] { "工作账号…丁一号 周", "工作账号…丁二号 周" });
    }

    // MARK: 称呼

    /// 编号给过就不换；只有用户起了一样的名字时，撞上的那个换成下一个没用过的。
    [Fact] public void NumbersStayWithTheirSource()
    {
        QuotaNumbers numbers = new();
        string Names(params (string Id, string? Nickname)[] sources)
        {
            QuotaNames.Resolve([.. sources.Select(s => new QuotaEntry(new() { Id = s.Id, Provider = "codex", Nickname = s.Nickname }, new()))], numbers, out var names);
            return string.Join("、", sources.Select(s => names[s.Id]));
        }
        Eq("只有一个", Names(("a", null)), "Codex");
        Eq("两个", Names(("a", null), ("b", null)), "Codex 1、Codex 2");
        Eq("别的来源起名“Codex 1”", Names(("a", null), ("b", null), ("c", "Codex 1")), "Codex 3、Codex 2、Codex 1");
        Eq("又改成“Codex 2”", Names(("a", null), ("b", null), ("c", "Codex 2")), "Codex 3、Codex 4、Codex 2");
        Eq("改成别的，不换回来", Names(("a", null), ("b", null), ("c", "Work")), "Codex 3、Codex 4、Work");
        Eq("删掉一个，编号不给别人", Names(("b", null), ("d", null)), "Codex 4、Codex 5");
        // 存到文件再读回来，还是那几个。
        numbers = JsonSerializer.Deserialize<QuotaNumbers>(JsonSerializer.Serialize(numbers))!;
        Eq("重启以后", Names(("b", null), ("d", null)), "Codex 4、Codex 5");
        Assert.False(QuotaNames.Resolve([], numbers, out _));
    }

    [Fact] public void SourcesOnOtherComputersSayWhichOne()
    {
        var cards = Merge([Local("1", 30, 1, null)], [Desk(near, "Office", Part("r", 20, 1, null) with { Account = "y" }), Desk(far, "Home", Part("r", 20, 1, null) with { Account = "z", Title = "工作" })]);
        QuotaNames.Resolve(cards, new(), out var names);
        Eq("加电脑名", cards.Select(c => names[c.Id]), new[] { "Claude", "Claude · Office", "工作" });
    }
}

/// 固定项和编号存在设置里，重启后照旧。数据都在临时目录，来源是假的，不读凭据、不联网。
public sealed class QuotaPinStorageTests : ChineseTests
{
    readonly string data = Temp();

    [Fact] public void PinsAndNamesSurviveARestart()
    {
        QuotaSource Glm(string id) => new() { Id = id, Provider = "glm", ConsentedAt = now };
        QuotaState Read(double left) => new() { Snapshot = new(null, DateTimeOffset.Now) { Windows = [new("weekly", Msg.Of("window.weekly"), 100 - left, DateTimeOffset.Now.AddDays(1), 604_800)] } };
        void Settings(params QuotaSource[] quotas) => File.WriteAllText(Path.Combine(data, "settings.json"), JsonSerializer.Serialize(new Settings { Quotas = [.. quotas], Language = "zh-CN" }));
        Settings(Glm("a"), Glm("b"));
        File.WriteAllText(Path.Combine(data, "quota-cache.json"), JsonSerializer.Serialize(new Dictionary<string, QuotaState> { ["a"] = Read(10), ["b"] = Read(60) }));
        using (var state = new AppState(data))
        {
            Eq("自动：最紧的在前", state.Slots.All.Select(s => s.Title), new[] { "GLM 1", "GLM 2" });
            var b = state.PinChoices.Single(e => e.Id == "b");
            state.TogglePin(b, b.State.Snapshot!.Windows[0]);
            Eq("固定的在前，不另占一格", state.Slots.All.Select(s => s.Title), new[] { "GLM 2", "GLM 1" });
            state.MoveQuota(1, 0);
            Eq("拖动排序不改编号", state.Entries.Select(e => e.Title), new[] { "GLM 2", "GLM 1" });
        }
        using (var state = new AppState(data))
        {
            Eq("重启以后", (state.Slots.Pinned, state.Slots.All.First().Title, state.Slots.All.First().Remaining), (1, "GLM 2", 60.0));
            // 位置只有一个：固定的占着，现在的最紧的也不能挤掉它。
            Eq("一格", state.Slots.Shown(1).Single().Title, "GLM 2");
        }
        var saved = JsonSerializer.Deserialize<Settings>(File.ReadAllText(Path.Combine(data, "settings.json")))!;
        saved.Quotas.RemoveAll(q => q.Id == "b");
        File.WriteAllText(Path.Combine(data, "settings.json"), JsonSerializer.Serialize(saved));
        using (var state = new AppState(data))
        {
            var slot = state.Slots.All.First();
            Eq("来源没了：位置和名字还在", (slot.Problem, slot.Title), (PinProblem.Removed, "GLM 2"));
            state.Unpin(slot.Pin!);
            Eq("取消以后恢复自动", state.Slots.All.Select(s => s.Entry!.Id), new[] { "a" });
        }
    }
}
