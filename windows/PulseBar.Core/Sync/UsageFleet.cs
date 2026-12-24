namespace PulseBar;

/// 参加统计的用量来源：本机的，加上别的机器同步来的。只含打开的。
public sealed class UsageFleet
{
    /// `Display`：界面上归到哪一行，几台机器的同一种内置来源归到一行；`Kind`：自动发现的来源是哪种工具，跨机器去重用，
    /// 用户自己添加的目录为空；`AsOf`：统计完整到什么时候。
    public sealed record Source(UsageSource Display, string? Kind, DateTimeOffset? AsOf);

    public string Me { get; }
    /// 打开同步后，不合规的请求在本机也不算，这样每台的合计相同。
    public bool IsSyncing { get; init; }
    public Dictionary<SyncMember, Source> Sources { get; } = [];
    /// 本机的来源 ID → 编号。
    public Dictionary<string, SyncMember> Locals { get; } = [];

    static string Name(LogKind kind) => kind.ToString().ToLowerInvariant();

    public UsageFleet(string me, IEnumerable<UsageSource> local, IReadOnlyDictionary<string, DateTimeOffset>? asOf = null)
    {
        Me = me;
        foreach (var s in local)
        {
            var member = Locals[s.Id] = new(me, SyncId.Source(me, s.Id));
            Sources[member] = new(s, s.Custom ? null : Name(s.Kind), asOf?.TryGetValue(s.Id, out var at) == true ? at : null);
        }
    }

    public void Add(SyncDevice device, IReadOnlyList<UsageSource> builtIn)
    {
        foreach (var u in device.State?.Usage.Where(u => u.Enabled) ?? [])
        {
            // 对方版本较新时，可能有这一版不认识的工具。
            LogKind? kind = Enum.GetValues<LogKind>().Where(k => Name(k) == u.Kind).Select(k => (LogKind?)k).FirstOrDefault();
            var display = u.BuiltIn ? builtIn.FirstOrDefault(s => s.Kind == kind) : null;
            Sources[new(device.Id, u.Ref)] = new(display ?? new($"{device.Id}/{u.Ref}", kind ?? LogKind.Claude, $"{u.Name} · {device.Title}", u.Brand, "", Custom: true),
                u.BuiltIn ? u.Kind : null, u.AsOf is { } at ? DateTimeOffset.FromUnixTimeMilliseconds(at) : null);
        }
    }

    public IEnumerable<string> Devices => Sources.Keys.Select(m => m.Device).Distinct();
    public bool HasRemote(UsageMerge.Scope scope) => Sources.Keys.Any(m => m.Device != Me && scope.Contains(m));
}

/// 合计本机和别的机器的用量。每次用完就关库，扫描和同步时照样能读。
public sealed class UsageReader(string usagePath, string devicesPath)
{
    public readonly record struct Span(long From, long To, Func<string?, bool> Includes);

    public UsageSummary Summary(UsageFleet fleet, UsageMerge.Scope scope, DateTimeOffset? scannedAt) =>
        UsageSummary.Load(scannedAt, (since, body) => ForEach(fleet, scope, since, long.MaxValue, (member, e) => body(fleet.Sources[member].Display, e)));

    /// 各时间段的合计，顺序和 `spans` 一致；各段可以重叠，起止是 UTC 毫秒。
    public UsageTotals[] Totals(IReadOnlyList<Span> spans, UsageFleet fleet, UsageMerge.Scope scope)
    {
        var result = new UsageTotals[spans.Count];
        if (spans.Count == 0) return result;
        ForEach(fleet, scope, spans.Min(s => s.From), spans.Max(s => s.To), (_, e) =>
        {
            UsageTotals? totals = null;
            for (var i = 0; i < spans.Count; i++)
                if (e.Ts >= spans[i].From && e.Ts < spans[i].To && spans[i].Includes(e.Model)) result[i] += totals ??= UsagePricing.Totals(e);
        });
        return result;
    }

    /// 各台机器的 token 数，按去重后留下的那一份归属。
    public Dictionary<string, long> Shares(UsageFleet fleet, UsageMerge.Scope scope, long since, Func<string?, bool> includes)
    {
        Dictionary<string, long> result = [];
        ForEach(fleet, scope, since, long.MaxValue, (member, e) => { if (includes(e.Model)) result[member.Device] = result.GetValueOrDefault(member.Device) + e.Tokens; });
        return result;
    }

    /// 内容超出协议限制、没有同步的请求数。
    public int Unsyncable()
    {
        var count = 0;
        using var store = new UsageStore(usagePath);
        store.ForEachEvent(0, (_, e) => { if (!Row("", e).IsValid) count++; }, ids: true);
        return count;
    }

    /// 先定范围，再去重，最后按时间筛。
    void ForEach(UsageFleet fleet, UsageMerge.Scope scope, long since, long until, Action<SyncMember, UsageEvent> body)
    {
        using var store = new UsageStore(usagePath);
        if (!fleet.IsSyncing)
        {
            store.ForEachEvent(since, (id, e) => { if (fleet.Locals.TryGetValue(id, out var member) && scope.Contains(member)) body(member, e); }, until);
            return;
        }
        // 同一请求在两份日志或两台上记的时间可能差一点，多读前后一天再去重，免得边界上的只看到一份。
        const long day = 86_400_000;
        var (from, to) = (Math.Max(0, since - day), until > long.MaxValue - day ? long.MaxValue : until + day);
        List<UsageMerge.Item> items = [];
        store.ForEachEvent(from, (id, e) =>
        {
            if (fleet.Locals.TryGetValue(id, out var member) && scope.Contains(member) && Row(member.Ref, e) is { IsValid: true } row) items.Add(new(member, fleet.Sources[member].Kind, row));
        }, to, ids: true);
        if (fleet.HasRemote(scope))
        {
            using var devices = new DeviceStore(devicesPath);
            devices.ForEachUsage(from, to, (device, row) =>
            {
                SyncMember member = new(device, row.Source);
                if (fleet.Sources.TryGetValue(member, out var source) && scope.Contains(member)) items.Add(new(member, source.Kind, row));
            });
        }
        foreach (var (member, _, r) in UsageMerge.Deduplicated(items))
            if (r.Ts >= since && r.Ts < until) body(member, new(r.Id, r.Ts, "", null, r.Model, null, r.Input, r.Output, null, r.CacheRead, r.CacheWrite5m, r.CacheWrite1h));
    }

    static SyncUsageRow Row(string source, UsageEvent e) => new(source, e.Id, e.Ts, e.Model, e.Input, e.Output, e.CacheRead, e.CacheWrite5m, e.CacheWrite1h);
}
