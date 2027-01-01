using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Runtime;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Windows;
using System.Windows.Threading;

namespace PulseBar;

enum Appearance { Dark, Light, System }

/// 存在 settings.json。
sealed class Settings
{
    public sealed record WslHome(string Distro, string User);
    /// 用户添加的额度来源，按添加顺序。API key 不在这里，在凭据管理器里。
    public List<QuotaSource> Quotas { get; set; } = [];
    /// 用户拖出来的显示顺序，存来源编号；没拖过是空的。只在本机，不同步。
    public List<string> QuotaOrder { get; set; } = [];
    /// 早期版本只存来源的名字；读到后换成 `Quotas`。
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] public List<string>? QuotaSources { get; set; }
    public List<UsageSource> CustomUsage { get; set; } = [];
    public List<string> DisabledUsage { get; set; } = [];
    public List<WslHome> WslHomes { get; set; } = [];
    public DockPlace Dock { get; set; } = new();
    public Appearance Appearance { get; set; } = Appearance.System;
    public PanelSize PanelSize { get; set; } = PanelSize.Normal;
    public StripSettings Strip { get; set; } = new();
    /// 固定在信息条最前面的窗口，按固定的先后。只在本机，不同步。
    public List<QuotaPin> StripPins { get; set; } = [];
    /// 重名的来源给过的编号，见 `QuotaNames`。只在本机，不同步。
    public QuotaNumbers QuotaNumbers { get; set; } = new();
    public int RefreshMinutes { get; set; } = 2;
    /// 为空表示跟随系统。
    public string? Language { get; set; }
    /// 统计按哪个时区分天，IANA 名称；为空表示跟随系统。
    public string? TimeZone { get; set; }
    /// 为空表示不用快捷键。
    public HotKey? HotKey { get; set; } = HotKey.Standard;
    public SyncSettings Sync { get; set; } = new();
    /// 信息条和面板顶部的用量只算本机；默认合计各台电脑。
    public bool StripLocalOnly { get; set; }
    /// 用户手动合并或拆开的卡片，只存在本机：“设备 来源” → 归卡用的键。
    public Dictionary<string, string> QuotaGroups { get; set; } = [];
    public AlertSettings Alerts { get; set; } = new();
    public UpdateSettings Updates { get; set; } = new();
    /// 每次刷新后写一份 `status.json` 给状态栏脚本读。
    public bool StatusFile { get; set; }
    // 旧设置缺少此项，不能在升级时扩大授权。
    public bool StatusBalances { get; set; }
    public StatusIdentity? StatusOwner { get; set; }
    public bool StatusCleanupPending { get; set; }
    /// 机器脚本别名：设备 ID → 别名，status.json 里跟在匿名机器号旁。只在本机，不同步。
    public Dictionary<string, string> MachineAliases { get; set; } = [];
}

/// 所有状态都在界面线程上读写；扫描、请求和读历史在后台跑。
sealed class AppState : ISyncHost, IDisposable
{
    public const int MinMinutes = 1, MaxMinutes = 15;
    public static string DefaultDirectory { get; } = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), App.Name);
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
    /// 重新合计用量时又来了新的，合计完再来一遍。
    bool totaling, totalAgain;
    /// 处理到设备数据的哪一版，和那时有哪几台。
    int syncRevision;
    HashSet<string> shownDevices = [];

    public event Action? Changed;
    public void Redraw() => Changed?.Invoke();
    /// 用量页显示的用量，范围是 `UsageScope`。
    public UsageSummary Usage { get; private set; } = UsageSummary.Empty;
    /// 信息条和面板顶部显示的用量，默认合计各台电脑。
    public UsageSummary StripUsage { get; private set; } = UsageSummary.Empty;
    public (int Done, int Total)? Scan { get; private set; }
    public Dictionary<string, Msg> Unreadable { get; private set; } = [];
    public Dictionary<string, SourceStatus> UsageStatus { get; private set; } = [];
    public Msg? Error { get; set; }
    public DateTimeOffset? LastUpdated { get; private set; }
    public bool Demo { get; }
    /// 自动更新的测试包（PulseBarUpdateTest、PulseBarRehearsal）：不扫描用量。更新、额度、登录项和凭据照常，那些正是要实测的。
    readonly bool rehearsal;
    public bool Refreshing => states.Values.Any(s => s.Fetching);

    static string Version { get; } = typeof(AppState).Assembly.GetName().Version!.ToString(3);
    /// 登录时打开、检查更新、额度提醒，在配置窗口的“通用”“关于与更新”“提醒”页里。
    public LoginItem Login { get; }
    public CliRegistration Command { get; init; }
    public AppUpdater Updates { get; }
    public QuotaAlerts Alerts { get; }
    void SaveAndRedraw() { Save(); Changed?.Invoke(); }

    /// 用浏览器打开网页，或者打开系统设置里的某一页（`ms-settings:`）。
    public void Open(string address)
    {
        try { Process.Start(new ProcessStartInfo(address) { UseShellExecute = true })?.Dispose(); }
        catch (Win32Exception e) { Error = Msg.From(e); Changed?.Invoke(); }
    }

    /// `rehearsal`：按自动更新测试包对待，测试里直接指定；没指定时看安装名（`App.Name`）。
    public AppState(string directory, bool demo = false, bool rehearsal = false)
    {
        (this.directory, Demo) = (directory, demo);
        this.rehearsal = rehearsal || App.Rehearsal(App.Name);
        settings = Load();
        settings.Strip = settings.Strip.Checked();
        settings.RefreshMinutes = Math.Clamp(settings.RefreshMinutes, MinMinutes, MaxMinutes);
        settings.Quotas.RemoveAll(q => ProviderInfo.All.All(p => p.Id != q.Provider));
        states = LoadCache<QuotaState>(CachePath);
        usageAsOf = LoadCache<DateTimeOffset>(AsOfPath);
        I18n.Use(settings.Language);
        Clock.Use(settings.TimeZone);
        Carousel = new(this);
        Sync = new(SyncId.ThisDevice(), settings.Sync, new CredentialSyncCode(directory == DefaultDirectory ? "sync-code" : "sync-code-" + SyncId.Hash(directory)[..8]), UsagePath, DevicesPath, this, Version);
        Sync.Changed += () => dispatcher.InvokeAsync(() => { if (Sync.Revision != syncRevision) DevicesChanged(); Changed?.Invoke(); });
        usageReader = new(UsagePath, DevicesPath);
        // 演示和测试实例不发真通知，也不碰这台电脑的登录项。
        var isReal = directory == DefaultDirectory && !demo;
        Command = isReal ? CliRegistration.Current() : new(AppContext.BaseDirectory, null);
        Login = new(isReal ? new RunKeyLogin(Environment.ProcessPath!) : new MemoryLogin());
        Alerts = new(settings.Alerts, isReal ? new ToastNotifier(directory) : new SilentNotifier(), () => Added, SaveAndRedraw);
        Updates = new(settings.Updates, AppVersion.Parse(Version)!, new VelopackEngine(), Save, Redraw, () => Application.Current.Shutdown()) { Demo = demo };
        if (!WritesStatusFile && settings.StatusCleanupPending) UpdateStatusFile();
        timer.Tick += (_, _) => { RedrawReadings(); RefreshQuotas(false); _ = Updates.CheckIfDue(DateTimeOffset.Now); if (Age(usageTriedAt) >= TimeSpan.FromMinutes(RefreshMinutes)) _ = RefreshUsage(); if (Firewall != FirewallState.Open) _ = CheckFirewall(); };
    }

    // MARK: 存取

    string SettingsPath => Path.Combine(directory, "settings.json");
    string CachePath => Path.Combine(directory, "quota-cache.json");
    string HistoryPath => Path.Combine(directory, "quota-history.sqlite");
    string UsagePath => Path.Combine(directory, "usage.sqlite");
    string DevicesPath => Path.Combine(directory, "devices.sqlite");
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

    /// 先写临时文件再改名，读的一方不会看到写了一半的。
    void Write<T>(string path, T value, JsonSerializerOptions? format = null)
    {
        if (Demo) return;
        Directory.CreateDirectory(directory);
        File.WriteAllBytes(path + ".tmp", JsonSerializer.SerializeToUtf8Bytes(value, format ?? indented));
        File.Move(path + ".tmp", path, overwrite: true);
    }

    void Save() => Write(SettingsPath, settings);
    /// 额度变了就调。
    void SaveCache() { Write(CachePath, states.Where(s => settings.Quotas.Any(q => q.Id == s.Key)).ToDictionary()); UpdateStatusFile(); }

    // MARK: 状态文件

    string StatusPath => Path.Combine(directory, "status.json");
    /// 上次没写成、没删掉的原因。
    public Msg? StatusFileError { get; private set; }

    public bool ExportsBalances => settings.StatusFile && settings.StatusBalances;
    bool saveStatusSettings;

    void SaveStatusSettings()
    {
        saveStatusSettings = true;
        Save();
        saveStatusSettings = false;
    }

    public bool WritesStatusFile
    {
        get => settings.StatusFile;
        set
        {
            if (value != settings.StatusFile)
            {
                settings.StatusFile = settings.StatusBalances = value;
                settings.StatusCleanupPending = !value;
                saveStatusSettings = true;
            }
            UpdateStatusFile();
            Changed?.Invoke();
        }
    }

    /// 开关先落盘，保证关掉后即使文件被占用，重启也会继续清理。普通刷新不扩大旧授权。
    internal void UpdateStatusFile()
    {
        if (Demo || !WritesStatusFile && !settings.StatusCleanupPending && !saveStatusSettings) return;
        try
        {
            if (saveStatusSettings) SaveStatusSettings();
            if (WritesStatusFile)
            {
                // 脚本按添加顺序取同一厂商的多个账号，不随卡片拖动或剩余量排序。
                var file = StatusFile.Build(Sync.Me, Cards(Added), StripUsage, usageAt, DateTimeOffset.Now, ExportsBalances, settings.MachineAliases);
                settings.StatusOwner = StatusExport.Write(StatusPath, file);
            }
            else if (StatusExport.Remove(StatusPath, settings.StatusOwner))
            {
                settings.StatusOwner = null;
                settings.StatusCleanupPending = false;
            }
            else
            {
                // 编辑过、已被替换或根本没有记录。保留提示，此后只看文件是否还在。
                if (settings.StatusOwner != null)
                {
                    settings.StatusOwner = null;
                    SaveStatusSettings();
                }
                StatusFileError = Msg.Of("settings.statusFile.unverified");
                return;
            }
            SaveStatusSettings();
            StatusFileError = null;
        }
        catch (Exception e) when (Expected(e) || e is Win32Exception)
        {
            StatusFileError = WritesStatusFile ? Msg.Of("settings.statusFile.failed", ("reason", Msg.From(e))) :
                settings.StatusOwner == null ? Msg.Of("settings.statusFile.unverified") : Msg.Of("settings.statusFile.retry", ("reason", Msg.From(e)));
        }
    }

    public void RevealStatusFile() => Process.Start("explorer.exe", $"/select,\"{StatusPath}\"").Dispose();

    // MARK: 机器脚本别名

    /// 已设的脚本别名；没设过为空。与设备名和界面改名无关。
    public string? ScriptAlias(string device) => settings.MachineAliases.GetValueOrDefault(device) is { Length: > 0 } a ? a : null;

    /// 设置、修改或清空；存完立即重写 status.json。
    public void SetMachineAlias(string device, string? text)
    {
        var alias = MachineAlias.Normalize(text);
        if (alias is null) settings.MachineAliases.Remove(device);
        else settings.MachineAliases[device] = alias;
        Save();
        UpdateStatusFile();
        Changed?.Invoke();
    }

    /// 移除配对设备时，它的脚本别名一并删掉。
    public async Task RemoveDevice(SyncDevice d)
    {
        await Sync.Remove(d.Id);
        if (settings.MachineAliases.Remove(d.Id)) { Save(); UpdateStatusFile(); }
    }

    /// 退出同步：别的机器的脚本别名都删掉，本机的保留。
    public async Task LeaveSync()
    {
        await Sync.Leave();
        var kept = settings.MachineAliases.Where(kv => kv.Key == Sync.Me).ToDictionary();
        if (kept.Count != settings.MachineAliases.Count)
        {
            settings.MachineAliases = kept;
            Save();
            UpdateStatusFile();
        }
    }

    // MARK: 设置

    /// 贴在哪条边或悬浮在哪里，下次启动照旧。
    public DockPlace Dock { get => settings.Dock; set { settings.Dock = value; Save(); } }

    /// 默认深色，和 macOS 版截图一致，不跟系统走。
    public Appearance Appearance { get => settings.Appearance; set { settings.Appearance = value; Save(); Changed?.Invoke(); } }

    public PanelSize PanelSize { get => settings.PanelSize; set { settings.PanelSize = value; Save(); SizeChanged?.Invoke(); Changed?.Invoke(); } }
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

    public void Dispose() => usageReader.Dispose();

    public void Start() { timer.Start(); Refresh(false); _ = Updates.CheckIfDue(DateTimeOffset.Now); _ = Resume(); }

    async Task Resume() { await CheckFirewall(); await Sync.Resume(); await IdentifyAccounts(); }

    // MARK: 和别的电脑同步

    public SyncCenter Sync { get; }
    readonly Dispatcher dispatcher = Dispatcher.CurrentDispatcher;
    readonly UsageReader usageReader;

    /// 演示数据里的另外几台；为空就是真实的。
    List<SyncDevice>? demoDevices;
    public bool IsSyncing => demoDevices is not null || Sync.IsOn;
    public List<SyncDevice> Devices => demoDevices ?? Sync.Devices;
    /// 去每台拉数据的连接；离线的不在里面。
    public Dictionary<string, SyncLink> DeviceLinks => demoDevices is null ? Sync.Links : DemoData.Links;

    /// `Usage` 是全部电脑的还是某一台的，是哪个项目的（null 表示全部）。和 `Usage` 一起换，写着的范围和数字不会对不上。
    public UsageMerge.Scope UsageScope { get; private set; } = UsageMerge.Scope.All;
    public UsageProject? UsageProject { get; private set; }
    /// 用量页选的本月、上月或自选日期，和它的用量；看今天、7 天、30 天时都为空。不保存，重启后回到 7 天。
    public UsagePeriod? UsagePeriod { get; private set; }
    public UsageSummary? PeriodUsage { get; private set; }
    /// 用户选了、还没合计好的范围。
    (UsageMerge.Scope Scope, UsageProject? Project, UsagePeriod? Period) wanted = (UsageMerge.Scope.All, null, null);
    public bool UsagePending => (wanted.Scope, wanted.Project) != (UsageScope, UsageProject);
    /// 用户选的时间；和 `UsagePeriod` 不同就是还没算好。
    public UsagePeriod? WantedPeriod => wanted.Period;

    public void ShowUsage(UsageMerge.Scope scope) { if (scope != wanted.Scope) _ = Show((scope, null, wanted.Period)); } // 另一台上多半没有这个项目
    public void ShowPeriod(UsagePeriod? period) { if (period != wanted.Period) _ = Show(wanted with { Period = period }); }
    /// 正在换电脑时，页面上还是上一台的项目，点了不算。
    public void ShowProject(UsageProject? project) { if (wanted.Scope == UsageScope && !Equals(project, wanted.Project)) _ = Show(wanted with { Project = project }); }

    async Task Show((UsageMerge.Scope, UsageProject?, UsagePeriod?) range)
    {
        wanted = range;
        var total = TotalUsage();
        // 多数时候马上就好；要等的话重画一次，让用户看到点中了。
        await Task.Delay(150);
        if (UsagePending || wanted.Period != UsagePeriod) Changed?.Invoke();
        await total;
    }

    /// 统计按哪个时区分天，IANA 名称；为空表示跟随系统。
    public string? TimeZoneId { get => settings.TimeZone; set { settings.TimeZone = value; Save(); ClockChanged(); } }

    /// 换了时区，或者系统的时间、时区变了：从中间合计重新分天，不用重新扫描。
    public void ClockChanged() { Clock.Use(settings.TimeZone); Changed?.Invoke(); _ = TotalUsage(); }

    public bool StripLocalOnly { get => settings.StripLocalOnly; set { settings.StripLocalOnly = value; Save(); Changed?.Invoke(); _ = TotalUsage(); } }

    /// 内容超出协议限制、没有同步的请求数，显示在设备页。只是提示，库读不了时别处已经报错。
    public async Task<int> UnsyncableRequests()
    {
        try { return Demo ? 0 : await Task.Run(usageReader.Unsyncable); }
        catch (Exception e) when (Expected(e)) { return 0; }
    }

    static bool Expected(Exception e) => e is MsgException or Microsoft.Data.Sqlite.SqliteException or IOException or UnauthorizedAccessException;

    /// 收到了别的电脑的数据，或者设备列表变了。
    void DevicesChanged()
    {
        syncRevision = Sync.Revision;
        var others = Sync.Devices.Select(d => d.Id).ToHashSet();
        // 有电脑移除了：算好的数据里有它的，不能再显示。
        if (!shownDevices.IsSubsetOf(others)) { (Usage, StripUsage, UsageScope, UsageProject, UsagePeriod, PeriodUsage) = (UsageSummary.Empty, UsageSummary.Empty, UsageMerge.Scope.All, null, null, null); details.Clear(); }
        shownDevices = others;
        // 移除的电脑、退出以后的全部手动归卡都不留。键是“厂商 账号”或“设备 来源”，后一种可能指着移除的电脑。
        bool Known(string text) => text.Split(' ')[0] is var owner && (owner == Sync.Me || others.Contains(owner));
        var kept = settings.QuotaGroups.Where(g => Sync.IsOn && Known(g.Key) && (Known(g.Value) || ProviderInfo.All.Any(p => p.Id == g.Value.Split(' ')[0]))).ToDictionary();
        if (kept.Count < settings.QuotaGroups.Count) { settings.QuotaGroups = kept; Save(); }
        // 不在列表里的电脑，脚本别名也不留。同步没打开成时列表可能还没读出来，先不清。
        var aliases = settings.MachineAliases.Where(a => a.Key == Sync.Me || others.Contains(a.Key)).ToDictionary();
        if (Sync.Problem is null && aliases.Count < settings.MachineAliases.Count) { settings.MachineAliases = aliases; Save(); UpdateStatusFile(); }
        // 正在看的那台被移除了，或者退出了同步。
        if (wanted.Scope.Device is { } shown && !(Sync.IsOn && shown == Sync.Me || others.Contains(shown))) wanted.Scope = UsageMerge.Scope.All;
        _ = TotalUsage();
    }

    /// 参加统计的全部用量来源。
    UsageFleet Fleet()
    {
        UsageFleet fleet = new(Sync.Me, AllUsage().Where(IsOn), usageAsOf) { IsSyncing = Sync.IsOn };
        if (Sync.IsOn) foreach (var d in Sync.Devices) fleet.Add(d, [.. BuiltInUsage()]);
        return fleet;
    }

    /// 当前速率算到什么时候：只看在线的电脑，取其中最早的，免得把还没收到的当成没有。
    DateTimeOffset? ScannedAt(UsageMerge.Scope scope)
    {
        static DateTimeOffset? Of(SyncDevice d) => d.State?.ScannedAt is { } at ? DateTimeOffset.FromUnixTimeMilliseconds(at) : null;
        var links = Sync.Links;
        var online = Sync.Devices.Where(d => links.TryGetValue(d.Id, out var l) && l.State == SyncLinkState.Online).ToList();
        if (scope.Device is { } id && id != Sync.Me) return online.Where(d => d.Id == id).Select(Of).FirstOrDefault();
        return scope.Device is not null || usageAt is null ? usageAt : online.Select(Of).Append(usageAt).Min();
    }

    /// 不重新扫描，只重新合计：扫描完、收到别的电脑的数据、换了范围时。
    async Task TotalUsage()
    {
        if (Demo) { (UsageScope, UsageProject, UsagePeriod) = wanted; Usage = DemoData.Usage(IsSyncing, Sync.Me, wanted.Scope, wanted.Project); PeriodUsage = wanted.Period is null ? null : DemoData.Period(Usage, wanted.Period.At(DateTimeOffset.Now, Clock.Zone)); Changed?.Invoke(); return; }
        if (totaling) { totalAgain = true; return; }
        totaling = true;
        try
        {
            do
            {
                totalAgain = false;
                var (fleet, (scope, project, period)) = (Fleet(), wanted);
                var strip = settings.StripLocalOnly && fleet.IsSyncing ? new(Sync.Me) : UsageMerge.Scope.All;
                var (at, stripAt, now, zone) = (ScannedAt(scope), ScannedAt(strip), DateTimeOffset.Now, Clock.Zone);
                var (shown, total, ranged) = await Task.Run(() =>
                {
                    var one = usageReader.Summary(fleet, scope, at, now, zone, project);
                    var two = scope == strip && project is null ? one : usageReader.Summary(fleet, strip, stripAt, now, zone);
                    var three = period is null ? null : usageReader.Between(fleet, scope, period.At(now, zone), now, zone, project);
                    Trim();
                    return (one, two, three);
                });
                if (!fleet.Devices.All(d => d == Sync.Me || Sync.Devices.Any(x => x.Id == d))) continue; // 期间移除了电脑，下一遍会更新
                StripUsage = total;
                if (wanted == (scope, project, period)) (Usage, UsageScope, UsageProject, UsagePeriod, PeriodUsage) = (shown, scope, project, period, ranged);
                usageRevision++;
                UpdateStatusFile();
                Changed?.Invoke();
            } while (totalAgain);
        }
        catch (Exception e) when (Expected(e)) { Error = Msg.Of("usage.updateFailed", ("reason", Msg.From(e))); wanted = (UsageScope, UsageProject, UsagePeriod); Changed?.Invoke(); }
        finally { totaling = false; }
    }

    /// 演示数据不在用量库里，导出会写成这台电脑真实的用量。选的时间还没算好时也不能导出。
    public bool CanExport(int count) => !Demo && wanted.Period == UsagePeriod && (PeriodUsage is { } ranged ? ranged.Totals(ranged.Count) : Usage.Totals(count)).Tokens != 0;

    /// 用量页正在看的内容导出成 CSV：同样的时间范围（选了本月、上月或自选日期就是它，否则最近 `count` 天）、电脑和项目。
    public async Task<(string Name, byte[] Data)> UsageCsv(int count)
    {
        await TotalUsage(); // 先重新合计一遍，免得从上次刷新到现在的用量只出现在文件里、不在界面上
        var (fleet, scope, project, zone) = (Fleet(), UsageScope, UsageProject, Clock.Zone);
        var range = UsagePeriod?.At(DateTimeOffset.Now, zone);
        var days = range?.Days ?? [.. Usage.Daily(UsageSummary.ProjectDays).Select(d => d.Date)];
        var last = range is null ? count : days.Length;
        List<(string Id, string Name)> devices = [(Sync.Me, Sync.DeviceName), .. Sync.Devices.Select(d => (d.Id, d.Title))];
        var names = devices.ToDictionary(d => d.Id, d => devices.Count(x => x.Name == d.Name) == 1 ? d.Name : $"{d.Name} ({d.Id[..4]})");
        var rows = await Task.Run(() => usageReader.Export(fleet, scope, project, days, last, zone, names, range?.End));
        var period = string.Join('_', new[] { days[^last], days[^1] }.Distinct().Select(UsageExport.Day));
        return ($"PulseBar-{period}.csv", UsageExport.Csv(rows, UsageExport.Header));
    }

    // MARK: 合并后的卡片

    /// 让这张卡和另一张合成一张；`other` 为空表示拆开，每个来源各一张。
    public void Group(QuotaEntry entry, QuotaEntry? other)
    {
        foreach (var m in entry.Merged?.Members ?? []) settings.QuotaGroups[Name(m)] = other?.Merged?.Key ?? Name(m);
        // 对方那张卡也固定在这个键上：它以后认出了账号，自动归卡的键会变。
        foreach (var m in other?.Merged?.Members ?? []) settings.QuotaGroups[Name(m)] = other!.Merged!.Key;
        GroupsChanged();
    }

    /// 恢复成按账号自动归卡。
    public void Ungroup(QuotaEntry entry)
    {
        foreach (var m in entry.Merged?.Members ?? []) settings.QuotaGroups.Remove(Name(m));
        GroupsChanged();
    }

    public bool IsGrouped(QuotaEntry entry) => entry.Merged?.Members.Any(m => settings.QuotaGroups.ContainsKey(Name(m))) == true;
    static string Name(SyncMember m) => $"{m.Device} {m.Ref}";
    void GroupsChanged() { Save(); usageRevision++; UpdateStatusFile(); Changed?.Invoke(); }

    public async Task JoinSync(SyncCode code) { await CheckFirewall(joining: true); await Sync.Join(code); await IdentifyAccounts(); }

    /// 同步开着时，防火墙挡没挡别的电脑连进来。挡着时每 30 秒重看一次：用户可能换了网络，或者自己去系统里放行了。
    public FirewallState Firewall { get; set; }

    public async Task CheckFirewall(bool joining = false)
    {
        if (Demo) return;
        var now = joining || Sync.IsOn ? await Task.Run(() => PulseBar.Firewall.Read(Environment.ProcessPath!)) : FirewallState.Open;
        var changed = (Firewall, Sync.HoldsPort) != (now, now == FirewallState.NoRule);
        Firewall = now;
        Sync.HoldPort(now == FirewallState.NoRule);
        if (changed) Changed?.Invoke();
    }

    /// 只有这一步要管理员权限，所以另起一个提权的自己去做。用户取消授权时什么都不变。
    public async Task AllowThroughFirewall()
    {
        try
        {
            using var helper = Process.Start(new ProcessStartInfo(Environment.ProcessPath!, PulseBar.Firewall.AllowArgument) { UseShellExecute = true, Verb = "runas" })!;
            await helper.WaitForExitAsync();
            if (helper.ExitCode != 0) throw new Win32Exception(helper.ExitCode);
        }
        catch (Win32Exception e) when (e.NativeErrorCode == 1223) { }
        await CheckFirewall();
    }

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
        yield return new("copilot", LogKind.Copilot, "Copilot CLI", "copilot", ProviderInfo.ToolRoot(Environment.GetEnvironmentVariable("COPILOT_HOME"), ".copilot"));
        yield return new("kimi", LogKind.Kimi, "Kimi Code", "kimi", ProviderInfo.ToolRoot(Environment.GetEnvironmentVariable("KIMI_CODE_HOME"), ".kimi-code"));
        yield return new("opencode", LogKind.OpenCode, "OpenCode", "opencode", Path.Combine(ProviderInfo.ToolRoot(Environment.GetEnvironmentVariable("XDG_DATA_HOME"), @".local\share"), "opencode"));
        foreach (var h in settings.WslHomes)
        {
            yield return new($"claude@{h.Distro}/{h.User}", LogKind.Claude, "Claude Code · WSL", "claude", WslPath(h) + @"\.claude");
            yield return new($"codex@{h.Distro}/{h.User}", LogKind.Codex, "Codex · WSL", "codex", WslPath(h) + @"\.codex");
            yield return new($"agy@{h.Distro}/{h.User}", LogKind.Agy, "Antigravity CLI · WSL", "antigravity", WslPath(h) + @"\.gemini\antigravity-cli");
            yield return new($"copilot@{h.Distro}/{h.User}", LogKind.Copilot, "Copilot CLI · WSL", "copilot", WslPath(h) + @"\.copilot");
            yield return new($"kimi@{h.Distro}/{h.User}", LogKind.Kimi, "Kimi Code · WSL", "kimi", WslPath(h) + @"\.kimi-code");
            yield return new($"opencode@{h.Distro}/{h.User}", LogKind.OpenCode, "OpenCode · WSL", "opencode", WslPath(h) + @"\.local\share\opencode");
        }
    }

    public IReadOnlyList<UsageSource> CustomUsage => settings.CustomUsage;
    public List<UsageSource> AllUsage() => demoUsage ?? [.. BuiltInUsage(), .. settings.CustomUsage];
    public bool IsOn(UsageSource s) => !settings.DisabledUsage.Contains(s.Id);
    /// 没找到日志的内置工具，在本机用量页折叠成一行。有问题的、第一轮还没读完的不算。
    public List<UsageSource> EmptyUsage => [.. BuiltInUsage().Where(s => !UsageStatus.ContainsKey(s.Id) && Problem(s) is null && (Demo || usageAt is not null || !IsOn(s)))];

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
        else _ = RefreshQuota(source.Id, true);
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
        _ = RefreshQuota(source.Id, true);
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
        settings.QuotaOrder.Remove(source.Id);
        states.Remove(source.Id);
        details.Remove(source.Id);
        if (source.Info.Key is not null) SecretStore.Delete(source.Id);
        Save();
        SaveCache();
        Changed?.Invoke();
        _ = WithHistory(h => { h.Delete(source.Id); return true; });
    }

    /// 回到用户设置里的那个来源：合并后的卡上可能是另一台起的名字。
    public QuotaSource? Original(string id) => settings.Quotas.Find(q => q.Id == id);

    List<QuotaEntry>? demoEntries;
    List<UsageSource>? demoUsage;

    /// 已添加的来源，按添加顺序。默认的用量关联、提醒和同步都看这个顺序，用户拖动排序时不动它，见 `Listed`。
    public IEnumerable<QuotaEntry> Added => demoEntries ?? settings.Quotas.Select(s => new QuotaEntry(s, State(s)));

    /// 订阅页上的顺序；拖动过以后面板也用它。没拖过的排在后面，按添加顺序。
    public List<QuotaEntry> Listed => [.. Added.OrderBy(e => settings.QuotaOrder.IndexOf(e.Id) is >= 0 and var at ? at : int.MaxValue)];

    /// 把订阅页上的第 `from` 行挪到第 `to` 行，只影响显示。
    public void MoveQuota(int from, int to)
    {
        List<string> order = [.. Listed.Select(e => e.Id)];
        var id = order[from];
        order.RemoveAt(from);
        order.Insert(to, id);
        settings.QuotaOrder = order;
        SaveAndRedraw();
    }

    /// 额度页的卡片：同一账号只有一张，不管在几台电脑上；没打开同步时就是本机的来源。只有余额的排在后面。
    /// 用户没拖动过顺序时，剩余最少的在前；拖动过就按用户的。
    public List<QuotaEntry> Entries => Cards(Listed) is var cards && settings.QuotaOrder.Count == 0 ? ByRemaining(cards) : [.. cards.OrderBy(e => e.IsMoney)];

    /// 有现在的值的在前，再是上次的、待刷新的。
    static List<QuotaEntry> ByRemaining(IEnumerable<QuotaEntry> cards) => DateTimeOffset.Now is var now ? [.. cards.OrderBy(e => e.IsMoney).ThenBy(e => QuotaReadings.Rank(e.Tightest(now)))] : [];

    /// 合并好、起好称呼的卡片。编号按添加的先后给，和 `locals` 的次序无关；第一次给出的存下来，以后不变。
    List<QuotaEntry> Cards(IEnumerable<QuotaEntry> locals)
    {
        var cards = Merge(locals);
        var added = Added.Select((e, i) => (e.Id, i)).ToDictionary(x => x.Id, x => x.i);
        if (QuotaNames.Resolve([.. cards.OrderBy(e => added.GetValueOrDefault(e.Id, int.MaxValue)).ThenBy(e => e.Id, StringComparer.Ordinal)], settings.QuotaNumbers, out var names)) Save();
        return [.. cards.Select(e => e with { Title = names[e.Id] })];
    }

    List<QuotaEntry> Merge(IEnumerable<QuotaEntry> locals)
    {
        List<QuotaEntry> mine = [.. locals];
        if (!IsSyncing) return mine;
        var groups = settings.QuotaGroups.ToDictionary(g => g.Key.Split(' ') is [var device, var source] ? new SyncMember(device, source) : default, g => g.Value);
        return new QuotaMerger(Sync.Me, Sync.DeviceName, Devices, DeviceLinks, groups, DateTimeOffset.Now).Entries(mine, Links());
    }

    /// 信息条、细条和托盘图标看的卡片，始终是剩余最少的在前。所属电脑早就离线的，旧的低额度不能一直占着位置。
    public List<QuotaEntry> LiveEntries => ByRemaining(Cards(Listed).Where(e => !e.IsRemote || e.Merged!.Devices.Any(d => d.IsRecent)));

    /// 订阅页的列表：每个来源一行，不合并，称呼和它所在的卡片一样。
    public List<QuotaEntry> Subscriptions => Cards(Added) is var cards ? [.. Listed.Select(e => e with { Title = TitleOf(e, cards) })] : [];
    public string TitleOf(QuotaEntry entry) => TitleOf(entry, Cards(Added));
    /// 合成一张卡、用的是别处起的名字时，这里仍写它自己的。
    static string TitleOf(QuotaEntry entry, List<QuotaEntry> cards) =>
        cards.FirstOrDefault(c => c.Id == entry.Id || c.Merged?.Accounts.ContainsKey(entry.Id) == true) is { } card && card.Source.Title == entry.Source.Title ? card.Title : entry.Source.Title;

    // MARK: 信息条的额度位

    /// 信息条、细条和托盘图标放哪些窗口。固定的来源即使在早就离线的电脑上也留着位置。
    /// 顺便跟上固定项的名字和账号：来源以后没了，还能说明是哪个。
    public QuotaSlots Slots
    {
        get
        {
            var all = Cards(Listed);
            List<QuotaPin> pins = [.. settings.StripPins.Select(p => p.Updated(all))];
            if (!pins.SequenceEqual(settings.StripPins)) { settings.StripPins = pins; Save(); }
            return new(LiveEntries, pins, DateTimeOffset.Now, all);
        }
    }

    /// 能固定的来源：读到过额度窗口的。
    public List<QuotaEntry> PinChoices => TrayCard.WithQuota(Cards(Listed));
    public bool IsPinned(QuotaEntry entry, QuotaWindow window) => QuotaPin.Pinned(settings.StripPins, entry, window) is not null;
    public void TogglePin(QuotaEntry entry, QuotaWindow window) { settings.StripPins = QuotaPin.Toggled(settings.StripPins, entry, window); SaveAndRedraw(); }
    public void Unpin(QuotaPin pin) { settings.StripPins = [.. settings.StripPins.Where(p => p != pin)]; SaveAndRedraw(); }

    string readings = "";
    /// 到了重置时间、超过 20 分钟没更新、又过了一分钟，都没有别的事来通知，要自己重画。
    void RedrawReadings()
    {
        var (now, cards) = (DateTimeOffset.Now, Cards(Added));
        var current = QuotaReadings.Signature(cards, now) + string.Concat(cards.Select(e => e.StaleAt(now) is { } at ? UI.ShortAgo(at, now) : ""));
        if (current == readings) return;
        readings = current;
        Changed?.Invoke();
    }

    QuotaState State(QuotaSource s) => states.TryGetValue(s.Id, out var state) ? state : states[s.Id] = new();

    // MARK: 刷新额度

    void RefreshQuotas(bool force) => _ = RefreshAll(force);

    /// 每个来源各自刷新；都有结果以后看一次要不要提醒，没有到时间的也看。
    async Task RefreshAll(bool force)
    {
        await Task.WhenAll([.. settings.Quotas.Select(q => q.Id).ToList().Select(id => RefreshQuota(id, force))]);
        await Alerts.Check();
    }

    /// 刷新一张卡：几个本机来源合成的，每个都刷新，不然显示的那个来源可能一直是旧的。
    public void RefreshCard(QuotaEntry entry) { foreach (var id in entry.Merged?.Accounts.Keys.ToList() ?? [entry.Id]) _ = RefreshQuota(id, true); }

    /// 手动刷新可以跳过间隔，但被限流后的等待时间始终遵守。
    public async Task RefreshQuota(string id, bool force)
    {
        if (Original(id) is not { } source) return;
        var state = State(source);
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
        if (fresh is not null) await Record(new(source, state), fresh);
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
        catch (Exception e) when (Expected(e)) { state.RecordError = Msg.From(e); }
        historyRevision++;
        if (watched == source.Id) Changed?.Invoke();
    }

    /// 关联到这个额度来源、而且开着的用量来源。
    public HashSet<SyncMember> LinkedUsage(QuotaEntry entry) => LinkedUsage(entry, Fleet());
    HashSet<SyncMember> LinkedUsage(QuotaEntry entry, UsageFleet fleet) =>
        [.. (entry.Merged?.Links ?? (Links().GetValueOrDefault(entry.Id) ?? []).Select(id => new SyncMember(Sync.Me, SyncId.Source(Sync.Me, id)))).Where(fleet.Sources.ContainsKey)];

    /// 其中用户明确选过的，不是默认关联的。
    static HashSet<SyncMember> ChosenUsage(QuotaEntry entry, HashSet<SyncMember> linked) => entry.Merged is { } merged ? [.. merged.Chosen.Where(linked.Contains)] : entry.Source.UsageSources is null ? [] : linked;

    Dictionary<string, List<string>> Links(IReadOnlyList<UsageSource> usage) => UsageLink.Resolve([.. Added.Select(e => e.Source)], usage);
    /// `editing`：按编辑窗口里还没保存的样子算。已经添加的留在原来的位置，新的排在最后。
    public Dictionary<string, List<string>> Links(QuotaSource? editing = null)
    {
        List<QuotaSource> sources = [.. Added.Select(e => e.Source.Id == editing?.Id ? editing : e.Source)];
        if (editing is not null && !sources.Contains(editing)) sources.Add(editing);
        return UsageLink.Resolve(sources, AllUsage());
    }

    readonly Dictionary<string, (string Key, QuotaDetails? Data)> details = [];
    /// 正在看的详情页；它的记录变了才需要重画。
    string? watched;

    /// 详情页要的历史和每日变化。没算过或过时了就在后台重算，算好后触发 `Changed`；期间先给旧的。
    public QuotaDetails? Details(QuotaEntry entry)
    {
        var id = watched = entry.Source.Id;
        if (Demo) return DemoData.Details(entry);
        var fleet = Fleet();
        var linked = LinkedUsage(entry, fleet);
        var key = $"{historyRevision}|{usageRevision}|{Clock.Today:d}|{Clock.Zone.Id}|{string.Join(',', linked.Order())}|{string.Join(',', ChosenUsage(entry, linked).Order())}|{string.Join(',', entry.Merged?.Members ?? [])}";
        var known = details.GetValueOrDefault(id);
        if (known.Key != key)
        {
            details[id] = (key, known.Data);
            _ = LoadDetails(entry, fleet, linked, key);
        }
        return known.Data?.Days[^1] == Clock.Today ? known.Data : null; // 刚过零点时等重算好再画
    }

    public void ForgetDetails() { watched = null; details.Clear(); }

    /// “1%”算到关联的各个用量来源里最早的那个；有一个还没统计过就不给，免得数字偏小。
    DateTimeOffset? UsageAsOf(QuotaEntry entry, UsageFleet fleet, HashSet<SyncMember> linked)
    {
        if (entry.Merged is null) return usageAt;
        var times = linked.Select(m => fleet.Sources[m].AsOf).ToList();
        return times.Contains(null) ? null : times.Min();
    }

    /// 用量比本机旧 30 分钟以上的电脑：合计还缺它们最近的部分。
    List<string> Waiting(UsageFleet fleet, HashSet<SyncMember> linked)
    {
        var limit = (usageAt ?? DateTimeOffset.Now).AddMinutes(-30);
        var late = linked.Where(m => m.Device != Sync.Me && !(fleet.Sources[m].AsOf >= limit)).Select(m => m.Device).ToHashSet();
        return [.. Sync.Devices.Where(d => late.Contains(d.Id)).Select(d => d.Title)];
    }

    async Task LoadDetails(QuotaEntry entry, UsageFleet fleet, HashSet<SyncMember> linked, string key)
    {
        var (source, now, windows, asOf) = (entry.Source, DateTimeOffset.Now, entry.State.Snapshot?.Windows ?? [], UsageAsOf(entry, fleet, linked));
        var zone = Clock.Zone;
        // 有别的电脑时，要先定下这张卡的范围再去重，不能从总合计里挑；用量页正只看某一台、某个项目时，也不能用。
        var shared = fleet.HasRemote(UsageMerge.Scope.All) || UsageScope != UsageMerge.Scope.All || UsageProject is not null;
        var (usage, waiting) = (Usage, Waiting(fleet, linked));
        var chosen = ChosenUsage(entry, linked);
        // 直接用总合计时，里面没有记哪些来源是选过的，按界面上的来源认。
        HashSet<string> own = shared ? [] : [.. chosen.Select(m => fleet.Sources[m].Display.Id)];
        var mine = Added.ToDictionary(e => new SyncMember(Sync.Me, SyncId.Source(Sync.Me, e.Id)), e => e.Id);
        QuotaDetails data;
        try
        {
            data = await WithHistory(h =>
            {
                QuotaDetails d;
                if (entry.Merged is { NeedsMerge: true } merged)
                {
                    using var devices = new DeviceStore(DevicesPath);
                    List<HistoryMerge.Source> sources = [];
                    foreach (var m in merged.Members)
                        if (mine.TryGetValue(m, out var id)) sources.Add(h.MergeSource(id, m, now));
                        else if (m.Device != Sync.Me && devices.History(m) is var theirs) sources.Add(theirs with { Samples = [.. theirs.Samples.Where(s => s.IsKept(now))] });
                    var curves = HistoryMerge.Samples(sources, now);
                    var (cycles, brief) = HistoryMerge.Overview(sources, curves, source.Provider, windows, now);
                    d = new() { Days = QuotaTrend.DayStarts(now, zone), Cycles = cycles, Short = brief };
                    d.Fill(curves, now, zone, asOf);
                }
                else
                {
                    var (cycles, brief) = h.Overview(source.Id, windows, now);
                    d = new() { Days = QuotaTrend.DayStarts(now, zone), Cycles = cycles, Short = brief };
                    d.Fill(h.Load(source.Id, now), now, zone, asOf);
                }
                if (linked.Count == 0) return d;
                UsageMerge.Scope scope = new(Members: linked, Chosen: chosen);
                UsageShare Share(UsageItem item, string? window) => UsageChannel.Share(item with { Chosen = item.Chosen || own.Contains(item.Source.Id) }, source.Provider, window);
                if (shared) usage = usageReader.Summary(fleet, scope, null, now, zone);
                if (fleet.HasRemote(scope))
                {
                    d.Shares = usageReader.Shares(fleet, scope, UsageSummary.StartUtc(d.Days[0], zone), item => Share(item, null).Counts());
                    d.WaitingFor = waiting;
                }
                // 期间又换了时区或移除了电脑时，手上的汇总对不上，后面那次更新会再来一遍。
                if (usage.Context == DayContext.Of(now, zone))
                {
                    HashSet<string>? shown = shared ? null : [.. linked.Select(m => fleet.Sources[m].Display.Id)];
                    d.Linked = usageReader.Linked(fleet, scope, usage, shown, zone, item => Share(item, null));
                    AddUsage(d, source.Provider, windows, fleet, scope, shown, usage, (item, window) => Share(item, window).Counts());
                }
                return d;
            });
        }
        catch (Exception e) when (Expected(e)) { data = new() { Days = QuotaTrend.DayStarts(now, zone), Error = Msg.From(e) }; }
        if (details.GetValueOrDefault(source.Id).Key != key) return; // 期间又有新的一轮，或者面板已经收起
        details[source.Id] = (key, data);
        Changed?.Invoke();
    }

    /// `usage` 里只看 `shown` 这几个来源；为空表示已经按范围筛过。
    void AddUsage(QuotaDetails d, string provider, List<QuotaWindow> windows, UsageFleet fleet, UsageMerge.Scope scope, HashSet<string>? shown, UsageSummary usage, Func<UsageItem, string?, bool> includes)
    {
        foreach (var id in windows.Select(w => (string?)w.Id).Append(null))
            if (usage.Daily(shown, item => includes(item, id)) is { Count: > 0 } daily) d.Usage[id ?? ""] = daily;
        // 还要按时间段合计的 token：“1%”，和 5 小时窗口的每一轮。
        // 第一版只有 Claude 按最近涨的点算并比较变化。
        var byPoint = provider == "claude";
        var points = byPoint ? d.Windows.SelectMany(w => w.Value.GainedPoints.Select(p => (w.Key, Point: p))).ToList() : [];
        var estimates = byPoint ? [] : d.Windows.Where(w => w.Value.Span?.Gain >= QuotaDetails.MinimumGain).Select(w => (w.Key, Span: w.Value.Span!.Value)).ToList();
        var rounds = d.Short.Where(s => d.Usage.ContainsKey(s.Window)).SelectMany(s => s.Rounds.Concat(s.Recent).DistinctBy(r => r.Id)).ToList();
        if (estimates.Count + points.Count + rounds.Count == 0) return;
        UsageReader.Span Span(DateTimeOffset from, DateTimeOffset to, string window) => new(from.ToUnixTimeMilliseconds(), to.ToUnixTimeMilliseconds(), item => includes(item, window));
        var totals = usageReader.Totals([.. estimates.Select(e => Span(e.Span.Start, e.Span.End, e.Key)), .. points.Select(p => Span(p.Point.Start, p.Point.End, p.Key)), .. rounds.Select(r => Span(r.Start, r.End, r.Window))], fleet, scope);
        for (var i = 0; i < estimates.Count; i++) if (totals[i].Tokens > 0) d.PerPoint[estimates[i].Key] = totals[i].DividedBy(estimates[i].Span.Gain);
        foreach (var gained in points.Select((p, i) => (p.Key, Usage: totals[estimates.Count + i].DividedBy(p.Point.SharedBy))).GroupBy(p => p.Key))
            d.Estimate(gained.Key, [.. gained.Select(p => p.Usage)]);
        for (var i = 0; i < rounds.Count; i++) d.Rounds[rounds[i].Id] = totals[estimates.Count + points.Count + i];
    }

    // MARK: 刷新用量

    internal Func<IReadOnlySet<string>> RunningWslForUsage { get; init; } = Wsl.Running;

    /// `reread`：手动“重新扫描”，把现存日志全部重读一遍。
    public async Task RefreshUsage(bool reread = false)
    {
        // 演示不扫；自动更新的测试包可能装到谁的电脑上，不读宿主和 WSL 的真实用量，也不探测 WSL 的家目录。
        if (Demo || rehearsal) return;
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
                var running = await Task.Run(RunningWslForUsage);
                var homes = await Task.Run(() => running.SelectMany(d => Wsl.Homes(d).Select(h => new Settings.WslHome(d, Path.GetFileName(h)))).ToList());
                var fresh = homes.Except(settings.WslHomes).ToList();
                if (fresh.Count > 0) { settings.WslHomes.AddRange(fresh); Save(); }
                var sources = AllUsage().Where(IsOn).ToList();
                usageTriedAt = DateTimeOffset.Now;
                (Unreadable, UsageStatus, var startedAt, var listed) = await Task.Run(() => ScanOnce(sources, deletions, running, progress, all));
                usageAt = startedAt;
                usageDeletions.RemoveAll(deletions.Contains);
                foreach (var id in deletions) usageAsOf.Remove(id);
                foreach (var id in listed) usageAsOf[id] = startedAt;
                Write(AsOfPath, usageAsOf);
                Error = null;
                await TotalUsage();
            } while (scanAgain);
        }
        catch (Exception e) when (e is Microsoft.Data.Sqlite.SqliteException or IOException or UnauthorizedAccessException)
        { Error = Msg.Of("usage.updateFailed", ("reason", Msg.From(e))); }
        finally // 没料到的错误也不能让以后的扫描一直停着
        {
            scanning = false;
            Scan = null;
            Changed?.Invoke();
        }
    }

    /// 返回的时间是这轮开始的时刻：那之前的请求都已入库。
    (Dictionary<string, Msg>, Dictionary<string, SourceStatus>, DateTimeOffset, HashSet<string>) ScanOnce(List<UsageSource> sources, List<string> deletions, IReadOnlySet<string> running, IProgress<(int, int)> progress, bool all)
    {
        using var store = new UsageStore(UsagePath);
        foreach (var id in deletions) store.Delete(id);
        var startedAt = DateTimeOffset.Now;
        var scanner = new UsageScanner(store);
        var unreadable = scanner.Scan(sources, running, (done, total) => progress.Report((done, total)), all);
        return (unreadable, usageReader.Status(), startedAt, scanner.Listed);
    }

    /// 合计会产生几万个临时对象，每次结束就把内存还给系统。
    static void Trim()
    {
        GCSettings.LargeObjectHeapCompactionMode = GCLargeObjectHeapCompactionMode.CompactOnce;
        GC.Collect(2, GCCollectionMode.Aggressive, true, true);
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
    /// `shared`：加上另外几台电脑。
    public static AppState CreateDemo(string directory, bool shared)
    {
        var state = new AppState(directory, demo: true) { demoEntries = DemoData.Entries(), demoUsage = DemoData.Sources(), demoDevices = shared ? DemoData.Devices() : null, LastUpdated = DateTimeOffset.Now };
        state.Usage = state.StripUsage = DemoData.Usage(shared);
        state.UsageStatus = DemoData.Status();
        return state;
    }
}
