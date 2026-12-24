using System.IO;
using System.Runtime;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Windows.Threading;

namespace PulseBar;

/// 重启后先显示上次的额度。`Error` 是最近一次失败的原因，成功后清掉。
sealed class QuotaState
{
    public ProviderSnapshot? Snapshot { get; set; }
    public Msg? Error { get; set; }
    /// 错误的种类，同步给别的机器用；原文里有目录名，不外传。
    public SyncFailure? Failure { get; set; }
    public DateTimeOffset? LastAttempt { get; set; }
    public DateTimeOffset? RetryAt { get; set; }
    [JsonIgnore] public bool Fetching { get; set; }
    /// 这次刷新没能写进历史记录的原因。
    [JsonIgnore] public Msg? RecordError { get; set; }
}

sealed record QuotaEntry(QuotaSource Source, QuotaState State);

enum Appearance { Dark, Light, System }

/// 存在 settings.json。
sealed class Settings
{
    public sealed record WslHome(string Distro, string User);
    /// 用户添加的额度来源，按添加顺序。API key 不在这里，在凭据管理器里。
    public List<QuotaSource> Quotas { get; set; } = [];
    /// 早期版本只存来源的名字；读到后换成 `Quotas`。
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] public List<string>? QuotaSources { get; set; }
    public List<UsageSource> CustomUsage { get; set; } = [];
    public List<string> DisabledUsage { get; set; } = [];
    public List<WslHome> WslHomes { get; set; } = [];
    public DockPlace Dock { get; set; } = new();
    public Appearance Appearance { get; set; } = Appearance.System;
    public PanelSize PanelSize { get; set; } = PanelSize.Normal;
    public StripSettings Strip { get; set; } = new();
    public int RefreshMinutes { get; set; } = 2;
    /// 为空表示跟随系统。
    public string? Language { get; set; }
    /// 为空表示不用快捷键。
    public HotKey? HotKey { get; set; } = HotKey.Standard;
    public SyncSettings Sync { get; set; } = new();
}

/// 所有状态都在界面线程上读写；扫描、请求和读历史在后台跑。
sealed class AppState : ISyncHost
{
    public const int MinMinutes = 1, MaxMinutes = 15;
    public static string DefaultDirectory { get; } = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "PulseBar");
    readonly string directory;
    readonly Settings settings;
    readonly Dictionary<string, QuotaState> states;
    readonly DispatcherTimer timer = new() { Interval = TimeSpan.FromSeconds(30) };
    /// 历史库同一时间只有一处在用。
    readonly SemaphoreSlim historyGate = new(1);
    readonly List<string> usageDeletions = [];
    /// `usageAt` 是上一轮成功的扫描从何时开始：那之前的请求都已入库。`usageTriedAt` 是上一轮开始的时刻，不管成不成功。
    DateTimeOffset? usageAt, usageTriedAt;
    /// 每个用量来源统计完整到什么时候：列出了它的目录才更新，读不了时保留原值。
    readonly Dictionary<string, DateTimeOffset> usageAsOf;
    bool scanning, scanAgain, rereadAll;
    int historyRevision, usageRevision;

    public event Action? Changed;
    public void Redraw() => Changed?.Invoke();
    public UsageSummary Usage { get; private set; } = UsageSummary.Empty;
    public (int Done, int Total)? Scan { get; private set; }
    public Dictionary<string, Msg> Unreadable { get; private set; } = [];
    public Dictionary<string, SourceStatus> UsageStatus { get; private set; } = [];
    public Msg? Error { get; set; }
    public DateTimeOffset? LastUpdated { get; private set; }
    public bool Demo { get; init; }
    public bool Refreshing => states.Values.Any(s => s.Fetching);

    public AppState(string directory)
    {
        this.directory = directory;
        settings = Load();
        settings.Strip = settings.Strip.Checked();
        settings.RefreshMinutes = Math.Clamp(settings.RefreshMinutes, MinMinutes, MaxMinutes);
        settings.Quotas.RemoveAll(q => ProviderInfo.All.All(p => p.Id != q.Provider));
        states = LoadCache<QuotaState>(CachePath);
        usageAsOf = LoadCache<DateTimeOffset>(AsOfPath);
        I18n.Use(settings.Language);
        Carousel = new(this);
        Sync = new(SyncId.ThisDevice(), settings.Sync, new CredentialSyncCode(directory == DefaultDirectory ? "sync-code" : "sync-code-" + SyncId.Hash(directory)[..8]), UsagePath, Path.Combine(directory, "devices.sqlite"), this, typeof(AppState).Assembly.GetName().Version!.ToString(3));
        Sync.Changed += () => dispatcher.InvokeAsync(() => Changed?.Invoke());
        timer.Tick += (_, _) => { RefreshQuotas(false); if (Age(usageTriedAt) >= TimeSpan.FromMinutes(RefreshMinutes)) _ = RefreshUsage(); };
    }

    // MARK: 存取

    string SettingsPath => Path.Combine(directory, "settings.json");
    string CachePath => Path.Combine(directory, "quota-cache.json");
    string HistoryPath => Path.Combine(directory, "quota-history.sqlite");
    string UsagePath => Path.Combine(directory, "usage.sqlite");
    string AsOfPath => Path.Combine(directory, "usage-as-of.json");
    static readonly JsonSerializerOptions indented = new() { WriteIndented = true };

    Settings Load()
    {
        if (!File.Exists(SettingsPath)) return new();
        Settings loaded;
        try { loaded = JsonSerializer.Deserialize<Settings>(File.ReadAllBytes(SettingsPath))!; }
        catch (JsonException)
        {
            // 读不出来时先改名保留，避免下次保存把它覆盖掉。
            File.Move(SettingsPath, SettingsPath + $".broken-{DateTimeOffset.Now.ToUnixTimeSeconds()}");
            return new();
        }
        if (loaded.QuotaSources is { } old)
        {
            // “claude@发行版/用户” 是 WSL 里的登录。编号照旧。
            loaded.Quotas.AddRange(old.Select(id => new QuotaSource
            {
                Id = id, Provider = id.Split('@')[0], ConsentedAt = File.GetLastWriteTime(SettingsPath),
                Root = id.Split('@') is [var kind, var home] && home.Split('/') is [var distro, var user] ? $@"\\wsl.localhost\{distro}\home\{user}\.{kind}" : null,
            }));
            loaded.QuotaSources = null;
        }
        return loaded;
    }

    /// 缓存是自己写的，读不出来就当没有，下次刷新会重写。
    static Dictionary<string, T> LoadCache<T>(string path)
    {
        try { return File.Exists(path) ? JsonSerializer.Deserialize<Dictionary<string, T>>(File.ReadAllBytes(path)) ?? [] : []; }
        catch (JsonException) { return []; }
    }

    void Write<T>(string path, T value)
    {
        if (Demo) return;
        Directory.CreateDirectory(directory);
        File.WriteAllBytes(path + ".tmp", JsonSerializer.SerializeToUtf8Bytes(value, indented));
        File.Move(path + ".tmp", path, overwrite: true);
    }

    void Save() => Write(SettingsPath, settings);
    void SaveCache() => Write(CachePath, states.Where(s => settings.Quotas.Any(q => q.Id == s.Key)).ToDictionary());

    // MARK: 设置

    /// 贴在哪条边或悬浮在哪里，下次启动照旧。
    public DockPlace Dock { get => settings.Dock; set { settings.Dock = value; Save(); } }

    /// 默认深色，和 macOS 版截图一致，不跟系统走。
    public Appearance Appearance { get => settings.Appearance; set { settings.Appearance = value; Save(); Changed?.Invoke(); } }

    public PanelSize PanelSize { get => settings.PanelSize; set { settings.PanelSize = value; Save(); SizeChanged?.Invoke(); } }
    public event Action? SizeChanged;

    /// 额度和本机用量多久刷新一次；额度来源可以单独设。
    public int RefreshMinutes { get => settings.RefreshMinutes; set { settings.RefreshMinutes = Math.Clamp(value, MinMinutes, MaxMinutes); Save(); Changed?.Invoke(); } }
    public int MinutesOf(QuotaSource s) => s.RefreshMinutes ?? RefreshMinutes;

    public string? Language { get => settings.Language; set { settings.Language = value; Save(); I18n.Use(value); Changed?.Invoke(); } }

    /// 注册成功后才由 `HotKeyCenter` 存进来。
    public HotKey? HotKey { get => settings.HotKey; set { settings.HotKey = value; Save(); } }

    /// 贴边信息条显示什么。改完调 `SaveStrip`。
    public StripSettings Strip => settings.Strip;
    public StripCarousel Carousel { get; }
    public void SaveStrip() { Save(); Changed?.Invoke(); }

    static TimeSpan Age(DateTimeOffset? at) => at is { } t ? DateTimeOffset.Now - t : TimeSpan.MaxValue;

    public void Start() { timer.Start(); Refresh(false); _ = Resume(); }

    async Task Resume() { await Sync.Resume(); await IdentifyAccounts(); }

    // MARK: 和别的电脑同步

    public SyncCenter Sync { get; }
    readonly Dispatcher dispatcher = Dispatcher.CurrentDispatcher;

    public async Task JoinSync(SyncCode code) { await Sync.Join(code); await IdentifyAccounts(); }

    /// 打开同步以前读到的快照没有账号标识，补上，不用等下一次刷新成功：登录过期的可能一直等不到。
    async Task IdentifyAccounts()
    {
        var unknown = settings.Quotas.Where(q => q.Provider == "claude" && State(q).Snapshot is { AccountKey: null }).ToList();
        if (!Sync.IsOn || unknown.Count == 0) return;
        var found = await Task.Run(() =>
        {
            var running = Wsl.Running(); // 没在运行的发行版不能碰，否则会把它启动
            return unknown.Where(q => q.Distro is null || running.Contains(q.Distro)).ToDictionary(q => q, q => ProviderInfo.LocalAccountKey(new(q, null, null, false, "", true)));
        });
        foreach (var (source, key) in found) if (State(source) is { Snapshot: { AccountKey: null } s } state) state.Snapshot = s with { AccountKey = key };
        SaveCache();
    }

    Task<SyncState> ISyncHost.State() => dispatcher.InvokeAsync(() =>
    {
        var usage = AllUsage();
        return SyncState.Build(Sync.Me, usageAt, Added.Select(e => new SyncState.Local(e.Source, e.State.Snapshot, e.State.Error is null ? null : e.State.Failure ?? SyncFailure.Other)), Links(usage), usage.Select(u => (u, IsOn(u))), usageAsOf);
    }).Task;
    Task<T> ISyncHost.History<T>(Func<QuotaHistory, T> body) => dispatcher.InvokeAsync(() => WithHistory(body)).Task.Unwrap();
    void ISyncHost.SaveSettings() => Save();

    /// 打开弹窗时：额度按间隔刷新，本机用量超过 8 秒没更新就重读。
    public void OnPopoverOpen() { if (Demo) return; Sync.PullNow(); RefreshQuotas(false); if (Age(usageTriedAt) >= TimeSpan.FromSeconds(8)) _ = RefreshUsage(); }

    public void Refresh(bool force) { if (Demo) return; RefreshQuotas(force); _ = RefreshUsage(); }

    // MARK: 用量来源

    static string Home => Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
    static string WslPath(Settings.WslHome h) => $@"\\wsl.localhost\{h.Distro}\home\{h.User}";

    public IEnumerable<UsageSource> BuiltInUsage()
    {
        yield return new("claude", LogKind.Claude, "Claude Code", "claude", ProviderInfo.DefaultRoot("claude"));
        yield return new("codex", LogKind.Codex, "Codex", "codex", ProviderInfo.DefaultRoot("codex"));
        yield return new("agy", LogKind.Agy, "Antigravity CLI", "antigravity", Path.Combine(Home, ".gemini", "antigravity-cli"));
        foreach (var h in settings.WslHomes)
        {
            yield return new($"claude@{h.Distro}/{h.User}", LogKind.Claude, "Claude Code · WSL", "claude", WslPath(h) + @"\.claude");
            yield return new($"codex@{h.Distro}/{h.User}", LogKind.Codex, "Codex · WSL", "codex", WslPath(h) + @"\.codex");
            yield return new($"agy@{h.Distro}/{h.User}", LogKind.Agy, "Antigravity CLI · WSL", "antigravity", WslPath(h) + @"\.gemini\antigravity-cli");
        }
    }

    public IReadOnlyList<UsageSource> CustomUsage => settings.CustomUsage;
    public List<UsageSource> AllUsage() => demoUsage ?? [.. BuiltInUsage(), .. settings.CustomUsage];
    public bool IsOn(UsageSource s) => !settings.DisabledUsage.Contains(s.Id);

    void UsageChanged() { Save(); Changed?.Invoke(); _ = RefreshUsage(); }

    public void Toggle(UsageSource s)
    {
        if (!settings.DisabledUsage.Remove(s.Id)) settings.DisabledUsage.Add(s.Id);
        UsageChanged();
    }

    /// 目录只在这里检查一次。自定义来源都是 Claude Code 格式。返回不能添加的原因。
    public Msg? AddUsage(string path, string name, string brand)
    {
        path = Environment.ExpandEnvironmentVariables(path.Trim().Trim('"'));
        if (path.StartsWith('~')) path = Home + path[1..];
        if (!Path.IsPathFullyQualified(path) || !Directory.Exists(Path.Combine(path, "projects"))) return Msg.Of("usageSources.noProjects");
        path = Path.TrimEndingDirectorySeparator(Path.GetFullPath(path));
        // 同一个目录的不同写法：大小写、链接。
        static string Real(string root)
        {
            var projects = new DirectoryInfo(Path.Combine(root, "projects"));
            try { return (projects.ResolveLinkTarget(true)?.FullName ?? (new DirectoryInfo(root).ResolveLinkTarget(true)?.FullName is { } r ? Path.Combine(r, "projects") : projects.FullName)).ToLowerInvariant(); }
            catch (IOException) { return projects.FullName.ToLowerInvariant(); }
        }
        var real = Real(path);
        if (AllUsage().FirstOrDefault(s => s.Kind == LogKind.Claude && Real(s.Root) == real) is { } same) return Msg.Of("usageSources.duplicate", ("source", same.Name));
        settings.CustomUsage.Add(new(Guid.NewGuid().ToString(), LogKind.Claude, Named(name, path), brand, path, Custom: true));
        UsageChanged();
        return null;
    }

    static string Named(string name, string path) => name.Trim() is { Length: > 0 } n ? n : Path.GetFileName(path);

    public void EditUsage(UsageSource s, string name, string brand)
    {
        var index = settings.CustomUsage.FindIndex(x => x.Id == s.Id);
        if (index < 0) return;
        settings.CustomUsage[index] = s with { Name = Named(name, s.Root), BrandId = brand };
        UsageChanged();
    }

    /// 连同统计一起删，不动原日志。删除和扫描排队，免得正在跑的一轮又写回来。
    public void RemoveUsage(UsageSource s)
    {
        settings.CustomUsage.RemoveAll(x => x.Id == s.Id);
        settings.DisabledUsage.Remove(s.Id);
        usageDeletions.Add(s.Id);
        UsageChanged();
    }

    // MARK: 额度来源

    /// 本机能找到的 Claude 或 Codex 目录，给编辑框选。只列位置，不读内容。
    public List<string> Roots(string provider) => [.. BuiltInUsage().Where(u => u.BrandId == provider).Select(u => u.Root), .. provider == "claude" ? settings.CustomUsage.Select(u => u.Root) : []];

    /// 先试拉一次，不保存。
    public Task<ProviderSnapshot> Test(QuotaSource source, string? secret) => Fetch(source, secret, null, true);

    async Task<ProviderSnapshot> Fetch(QuotaSource source, string? secret, ProviderSnapshot? previous, bool manual)
    {
        if (source.Distro is { } distro && !await Task.Run(() => Wsl.Running().Contains(distro))) throw new ProviderException(Msg.Of("win.wslStopped", ("distro", distro)));
        return await Task.Run(() => ProviderInfo.Load(new(source, secret, previous, manual, Path.Combine(directory, "Probe"), Sync.IsOn)));
    }

    /// `snapshot` 是添加前验证拿到的结果，直接用，不再请求一次。
    public void Add(QuotaSource source, string? secret, ProviderSnapshot? snapshot)
    {
        if (secret is not null) SecretStore.Save(source.Id, secret);
        settings.Quotas.Add(source);
        var state = states[source.Id] = new() { Snapshot = snapshot, LastAttempt = snapshot?.FetchedAt };
        Save();
        SaveCache();
        Changed?.Invoke();
        if (snapshot is not null) _ = Record(new(source, state), snapshot);
        else _ = RefreshQuota(new(source, state), true);
    }

    /// `secret` 为空表示不改 key。
    public void Edit(QuotaSource source, string? secret)
    {
        if (secret is not null) SecretStore.Save(source.Id, secret);
        var index = settings.Quotas.FindIndex(q => q.Id == source.Id);
        // 换了目录多半是换了账号，旧账号的额度和重置卡不能留着。
        if (settings.Quotas[index].Root != source.Root) { states.Remove(source.Id); SaveCache(); }
        settings.Quotas[index] = source;
        State(source).RetryAt = null;
        Save();
        Changed?.Invoke();
        _ = RefreshQuota(new(source, State(source)), true);
    }

    public void SetMinutes(QuotaSource source, int? minutes)
    {
        settings.Quotas[settings.Quotas.FindIndex(q => q.Id == source.Id)] = source with { RefreshMinutes = minutes };
        Save();
        Changed?.Invoke();
        RefreshQuotas(false);
    }

    /// 密钥和历史记录一起删。
    public void Remove(QuotaSource source)
    {
        settings.Quotas.RemoveAll(q => q.Id == source.Id);
        states.Remove(source.Id);
        details.Remove(source.Id);
        if (source.Info.Key is not null) SecretStore.Delete(source.Id);
        Save();
        SaveCache();
        Changed?.Invoke();
        _ = WithHistory(h => { h.Delete(source.Id); return true; });
    }

    List<QuotaEntry>? demoEntries;
    List<UsageSource>? demoUsage;

    /// 已添加的来源，按添加顺序。
    public IEnumerable<QuotaEntry> Added => demoEntries ?? settings.Quotas.Select(s => new QuotaEntry(s, State(s)));

    /// 订阅在前、剩余最少的在最前；只有余额的排在后面。
    public List<QuotaEntry> Entries => [.. Added.OrderBy(e => e.Source.Info.IsBalance).ThenBy(e => e.State.Snapshot?.Tightest?.Remaining ?? 101)];

    QuotaState State(QuotaSource s) => states.TryGetValue(s.Id, out var state) ? state : states[s.Id] = new();

    // MARK: 刷新额度

    void RefreshQuotas(bool force) { foreach (var e in Entries) _ = RefreshQuota(e, force); }

    /// 手动刷新可以跳过间隔，但被限流后的等待时间始终遵守。
    public async Task RefreshQuota(QuotaEntry entry, bool force)
    {
        var (source, state) = entry;
        if (Demo || state.Fetching || state.RetryAt > DateTimeOffset.Now || !force && Age(state.LastAttempt) < TimeSpan.FromMinutes(MinutesOf(source))) return;
        state.Fetching = true;
        Changed?.Invoke();
        ProviderSnapshot? fresh = null;
        try
        {
            fresh = await Fetch(source, source.Info.Key is null ? null : SecretStore.Read(source.Id), state.Snapshot, force);
            (state.Snapshot, state.Error, state.Failure, state.RetryAt) = (fresh, null, null, null);
            LastUpdated = DateTimeOffset.Now;
        }
        catch (ProviderException e) { (state.Error, state.Failure, state.RetryAt) = (e.Msg, e.Failure, e.RetryAt); } // 保留上一次的快照
        state.LastAttempt = DateTimeOffset.Now;
        state.Fetching = false;
        // 请求期间被移除了，或者换了目录：旧账号的结果不能记到新账号名下。
        if (!settings.Quotas.Any(q => q.Id == source.Id && q.Root == source.Root)) return;
        SaveCache();
        Changed?.Invoke();
        if (fresh is not null) await Record(entry, fresh);
    }

    // MARK: 历史和每日变化

    /// 每次开关一次数据库，待机时不占着连接和缓存。
    async Task<T> WithHistory<T>(Func<QuotaHistory, T> body)
    {
        await historyGate.WaitAsync();
        var providers = settings.Quotas.ToDictionary(q => q.Id, q => q.Provider);
        try { return await Task.Run(() => { using var history = new QuotaHistory(HistoryPath, providers); return body(history); }); }
        finally { historyGate.Release(); }
    }

    async Task Record(QuotaEntry entry, ProviderSnapshot snapshot)
    {
        var (source, state) = entry;
        try
        {
            await WithHistory(h => { h.Record(source.Id, source.Provider, snapshot, snapshot.FetchedAt); return true; });
            state.RecordError = null;
            // 写入期间来源可能被移除了，别留下没有主人的记录。
            if (settings.Quotas.All(q => q.Id != source.Id)) await WithHistory(h => { h.Delete(source.Id); return true; });
        }
        catch (Exception e) when (e is MsgException or Microsoft.Data.Sqlite.SqliteException or IOException or UnauthorizedAccessException) { state.RecordError = Msg.From(e); }
        historyRevision++;
        if (watched == source.Id) Changed?.Invoke();
    }

    /// 关联到这个额度来源、而且开着的用量来源。
    public HashSet<string> LinkedUsage(QuotaSource source)
    {
        var usage = AllUsage();
        return [.. (Links(usage).GetValueOrDefault(source.Id) ?? []).Intersect(usage.Where(IsOn).Select(u => u.Id))];
    }

    Dictionary<string, List<string>> Links(IReadOnlyList<UsageSource> usage) => UsageLink.Resolve([.. Added.Select(e => e.Source)], usage);
    public Dictionary<string, List<string>> Links(QuotaSource? adding = null) => UsageLink.Resolve([.. Added.Select(e => e.Source).Where(s => s.Id != adding?.Id), .. adding is null ? Array.Empty<QuotaSource>() : [adding]], AllUsage());

    readonly Dictionary<string, (string Key, QuotaDetails? Data)> details = [];
    /// 正在看的详情页；它的记录变了才需要重画。
    string? watched;

    /// 详情页要的历史和每日变化。没算过或过时了就在后台重算，算好后触发 `Changed`；期间先给旧的。
    public QuotaDetails? Details(QuotaEntry entry)
    {
        var id = watched = entry.Source.Id;
        if (Demo) return DemoData.Details(entry);
        var linked = LinkedUsage(entry.Source);
        var key = $"{historyRevision}|{usageRevision}|{DateTime.Today:d}|{TimeZoneInfo.Local.BaseUtcOffset}|{string.Join(',', linked.Order())}";
        var known = details.GetValueOrDefault(id);
        if (known.Key != key)
        {
            details[id] = (key, known.Data);
            _ = LoadDetails(entry, linked, key);
        }
        return known.Data?.Days[^1] == DateTime.Today ? known.Data : null; // 刚过零点时等重算好再画
    }

    public void ForgetDetails() { watched = null; details.Clear(); }

    async Task LoadDetails(QuotaEntry entry, HashSet<string> linked, string key)
    {
        var (source, now, usage, asOf) = (entry.Source, DateTimeOffset.Now, Usage, usageAt);
        var windows = entry.State.Snapshot?.Windows ?? [];
        QuotaDetails data;
        try
        {
            data = await WithHistory(h =>
            {
                var (cycles, brief) = h.Overview(source.Id, windows, now);
                var d = new QuotaDetails { Days = QuotaTrend.DayStarts(now), Cycles = cycles, Short = brief };
                d.Fill(h.Load(source.Id, now), now, asOf);
                if (linked.Count > 0 && usage.Today == d.Days[^1]) AddUsage(d, source.Provider, windows, linked, usage);
                return d;
            });
        }
        catch (Exception e) when (e is MsgException or Microsoft.Data.Sqlite.SqliteException or IOException or UnauthorizedAccessException) { data = new() { Days = QuotaTrend.DayStarts(now), Error = Msg.From(e) }; }
        if (details.GetValueOrDefault(source.Id).Key != key) return; // 期间又有新的一轮，或者面板已经收起
        details[source.Id] = (key, data);
        Changed?.Invoke();
    }

    void AddUsage(QuotaDetails d, string provider, List<QuotaWindow> windows, HashSet<string> linked, UsageSummary usage)
    {
        foreach (var id in windows.Select(w => (string?)w.Id).Append(null))
            if (usage.Daily(linked, m => UsageLink.Includes(m, provider, id)) is { Count: > 0 } daily) d.Usage[id ?? ""] = daily;
        // 还要按时间段合计的 token：当前周期的“1%”，和 5 小时窗口的每一轮。
        var estimates = d.Windows.Where(w => w.Value.Span?.Gain >= QuotaDetails.MinimumGain).Select(w => (w.Key, Span: w.Value.Span!.Value)).ToList();
        var rounds = d.Short.Where(s => d.Usage.ContainsKey(s.Window)).SelectMany(s => s.Rounds.Concat(s.Recent).DistinctBy(r => r.Id)).ToList();
        if (estimates.Count + rounds.Count == 0) return;
        (long, long, Func<string?, bool>) Span(DateTimeOffset from, DateTimeOffset to, string window) => (from.ToUnixTimeMilliseconds(), to.ToUnixTimeMilliseconds(), m => UsageLink.Includes(m, provider, window));
        using var store = new UsageStore(UsagePath);
        var totals = store.Totals([.. estimates.Select(e => Span(e.Span.Start, e.Span.End, e.Key)), .. rounds.Select(r => Span(r.Start, r.End, r.Window))], linked);
        for (var i = 0; i < estimates.Count; i++) if (totals[i].Tokens > 0) d.PerPoint[estimates[i].Key] = totals[i].DividedBy(estimates[i].Span.Gain);
        for (var i = 0; i < rounds.Count; i++) d.Rounds[rounds[i].Id] = totals[estimates.Count + i];
    }

    // MARK: 刷新用量

    /// `reread`：手动“重新扫描”，把现存日志全部重读一遍。
    public async Task RefreshUsage(bool reread = false)
    {
        if (Demo) return;
        rereadAll |= reread;
        if (scanning) { scanAgain = true; return; }
        scanning = true;
        if (reread) { Scan = (0, 0); Changed?.Invoke(); }
        var progress = new Progress<(int, int)>(p => { if (scanning) { Scan = p; if (p.Item1 % 50 == 0) Changed?.Invoke(); } });
        try
        {
            do
            {
                scanAgain = false;
                var all = rereadAll;
                rereadAll = false;
                var deletions = usageDeletions.ToList();
                var running = await Task.Run(Wsl.Running);
                var homes = await Task.Run(() => running.SelectMany(d => Wsl.Homes(d).Select(h => new Settings.WslHome(d, Path.GetFileName(h)))).ToList());
                var fresh = homes.Except(settings.WslHomes).ToList();
                if (fresh.Count > 0) { settings.WslHomes.AddRange(fresh); Save(); }
                var sources = AllUsage().Where(IsOn).ToList();
                usageTriedAt = DateTimeOffset.Now;
                (Usage, Unreadable, UsageStatus, var startedAt, var listed) = await Task.Run(() => ScanOnce(sources, deletions, running, progress, all));
                usageAt = startedAt;
                usageDeletions.RemoveAll(deletions.Contains);
                foreach (var id in deletions) usageAsOf.Remove(id);
                foreach (var id in listed) usageAsOf[id] = startedAt;
                Write(AsOfPath, usageAsOf);
                usageRevision++;
            } while (scanAgain);
            Error = null;
        }
        catch (Exception e) when (e is Microsoft.Data.Sqlite.SqliteException or IOException or UnauthorizedAccessException)
        { Error = Msg.Of("usage.updateFailed", ("reason", Msg.From(e))); }
        scanning = false;
        Scan = null;
        Changed?.Invoke();
    }

    /// 返回的时间是这轮开始的时刻：那之前的请求都已入库。
    (UsageSummary, Dictionary<string, Msg>, Dictionary<string, SourceStatus>, DateTimeOffset, HashSet<string>) ScanOnce(List<UsageSource> sources, List<string> deletions, IReadOnlySet<string> running, IProgress<(int, int)> progress, bool all)
    {
        using var store = new UsageStore(UsagePath);
        foreach (var id in deletions) store.Delete(id);
        var startedAt = DateTimeOffset.Now;
        var scanner = new UsageScanner(store);
        var unreadable = scanner.Scan(sources, running, (done, total) => progress.Report((done, total)), all);
        var result = (UsageSummary.Load(store, sources, startedAt), unreadable, store.Status(), startedAt, scanner.Listed);
        // 查询会产生几万个临时对象，每轮结束就把内存还给系统。
        GCSettings.LargeObjectHeapCompactionMode = GCLargeObjectHeapCompactionMode.CompactOnce;
        GC.Collect(2, GCCollectionMode.Aggressive, true, true);
        return result;
    }

    /// 已打开的来源有什么要处理的；没有问题为空。
    public Msg? Problem(UsageSource s)
    {
        if (!IsOn(s) || Demo) return null;
        if (Unreadable.TryGetValue(s.Id, out var reason)) return reason;
        if (!UsageStatus.TryGetValue(s.Id, out var status)) return null;
        return status.LastError is { } error ? Msg.Of("usageSources.failures", ("count", status.Failures), ("reason", error)) : status.BadLines > 0 ? Msg.Of("usageSources.badLines", ("count", status.BadLines)) : null;
    }

    // MARK: 演示数据

    /// 截图和看样式用：不读凭据、不读日志、不联网。数字和 macOS 版截图一致。
    public static AppState CreateDemo(string directory)
    {
        var state = new AppState(directory) { Demo = true, demoEntries = DemoData.Entries(), demoUsage = DemoData.Sources(), LastUpdated = DateTimeOffset.Now };
        state.Usage = DemoData.Usage();
        return state;
    }
}
