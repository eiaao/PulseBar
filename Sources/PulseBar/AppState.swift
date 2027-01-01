import AppKit
import Foundation
import Observation
import SwiftUI

@MainActor
@Observable
final class AppState {
    // MARK: - 数据
    /// 订阅额度：用户在“订阅”里添加了什么，就只读取和请求什么。
    let quotaStore: QuotaStore
    /// 和局域网里别的机器同步。
    let sync: SyncCenter
    /// 周额度提醒。
    let alerts: QuotaAlerts
    let updates: AppUpdater
    let loginItem = LoginItem()
    /// 用量页显示的用量（已打开的来源），最近 18 周，按本地日期分天。
    var usage = UsageSummary.empty
    /// 状态栏和面板顶部显示的用量，默认合计各台机器。
    var statusUsage = UsageSummary.empty
    var usageStatus: [String: UsageStore.SourceStatus] = [:]
    /// 用量每次更新后递增，详情页据此重算关联的 token。
    private(set) var usageRevision = 0
    /// 打开过详情页的额度来源的每日变化。
    private(set) var trends: [UUID: QuotaTrendData] = [:]
    /// 上一轮列不出目录的来源和原因。
    private(set) var usageUnreadable: [String: LocalizedMessage] = [:]
    private(set) var usageSources: UsageSourceConfig
    /// 非 nil 表示正在读取日志。
    var usageScan: UsageScanner.Progress?

    var isRefreshing = false
    var lastUpdated: Date?
    var lastError: LocalizedMessage?

    // MARK: - 界面状态
    var selectedTab: AppTab = .quotas
    /// 用量页看哪段时间。
    var usagePeriod: UsagePeriod = .recent(.sevenDays) {
        didSet { if usagePeriod != oldValue { reloadPeriodSoon() } }
    }
    /// 近 18 周以外、或者不是到今天为止的，另外合计一份；`period` 说明是哪段的。
    private var periodUsage: (period: UsagePeriod, summary: UsageSummary)?
    /// 用量页显示的合计，和其中最后几天算在内。换了时间还没算好时为 nil。
    var shownUsage: (summary: UsageSummary, days: Int)? {
        if case let .recent(range) = usagePeriod { return (usage, range.dayCount) }
        return periodUsage?.period == usagePeriod ? periodUsage.map { ($0.summary, $0.summary.days.count) } : nil
    }
    /// 订阅详情里的用量看多久，切换订阅时不变。
    var detailRange: LinkedUsage.Range = .sevenDays
    /// 轮换到第几个来源，从它开始显示。
    private var carouselIndex = 0
    /// 用量页看全部机器还是某一台。
    var usageScope = UsageMerge.Scope.all {
        didSet {
            guard usageScope != oldValue else { return }
            usageProject = nil // 另一台上多半没有这个项目
            reloadUsageSoon()
        }
    }
    /// 用量页只看某个项目；nil 表示全部。
    var usageProject: UsageProject? {
        didSet { if usageProject != oldValue { reloadUsageSoon() } }
    }

    // MARK: - 用户设置
    /// 面板和配置窗口的外观。
    var appearanceMode: AppearanceMode {
        didSet {
            defaults.set(appearanceMode.rawValue, forKey: "pb.appearance")
            onAppearanceChange?()
        }
    }
    /// 统计按哪个时区分天，IANA 名称；nil 表示跟随系统。
    var timeZoneID: String? {
        didSet {
            defaults.set(timeZoneID, forKey: Self.timeZoneKey)
            reloadUsageSoon()
        }
    }
    /// 状态栏显示哪几项、按什么顺序。
    var statusBarItems: [StatusBarItem] {
        didSet {
            StatusBarItem.save(statusBarItems, to: defaults)
            onMenuBarNeedsUpdate?()
        }
    }
    /// 固定在状态栏里的窗口，按显示的先后。
    var statusBarPins: [QuotaPin] {
        didSet {
            QuotaPin.save(statusBarPins, to: defaults)
            onMenuBarNeedsUpdate?()
        }
    }
    /// 重名的来源给过的编号。
    private var quotaNames: QuotaNames
    /// 状态栏的用量只算本机；默认合计各台机器。
    var statusBarLocalOnly: Bool {
        didSet {
            defaults.set(statusBarLocalOnly, forKey: "pb.statusBarLocalOnly")
            reloadUsageSoon()
        }
    }
    /// 每次刷新后写一份 `status.json` 给状态栏脚本读，关掉时只删除能确认由自己写出的文件。
    var writesStatusFile: Bool {
        didSet {
            // 旧版明确承诺不导出余额。已有开关不自动扩权，用户重新打开后才写。
            defaults.set(writesStatusFile, forKey: "pb.statusBalances")
            defaults.set(writesStatusFile, forKey: "pb.statusFile")
            if oldValue && !writesStatusFile { defaults.set(true, forKey: Self.statusCleanupKey) }
            updateStatusFile()
        }
    }
    /// 上次没写成、没删掉的原因。
    private(set) var statusFileError: LocalizedMessage?
    let statusFileURL: URL
    var includesStatusBalances: Bool { writesStatusFile && defaults.bool(forKey: "pb.statusBalances") }
    /// 用户手动合并或拆开的卡片，只存在本机：来源 → 归卡用的键。
    private(set) var quotaGroups: [SyncMember: String]
    /// 写进 status.json 的别名，只存在本机，不同步：设备 ID → 别名。
    private(set) var machineAliases: [String: String]
    /// 菜单栏同时显示几个来源（1–5）。
    var menuBarCount: Int {
        didSet {
            defaults.set(menuBarCount, forKey: "pb.menuBarCount")
            restartCarouselTimer()
            onMenuBarNeedsUpdate?()
        }
    }
    /// 来源比显示数量多时，按间隔换下一组。
    var menuBarRotates: Bool {
        didSet {
            defaults.set(menuBarRotates, forKey: "pb.menuBarRotates")
            restartCarouselTimer()
            onMenuBarNeedsUpdate?()
        }
    }
    var carouselIntervalSeconds: Int {
        didSet {
            defaults.set(carouselIntervalSeconds, forKey: "pb.carouselInterval")
            restartCarouselTimer()
        }
    }
    /// 全局后台同步周期（1–15 分钟，默认 2 分钟），与 `QuotaStore.defaultRefreshMinutes` 共用同一份状态。
    var refreshIntervalMinutes: Int {
        get { quotaStore.defaultRefreshMinutes }
        set { quotaStore.defaultRefreshMinutes = newValue }
    }

    /// 打开弹窗的全局快捷键；nil 表示用户不用。
    private(set) var hotKey: HotKey?
    /// 启动时没能注册成功的原因，显示在配置页。
    private(set) var hotKeyError: LocalizedMessage?

    private let defaults: UserDefaults
    private let usageDatabaseURL: URL
    private let devicesDatabaseURL: URL
    private var openedUsageEngine: (scanner: UsageScanner, reader: UsageReader)?
    /// 上一轮成功的扫描从何时开始：那之前的请求都已入库。
    private var usageUpdatedAt: Date?
    /// 这次启动以来读完过一轮日志。
    var hasReadUsage: Bool { usageUpdatedAt != nil }
    /// 每个用量来源统计完整到什么时候：列出了它的目录才更新，读不了时保留原值。
    private var usageAsOf: [String: Date] {
        didSet { defaults.set(usageAsOf, forKey: Self.usageAsOfKey) }
    }
    private static let usageAsOfKey = "pb.usageAsOf"
    private static let quotaGroupsKey = "pb.quotaGroups"
    private static let machineAliasesKey = "pb.machineAliases"
    private static let timeZoneKey = "pb.timeZone"
    /// 已移除、统计还没删的来源。和扫描排队，免得正在跑的一轮又写回来。
    private var usageDeletions: [String] = []
    /// 上次设备列表里有哪几台。
    private var shownDevices = Set<String>()
    private var refreshTask: Task<Void, Never>?
    private var carouselTask: Task<Void, Never>?

    var onMenuBarNeedsUpdate: (() -> Void)?
    var onAppearanceChange: (() -> Void)?

    init(
        defaults: UserDefaults = .standard, quotaStore: QuotaStore? = nil,
        usageSources: UsageSourceConfig = .load(), usageDatabaseURL: URL = UsageStore.defaultURL,
        sync: SyncCenter? = nil, notifier: (any Notifier)? = nil
    ) {
        self.defaults = defaults
        self.usageSources = usageSources
        let quotaStore = quotaStore ?? QuotaStore()
        self.quotaStore = quotaStore
        self.usageDatabaseURL = usageDatabaseURL
        devicesDatabaseURL = usageDatabaseURL.deletingLastPathComponent().appending(path: "devices.sqlite") // 两个库总是放在一起
        statusFileURL = usageDatabaseURL.deletingLastPathComponent().appending(path: "status.json")
        writesStatusFile = defaults.bool(forKey: "pb.statusFile")
        self.sync = sync ?? SyncCenter(defaults: defaults, usageURL: usageDatabaseURL, devicesURL: devicesDatabaseURL, history: quotaStore.historyStore)
        updates = AppUpdater(defaults: defaults)
        alerts = QuotaAlerts(defaults: defaults, notifier: notifier ?? SystemNotifier.shared)
        statusBarLocalOnly = defaults.bool(forKey: "pb.statusBarLocalOnly")
        usageAsOf = defaults.dictionary(forKey: Self.usageAsOfKey) as? [String: Date] ?? [:]
        quotaGroups = (defaults.dictionary(forKey: Self.quotaGroupsKey) as? [String: String] ?? [:]).reduce(into: [:]) { groups, item in
            let parts = item.key.split(separator: " ").map(String.init)
            groups[SyncMember(device: parts[0], ref: parts[1])] = item.value
        }
        machineAliases = defaults.dictionary(forKey: Self.machineAliasesKey) as? [String: String] ?? [:]
        // 这台系统不认识的时区按跟随系统处理。
        timeZoneID = defaults.string(forKey: Self.timeZoneKey).flatMap { TimeZone(identifier: $0) == nil ? nil : $0 }
        statusBarItems = StatusBarItem.load(from: defaults)
        statusBarPins = QuotaPin.load(from: defaults)
        quotaNames = QuotaNames.load(from: defaults)
        appearanceMode = defaults.string(forKey: "pb.appearance").flatMap(AppearanceMode.init) ?? .system
        // 清除后存的是 JSON 的 null，和“从没设置过”区分开。
        hotKey = defaults.data(forKey: Self.hotKeyKey).map { try? JSONDecoder().decode(HotKey?.self, from: $0) } ?? .standard

        let savedCount = defaults.integer(forKey: "pb.menuBarCount")
        self.menuBarCount = MenuBarWindow.sizes.contains(savedCount) ? savedCount : 3
        self.menuBarRotates = defaults.bool(forKey: "pb.menuBarRotates")

        let savedCarousel = defaults.integer(forKey: "pb.carouselInterval")
        self.carouselIntervalSeconds = savedCarousel > 0 ? savedCarousel : 6

        quotaStore.onChange = { [weak self] in
            self?.rememberNames()
            self?.onMenuBarNeedsUpdate?()
            self?.updateStatusFile()
        }
        alerts.entries = { [quotaStore] in quotaStore.entries } // 只看本机读到的，不看别的电脑同步来的
        alerts.calendar = { [weak self] in self?.calendar ?? .current }
        quotaStore.onRefreshed = { [alerts] in await alerts.check() }
        self.sync.localState = { [weak self] in self?.localSyncState ?? SyncState(scannedAt: nil, sources: [], usage: []) }
        quotaStore.isSyncing = { [weak self] in self?.sync.isOn == true }
        self.sync.onChange = { [weak self] in self?.devicesChanged() }
        if !writesStatusFile { updateStatusFile() } // 上次关闭时可能没有权限删除。
    }

    func start() {
        Task {
            await refreshAll()
        }
        Task { await sync.resume() }
        Task { await alerts.resume() }
        restartRefreshTimer()
        restartCarouselTimer()
        observeSystemWake()
    }

    private func observeSystemWake() {
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.sync.pullNow()
                await self?.refreshAll()
            }
        }
        // 出差换了时区：跟随系统时，今天马上按新的零点重新算。
        NotificationCenter.default.addObserver(forName: .NSSystemTimeZoneDidChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.reloadUsageSoon() }
        }
    }

    /// 界面和统计都用它分天、写钟点。
    var calendar: Calendar {
        var calendar = Calendar.current
        if let zone = timeZoneID.flatMap(TimeZone.init(identifier:)) { calendar.timeZone = zone }
        return calendar
    }

    /// 用户点菜单栏图标打开弹窗时：额度按各自的间隔刷新，本机用量超过 8 秒没更新就重新读。
    func refreshOnPopoverOpen() async {
        sync.pullNow()
        await refreshAll(usageMaxAge: 8)
    }

    /// `force`：手动点刷新时为 true，额度来源可以跳过普通的最小间隔（限流和 Claude 的 15 分钟仍然遵守）。
    /// 用量单独跑：首次读取历史日志较久，不能拖住额度。
    func refreshAll(force: Bool = false, usageMaxAge: TimeInterval = 0) async {
        let usageAge = usageUpdatedAt.map { Date().timeIntervalSince($0) } ?? .infinity
        if usageAge >= usageMaxAge { Task { await refreshUsage() } }

        guard !isRefreshing else {
            await quotaStore.refreshAll(force: false)
            return
        }
        isRefreshing = true
        lastError = nil
        await quotaStore.refreshAll(force: force)
        lastUpdated = Date()
        isRefreshing = false
        onMenuBarNeedsUpdate?()
    }

    /// 读取变化的日志并更新用量页。`rereadAll`：手动“重新扫描”。
    /// 期间来源配置又变了，就紧接着再跑一轮。
    func refreshUsage(rereadAll: Bool = false) async {
        guard usageScan == nil else { return }
        usageScan = UsageScanner.Progress(done: 0, total: 0)
        defer { usageScan = nil }
        var rereadAll = rereadAll
        var sources: [UsageSource]
        repeat {
            sources = usageSources.enabled()
            do {
                try await runUsageRound(sources, rereadAll: rereadAll)
            } catch {
                lastError = LocalizedMessage("usage.updateFailed", ["reason": LocalizedMessage(error)])
                return // 没做完的下次刷新再做
            }
            rereadAll = false
        } while sources != usageSources.enabled() || !usageDeletions.isEmpty
    }

    private func runUsageRound(_ sources: [UsageSource], rereadAll: Bool) async throws {
        let engine = try usageEngine()
        for id in usageDeletions {
            try await engine.scanner.delete(sourceID: id)
            usageDeletions.removeAll { $0 == id }
            usageAsOf[id] = nil
        }
        try await reloadUsage(engine.reader)

        let startedAt = Date()
        let (updates, continuation) = AsyncStream.makeStream(of: UsageScanner.Progress.self, bufferingPolicy: .bufferingNewest(1))
        let scan = Task {
            defer { continuation.finish() }
            return try await engine.scanner.scan(sources, rereadAll: rereadAll) { continuation.yield($0) }
        }
        var lastReload = Date()
        for await progress in updates {
            usageScan = progress
            // 首次读取历史时边读边显示。
            if Date().timeIntervalSince(lastReload) > 2 {
                try await reloadUsage(engine.reader)
                lastReload = Date()
            }
        }
        usageUnreadable = try await scan.value
        usageUpdatedAt = startedAt
        for source in sources where usageUnreadable[source.id] == nil { usageAsOf[source.id] = startedAt }
        try await reloadUsage(engine.reader)
    }

    private func usageEngine() throws -> (scanner: UsageScanner, reader: UsageReader) {
        if let openedUsageEngine { return openedUsageEngine }
        let engine = try (scanner: UsageScanner(databaseURL: usageDatabaseURL), reader: UsageReader(databaseURL: usageDatabaseURL, devicesURL: devicesDatabaseURL))
        openedUsageEngine = engine
        return engine
    }

    private func reloadUsage(_ reader: UsageReader, now: Date = Date(), calendar: Calendar? = nil) async throws {
        let calendar = calendar ?? self.calendar
        let fleet = fleet, scope = usageScope, project = usageProject, statusScope: UsageMerge.Scope = statusBarLocalOnly && fleet.isSyncing ? .device(sync.me) : .all
        usageStatus = try await reader.status()
        try await loadPeriod(reader, now: now, calendar: calendar)
        let shown = try await reader.summary(fleet, scope: scope, project: project, scannedAt: scannedAt(scope), now: now, calendar: calendar)
        let status = scope == statusScope && project == nil ? shown : try await reader.summary(fleet, scope: statusScope, scannedAt: scannedAt(statusScope), now: now, calendar: calendar)
        guard fleet.devices == self.fleet.devices else { return } // 期间移除了机器，后面那次会更新
        statusUsage = status
        if scope == usageScope, project == usageProject { usage = shown } // 期间又切换了的话，后面那次会更新
        usageRevision &+= 1
        onMenuBarNeedsUpdate?()
        updateStatusFile()
    }

    /// 选了本月、上月或自选日期时，按同样的电脑和项目合计那段时间。
    private func loadPeriod(_ reader: UsageReader, now: Date, calendar: Calendar) async throws {
        let period = usagePeriod, fleet = fleet, scope = usageScope, project = usageProject
        if case .recent = period { return }
        let summary = try await reader.summary(fleet, scope: scope, project: project, period: period, scannedAt: nil, now: now, calendar: calendar)
        // 期间又切换了的话，后面那次会更新。
        guard period == usagePeriod, scope == usageScope, project == usageProject, calendar.timeZone == self.calendar.timeZone, fleet.devices == self.fleet.devices else { return }
        periodUsage = (period, summary)
    }

    private func reloadPeriodSoon() {
        Task {
            do {
                try await loadPeriod(usageEngine().reader, now: Date(), calendar: calendar)
            } catch {
                lastError = LocalizedMessage("usage.updateFailed", ["reason": LocalizedMessage(error)])
            }
        }
    }

    /// 切换范围、收到别的机器的数据后，不重新扫描，只重新合计。
    private func reloadUsageSoon() {
        Task {
            do {
                try await reloadUsage(usageEngine().reader)
            } catch {
                lastError = LocalizedMessage("usage.updateFailed", ["reason": LocalizedMessage(error)])
            }
        }
    }

    /// 用量页正在看的内容导出成 CSV：同样的时间范围、电脑和项目。
    func usageCSV() async throws -> (name: String, data: Data) {
        // 先重新合计一遍，免得从上次刷新到现在的用量只出现在文件里、不在界面上。
        let reader = try usageEngine().reader
        let now = Date(), calendar = calendar, period = usagePeriod, zone = calendar.timeZone
        try await reloadUsage(reader, now: now, calendar: calendar)
        let devices = [(id: sync.me, name: sync.deviceName)] + sync.devices.map { (id: $0.id, name: $0.title) }
        let names = Dictionary(uniqueKeysWithValues: devices.map { device in
            let isUnique = devices.count { $0.name == device.name } == 1
            return (device.id, isUnique ? device.name : "\(device.name) (\(device.id.prefix(4)))")
        })
        let rows = try await reader.export(fleet, scope: usageScope, project: usageProject, period: period, now: now, calendar: calendar, names: names)
        let style = Date.ISO8601FormatStyle(timeZone: zone).year().month().day()
        let bounds = period.bounds(now: now, calendar: calendar)
        let dates = Set([bounds.first, bounds.last].map { $0.noon(calendar).formatted(style) }).sorted().joined(separator: "_")
        return ("PulseBar-\(dates).csv", UsageExport.csv(rows, header: UsageExport.header, timeZone: zone))
    }

    // MARK: - 几台机器

    /// 内容超出协议限制、没有同步的请求数，显示在设备页。
    func unsyncableRequests() async -> Int {
        do { return try await usageEngine().reader.unsyncableRequests() } catch { return 0 } // 只是提示，库读不了时别处已经报错
    }

    private func devicesChanged() {
        // 有机器移除了：算好的数据里有它的，不能再显示。
        let devices = Set(sync.devices.map(\.id)), known = devices.union([sync.me])
        if !shownDevices.isSubset(of: devices) { (trends, usage, statusUsage, periodUsage) = ([:], .empty, .empty, nil) }
        shownDevices = devices
        if sync.isOn { quotaStore.identifyAccounts() }
        // 移除的机器、退出以后的全部手动归卡都不留。
        let kept = sync.isOn ? quotaGroups.filter { member, key in
            // 键是“厂商 账号”或“设备 来源”，后一种可能指着移除的机器。
            let owner = String(key.prefix { $0 != " " })
            return known.contains(member.device) && (known.contains(owner) || ProviderRegistry.provider(owner) != nil)
        } : [:]
        if kept.count < quotaGroups.count {
            quotaGroups = kept
            saveGroups()
        }
        let aliases = machineAliases.filter { known.contains($0.key) }
        if aliases.count < machineAliases.count { saveAliases(aliases) }
        // 正在看的那台被移除了，或者退出了同步。
        if case let .device(id) = usageScope, id != sync.me || !sync.isOn, !sync.devices.contains(where: { $0.id == id }) { usageScope = .all }
        rememberNames()
        onMenuBarNeedsUpdate?()
        reloadUsageSoon()
    }

    /// 参加统计的全部用量来源。
    private var fleet: UsageFleet {
        var fleet = UsageFleet(me: sync.me, local: usageSources.enabled(), asOf: usageAsOf)
        guard sync.isOn else { return fleet }
        fleet.isSyncing = true
        let builtIn = usageSources.all().filter(\.isBuiltIn)
        for device in sync.devices { fleet.add(device, builtIn: builtIn) }
        return fleet
    }

    /// 当前速率算到什么时候：只看在线的机器，取其中最早的，免得把还没收到的当成没有。
    private func scannedAt(_ scope: UsageMerge.Scope) -> Date? {
        func remote(_ device: SyncDevice) -> Date? { device.state?.scannedAt.map { Date(milliseconds: Int($0)) } }
        let online = sync.devices.filter { sync.links[$0.id] == .online }
        if case let .device(id) = scope, id != sync.me { return online.first { $0.id == id }.flatMap(remote) }
        guard scope == .all, let mine = usageUpdatedAt else { return usageUpdatedAt }
        return ([mine] + online.compactMap(remote)).min()
    }

    /// 额度页的卡片，按订阅页上的顺序：同一账号只有一张，不管在几台机器上。没打开同步时就是本机的来源。
    var entries: [QuotaStore.Entry] {
        var entries = merged(quotaStore.displayEntries), names = quotaNames
        let distinct = names.names(for: entries, order: quotaStore.sources.map(\.id))
        for index in entries.indices { entries[index].distinctName = distinct[entries[index].id] }
        return entries
    }

    /// 打开同步时，和别的电脑上同一账号的合成一张。
    private func merged(_ local: [QuotaStore.Entry]) -> [QuotaStore.Entry] {
        guard sync.isOn else { return local }
        return QuotaMerger(me: sync.me, localName: sync.deviceName, devices: sync.devices, links: sync.links, overrides: quotaGroups, now: Date())
            .entries(local, usageLinks: quotaStore.usageLinks(usageSources))
    }

    /// 用户没拖动过顺序时，剩余最少的在前；拖动过就完全按用户的。
    var subscriptionEntries: [QuotaStore.Entry] {
        let entries = entries.filter { $0.kind == .subscription }, now = Date()
        return quotaStore.displayOrder.isEmpty ? entries.sorted { ($0.tightestRemaining(at: now) ?? 101) < ($1.tightestRemaining(at: now) ?? 101) } : entries
    }
    /// 余额和花费：各占一行，排在有窗口的后面。
    var moneyEntries: [QuotaStore.Entry] { entries.filter { $0.kind != .subscription } }
    /// 面板上从上到下的顺序。
    var panelEntries: [QuotaStore.Entry] { subscriptionEntries + moneyEntries }

    /// 让这张卡和另一张合成一张；`nil` 表示拆开，每个来源各一张。
    func group(_ entry: QuotaStore.Entry, with other: QuotaStore.Entry?) {
        for member in entry.merged?.members ?? [] { quotaGroups[member] = other?.merged?.key ?? "\(member.device) \(member.ref)" }
        // 对方那张卡也固定在这个键上：它以后认出了账号，自动归卡的键会变。
        if let other = other?.merged { for member in other.members { quotaGroups[member] = other.key } }
        saveGroups()
    }

    /// 恢复成按账号自动归卡。
    func resetGroup(_ entry: QuotaStore.Entry) {
        for member in entry.merged?.members ?? [] { quotaGroups[member] = nil }
        saveGroups()
    }

    /// 留空就是清除。
    func setMachineAlias(_ input: String, for device: String) {
        var aliases = machineAliases
        aliases[device] = StatusFile.Machine.alias(input)
        saveAliases(aliases)
        updateStatusFile()
    }

    private func saveAliases(_ aliases: [String: String]) {
        machineAliases = aliases
        defaults.set(aliases, forKey: Self.machineAliasesKey)
    }

    private func saveGroups() {
        defaults.set(Dictionary(uniqueKeysWithValues: quotaGroups.map { ("\($0.key.device) \($0.key.ref)", $0.value) }), forKey: Self.quotaGroupsKey)
        usageRevision &+= 1
        onMenuBarNeedsUpdate?()
    }

    private var localSyncState: SyncState {
        SyncState(me: sync.me, scannedAt: usageUpdatedAt, sources: quotaStore.sources, states: quotaStore.states, links: quotaStore.usageLinks(usageSources),
                  usage: usageSources, asOf: usageAsOf)
    }

    // MARK: - 每日变化

    /// 关联到这个额度来源、而且开着的用量来源。
    func linkedUsageSources(_ entry: QuotaStore.Entry) -> Set<SyncMember> {
        let links = entry.merged?.links ?? Set((quotaStore.usageLinks(usageSources)[entry.id] ?? []).map { SyncMember(device: sync.me, ref: SyncID.source(device: sync.me, local: $0)) })
        return links.intersection(fleet.sources.keys)
    }

    /// 其中用户在订阅里明确选过的，不是默认关联的。
    private func chosenUsageSources(_ entry: QuotaStore.Entry) -> Set<SyncMember> {
        let links = linkedUsageSources(entry)
        guard let merged = entry.merged else { return entry.source.usageSourceIDs == nil ? [] : links }
        return merged.chosenLinks.intersection(links)
    }

    /// 详情页的各期历史；几台机器合并的要等每日变化一起算好。
    func historyOverview(for entry: QuotaStore.Entry, now: Date) -> QuotaHistoryStore.Overview {
        guard entry.merged?.needsMerge == true else { return quotaStore.historyOverview(for: entry, now: now) }
        return trends[entry.id]?.overview ?? ([], [])
    }

    /// 读出记录并推算。读库和计算都不在主线程。
    func loadTrend(for entry: QuotaStore.Entry, now: Date = Date(), calendar: Calendar? = nil) async {
        let calendar = calendar ?? self.calendar
        var data = QuotaTrendData(now: now, calendar: calendar)
        do {
            if let merged = entry.merged, merged.needsMerge {
                data = try await mergedTrend(entry, merged, now: now, calendar: calendar)
            } else {
                data = try await Self.trendData(historyStore: quotaStore.historyStore, id: entry.id, now: now, calendar: calendar, usageAsOf: usageAsOf(for: entry))
            }
            try await addUsage(to: &data, entry: entry, now: now, calendar: calendar)
        } catch {
            data.error = LocalizedMessage(error)
        }
        if !Task.isCancelled { trends[entry.id] = data }
    }

    /// “1%”算到关联的各个用量来源里最早的那个；有一个还没统计过就不给，免得数字偏小。
    private func usageAsOf(for entry: QuotaStore.Entry) -> Date? {
        guard entry.merged != nil else { return usageUpdatedAt }
        let fleet = fleet, times = linkedUsageSources(entry).map { fleet.sources[$0]!.asOf }
        return times.contains(nil) ? nil : times.compactMap { $0 }.min()
    }

    private func mergedTrend(_ entry: QuotaStore.Entry, _ merged: MergedQuota, now: Date, calendar: Calendar) async throws -> QuotaTrendData {
        let reader = try usageEngine().reader
        let locals = Dictionary(uniqueKeysWithValues: quotaStore.sources.map { (SyncID.source(device: sync.me, local: $0.id.uuidString), $0.id) })
        var sources: [HistoryMerge.Source] = []
        for member in merged.members {
            if member.device != sync.me {
                sources.append(try await reader.history(member, now: now))
            } else if let id = locals[member.ref] {
                sources.append(try await quotaStore.historyStore.mergeSource(id, member: member, now: now))
            }
        }
        return await Self.mergedTrendData(sources, entry: entry, now: now, calendar: calendar, usageAsOf: usageAsOf(for: entry))
    }

    private nonisolated static func mergedTrendData(
        _ sources: [HistoryMerge.Source], entry: QuotaStore.Entry, now: Date, calendar: Calendar, usageAsOf: Date?
    ) async -> QuotaTrendData {
        let curves = HistoryMerge.samples(sources, now: now)
        var data = QuotaTrendData(samples: curves, now: now, calendar: calendar, usageAsOf: usageAsOf)
        data.overview = HistoryMerge.overview(sources, curves: curves, entryID: entry.id, providerID: entry.source.providerID,
                                              currentWindows: entry.historyWindows, now: now)
        return data
    }

    private func addUsage(to data: inout QuotaTrendData, entry: QuotaStore.Entry, now: Date, calendar: Calendar) async throws {
        let providerID = entry.source.providerID, sources = linkedUsageSources(entry)
        var fleet = fleet
        fleet.chosen = chosenUsageSources(entry)
        guard !sources.isEmpty else { return }
        let reader = try usageEngine().reader
        // 过了零点或换了时区：用量也从请求的 UTC 时间重新分天，和额度用同一套零点。
        if usage.context != data.context { try await reloadUsage(reader, now: now, calendar: calendar) }
        // 有别的机器时，要先定下这张卡的范围再去重，不能从总合计里挑。
        // 用量页正只看某一台、某个项目时，也不能用。用户明确选过 OpenCode 时，看不出渠道的归法和用量页不同，也另算。
        let isShared = fleet.hasRemote(in: .all) || fleet.chosen.contains { fleet.sources[$0]!.recordsChannel } || usageScope != .all || usageProject != nil, scope = UsageMerge.Scope.members(sources)
        let summary = isShared ? try await reader.summary(fleet, scope: scope, scannedAt: nil, now: now, calendar: calendar) : usage
        let displays = isShared ? nil : Set(sources.map { fleet.sources[$0]!.display.id })
        if fleet.hasRemote(in: scope) {
            data.shares = try await reader.shares(fleet, scope: scope, since: data.days[0].milliseconds) { UsageLink.includes(model: $0, channel: $1, providerID: providerID, windowID: nil) }
            data.waitingFor = waitingDevices(sources, fleet)
        }
        for windowID in entry.historyWindows.map(\.id) + [nil] {
            let daily = summary.daily(sources: displays, calendar: calendar) { UsageLink.includes(model: $0, channel: $1, providerID: providerID, windowID: windowID) }
            if !daily.isEmpty { data.usage[windowID ?? ""] = daily }
        }
        // 期间又换了时区或移除了机器时，手上的汇总对不上，后面那次更新会再来一遍。
        if summary.context == data.context {
            data.linked = try await reader.linked(fleet, scope: scope, summary: summary, sources: displays, providerID: providerID)
        }

        // 还要按时间段合计的 token：“1%”，和 5 小时窗口的每一轮。
        // 第一版只有 Claude 按最近涨的点算并比较变化。
        let byPoint = providerID == "claude"
        let points = byPoint ? data.windows.flatMap { id, trend in trend.gainedPoints.map { (id: id, point: $0) } } : []
        let estimates = byPoint ? [] : data.windows.compactMap { id, trend in trend.span.map { (id: id, span: $0) } }
            .filter { $0.span.gain >= QuotaTrendData.minimumGain }
        let rounds = (data.overview ?? quotaStore.historyOverview(for: entry, now: now)).short
            .filter { data.usage[$0.windowID] != nil }
            .flatMap { history in
                Dictionary((history.rounds + history.recent).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }).values
                    .map { (windowID: history.windowID, round: $0) }
            }
        func span(_ start: Date, _ end: Date, _ windowID: String) -> UsageStore.Span {
            UsageStore.Span(range: start.milliseconds..<max(start.milliseconds, end.milliseconds)) {
                UsageLink.includes(model: $0, channel: $1, providerID: providerID, windowID: windowID)
            }
        }
        let totals = try await reader.totals(
            of: estimates.map { span($0.span.start, $0.span.end, $0.id) } + points.map { span($0.point.start, $0.point.end, $0.id) }
                + rounds.map { span($0.round.startAt, $0.round.endAt, $0.windowID) },
            fleet, scope: scope
        )
        for (estimate, total) in zip(estimates, totals) where total.tokens > 0 {
            data.perPoint[estimate.id] = total.divided(by: estimate.span.gain)
        }
        let gained = zip(points, totals.dropFirst(estimates.count)).map { item, total in (id: item.id, usage: total.divided(by: Double(item.point.sharedBy))) }
        for (id, usage) in Dictionary(grouping: gained, by: \.id) {
            guard let estimate = PointEstimate(usage.map(\.usage)) else { continue }
            data.perPoint[id] = estimate.perPoint
            data.pointEstimates[id] = estimate
        }
        for (item, total) in zip(rounds, totals.dropFirst(estimates.count + points.count)) { data.rounds[item.round.id] = total }
    }

    /// 用量比本机旧 30 分钟以上的机器：合计还缺它们最近的部分。
    private func waitingDevices(_ sources: Set<SyncMember>, _ fleet: UsageFleet) -> [String] {
        let limit = (usageUpdatedAt ?? Date()).addingTimeInterval(-30 * 60)
        let late = Set(sources.filter { $0.device != sync.me && (fleet.sources[$0]!.asOf ?? .distantPast) < limit }.map(\.device))
        return sync.devices.filter { late.contains($0.id) }.map(\.title)
    }

    private nonisolated static func trendData(
        historyStore: QuotaHistoryStore, id: UUID, now: Date, calendar: Calendar, usageAsOf: Date?
    ) async throws -> QuotaTrendData {
        QuotaTrendData(samples: try await historyStore.samples(id, now: now), now: now, calendar: calendar, usageAsOf: usageAsOf)
    }

    // MARK: - 用量来源配置

    func addUsageSource(path: String, name: String, brandID: String) throws {
        try changeUsageSources { try $0.add(path: path, name: name, brandID: brandID) }
    }

    func updateUsageSource(_ id: String, name: String, brandID: String) throws {
        try changeUsageSources { $0.update(id, name: name, brandID: brandID) }
    }

    func setUsageSource(_ id: String, enabled: Bool) throws {
        try changeUsageSources { config in
            if enabled { config.disabled.remove(id) } else { config.disabled.insert(id) }
        }
    }

    /// 连同统计一起删，不动原日志。
    func removeUsageSource(_ id: String) throws {
        try changeUsageSources { $0.remove(id) }
        usageDeletions.append(id)
    }

    private func changeUsageSources(_ change: (inout UsageSourceConfig) throws -> Void) throws {
        var config = usageSources
        try change(&config)
        try config.save()
        usageSources = config
        Task { await refreshUsage() }
    }

    // MARK: - 快捷键

    private static let hotKeyKey = "pb.hotKey"

    /// 换快捷键并保存。注册不了就保持原来的，返回原因。
    func setHotKey(_ new: HotKey?) -> LocalizedMessage? {
        do {
            try HotKeyCenter.shared.register(new)
        } catch {
            resumeHotKey()
            return LocalizedMessage(error)
        }
        hotKey = new
        hotKeyError = nil
        defaults.set(try! JSONEncoder().encode(new), forKey: Self.hotKeyKey) // 只有数字和文字，不会编码失败
        return nil
    }

    func pauseHotKey() { try? HotKeyCenter.shared.register(nil) }

    /// 按保存的设置注册；启动时和取消录制后调用。
    func resumeHotKey() {
        do {
            try HotKeyCenter.shared.register(hotKey)
            hotKeyError = nil
        } catch {
            hotKeyError = LocalizedMessage(error)
        }
    }

    // MARK: - 状态栏内容

    /// 状态栏里的一个额度位。
    struct QuotaSlot {
        /// 来源的称呼；不在了的用最近一次的。
        var name: String { entry?.name ?? pin!.title }
        /// 只有固定的窗口才可能没有：来源不在了。
        let entry: QuotaStore.Entry?
        /// 还没读到过，或者固定的窗口现在给不出来时为 nil。
        let reading: WindowReading?
        var pin: QuotaPin?
        var problem: QuotaPin.Problem?
    }

    // MARK: 固定的窗口

    /// 这个窗口固定了没有：编号变了、卡合并过，认的都是同一个。菜单打勾、新增、取消都看它。
    func pins(of window: QuotaWindow, in entry: QuotaStore.Entry) -> [QuotaPin] {
        statusBarPins.filter { entry.contains($0.source, me: sync.me) && $0.find(in: entry.historyWindows)?.id == window.id }
    }

    func unpin(_ pins: [QuotaPin]) {
        let ids = Set(pins.map(\.id))
        statusBarPins.removeAll { ids.contains($0.id) }
    }

    func pin(_ window: QuotaWindow, of entry: QuotaStore.Entry) {
        guard pins(of: window, in: entry).isEmpty else { return }
        statusBarPins.append(QuotaPin(source: entry.id, window: window.id, label: window.label, duration: window.duration, account: account(of: entry, source: entry.id),
                                      provider: entry.source.providerID, title: entry.name))
        rememberNames()
    }

    func movePin(_ id: String, by step: Int) {
        guard let from = statusBarPins.firstIndex(where: { $0.id == id }), statusBarPins.indices.contains(from + step) else { return }
        statusBarPins.swapAt(from, from + step)
    }

    /// 只有读本机登录的才比：填 key 的，标识是从 key 算的，换一把 key 还是同一个账号。
    private func account(of entry: QuotaStore.Entry, source: UUID) -> String? {
        entry.descriptor.readsLocalLogin ? entry.account(of: source, me: sync.me) : nil
    }

    /// 记住给过的编号；固定的跟着改名，以后来源删掉了还说得清是哪个。固定时还不知道账号的，知道了就补上。
    private func rememberNames() {
        var names = quotaNames
        let entries = entries
        _ = names.names(for: entries, order: quotaStore.sources.map(\.id))
        if names != quotaNames {
            quotaNames = names
            names.save(to: defaults)
        }
        let updated = statusBarPins.map { pin in
            guard let entry = entries.first(where: { $0.contains(pin.source, me: sync.me) }) else { return pin }
            var pin = pin
            pin.title = entry.name
            pin.account = pin.account ?? account(of: entry, source: pin.source)
            return pin
        }
        if updated != statusBarPins { statusBarPins = updated }
    }

    /// 固定的窗口现在的情况，和 `statusBarPins` 一一对应。
    func pinnedSlots(at now: Date = Date()) -> [QuotaSlot] {
        let entries = entries
        return statusBarPins.map { pin in
            guard let entry = entries.first(where: { $0.contains(pin.source, me: sync.me) }) else { return QuotaSlot(entry: nil, reading: nil, pin: pin, problem: .removed) }
            if let old = pin.account, let new = account(of: entry, source: pin.source), old != new { return QuotaSlot(entry: entry, reading: nil, pin: pin, problem: .accountChanged) }
            let window = pin.find(in: entry.historyWindows)
            return QuotaSlot(entry: entry, reading: window.flatMap { entry.reading(of: $0, at: now) }, pin: pin, problem: window == nil && entry.state.snapshot != nil ? .windowMissing : nil)
        }
    }

    // MARK: 自动挑选的

    /// 读到过额度的订阅来源：现在的值在前，最紧的在前；上次的值、待刷新的依次排在后面。
    func menuBarCandidates(at now: Date = Date()) -> [(entry: QuotaStore.Entry, reading: WindowReading)] {
        subscriptionEntries.compactMap { entry in
            // 所属机器早就离线的，旧的低额度不能一直占着位置。
            if let merged = entry.merged, merged.isRemote, !merged.devices.contains(where: \.isRecent) { return nil }
            return entry.tightestReading(at: now).map { (entry, $0) }
        }.sorted { ($0.reading.state, $0.reading.window.remainingPercent) < ($1.reading.state, $1.reading.window.remainingPercent) }
    }

    var menuBarEligibleEntries: [QuotaStore.Entry] { menuBarCandidates().map(\.entry) }

    /// 状态栏现在显示的额度位，和还有多少个在后面轮换。固定的先占位置，然后是现在的值，旧的只用剩下的：
    /// 刷新失败留下来的 3% 不能挤掉现在的 30%。固定过窗口的来源不再另占一格，那个窗口现在给不出数也一样。
    /// `size`、`start`：几个位置、轮换到第几个，不写就按设置。
    func quotaSlots(at now: Date = Date(), size: Int? = nil, start: Int? = nil) -> (shown: [QuotaSlot], rotating: (total: Int, size: Int)?) {
        let pinned = pinnedSlots(at: now), taken = Set(pinned.compactMap { $0.entry?.id })
        let candidates = menuBarCandidates(at: now).filter { !taken.contains($0.entry.id) }.map { QuotaSlot(entry: $0.entry, reading: $0.reading) }
        let groups = [pinned, candidates.filter { $0.reading?.state == .current }, candidates.filter { $0.reading?.state != .current }]
        let filled = MenuBarWindow.fill(groups.map(\.count), size: size ?? menuBarCount, start: start ?? (menuBarRotates ? carouselIndex : 0))
        return (filled.picked.map { groups[$0.group][$0.index] }, filled.rotating)
    }

    /// 状态栏现在要画的内容；空的时候显示默认图标。
    var statusStrip: [StatusStrip.Segment] {
        statusBarItems.filter(\.isOn).flatMap { item -> [StatusStrip.Segment] in
            switch item.kind {
            case .quota:
                let now = Date()
                return quotaSlots(at: now).shown.map { $0.segment(at: now, among: statusBarPins) }
            case .tokens: return [.metric(value: statusBarMetric(.tokens), name: t("statusBar.today"))]
            case .tpm, .rpm: return [.metric(value: statusBarMetric(item.kind), name: item.kind.title)]
            }
        }
    }

    /// 鼠标停在状态栏图标上时，逐个写清是哪个来源的哪个窗口、现在是多少；旧的写上次什么时候读到、为什么没更新。
    var statusStripTip: String? {
        guard statusBarItems.contains(where: { $0.kind == .quota && $0.isOn }) else { return nil }
        let now = Date(), lines = quotaSlots(at: now).shown.map { $0.tip(at: now) }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    /// 用量项的当前数值，和用量页一致；还没统计出来时为“—”。
    func statusBarMetric(_ kind: StatusBarKind) -> String {
        switch kind {
        case .quota: return ""
        case .tokens: return statusUsage.days.isEmpty ? "—" : MetricFormat.tokens(statusUsage.totals(last: 1).tokens)
        case .tpm: return statusUsage.rates.map { MetricFormat.tpm($0.current.tpm) } ?? "—"
        case .rpm: return statusUsage.rates.map { MetricFormat.rpm($0.current.rpm) } ?? "—"
        }
    }

    // MARK: - 状态文件

    /// 和面板上的卡片、状态栏上的今日用量同一份数据。先后固定按添加顺序：脚本可能只取某家的第一个，不能随额度或拖动换成别的账号。
    var statusFile: StatusFile {
        StatusFile(me: sync.me, aliases: machineAliases, entries: merged(quotaStore.entries), usage: statusUsage, usageReadAt: usageUpdatedAt, calendar: calendar, now: Date(), includeBalances: includesStatusBalances)
    }

    /// 升级时可能有旧版导出却没有身份记录。只在用户明确关闭后检查，默认关闭时不碰文件。
    private static let statusCleanupKey = "pb.statusFileUnverified"

    private func updateStatusFile() {
        let key = "pb.statusFileIdentity"
        do {
            if writesStatusFile {
                let identity = try statusFile.write(to: statusFileURL)
                defaults.set(identity, forKey: key)
            } else {
                let identity = defaults.string(forKey: key)
                guard identity != nil || defaults.bool(forKey: Self.statusCleanupKey) else { return }
                let removed = try StatusFile.revoke(at: statusFileURL, matching: identity)
                if identity != nil { defaults.removeObject(forKey: key) }
                if !removed {
                    defaults.set(true, forKey: Self.statusCleanupKey)
                    statusFileError = LocalizedMessage("settings.statusFile.unverified")
                    return
                }
            }
            defaults.removeObject(forKey: Self.statusCleanupKey)
            statusFileError = nil
        } catch {
            // 已认领的文件删除失败时保留身份，重启或数据变化时再试。
            let reason = LocalizedMessage(error)
            statusFileError = writesStatusFile
                ? LocalizedMessage("settings.statusFile.failed", ["reason": reason])
                : LocalizedMessage("settings.statusFile.retry", ["reason": reason])
        }
    }

    // MARK: - 定时器

    private func restartRefreshTimer() {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                // 每 30 秒巡检一次：单来源可能设了比全局更短的周期（如 1 分钟），各自按到期时间触发。
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled, let self else { break }
                await self.quotaStore.refreshAll(force: false)
                self.onMenuBarNeedsUpdate?() // 没有新结果时，读数也会随时间变旧、过重置点
                self.updates.checkIfDue()
                let usageAge = self.usageUpdatedAt.map { Date().timeIntervalSince($0) } ?? .infinity
                if usageAge >= TimeInterval(max(1, self.refreshIntervalMinutes) * 60) {
                    Task { await self.refreshUsage() }
                }
            }
        }
    }

    private func restartCarouselTimer() {
        carouselTask?.cancel()
        carouselIndex = 0
        guard menuBarRotates else { return }
        let seconds = max(3, carouselIntervalSeconds)
        carouselTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(seconds))
                guard !Task.isCancelled, let self else { break }
                if let rotating = self.quotaSlots().rotating {
                    self.carouselIndex = (self.carouselIndex + rotating.size) % rotating.total
                    self.onMenuBarNeedsUpdate?()
                }
            }
        }
    }
}
