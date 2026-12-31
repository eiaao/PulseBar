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
        /// 错误的种类，同步给别的机器用；原文里有目录名，不外传。
        var failure: SyncState.Failure?
        var lastAttempt: Date?
        var retryAt: Date?
        var isFetching = false

        private enum CodingKeys: String, CodingKey { case snapshot, error, errorIsAuth, failure, lastAttempt, retryAt }
    }

    struct Entry: Identifiable {
        let source: QuotaSource
        let provider: any QuotaProvider
        let state: SourceState
        let effectiveRefreshMinutes: Int
        /// 来自哪几台机器；没有别的机器时为 nil。
        var merged: MergedQuota? = nil
        var id: UUID { source.id }
        var descriptor: ProviderDescriptor { provider.descriptor }
        /// 有的厂商同一个来源可能是套餐，也可能是按量付费（MiMo）：只读到余额时按余额类显示。
        /// Claude 和 Codex 不算：企业账号只有额外用量或 Credits，仍是订阅，还要看每日用量。
        var kind: ProviderDescriptor.Kind {
            if descriptor.kind == .subscription, let snapshot = state.snapshot, snapshot.windows.isEmpty, !snapshot.balances.isEmpty, !["claude", "codex"].contains(source.providerID) { return .balance }
            return descriptor.kind
        }
        var title: String { source.nickname?.isEmpty == false ? source.nickname! : descriptor.name }
        /// 和别的卡重名时的称呼，见 `QuotaNames`；不重名时为 nil。
        var distinctName: QuotaNames.Name?
        /// 界面上怎么称呼它。
        var name: String { Self.numbered(distinctName?.base ?? title, distinctName?.number) }
        /// 磁贴和详情页的标题：电脑名另有一行，这里不重复。
        var cardName: String { Self.numbered(title, distinctName?.number) }
        private static func numbered(_ name: String, _ number: Int?) -> String { number.map { "\(name) \($0)" } ?? name }
        var regionName: LocalizedMessage? { descriptor.regions.isEmpty ? nil : descriptor.region(source.regionID)?.name }
        /// 历史按哪些窗口显示：别的机器离线后，过了重置时间的窗口不再显示当前额度，但历史还在。
        var historyWindows: [QuotaWindow] { (state.snapshot?.windows ?? []) + (merged?.expired ?? []) }
        /// 结果来自早已离线的机器时，它是什么时候读到的。
        var staleAt: Date? { merged?.isStale == true ? state.snapshot?.fetchedAt : nil }
        /// 要不要写明来自哪台电脑：几台合成的、本机没有的、结果来自离线机器的，以及和别的电脑上的卡片重名的。其余本机的卡不写。
        func needsOrigin(among entries: [Entry]) -> Bool {
            guard let merged else { return false }
            return merged.devices.count > 1 || merged.isRemote || merged.isStale || entries.contains { $0.title == title && $0.merged?.devices.map(\.id) != merged.devices.map(\.id) }
        }
        /// 最紧窗口的剩余百分比；没有窗口（余额类、出错）为 nil。
        /// 剩得最少的窗口还剩多少；过了重置或到期时间的不算。
        func tightestRemaining(at now: Date) -> Double? { state.snapshot?.windows.filter { $0.status(at: now) != nil }.map(\.remainingPercent).min() }
    }

    static let defaultRefreshKey = "pb.refreshInterval"
    private static let displayOrderKey = "pb.quotaOrder"
    static let fallbackRefreshMinutes = 2

    /// 按添加顺序。默认的用量关联和同步都看这个顺序，用户拖动排序时不动它，见 `displayOrder`。
    private(set) var sources: [QuotaSource] = []
    /// 用户拖出来的显示顺序；没拖过是空的。没列出的排在后面，按添加顺序。
    private(set) var displayOrder: [UUID]
    private(set) var states: [UUID: SourceState] = [:]
    /// 每次写入周期历史后递增，驱动详情页历史卡片实时重绘。
    private(set) var historyRevision: Int = 0
    let historyStore: QuotaHistoryStore
    /// 打开了和别的机器同步没有。
    @ObservationIgnored var isSyncing: () -> Bool = { false }
    /// 这次刷新没记上的原因，显示在详情页的卡片上；下次记成功就清掉。
    private(set) var recordErrors: [UUID: LocalizedMessage] = [:]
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
    /// 每轮刷新（含自动巡检）结束后调用。
    @ObservationIgnored var onRefreshed: () async -> Void = {}

    private let defaults: UserDefaults
    private let readSecret: (UUID) throws -> String?
    /// 这次启动以来读钥匙串的结果。
    @ObservationIgnored private var secrets: [UUID: Result<String?, any Error>] = [:]
    private let sourcesURL: URL
    private let cacheURL: URL

    init(defaults: UserDefaults = .standard, directory: URL = QuotaPaths.support, historyStore: QuotaHistoryStore? = nil, readSecret: @escaping (UUID) throws -> String? = SecretStore.read) {
        self.readSecret = readSecret
        sourcesURL = directory.appendingPathComponent("quota-sources.json")
        cacheURL = directory.appendingPathComponent("quota-cache.json")
        self.defaults = defaults
        let historyStore = historyStore ?? QuotaHistoryStore(databaseURL: directory.appendingPathComponent("quota-history.sqlite"))
        self.historyStore = historyStore
        displayOrder = (defaults.stringArray(forKey: Self.displayOrderKey) ?? []).compactMap(UUID.init)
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

    /// 订阅页上的顺序；拖动过以后弹窗也用它。
    var displayEntries: [Entry] {
        let rank = Dictionary(uniqueKeysWithValues: displayOrder.enumerated().map { ($1, $0) })
        return entries.enumerated().sorted { (rank[$0.element.id] ?? .max, $0.offset) < (rank[$1.element.id] ?? .max, $1.offset) }.map(\.element)
    }

    /// 和上一个（-1）或下一个（1）换位，只影响显示。到头了返回 false。
    @discardableResult
    func move(_ id: UUID, by step: Int) -> Bool {
        var order = displayEntries.map(\.id)
        guard let from = order.firstIndex(of: id), order.indices.contains(from + step) else { return false }
        order.swapAt(from, from + step)
        saveOrder(order)
        onChange?()
        return true
    }

    private func saveOrder(_ order: [UUID]) {
        displayOrder = order
        defaults.set(order.map(\.uuidString), forKey: Self.displayOrderKey)
    }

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
    func usageLinks(_ usage: UsageSourceConfig) -> [UUID: [String]] { UsageLink.resolve(sources, usage: usage.all()) }

    // MARK: 增删改

    /// 先试拉一次，不保存。添加弹框里用来验证。
    func test(_ source: QuotaSource, secret: String?) async throws -> ProviderSnapshot {
        guard let provider = ProviderRegistry.provider(source.providerID) else {
            throw ProviderError.notConfigured(LocalizedMessage("error.unknownProvider", ["provider": source.providerID]))
        }
        return try await provider.fetch(ProviderContext(source: source, secret: secret, now: Date(), isManual: true, isSyncing: isSyncing()))
    }

    /// 添加来源。`snapshot` 是添加前验证拿到的结果，直接用，不再请求一次。
    func add(_ source: QuotaSource, secret: String?, snapshot: ProviderSnapshot?) throws {
        if let secret {
            try SecretStore.save(secret, for: source.id)
            secrets[source.id] = .success(secret)
        }
        sources.append(source)
        var state = SourceState()
        if let snapshot {
            state.snapshot = snapshot
            state.lastAttempt = snapshot.fetchedAt
            Task { await record(snapshot, for: source, at: snapshot.fetchedAt) }
        }
        states[source.id] = state
        persist()
        onChange?()
        if snapshot == nil { Task { await refresh(source.id, force: true) } }
    }

    /// 修改来源。`secret` 为 nil 表示不改 key。
    func update(_ source: QuotaSource, secret: String?) throws {
        guard let index = sources.firstIndex(where: { $0.id == source.id }) else { return }
        if let secret {
            try SecretStore.save(secret, for: source.id)
            secrets[source.id] = .success(secret)
        }
        var normalized = source
        normalized.refreshMinutes = source.refreshMinutes.map(QuotaSource.clampMinutes)
        // 换了目录多半是换了账号，旧账号的额度和重置卡不能留着。
        if sources[index].root != source.root { states[source.id] = SourceState() }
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
        if displayOrder.contains(id) { saveOrder(displayOrder.filter { $0 != id }) }
        states[id] = nil
        SecretStore.delete(id)
        secrets[id] = nil
        recordErrors[id] = nil
        Task { await deleteHistory(id) }
        persist()
        onChange?()
    }

    /// 系统按签名授权：换了没签名的新版，读以前存的密钥要问用户，只点“允许”的下次启动还问。
    /// 所以读到了就一直用到退出；没读到的也不自动再读，免得每次刷新都弹框，手动刷新才再问。
    func secret(for id: UUID, askAgain: Bool) throws -> String? {
        if askAgain, case .failure = secrets[id] { secrets[id] = nil }
        let result = secrets[id] ?? Result { try readSecret(id) }
        secrets[id] = result
        return try result.get()
    }

    // MARK: 刷新

    func refreshAll(force: Bool) async {
        await withTaskGroup(of: Void.self) { group in
            for source in sources {
                group.addTask { await self.refresh(source.id, force: force) }
            }
        }
        await onRefreshed()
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
            let secret: String? = if case .apiKey = provider.descriptor.access { try self.secret(for: id, askAgain: force) } else { nil }
            let context = ProviderContext(
                source: source,
                secret: secret,
                now: now,
                previousSnapshot: state.snapshot,
                isManual: force,
                isSyncing: isSyncing()
            )
            let snapshot = try await provider.fetch(context)
            state.snapshot = snapshot
            state.error = nil
            state.failure = nil
            state.errorIsAuth = false
            state.retryAt = nil
        } catch let error as ProviderError {
            state.error = error.message
            state.failure = error.kind
            if case .rateLimited(let at) = error { state.retryAt = at }
            if case .authExpired = error { state.errorIsAuth = true } else { state.errorIsAuth = false }
            if case .notConfigured = error { state.errorIsAuth = true }
        } catch {
            state.error = LocalizedMessage(error)
            state.failure = .other
            state.errorIsAuth = false
        }
        state.lastAttempt = now
        state.isFetching = false
        // 拉取期间来源可能被删掉了，或者换了目录：旧账号的结果不能记到新账号名下。
        guard sources.contains(where: { $0.id == id && $0.root == source.root }) else { return }
        if let snapshot = state.snapshot, state.error == nil {
            Task { await record(snapshot, for: source, at: snapshot.fetchedAt) } // 收到回复的时刻，不是开始请求的时刻
        }
        states[id] = state
        persistCache()
        onChange?()
    }

    /// 打开同步以前读到的快照没有账号标识，补上，不用等下一次刷新成功：登录过期的可能一直等不到。
    func identifyAccounts() {
        var changed = false
        for source in sources where states[source.id]?.snapshot != nil && states[source.id]?.snapshot?.accountKey == nil {
            guard let provider = ProviderRegistry.provider(source.providerID),
                  let key = provider.localAccountKey(ProviderContext(source: source, secret: nil, now: Date(), isSyncing: true)) else { continue }
            states[source.id]!.snapshot!.accountKey = key
            changed = true
        }
        if changed { persistCache() }
    }

    /// 记下这次读到的数值，记完才通知图表重读。
    private func record(_ snapshot: ProviderSnapshot, for source: QuotaSource, at now: Date) async {
        do {
            try await historyStore.record(sourceID: source.id, providerID: source.providerID, snapshot: snapshot, at: now)
            recordErrors[source.id] = nil
        } catch {
            recordErrors[source.id] = LocalizedMessage(error)
        }
        historyRevision &+= 1
        // 写入期间来源可能被删掉了，别留下没有主人的记录。
        if !sources.contains(where: { $0.id == source.id }) { await deleteHistory(source.id) }
    }

    private func deleteHistory(_ id: UUID) async {
        do {
            try await historyStore.removeSource(id)
        } catch {
            NSLog("PulseBar: cannot delete the history of a removed source: \(LocalizedMessage(error).text)") // 来源已经不在界面上，没有地方显示
        }
        historyRevision &+= 1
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
