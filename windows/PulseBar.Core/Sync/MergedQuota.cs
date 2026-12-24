namespace PulseBar;

/// 一张卡来自哪几台机器。没有打开同步时，卡上没有它。
/// `Members`、`Devices` 里本机的在前。`ResultDevice`：额度用的是哪台的结果，用本机的或还没有结果时为空。
/// `LocalProblem`：本机读取失败，显示的是别的机器的结果。`Expired`：过了重置时间的窗口，旧的百分比已经不对，等对方更新；历史仍要按它们显示。
/// `Key`：归卡用的键，手动合并时让另一张卡归到这里。
public sealed record MergedQuota(List<SyncMember> Members, List<MergedQuota.Device> Devices, MergedQuota.Device? ResultDevice, Msg? LocalProblem, List<QuotaWindow> Expired, HashSet<SyncMember> Links, string Key)
{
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
                [.. (usageLinks.GetValueOrDefault(e.Id) ?? []).Select(id => SyncId.Source(me, id))]));
        }
        foreach (var d in devices)
            foreach (var s in d.State?.Sources.Where(s => ProviderInfo.All.Any(p => p.Id == s.Provider)) ?? [])
            {
                SyncMember member = new(d.Id, s.Ref);
                theirs[member] = s;
                sources.Add(new(member, s.Provider, s.Account, s.Snapshot?.At, s.Snapshot?.ResetsAt, s.Title, s.Links));
            }
        var keys = sources.ToDictionary(s => s.Member, s => overrides.GetValueOrDefault(s.Member) ?? AccountMerge.Key(s));
        var order = locals.Select((e, i) => (e.Id, i)).ToDictionary(x => x.Id, x => x.i);
        // 本机的保持原来的次序，别的机器独有的排在后面。
        return [.. AccountMerge.Cards(sources, me, overrides).Select(c => Entry(c, keys[c.Members[0]], mine, theirs)).OrderBy(e => order.GetValueOrDefault(e.Id, int.MaxValue))];
    }

    QuotaEntry Entry(AccountMerge.Card card, string key, Dictionary<SyncMember, QuotaEntry> mine, Dictionary<SyncMember, SyncState.QuotaPart> theirs)
    {
        ProviderSnapshot? Snapshot(SyncMember? of) => of is not { } m ? null : mine.TryGetValue(m, out var e) ? e.State.Snapshot : theirs[m].Snapshot?.Local;
        var local = card.Members.Select(m => mine.GetValueOrDefault(m)).FirstOrDefault(e => e is not null);
        var result = card.Result is { } r && r.Device != me ? Device(r.Device) : null;

        var merged = Snapshot(card.Result);
        if (merged is not null) merged = merged with { Resets = (Snapshot(card.Resets) ?? merged).Resets, Account = local?.State.Snapshot?.Account };
        List<QuotaWindow> expired = [];
        if (result is not null && merged is not null)
        {
            expired = [.. merged.Windows.Where(w => w.ResetsAt <= now)];
            merged = merged with { Windows = [.. merged.Windows.Except(expired)] };
        }
        var problem = result is null ? null : local?.State.Error;
        var error = local is null ? card.Members.Select(m => theirs[m].Error).FirstOrDefault(e => e is not null) is { } failure ? Msg.Of("sync.failure." + failure.ToString().ToLowerInvariant()) : null
            : problem is null ? local.State.Error : null;
        QuotaState state = new() { Snapshot = merged, Error = error, Failure = local?.State.Failure, LastAttempt = local?.State.LastAttempt, RetryAt = local?.State.RetryAt, Fetching = local?.State.Fetching == true, RecordError = local?.State.RecordError };
        MergedQuota origin = new(card.Members, [.. card.Members.Select(m => m.Device).Distinct().Select(Device)], result, problem, expired, card.Links, key);
        if (local is not null) return new(local.Source with { Nickname = card.Title }, state) { Merged = origin };
        var remote = theirs[card.Members[0]];
        // 编号由设备和来源得出，每次都一样，正在看的卡不会跳。
        return new(new() { Id = $"{card.Members[0].Device}/{remote.Ref}", Provider = remote.Provider, Nickname = card.Title, Region = remote.Site.Length == 0 ? null : remote.Site }, state) { Merged = origin };
    }

    MergedQuota.Device Device(string id) => devices.FirstOrDefault(d => d.Id == id) is not { } d ? new(me, localName, "windows", true, true)
        : new(id, d.Title, d.Os, false, links.GetValueOrDefault(id).State == SyncLinkState.Online && links.ContainsKey(id) || now - d.SyncedAt < TimeSpan.FromMinutes(30));
}
