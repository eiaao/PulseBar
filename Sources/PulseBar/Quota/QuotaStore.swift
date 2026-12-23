import Foundation
import Observation

/// 额度来源的唯一状态源：用户添加了哪些来源、每个来源最近一次的结果、什么时候能再请求。
/// 没添加的厂商不会被读取或请求。
@MainActor
@Observable
final class QuotaStore {
    struct SourceState: Codable, Equatable {
        var snapshot: ProviderSnapshot?
        var error: LocalizedMessage?
        var errorIsAuth = false
        var lastAttempt: Date?
        var retryAt: Date?
        var isFetching = false

        private enum CodingKeys: String, CodingKey { case snapshot, error, errorIsAuth, lastAttempt, retryAt }
    }

    struct Entry: Identifiable {
        let source: QuotaSource
        let provider: any QuotaProvider
        let state: SourceState
        let effectiveRefreshMinutes: Int
        var id: UUID { source.id }
        var descriptor: ProviderDescriptor { provider.descriptor }
        var title: String { source.nickname?.isEmpty == false ? source.nickname! : descriptor.name }
        var regionName: LocalizedMessage? { descriptor.regions.isEmpty ? nil : descriptor.region(source.regionID)?.name }
        /// 最紧窗口的剩余百分比；没有窗口（余额类、出错）为 nil。
        var tightestRemaining: Double? { state.snapshot?.tightestWindow?.remainingPercent }
    }

    static let defaultRefreshKey = "pb.refreshInterval"
    static let fallbackRefreshMinutes = 2

    private(set) var sources: [QuotaSource] = []
    private(set) var states: [UUID: SourceState] = [:]
    /// 每次写入周期历史后递增，驱动详情页历史卡片实时重绘。
    private(set) var historyRevision: Int = 0
    let historyStore: QuotaHistoryStore
    let sampleStore: QuotaSampleStore
    /// 每日变化没记上的原因，显示在详情页的卡片上；下次记成功就清掉。
    private(set) var sampleErrors: [UUID: LocalizedMessage] = [:]
    /// 全局默认的自动刷新间隔（1–15 分钟，默认 2 分钟）；单来源未自定义时使用它。
    var defaultRefreshMinutes: Int {
        didSet {
            let clamped = QuotaSource.clampMinutes(defaultRefreshMinutes)
            if defaultRefreshMinutes != clamped {
                defaultRefreshMinutes = clamped
                return
            }
            defaults.set(defaultRefreshMinutes, forKey: Self.defaultRefreshKey)
            onChange?()
            Task { await refreshAll(force: false) }
        }
    }
    /// 任何来源的数据变化后调用（刷新顶部栏图标）。
    var onChange: (() -> Void)?

    private let defaults: UserDefaults
    private let sourcesURL = QuotaPaths.support.appendingPathComponent("quota-sources.json")
    private let cacheURL = QuotaPaths.support.appendingPathComponent("quota-cache.json")

    init(defaults: UserDefaults = .standard, historyStore: QuotaHistoryStore? = nil) {
        self.defaults = defaults
        let historyStore = historyStore ?? QuotaHistoryStore()
        self.historyStore = historyStore
        sampleStore = QuotaSampleStore(databaseURL: historyStore.dbURL)
        let savedRefresh = defaults.integer(forKey: Self.defaultRefreshKey)
        self.defaultRefreshMinutes = savedRefresh > 0
            ? QuotaSource.clampMinutes(savedRefresh)
            : Self.fallbackRefreshMinutes
        if let list = Self.load([QuotaSource].self, from: sourcesURL) {
            sources = list
        } else if FileManager.default.fileExists(atPath: sourcesURL.path) {
            // 来源列表是用户数据：读不出来时先改名保留原文件，避免下次保存把它覆盖掉。
            let backup = sourcesURL.deletingPathExtension().appendingPathExtension("broken-\(Int(Date().timeIntervalSince1970)).json")
            try? FileManager.default.moveItem(at: sourcesURL, to: backup)
            NSLog("PulseBar: cannot read quota-sources.json, renamed it to \(backup.lastPathComponent)")
        }
        let loadedStates = Self.load([UUID: SourceState].self, from: cacheURL) ?? [:]
        states = loadedStates
        for source in sources {
            if let snapshot = loadedStates[source.id]?.snapshot {
                historyStore.seedIfEmpty(sourceID: source.id, providerID: source.providerID, snapshot: snapshot)
            }
        }
    }

    // MARK: 读

    func effectiveRefreshMinutes(for source: QuotaSource) -> Int {
        QuotaSource.clampMinutes(source.refreshMinutes ?? defaultRefreshMinutes)
    }

    var entries: [Entry] {
        sources.compactMap { source in
            guard let provider = ProviderRegistry.provider(source.providerID) else { return nil }
            return Entry(
                source: source,
                provider: provider,
                state: states[source.id] ?? SourceState(),
                effectiveRefreshMinutes: effectiveRefreshMinutes(for: source)
            )
        }
    }

    /// 有窗口的来源，按最紧的剩余从少到多排。
    var subscriptionEntries: [Entry] {
        entries.filter { $0.descriptor.kind == .subscription }
            .sorted { ($0.tightestRemaining ?? 101) < ($1.tightestRemaining ?? 101) }
    }

    var balanceEntries: [Entry] { entries.filter { $0.descriptor.kind == .balance } }

    var isAnyFetching: Bool { states.values.contains { $0.isFetching } }

    func historyOverview(
        for entry: Entry,
        now: Date = Date()
    ) -> (summaries: [QuotaWindowHistorySummary], short: [ShortWindowHistory]) {
        _ = historyRevision
        return historyStore.loadOverview(
            for: entry.id,
            currentWindows: entry.state.snapshot?.windows ?? [],
            chartLimit: 8,
            now: now
        )
    }

    /// 每个额度来源实际关联的用量来源 ID。
    var usageLinks: [UUID: [String]] { UsageLink.resolve(sources) }

    // MARK: 增删改

    /// 先试拉一次，不保存。添加弹框里用来验证。
    func test(_ source: QuotaSource, secret: String?) async throws -> ProviderSnapshot {
        guard let provider = ProviderRegistry.provider(source.providerID) else {
            throw ProviderError.notConfigured(LocalizedMessage("error.unknownProvider", ["provider": source.providerID]))
        }
        return try await provider.fetch(ProviderContext(source: source, secret: secret, now: Date(), isManual: true))
    }

    /// 添加来源。`snapshot` 是添加前验证拿到的结果，直接用，不再请求一次。
    func add(_ source: QuotaSource, secret: String?, snapshot: ProviderSnapshot?) throws {
        if let secret { try SecretStore.save(secret, for: source.id) }
        sources.append(source)
        var state = SourceState()
        if let snapshot {
            state.snapshot = snapshot
            state.lastAttempt = snapshot.fetchedAt
            historyStore.record(sourceID: source.id, providerID: source.providerID, snapshot: snapshot)
            Task { await recordSamples(snapshot, for: source.id, at: snapshot.fetchedAt) }
        }
        states[source.id] = state
        persist()
        onChange?()
        if snapshot == nil { Task { await refresh(source.id, force: true) } }
    }

    /// 修改来源。`secret` 为 nil 表示不改 key。
    func update(_ source: QuotaSource, secret: String?) throws {
        guard let index = sources.firstIndex(where: { $0.id == source.id }) else { return }
        if let secret { try SecretStore.save(secret, for: source.id) }
        var normalized = source
        normalized.refreshMinutes = source.refreshMinutes.map(QuotaSource.clampMinutes)
        sources[index] = normalized
        states[source.id]?.retryAt = nil
        persist()
        Task { await refresh(source.id, force: true) }
    }

    /// 快捷修改单个来源的自动刷新间隔（`nil` 表示跟随全局同步周期），不重置密钥。
    func setRefreshMinutes(_ minutes: Int?, for id: UUID) {
        guard let index = sources.firstIndex(where: { $0.id == id }) else { return }
        sources[index].refreshMinutes = minutes.map(QuotaSource.clampMinutes)
        persist()
        onChange?()
        Task { await refresh(id, force: false) }
    }

    func remove(_ id: UUID) {
        sources.removeAll { $0.id == id }
        states[id] = nil
        SecretStore.delete(id)
        historyStore.removeSource(id)
        historyRevision &+= 1
        sampleErrors[id] = nil
        Task { await deleteSamples(id) }
        persist()
        onChange?()
    }

    func secret(for id: UUID) throws -> String? { try SecretStore.read(id) }

    // MARK: 刷新

    func refreshAll(force: Bool) async {
        await withTaskGroup(of: Void.self) { group in
            for source in sources {
                group.addTask { await self.refresh(source.id, force: force) }
            }
        }
    }

    /// 自动刷新按来源的有效间隔（1–15 分钟，未单独设置则取全局周期）节流；
    /// 手动刷新（`force == true`）随时放行，但服务端返回 429 后的 `retryAt` 退避期始终遵守。
    func refresh(_ id: UUID, force: Bool) async {
        guard let source = sources.first(where: { $0.id == id }),
              let provider = ProviderRegistry.provider(source.providerID) else { return }
        var state = states[id] ?? SourceState()
        let now = Date()
        guard !state.isFetching else { return }
        if let retryAt = state.retryAt, now < retryAt { return }
        let interval = TimeInterval(effectiveRefreshMinutes(for: source) * 60)
        if !force, let last = state.lastAttempt, now.timeIntervalSince(last) < interval { return }

        state.isFetching = true
        states[id] = state

        do {
            let secret: String? = if case .apiKey = provider.descriptor.access { try SecretStore.read(id) } else { nil }
            let context = ProviderContext(
                source: source,
                secret: secret,
                now: now,
                previousSnapshot: state.snapshot,
                isManual: force
            )
            let snapshot = try await provider.fetch(context)
            state.snapshot = snapshot
            state.error = nil
            state.errorIsAuth = false
            state.retryAt = nil
        } catch let error as ProviderError {
            state.error = error.message
            if case .rateLimited(let at) = error { state.retryAt = at }
            if case .authExpired = error { state.errorIsAuth = true } else { state.errorIsAuth = false }
            if case .notConfigured = error { state.errorIsAuth = true }
        } catch {
            state.error = LocalizedMessage(error)
            state.errorIsAuth = false
        }
        state.lastAttempt = now
        state.isFetching = false
        // 拉取期间来源可能被删掉了。
        guard sources.contains(where: { $0.id == id }) else { return }
        if let snapshot = state.snapshot, state.error == nil {
            historyStore.record(sourceID: source.id, providerID: source.providerID, snapshot: snapshot, recordedAt: now)
            Task { await recordSamples(snapshot, for: id, at: now) }
        }
        states[id] = state
        persistCache()
        onChange?()
    }

    /// 记下这次读到的数值，记完才通知图表重读。
    private func recordSamples(_ snapshot: ProviderSnapshot, for id: UUID, at now: Date) async {
        do {
            try await sampleStore.record(snapshot.readings, sourceID: id, at: now)
            sampleErrors[id] = nil
        } catch {
            sampleErrors[id] = LocalizedMessage(error)
        }
        historyRevision &+= 1
        // 写入期间来源可能被删掉了，别留下没有主人的记录。
        if !sources.contains(where: { $0.id == id }) { await deleteSamples(id) }
    }

    private func deleteSamples(_ id: UUID) async {
        do {
            try await sampleStore.delete(id)
        } catch {
            NSLog("PulseBar: cannot delete quota samples of a removed source: \(LocalizedMessage(error).text)") // 来源已经不在界面上，没有地方显示
        }
    }

    // MARK: 持久化

    private func persist() {
        Self.save(sources, to: sourcesURL)
        persistCache()
    }

    private func persistCache() {
        Self.save(states, to: cacheURL)
    }

    private static func load<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        // 缓存是 PulseBar 自己写的；格式升级后读不出来就当没有缓存，下次刷新会重写。
        return try? decoder.decode(T.self, from: data)
    }

    private static func save<T: Encodable>(_ value: T, to url: URL) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try encoder.encode(value).write(to: url, options: .atomic)
        } catch {
            NSLog("PulseBar: cannot write \(url.lastPathComponent): \(error.localizedDescription)")
        }
    }
}
