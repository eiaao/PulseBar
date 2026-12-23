import AppKit
import Foundation
import Observation
import SwiftUI

@MainActor
@Observable
final class AppState {
    // MARK: - 数据
    /// 订阅额度：用户在“额度来源”里添加了什么，就只读取和请求什么。
    let quotaStore: QuotaStore
    /// 本机用量（已打开的来源），最近 18 周，按本地日期分天。
    var usage = UsageSummary.empty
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
    var selectedRange: UsageRange = .sevenDays
    /// 轮换到第几个来源，从它开始显示。
    private var carouselIndex = 0

    // MARK: - 用户设置
    /// 面板和配置窗口的外观。
    var appearanceMode: AppearanceMode {
        didSet {
            defaults.set(appearanceMode.rawValue, forKey: "pb.appearance")
            onAppearanceChange?()
        }
    }
    /// 状态栏显示哪几项、按什么顺序。
    var statusBarItems: [StatusBarItem] {
        didSet {
            StatusBarItem.save(statusBarItems, to: defaults)
            onMenuBarNeedsUpdate?()
        }
    }
    /// 菜单栏同时显示几个来源（1–5）。
    var menuBarCount: Int {
        didSet {
            UserDefaults.standard.set(menuBarCount, forKey: "pb.menuBarCount")
            restartCarouselTimer()
            onMenuBarNeedsUpdate?()
        }
    }
    /// 来源比显示数量多时，按间隔换下一组。
    var menuBarRotates: Bool {
        didSet {
            UserDefaults.standard.set(menuBarRotates, forKey: "pb.menuBarRotates")
            restartCarouselTimer()
            onMenuBarNeedsUpdate?()
        }
    }
    var carouselIntervalSeconds: Int {
        didSet {
            UserDefaults.standard.set(carouselIntervalSeconds, forKey: "pb.carouselInterval")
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
    private var openedUsageEngine: (scanner: UsageScanner, reader: UsageReader)?
    /// 上一轮成功的扫描从何时开始：那之前的请求都已入库。
    private var usageUpdatedAt: Date?
    /// 已移除、统计还没删的来源。和扫描排队，免得正在跑的一轮又写回来。
    private var usageDeletions: [String] = []
    private var refreshTask: Task<Void, Never>?
    private var carouselTask: Task<Void, Never>?

    var onMenuBarNeedsUpdate: (() -> Void)?
    var onAppearanceChange: (() -> Void)?

    init(
        defaults: UserDefaults = .standard, quotaStore: QuotaStore? = nil,
        usageSources: UsageSourceConfig = .load(), usageDatabaseURL: URL = UsageStore.defaultURL
    ) {
        self.defaults = defaults
        self.usageSources = usageSources
        let quotaStore = quotaStore ?? QuotaStore()
        self.quotaStore = quotaStore
        self.usageDatabaseURL = usageDatabaseURL
        statusBarItems = StatusBarItem.load(from: defaults)
        appearanceMode = defaults.string(forKey: "pb.appearance").flatMap(AppearanceMode.init) ?? .system
        // 清除后存的是 JSON 的 null，和“从没设置过”区分开。
        hotKey = defaults.data(forKey: Self.hotKeyKey).map { try? JSONDecoder().decode(HotKey?.self, from: $0) } ?? .standard

        let savedCount = UserDefaults.standard.integer(forKey: "pb.menuBarCount")
        self.menuBarCount = MenuBarWindow.sizes.contains(savedCount) ? savedCount : 3
        self.menuBarRotates = UserDefaults.standard.bool(forKey: "pb.menuBarRotates")

        let savedCarousel = UserDefaults.standard.integer(forKey: "pb.carouselInterval")
        self.carouselIntervalSeconds = savedCarousel > 0 ? savedCarousel : 6

        quotaStore.onChange = { [weak self] in self?.onMenuBarNeedsUpdate?() }
    }

    func start() {
        Task {
            await refreshAll()
        }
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
                await self?.refreshAll()
            }
        }
    }

    /// 用户点菜单栏图标打开弹窗时：额度按各自的间隔刷新，本机用量超过 8 秒没更新就重新读。
    func refreshOnPopoverOpen() async {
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
        try await reloadUsage(engine.reader)
    }

    private func usageEngine() throws -> (scanner: UsageScanner, reader: UsageReader) {
        if let openedUsageEngine { return openedUsageEngine }
        let engine = try (scanner: UsageScanner(databaseURL: usageDatabaseURL), reader: UsageReader(databaseURL: usageDatabaseURL))
        openedUsageEngine = engine
        return engine
    }

    private func reloadUsage(_ reader: UsageReader, now: Date = Date(), calendar: Calendar = .current) async throws {
        (usage, usageStatus) = try await reader.load(usageSources.enabled(), scannedAt: usageUpdatedAt, now: now, calendar: calendar)
        usageRevision &+= 1
        onMenuBarNeedsUpdate?()
    }

    // MARK: - 每日变化

    /// 关联到这个额度来源、而且开着的用量来源。
    func linkedUsageSources(_ id: UUID) -> Set<String> {
        Set(quotaStore.usageLinks(usageSources)[id] ?? []).intersection(usageSources.enabled().map(\.id))
    }

    /// 读出记录并推算。读库和计算都不在主线程。
    func loadTrend(for entry: QuotaStore.Entry, now: Date = Date(), calendar: Calendar = .current) async {
        var data = QuotaTrendData(now: now, calendar: calendar)
        do {
            data = try await Self.trendData(historyStore: quotaStore.historyStore, id: entry.id, now: now, calendar: calendar, usageAsOf: usageUpdatedAt)
            try await addUsage(to: &data, entry: entry, now: now, calendar: calendar)
        } catch {
            data.error = LocalizedMessage(error)
        }
        if !Task.isCancelled { trends[entry.id] = data }
    }

    private func addUsage(to data: inout QuotaTrendData, entry: QuotaStore.Entry, now: Date, calendar: Calendar) async throws {
        let providerID = entry.source.providerID, sources = linkedUsageSources(entry.id)
        guard !sources.isEmpty else { return }
        let reader = try usageEngine().reader
        // 过了零点或换了时区：用量也从请求的 UTC 时间重新分天，和额度用同一套零点。
        if usage.context != data.context { try await reloadUsage(reader, now: now, calendar: calendar) }
        for windowID in (entry.state.snapshot?.windows ?? []).map(\.id) + [nil] {
            let daily = usage.daily(sources: sources, calendar: calendar) { UsageLink.includes(model: $0, providerID: providerID, windowID: windowID) }
            if !daily.isEmpty { data.usage[windowID ?? ""] = daily }
        }

        // 还要按时间段合计的 token：当前周期的“1%”，和 5 小时窗口的每一轮。
        let estimates = data.windows.compactMap { id, trend in trend.span.map { (id: id, span: $0) } }
            .filter { $0.span.gain >= QuotaTrendData.minimumGain }
        let rounds = quotaStore.historyOverview(for: entry, now: now).short
            .filter { data.usage[$0.windowID] != nil }
            .flatMap { history in
                Dictionary((history.rounds + history.recent).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }).values
                    .map { (windowID: history.windowID, round: $0) }
            }
        func span(_ start: Date, _ end: Date, _ windowID: String) -> UsageStore.Span {
            UsageStore.Span(range: start.milliseconds..<max(start.milliseconds, end.milliseconds)) {
                UsageLink.includes(model: $0, providerID: providerID, windowID: windowID)
            }
        }
        let totals = try await reader.totals(
            of: estimates.map { span($0.span.start, $0.span.end, $0.id) } + rounds.map { span($0.round.startAt, $0.round.endAt, $0.windowID) },
            sources: sources
        )
        for (estimate, total) in zip(estimates, totals) where total.tokens > 0 {
            data.perPoint[estimate.id] = total.divided(by: estimate.span.gain)
        }
        for (item, total) in zip(rounds, totals.dropFirst(estimates.count)) { data.rounds[item.round.id] = total }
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

    /// 有剩余百分比的订阅来源，最紧的在前。
    var menuBarEligibleEntries: [QuotaStore.Entry] {
        quotaStore.subscriptionEntries.filter { $0.tightestRemaining != nil }
    }

    /// 状态栏现在要画的内容；空的时候显示默认图标。
    var statusStrip: [StatusStrip.Segment] {
        statusBarItems.filter(\.isOn).flatMap { item -> [StatusStrip.Segment] in
            switch item.kind {
            case .quota:
                let eligible = menuBarEligibleEntries
                return MenuBarWindow.indices(start: menuBarRotates ? carouselIndex : 0, size: menuBarCount, total: eligible.count)
                    .map { .quota(providerID: eligible[$0].descriptor.brandID, remaining: eligible[$0].tightestRemaining!) }
            case .tokens: return [.metric(value: statusBarMetric(.tokens), name: t("statusBar.today"))]
            case .tpm, .rpm: return [.metric(value: statusBarMetric(item.kind), name: item.kind.title)]
            }
        }
    }

    /// 用量项的当前数值，和用量页一致；还没统计出来时为“—”。
    func statusBarMetric(_ kind: StatusBarKind) -> String {
        switch kind {
        case .quota: return ""
        case .tokens: return usage.days.isEmpty ? "—" : MetricFormat.tokens(usage.totals(last: 1).tokens)
        case .tpm: return usage.rates.map { MetricFormat.tpm($0.current.tpm) } ?? "—"
        case .rpm: return usage.rates.map { MetricFormat.rpm($0.current.rpm) } ?? "—"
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
                let total = self.menuBarEligibleEntries.count
                if total > self.menuBarCount {
                    self.carouselIndex = (self.carouselIndex + self.menuBarCount) % total
                    self.onMenuBarNeedsUpdate?()
                }
            }
        }
    }
}
