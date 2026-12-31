namespace PulseBar;

/// 一张卡来自哪几台机器。没有打开同步时，卡上没有它。
/// `Members`、`Devices` 里本机的在前。`ResultDevice`：额度用的是哪台的结果，用本机的或还没有结果时为空。
/// `LocalProblem`：本机读取失败，显示的是别的机器的结果。`Problems`：另外还有哪些来源失败了，只用来说明，不影响结果算不算数。
/// `Accounts`：每个来源的编号和它自己登录的账号，固定的窗口按它认，不随给出结果的来源变。
/// `Links`：关联的用量来源；`Chosen` 是其中用户明确选过的。`Key`：归卡用的键，手动合并时让另一张卡归到这里。
public sealed record MergedQuota(List<SyncMember> Members, List<MergedQuota.Device> Devices, MergedQuota.Device? ResultDevice, Msg? LocalProblem, List<MergedQuota.Problem> Problems,
    Dictionary<string, string?> Accounts, HashSet<SyncMember> Links, HashSet<SyncMember> Chosen, string Key)
{
    /// `Where`：在哪台电脑上。
    public sealed record Problem(string Where, Msg Reason);

    /// 卡上的错误是本机哪个来源的，“去处理”就打开它；是别的机器的，或者没有错误时为空。
    public string? ErrorSource { get; init; }
    /// 卡上的错误是哪台别的电脑的。
    public Device? ErrorDevice { get; init; }

    /// 远端结果同账号的本机成功读数。只供授权导出，面板和同步仍用原来的结果。
    internal ProviderSnapshot? LocalReading { get; init; }

    /// `IsRecent`：在线，或者上次同步还不到 30 分钟。
    public sealed record Device(string Id, string Title, string Os, bool IsLocal, bool IsRecent);

    /// 显示的结果来自一台早已离线的机器。
    public bool IsStale => ResultDevice?.IsRecent == false;
    public bool IsRemote => !Devices.Any(d => d.IsLocal);
    public string DeviceNames => string.Join(" · ", Devices.Select(d => d.Title));
    /// 悬停时写的：全部机器名；几台里显示的是离线那台的结果时，另起一行说明是哪台。
    public string OriginTip => Devices.Count > 1 && IsStale ? $"{DeviceNames}\n{ResultDevice!.Title} · {I18n.t("devices.offline")}" : DeviceNames;
    /// 历史要不要和别的机器合并。
    public bool NeedsMerge => IsRemote || Members.Count > 1;
}

/// 把几台机器的额度来源合成界面上的卡片。`overrides`：用户手动合并或拆开的，来源 → 归卡用的键。
public sealed class QuotaMerger(string me, string localName, IReadOnlyList<SyncDevice> devices, IReadOnlyDictionary<string, SyncLink> links, IReadOnlyDictionary<SyncMember, string> overrides, DateTimeOffset now)
{
    /// `locals`：本机的来源；`usageLinks`：它们关联的本机用量来源，都用本机的 ID。
    public List<QuotaEntry> Entries(IReadOnlyList<QuotaEntry> locals, IReadOnlyDictionary<string, List<string>> usageLinks)
    {
        List<AccountMerge.Source> sources = [];
        Dictionary<SyncMember, QuotaEntry> mine = [];
        Dictionary<SyncMember, SyncState.QuotaPart> theirs = [];
        foreach (var e in locals)
        {
            SyncMember member = new(me, SyncId.Source(me, e.Id));
            var s = e.State.Snapshot;
            mine[member] = e;
            sources.Add(new(member, e.Source.Provider, s?.AccountKey, s?.FetchedAt.Ms(), s?.ResetsReadAt.Ms(), string.IsNullOrEmpty(e.Source.Nickname) ? null : e.Source.Nickname,
                [.. (usageLinks.GetValueOrDefault(e.Id) ?? []).Select(id => SyncId.Source(me, id))], e.Source.UsageSources is not null));
        }
        foreach (var d in devices)
            foreach (var s in d.State?.Sources.Where(s => ProviderInfo.All.Any(p => p.Id == s.Provider)) ?? [])
            {
                SyncMember member = new(d.Id, s.Ref);
                theirs[member] = s;
                sources.Add(new(member, s.Provider, s.Account, s.Snapshot?.At, s.Snapshot?.ResetsAt, s.Title, s.Links, s.LinksChosen == true));
            }
        var keys = sources.ToDictionary(s => s.Member, s => overrides.GetValueOrDefault(s.Member) ?? AccountMerge.Key(s));
        var order = locals.Select((e, i) => (e.Id, i)).ToDictionary(x => x.Id, x => x.i);
        // 本机的保持原来的次序，别的机器独有的排在后面。
        return [.. AccountMerge.Cards(sources, me, overrides).Select(c => Entry(c, keys[c.Members[0]], mine, theirs)).OrderBy(e => order.GetValueOrDefault(e.Id, int.MaxValue))];
    }

    QuotaEntry Entry(AccountMerge.Card card, string key, Dictionary<SyncMember, QuotaEntry> mine, Dictionary<SyncMember, SyncState.QuotaPart> theirs)
    {
        ProviderSnapshot? Snapshot(SyncMember? of) => of is not { } m ? null : mine.TryGetValue(m, out var e) ? e.State.Snapshot : theirs[m].Snapshot?.Local;
        // 对方的错误只传来种类。
        static Msg? Failure(SyncFailure? kind) => kind is { } k ? Msg.Of("sync.failure." + k.ToString().ToLowerInvariant()) : null;
        (Msg? Reason, SyncFailure? Kind) Error(SyncMember m) => mine.TryGetValue(m, out var e) ? (e.State.Error, e.State.Failure) : (Failure(theirs[m].Error), theirs[m].Error);
        var locals = card.Members.Select(m => mine.GetValueOrDefault(m)).OfType<QuotaEntry>().ToList();
        var local = locals.FirstOrDefault();
        var result = card.Result is { } r && r.Device != me ? Device(r.Device) : null;

        var merged = Snapshot(card.Result);
        if (merged is not null) merged = merged with { Resets = (Snapshot(card.Resets) ?? merged).Resets, Account = local?.State.Snapshot?.Account };
        // 先定下用谁的结果，值、读取时间、错误和原因都取它的，再判断算不算数。都还没有结果时，写第一个失败的原因。
        var from = card.Result ?? card.Members.Select(m => (SyncMember?)m).FirstOrDefault(m => Error(m!.Value).Reason is not null);
        var (error, kind) = from is { } f ? Error(f) : default;
        // 其余失败了的。结果来自别处时，本机的失败单独说：那句话里带着显示的是哪台的结果。
        var failed = card.Members.Where(m => m != from && Error(m).Reason is not null).ToList();
        var problem = result is null ? null : failed.Where(m => m.Device == me).Select(m => Error(m).Reason).FirstOrDefault();
        List<MergedQuota.Problem> problems = [.. failed.Where(m => result is null || m.Device != me).Select(m => new MergedQuota.Problem(Device(m.Device).Title, Error(m).Reason!))];
        // 限流和刷新的状态是本机的：刷新按钮只管本机的来源。
        QuotaState state = new() { Snapshot = merged, Error = error, Failure = kind, LastAttempt = local?.State.LastAttempt, RetryAt = locals.All(e => e.State.RetryAt is not null) ? locals.Min(e => e.State.RetryAt) : null, Fetching = locals.Any(e => e.State.Fetching), RecordError = local?.State.RecordError };
        var accounts = card.Members.ToDictionary(m => mine.TryGetValue(m, out var e) ? e.Id : $"{m.Device}/{m.Ref}", m => mine.TryGetValue(m, out var e) ? e.State.Snapshot?.AccountKey : theirs[m].Account);
        // 同一张卡也可能是手动归组的。逐项核对账号，不能默认用第一条本机来源。
        ProviderSnapshot? localReading = null;
        if (card.Result is { } winner && theirs.TryGetValue(winner, out var peer) &&
            peer.Provider is "codex" or "deepseek" && peer.Provider == local?.Source.Provider && !string.IsNullOrEmpty(peer.Account))
            localReading = locals.Where(e => e.Source.Provider == peer.Provider && e.State.Error == null)
                .Select(e => e.State.Snapshot).OfType<ProviderSnapshot>().Where(s => s.AccountKey == peer.Account)
                .MaxBy(s => s.FetchedAt);

        MergedQuota origin = new(card.Members, [.. card.Members.Select(m => m.Device).Distinct().Select(Device)], result, problem, problems, accounts, card.Links, card.Chosen, key)
        {
            LocalReading = localReading,
            ErrorSource = from is { } x && mine.TryGetValue(x, out var failing) && error is not null ? failing.Id : null,
            ErrorDevice = from is { } y && y.Device != me && error is not null ? Device(y.Device) : null,
        };
        if (local is not null) return new(local.Source with { Nickname = card.Title }, state) { Merged = origin };
        var remote = theirs[card.Members[0]];
        // 编号由设备和来源得出，每次都一样，正在看的卡不会跳。
        return new(new() { Id = $"{card.Members[0].Device}/{remote.Ref}", Provider = remote.Provider, Nickname = card.Title, Region = remote.Site.Length == 0 ? null : remote.Site }, state) { Merged = origin };
    }

    MergedQuota.Device Device(string id) => devices.FirstOrDefault(d => d.Id == id) is not { } d ? new(me, localName, "windows", true, true)
        : new(id, d.Title, d.Os, false, links.GetValueOrDefault(id).State == SyncLinkState.Online && links.ContainsKey(id) || now - d.SyncedAt < TimeSpan.FromMinutes(30));
}
