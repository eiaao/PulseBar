namespace PulseBar;

/// 某台机器上的一个来源。`Ref` 是协议里的来源编号，不是本机的来源 ID。
public readonly record struct SyncMember(string Device, string Ref) : IComparable<SyncMember>
{
    public int CompareTo(SyncMember other) => string.CompareOrdinal(Device, other.Device) is not 0 and var order ? order : string.CompareOrdinal(Ref, other.Ref);
}

/// 几台机器的用量合并，见协议第七节“用量”。
public static class UsageMerge
{
    /// `Kind`：自动发现的来源是哪种工具；用户自己添加的目录为空，各算各的。
    public readonly record struct Item(SyncMember Member, string? Kind, SyncUsageRow Row);

    /// 只看哪些来源，两项都为空是全部。要先定范围再去重：被拷贝的日志归了另一台，也不能从这一台里消失。
    public sealed record Scope(string? Device = null, IReadOnlySet<SyncMember>? Members = null)
    {
        public static readonly Scope All = new();
        public bool Contains(SyncMember member) => (Device is null || member.Device == Device) && Members?.Contains(member) != false;
    }

    /// 同一种工具的同一个请求只留一份：token 最多的，相同时取排在前面的来源。
    /// `items` 里每个来源的请求 ID 已经不重复，并且已经按范围筛过。
    public static List<Item> Deduplicated(IReadOnlyList<Item> items)
    {
        // 只有一个来源的工具不会重复，不用逐条比较。
        Dictionary<string, SyncMember> first = [];
        HashSet<string> shared = [];
        foreach (var item in items)
            if (item.Kind is { } kind && !first.TryAdd(kind, item.Member) && first[kind] != item.Member) shared.Add(kind);
        if (shared.Count == 0) return [.. items];

        List<Item> kept = new(items.Count);
        Dictionary<(string, string), int> index = [];
        foreach (var item in items)
        {
            if (item.Kind is not { } kind || !shared.Contains(kind) || index.TryAdd((kind, item.Row.Id), kept.Count)) { kept.Add(item); continue; }
            var at = index[(kind, item.Row.Id)];
            var (tokens, old) = (item.Row.Tokens, kept[at]);
            if (tokens > old.Row.Tokens || tokens == old.Row.Tokens && item.Member.CompareTo(old.Member) < 0) kept[at] = item;
        }
        return kept;
    }
}

/// 同一账号的几个额度来源合成一张卡，见协议第七节“账号”。
public static class AccountMerge
{
    /// `At` 是收到额度的时刻，还没有结果时为空；`ResetsAt` 是上次成功读到重置卡的时刻；`Links` 是关联的用量来源编号。
    public sealed record Source(SyncMember Member, string Provider, string? Account, long? At, long? ResetsAt, string? Title, IReadOnlyList<string> Links);

    /// `Members` 里本机的在前；`Result` 是额度用哪个来源的结果，`Resets` 是重置卡用哪个的，都没有时为空。
    public sealed record Card(List<SyncMember> Members, SyncMember? Result, SyncMember? Resets, string? Title, HashSet<SyncMember> Links);

    /// `overrides`：用户手动合并或拆开的来源，值相同的归一张卡；只存在本机。
    public static List<Card> Cards(IEnumerable<Source> sources, string local, IReadOnlyDictionary<SyncMember, string>? overrides = null) =>
        [.. sources.GroupBy(s => overrides?.GetValueOrDefault(s.Member) ?? Key(s)).Select(group =>
        {
            var ordered = group.OrderBy(s => s.Member.Device != local).ThenBy(s => s.Member).ToList();
            // 同时取得的，取排在前面的。
            Source? Newest(Func<Source, long?> time) => ordered.Where(s => time(s) is not null).MaxBy(s => time(s));
            var result = Newest(s => s.At);
            return new Card([.. ordered.Select(s => s.Member)], result?.Member, Newest(s => s.ResetsAt)?.Member,
                ordered.FirstOrDefault(s => s.Member.Device == local && s.Title is not null)?.Title ?? (result ?? ordered[0]).Title,
                [.. group.SelectMany(s => s.Links.Select(link => new SyncMember(s.Member.Device, link)))]);
        }).OrderBy(c => c.Members[0])];

    /// 自动归卡用的键；认不出账号的各自一张。
    public static string Key(Source s) => s.Account is { } account ? $"{s.Provider} {account}" : $"{s.Member.Device} {s.Member.Ref}";
}
