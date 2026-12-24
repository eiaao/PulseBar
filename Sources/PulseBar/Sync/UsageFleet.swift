import Foundation

/// 参加统计的用量来源：本机的，加上别的机器同步来的。只含打开的。
struct UsageFleet: Equatable, Sendable {
    struct Source: Equatable, Sendable {
        /// 界面上归到哪一行。几台机器的同一种内置来源归到一行。
        let display: UsageSource
        /// 自动发现的来源是哪种工具，跨机器去重用；用户自己添加的目录为 nil。
        let kind: String?
        /// 统计完整到什么时候。
        let asOf: Date?
    }

    let me: String
    /// 打开同步后，不合规的请求在本机也不算，这样每台的合计相同。
    var isSyncing = false
    private(set) var sources: [SyncMember: Source] = [:]
    /// 本机的来源 ID → 编号。
    private(set) var locals: [String: SyncMember] = [:]

    init(me: String, local: [UsageSource], asOf: [String: Date] = [:]) {
        self.me = me
        for source in local {
            let member = SyncMember(device: me, ref: SyncID.source(device: me, local: source.id))
            locals[source.id] = member
            sources[member] = Source(display: source, kind: source.isBuiltIn ? source.kind.rawValue : nil, asOf: asOf[source.id])
        }
    }

    mutating func add(_ device: SyncDevice, builtIn: [UsageSource]) {
        for usage in device.state?.usage ?? [] where usage.enabled {
            // 对方版本较新时，可能有这一版不认识的工具。
            let kind = UsageSource.Kind(rawValue: usage.kind)
            let display = usage.builtIn ? builtIn.first { $0.kind == kind } : nil
            sources[SyncMember(device: device.id, ref: usage.ref)] = Source(
                display: display ?? UsageSource(id: "\(device.id)/\(usage.ref)", kind: kind ?? .claude, name: "\(usage.name) · \(device.title)", brandID: usage.brand, root: ""),
                kind: usage.builtIn ? usage.kind : nil, asOf: usage.asOf.map { Date(milliseconds: Int($0)) }
            )
        }
    }

    func hasRemote(in scope: UsageMerge.Scope) -> Bool { sources.keys.contains { $0.device != me && scope.contains($0) } }
}

/// 查询用独立的连接，扫描和同步时界面照样能读。
actor UsageReader {
    private let store: UsageStore
    private let devicesURL: URL
    private var openedDevices: DeviceStore?

    init(databaseURL: URL = UsageStore.defaultURL, devicesURL: URL = DeviceStore.defaultURL) throws {
        store = try UsageStore(url: databaseURL)
        self.devicesURL = devicesURL
    }

    private func devices() throws -> DeviceStore {
        if let openedDevices { return openedDevices }
        let opened = try DeviceStore(url: devicesURL)
        openedDevices = opened
        return opened
    }

    func status() throws -> [String: UsageStore.SourceStatus] { try store.status() }

    func summary(_ fleet: UsageFleet, scope: UsageMerge.Scope = .all, scannedAt: Date?, now: Date, calendar: Calendar) throws -> UsageSummary {
        try UsageSummary(scannedAt: scannedAt, now: now, calendar: calendar) { since, body in
            try forEachEvent(fleet, scope: scope, since: since) { member, event in body(fleet.sources[member]!.display, event) }
        }
    }

    /// 各时间段的合计，顺序和 `spans` 一致；各段可以重叠。
    func totals(of spans: [UsageStore.Span], _ fleet: UsageFleet, scope: UsageMerge.Scope) throws -> [UsageTotals] {
        var result = spans.map { _ in UsageTotals() }
        guard let start = spans.map(\.range.lowerBound).min(), let end = spans.map(\.range.upperBound).max() else { return result }
        var pricer = UsagePricer()
        try forEachEvent(fleet, scope: scope, since: start, until: end) { _, event in
            for (index, span) in spans.enumerated() where span.range.contains(event.ts) && span.includes(event.model) { result[index] += pricer.totals(of: event) }
        }
        return result
    }

    /// 各台机器的 token 数，按去重后留下的那一份归属。
    func shares(_ fleet: UsageFleet, scope: UsageMerge.Scope, since: Int64, includes: (String?) -> Bool) throws -> [String: Int] {
        var result: [String: Int] = [:]
        try forEachEvent(fleet, scope: scope, since: since) { member, event in
            if includes(event.model) { result[member.device, default: 0] += event.input + event.output + event.cacheRead + event.cacheWrite5m + event.cacheWrite1h }
        }
        return result
    }

    /// 先定范围，再去重，最后按时间筛。
    private func forEachEvent(_ fleet: UsageFleet, scope: UsageMerge.Scope, since: Int64, until: Int64 = .max, _ body: (SyncMember, UsageEvent) -> Void) throws {
        guard fleet.hasRemote(in: scope) else {
            return try store.forEachEvent(since: since, until: until) { id, event in
                guard let member = fleet.locals[id], scope.contains(member), !fleet.isSyncing || SyncUsageRow(source: member.ref, event: event).isValid else { return }
                body(member, event)
            }
        }
        // 同一请求在两台上记的时间可能差一点，多读前后一天再去重，免得边界上的只看到一份。
        let day: Int64 = 86_400_000
        let from = max(0, since - day), to = until > .max - day ? .max : until + day
        var items: [UsageMerge.Item] = []
        try store.forEachEvent(since: from, until: to) { id, event in
            guard let member = fleet.locals[id], scope.contains(member) else { return }
            let row = SyncUsageRow(source: member.ref, event: event)
            if row.isValid { items.append(UsageMerge.Item(member: member, kind: fleet.sources[member]!.kind, row: row)) }
        }
        try devices().usageRows(since: from, until: to) { device, row in
            let member = SyncMember(device: device, ref: row.source)
            if let source = fleet.sources[member], scope.contains(member) { items.append(UsageMerge.Item(member: member, kind: source.kind, row: row)) }
        }
        for item in UsageMerge.deduplicated(items) where item.row.ts >= since && item.row.ts < until { body(item.member, item.row.event) }
    }

    func unsyncableRequests() throws -> Int {
        var count = 0
        try store.forEachEvent(since: 0) { if !SyncUsageRow(source: "", event: $1).isValid { count += 1 } }
        return count
    }

    /// 别的机器上一个额度来源的历史。
    func history(_ member: SyncMember, since: Date) throws -> HistoryMerge.Source {
        HistoryMerge.Source(member: member, samples: try devices().samples(device: member.device, source: member.ref).map(QuotaSample.init).filter { $0.lastAt >= since },
                            cycles: try devices().cycles(device: member.device, source: member.ref))
    }
}

extension SyncUsageRow {
    var event: UsageEvent {
        UsageEvent(id: id, ts: ts, sessionID: "", model: model, input: input, output: output, cacheRead: cacheRead, cacheWrite5m: cacheWrite5m, cacheWrite1h: cacheWrite1h)
    }
}
