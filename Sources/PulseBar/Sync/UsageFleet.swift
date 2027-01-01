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
        /// 日志里写了每条请求的渠道。
        let recordsChannel: Bool
    }

    let me: String
    /// 打开同步后，不合规的请求在本机也不算，这样每台的合计相同。
    var isSyncing = false
    private(set) var sources: [SyncMember: Source] = [:]
    /// 看某个订阅时，用户给它明确选过的来源：看不出渠道的请求也算它的。
    var chosen: Set<SyncMember> = []
    /// 本机的来源 ID → 编号。
    private(set) var locals: [String: SyncMember] = [:]

    init(me: String, local: [UsageSource], asOf: [String: Date] = [:]) {
        self.me = me
        for source in local {
            let member = SyncMember(device: me, ref: SyncID.source(device: me, local: source.id))
            locals[source.id] = member
            sources[member] = Source(display: source, kind: source.isBuiltIn ? source.kind.rawValue : nil, asOf: asOf[source.id], recordsChannel: source.kind == .opencode)
        }
    }

    mutating func add(_ device: SyncDevice, builtIn: [UsageSource]) {
        for usage in device.state?.usage ?? [] where usage.enabled {
            // 对方版本较新时，可能有这一版不认识的工具。
            let kind = UsageSource.Kind(rawValue: usage.kind)
            let display = usage.builtIn ? builtIn.first { $0.kind == kind } : nil
            sources[SyncMember(device: device.id, ref: usage.ref)] = Source(
                display: display ?? UsageSource(id: "\(device.id)/\(usage.ref)", kind: kind ?? .claude, name: "\(usage.name) · \(device.title)", brandID: usage.brand, root: ""),
                kind: usage.builtIn ? usage.kind : nil, asOf: usage.asOf.map { Date(milliseconds: Int($0)) }, recordsChannel: kind == .opencode
            )
        }
    }

    /// 库里存的写法还原成渠道。对方版本较新时可能有不认识的，算看不出。
    func channel(_ code: String?, of member: SyncMember) -> UsageChannel {
        guard sources[member]!.recordsChannel else { return .unrecorded }
        switch code {
        case UsageChannel.otherCode: return .other
        case let code? where UsageChannel.isVendor(code): return .vendor(code)
        default: return chosen.contains(member) ? .assigned : .unknown
        }
    }

    var devices: Set<String> { Set(sources.keys.map(\.device)) }
    func hasRemote(in scope: UsageMerge.Scope) -> Bool { sources.keys.contains { $0.device != me && scope.contains($0) } }
}

/// 一段用量：一条请求，或者一刻钟里同一来源、模型、项目的合计。
struct UsagePart: Sendable {
    let member: SyncMember
    /// UTC 毫秒；合计取这一刻钟的起点。
    let ts: Int64
    let model: String?
    /// 库里存的渠道，见 `UsageFleet.channel`。
    let channel: String?
    var project: UsageProject
    /// 用来从合计里扣掉重复的一份时是负数。
    var totals: UsageTotals
}

/// 查询用独立的连接，扫描和同步时界面照样能读。
///
/// 大部分用量从 `UsageRollup` 的合计里读；只有边界不在整刻钟上的那几刻钟，和近 24 小时的速率，才去读明细。
actor UsageReader {
    private let store: UsageStore
    private let devicesURL: URL
    private var openedDevices: DeviceStore?
    private var rollups: [UsageRollup] = []
    private var pricer = UsagePricer()
    /// 几台机器都有的请求要怎么更正合计，按参加统计的来源和它的工具种类存。这些请求没变就一直用。
    private var corrections: [[SyncMember: String?]: Correction] = [:]
    /// `corrections` 对应第几版合计。
    private var generation: Int64 = 0

    private struct Correction {
        var parts: [UsagePart] = []
        /// 涉及的每一份在哪一刻钟。
        var quarters = Set<Int64>()
    }

    init(databaseURL: URL, devicesURL: URL) throws {
        store = try UsageStore(url: databaseURL)
        self.devicesURL = devicesURL
    }

    private func devices() throws -> DeviceStore {
        if let openedDevices { return openedDevices }
        let opened = try DeviceStore(url: devicesURL)
        openedDevices = opened
        return opened
    }

    // MARK: - 更新合计

    /// 在同一份快照上读：读到一半，别的连接改了明细或合计，这里都看不到。变过的刻钟先重算好。
    private func reading<T>(_ body: () throws -> T) throws -> T {
        try open()
        while true {
            let result: T? = try store.db.transaction {
                guard let latest = try settledGeneration() else { return nil }
                // 别的连接重算过合计：变过的刻钟已经不在 `usage_dirty` 里，这里看不到变了什么，更正只能全部重来。
                if latest != generation { (corrections, generation) = ([:], latest) }
                return try body()
            }
            if let result { return result }
            try recomputeBatch()
        }
    }

    private func open() throws {
        if rollups.isEmpty {
            let local = UsageRollup(db: store.db, kind: .local)
            try local.prepare()
            rollups = [local]
        }
        // 没有用过同步就没有这个文件，不去建它。有的话，即使现在没打开同步也要一起更新：本机新增的请求要和已经收到的比。
        if rollups.count == 1, FileManager.default.fileExists(atPath: devicesURL.path) {
            _ = try devices() // 建表、升级
            try store.db.run("ATTACH ? AS devices", [.text(devicesURL.absoluteString)])
            rollups.append(UsageRollup(db: store.db, kind: .remote, schema: "devices"))
        }
    }

    /// 看到的是第几版合计；还有没重算的，或者两个库不是同一版，返回 nil。
    /// 两个库各有各的日志，一次提交是先后写进去的，可能只看到其中一个。
    private func settledGeneration() throws -> Int64? {
        let generations = Set(try rollups.map { try $0.generation() })
        guard generations.count == 1, try rollups.allSatisfy({ try $0.dirty(limit: 1).isEmpty }) else { return nil }
        return generations.first
    }

    /// 重算一批变过的刻钟。分批提交：第一次要算全部历史，不能让扫描和同步一直等着写。
    private func recomputeBatch() throws {
        let next = try store.db.transaction("BEGIN IMMEDIATE") {
            let latest = try rollups.map { try $0.generation() }.max()!
            if latest != generation { corrections = [:] }
            for rollup in rollups {
                for item in try rollup.dirty(limit: 400) {
                    try rollup.recompute(item, pricer: &pricer)
                    if rollups.count > 1 { try findOverlaps(rollup, item) }
                }
            }
            for rollup in rollups { try rollup.setGeneration(latest + 1) }
            return latest + 1
        }
        generation = next
    }

    /// 这一刻钟里有没有别的机器也有的请求。
    private func findOverlaps(_ rollup: UsageRollup, _ item: UsageRollup.Dirty) throws {
        let range: [SQLiteConnection.Value] = [.int(item.quarter * UsageRollup.quarter), .int((item.quarter + 1) * UsageRollup.quarter), .text(item.source)]
        let (rows, values) = rollup.kind == .local
            ? ("main.usage_events e INDEXED BY usage_events_ts WHERE ts >= ? AND ts < ? AND source = ?", range)
            : ("devices.usage e INDEXED BY usage_ts WHERE ts >= ? AND ts < ? AND source = ? AND device = ?", range + [.text(item.device)])
        let elsewhere = rollup.kind == .local
            ? "EXISTS (SELECT 1 FROM devices.usage o INDEXED BY usage_request WHERE o.event_id = e.event_id)"
            : """
            (EXISTS (SELECT 1 FROM main.usage_events o INDEXED BY usage_events_request WHERE o.event_id = e.event_id)
                OR EXISTS (SELECT 1 FROM devices.usage o INDEXED BY usage_request WHERE o.event_id = e.event_id AND (o.device, o.source) <> (e.device, e.source)))
            """
        try store.db.run("INSERT OR IGNORE INTO devices.usage_overlaps SELECT event_id FROM \(rows) AND \(elsewhere)", values)
        var touched = corrections.values.contains { $0.quarters.contains(item.quarter) }
        if !touched, !corrections.isEmpty {
            try store.db.query("SELECT 1 FROM \(rows) AND event_id IN (SELECT event_id FROM devices.usage_overlaps) LIMIT 1", values) { _ in touched = true }
        }
        if touched { corrections = [:] }
    }

    // MARK: - 几台机器都有的请求

    /// 一条请求在某台机器上的那一份。
    private struct Copy {
        let member: SyncMember
        let event: UsageEvent
    }

    /// 范围里的来源在读的时候才筛；`filter` 选出要看的请求。
    private func copies(_ filter: String, _ values: [SQLiteConnection.Value], _ fleet: UsageFleet, _ scope: UsageMerge.Scope, _ body: (Copy) -> Void) throws {
        let columns = "event_id, ts, model, input, output, cache_read, cache_write_5m, cache_write_1h, channel, generation_ms"
        // CROSS JOIN 固定先读左边；两半都按请求 ID 的次序出来，合起来不用再排。
        try store.db.query("""
        SELECT '' AS device, e.source, project, \(columns.split(separator: ", ").map { "e.\($0)" }.joined(separator: ", "))
            FROM (SELECT event_id AS id FROM devices.usage_overlaps \(filter)) CROSS JOIN main.usage_events e INDEXED BY usage_events_request ON e.event_id = id WHERE NOT \(UsageRollup.isLoser)
        UNION ALL SELECT r.device, r.source, NULL, \(columns.split(separator: ", ").map { "r.\($0)" }.joined(separator: ", "))
            FROM (SELECT event_id AS id FROM devices.usage_overlaps \(filter)) CROSS JOIN devices.usage r INDEXED BY usage_request ON r.event_id = id
        ORDER BY 4
        """, values + values) { row in
            let device = row.string(0)!, source = row.string(1)!
            guard let member = device.isEmpty ? fleet.locals[source] : SyncMember(device: device, ref: source), fleet.sources[member] != nil, scope.contains(member) else { return }
            let event = UsageEvent(tokens: row, first: 3, project: UsageProject.root(of: row.string(2)))
            if !device.isEmpty || SyncUsageRow(source: member.ref, event: event).isValid { body(Copy(member: member, event: event)) }
        }
    }

    /// 同一条请求的几份里留下哪些，各算在哪个项目里、走哪个渠道。别的机器那份留下时，项目仍按本机那份写的算；
    /// 渠道和耗时哪份写了就用哪份的：没升级的电脑发来的没有。
    private func resolved(_ copies: [Copy], _ fleet: UsageFleet) -> [(copy: Copy, project: UsageProject)] {
        let items = copies.map { UsageMerge.Item(member: $0.member, kind: fleet.sources[$0.member]!.kind, row: SyncUsageRow(source: $0.member.ref, event: $0.event)) }
        let kept = Set(UsageMerge.deduplicated(items).map(\.member))
        return zip(copies, items).filter { kept.contains($0.0.member) }.map { copy, item in
            // 自己添加的目录各算各的，不能借用别人的项目。
            let mine = item.kind == nil ? nil : zip(copies, items).first { $0.0.member.device == fleet.me && $0.1.kind == item.kind }?.0
            var event = copy.event
            for (other, its) in zip(copies, items) where item.kind != nil && its.kind == item.kind {
                event.channel = event.channel ?? other.event.channel
                event.generationMs = event.generationMs ?? other.event.generationMs
            }
            return (Copy(member: copy.member, event: event), project(of: mine ?? copy, fleet))
        }
    }

    private func project(of copy: Copy, _ fleet: UsageFleet) -> UsageProject {
        copy.member.device == fleet.me ? copy.event.project.map(UsageProject.path) ?? .unknown : .remote
    }

    /// 合计里每台机器各算了一次的，扣到只剩一次。
    private func correction(_ fleet: UsageFleet, _ scope: UsageMerge.Scope) throws -> Correction {
        let kinds = fleet.sources.filter { scope.contains($0.key) }.mapValues(\.kind)
        guard rollups.count > 1, kinds.keys.contains(where: { $0.device != fleet.me }) else { return Correction() }
        if let known = corrections[kinds] { return known }
        var result = Correction(), group: [Copy] = []
        func finish() {
            result.quarters.formUnion(group.map { $0.event.ts / UsageRollup.quarter })
            guard group.count > 1 else { return }
            let kept = resolved(group, fleet)
            func add(_ copy: Copy, _ project: UsageProject, sign: Int) {
                var totals = pricer.totals(of: copy.event)
                if sign < 0 { totals.negate() }
                result.parts.append(UsagePart(member: copy.member, ts: copy.event.ts / UsageRollup.quarter * UsageRollup.quarter, model: copy.event.model, channel: copy.event.channel, project: project, totals: totals))
            }
            for copy in group {
                let own = project(of: copy, fleet), now = kept.first { $0.copy.member == copy.member }
                if let now, now.project == own, now.copy.event == copy.event { continue }
                add(copy, own, sign: -1)
                if let now { add(now.copy, now.project, sign: 1) }
            }
        }
        try copies("", [], fleet, scope) { copy in
            if let last = group.last, last.event.id != copy.event.id {
                finish()
                group = []
            }
            group.append(copy)
        }
        finish()
        corrections[kinds] = result
        return result
    }

    // MARK: - 读

    /// `[from, to)` 里的用量，先定范围再去重。整刻钟给合计；`edges` 里不在整刻钟上的边界，所在的那一刻钟逐条给。
    private func forEachPart(_ fleet: UsageFleet, _ scope: UsageMerge.Scope, from: Int64, to: Int64 = .max, edges: [Int64] = [], _ body: (UsagePart) -> Void) throws {
        let size = UsageRollup.quarter
        let split = Set((edges + [from, to]).filter { $0 % size != 0 && $0 != .max }.map { $0 / size })
        let quarters = from / size..<(to == .max ? Int64.max : (to + size - 1) / size)
        for rollup in rollups where rollup.kind == .local || fleet.isSyncing {
            try store.db.query("""
            SELECT device, source, quarter, model, project, input, output, cache_read, cache_write, cost, unpriced, channel, timed_output, generation_ms FROM \(rollup.schema).usage_quarters
            WHERE quarter >= ? AND quarter < ? AND syncable >= ?
            """, [.int(quarters.lowerBound), .int(quarters.upperBound), .int(fleet.isSyncing ? 1 : 0)]) { row in
                let quarter = Int64(row.int(2)), source = row.string(1)!
                guard let member = rollup.kind == .local ? fleet.locals[source] : SyncMember(device: row.string(0)!, ref: source),
                      fleet.sources[member] != nil, scope.contains(member), !split.contains(quarter) else { return }
                body(UsagePart(
                    member: member, ts: quarter * size, model: row.string(3), channel: row.string(11), project: rollup.kind == .remote ? .remote : row.string(4).map(UsageProject.path) ?? .unknown,
                    totals: UsageTotals(input: row.int(5), output: row.int(6), cacheRead: row.int(7), cacheWrite: row.int(8), cost: row.double(9), unpricedTokens: row.int(10), timedOutput: row.int(12), generationMs: row.int(13))
                ))
            }
        }
        for part in try correction(fleet, scope).parts where quarters.contains(part.ts / size) && !split.contains(part.ts / size) { body(part) }
        for quarter in split {
            try forEachEvent(fleet, scope, from: max(from, quarter * size), to: min(to, (quarter + 1) * size)) { member, event, project in
                body(UsagePart(member: member, ts: event.ts, model: event.model, channel: event.channel, project: project, totals: pricer.totals(of: event)))
            }
        }
    }

    /// `[from, to)` 里的每条请求，已经去重。只用在很短的时间段上。
    private func forEachEvent(_ fleet: UsageFleet, _ scope: UsageMerge.Scope, from: Int64, to: Int64, _ body: (SyncMember, UsageEvent, UsageProject) -> Void) throws {
        var shared: [Copy] = []
        let isShared = rollups.count > 1 && fleet.isSyncing ? "event_id IN (SELECT event_id FROM devices.usage_overlaps)" : "0"
        let columns = "event_id, ts, model, input, output, cache_read, cache_write_5m, cache_write_1h, channel, generation_ms"
        func take(_ row: SQLiteConnection.Row, _ member: SyncMember?, project directory: String?) {
            guard let member, fleet.sources[member] != nil, scope.contains(member) else { return }
            let copy = Copy(member: member, event: UsageEvent(tokens: row, first: 2, project: UsageProject.root(of: directory)))
            guard !fleet.isSyncing || SyncUsageRow(source: member.ref, event: copy.event).isValid else { return }
            if row.int(1) != 0 { shared.append(copy) } else { body(member, copy.event, project(of: copy, fleet)) }
        }
        try store.db.query("""
        SELECT source, \(isShared), \(columns), project FROM main.usage_events e INDEXED BY usage_events_ts WHERE ts >= ? AND ts < ? AND NOT \(UsageRollup.isLoser)
        """, [.int(from), .int(to)]) { take($0, fleet.locals[$0.string(0)!], project: $0.string(12)) }
        if rollups.count > 1, fleet.isSyncing {
            try store.db.query("SELECT source, \(isShared), \(columns), device FROM devices.usage INDEXED BY usage_ts WHERE ts >= ? AND ts < ?", [.int(from), .int(to)]) {
                take($0, SyncMember(device: $0.string(12)!, ref: $0.string(0)!), project: nil)
            }
        }
        for copy in shared {
            var group: [Copy] = []
            try copies("WHERE event_id = ?", [.text(copy.event.id)], fleet, scope) { group.append($0) }
            if let kept = resolved(group, fleet).first(where: { $0.copy.member == copy.member }) { body(copy.member, kept.copy.event, kept.project) }
        }
    }

    /// 日志的扫描情况，和每个来源最新一条请求的时间。
    func status() throws -> [String: UsageStore.SourceStatus] { try reading { try currentStatus() } }

    private func currentStatus() throws -> [String: UsageStore.SourceStatus] {
        var result = try store.status()
        var latest: [(source: String, quarter: Int64)] = []
        try store.db.query("SELECT source, max(quarter) FROM main.usage_quarters GROUP BY source") { latest.append(($0.string(0)!, Int64($0.int(1)))) }
        for (source, quarter) in latest {
            try store.db.query("SELECT max(ts) FROM main.usage_events INDEXED BY usage_events_ts WHERE ts >= ? AND ts < ? AND source = ?",
                               [.int(quarter * UsageRollup.quarter), .int((quarter + 1) * UsageRollup.quarter), .text(source)]) {
                result[source]?.latestEvent = $0.optionalInt(0).map(Date.init(milliseconds:))
            }
        }
        return result
    }

    /// `project`：每日、模型和速率只算这一个项目；各项目的合计不受它影响。`period` 为 nil 时算近 18 周，其中项目只算近 30 天。
    func summary(_ fleet: UsageFleet, scope: UsageMerge.Scope = .all, project: UsageProject? = nil, period: UsagePeriod? = nil, scannedAt: Date?, now: Date, calendar: Calendar) throws -> UsageSummary {
        let (days, end) = period?.days(now: now, calendar: calendar) ?? (UsageSummary.days(endingAt: now, calendar: calendar), nil)
        let starts = days.map(\.milliseconds), projectDays = period == nil ? UsageSummary.projectDays : days.count
        var cells: [UsageSummary.Key: UsageTotals] = [:], projectCells: [UsageSummary.ProjectKey: UsageTotals] = [:]
        var rates = scannedAt.map(UsageRates.init(asOf:))
        try reading {
            try forEachPart(fleet, scope, from: starts[0], to: end?.milliseconds ?? .max, edges: starts) { part in
                // 按每天真实的零点划分，夏令时切换日的 23 或 25 小时也正确；时钟回拨等造成的“未来”记录归今天。
                let day = starts.partitioningIndex { $0 > part.ts } - 1
                if day >= starts.count - projectDays { projectCells[UsageSummary.ProjectKey(day: day, project: part.project), default: UsageTotals()] += part.totals }
                guard project == nil || project == part.project else { return }
                cells[UsageSummary.Key(day: day, source: fleet.sources[part.member]!.display, model: part.model, channel: fleet.channel(part.channel, of: part.member)), default: UsageTotals()] += part.totals
            }
            if let range = rates?.range {
                try forEachEvent(fleet, scope, from: range.lowerBound, to: range.upperBound) { member, event, own in
                    if project == nil || project == own { rates!.add(event, source: fleet.sources[member]!.display) }
                }
            }
        }
        return UsageSummary(days: days, cells: cells.filter { $0.value.tokens != 0 }, projectCells: projectCells.filter { $0.value.tokens != 0 }, rates: rates, context: DayContext(now: now, calendar: calendar))
    }

    /// 详情页的用量卡片。`summary` 是“每日变化”用的那一份，只有近 18 周；更早的在这里从合计里补上，“全部”才是全部。
    /// `sources` 为 nil 时算 `summary` 里的全部来源。
    func linked(_ fleet: UsageFleet, scope: UsageMerge.Scope, summary: UsageSummary, sources: Set<String>?, providerID: String) throws -> LinkedUsage {
        var earlier: [UsageSummary.Key: UsageTotals] = [:], tokens: [Int64: Int] = [:]
        try reading {
            try forEachPart(fleet, scope, from: 0, to: summary.days[0].milliseconds) { part in
                guard UsageLink.includes(model: part.model, providerID: providerID, windowID: nil) else { return }
                earlier[UsageSummary.Key(day: -1, source: fleet.sources[part.member]!.display, model: part.model, channel: fleet.channel(part.channel, of: part.member)), default: UsageTotals()] += part.totals
                tokens[part.ts, default: 0] += part.totals.tokens // 几台都有的请求会先加后扣，扣完才知道这一刻钟有没有
            }
        }
        return LinkedUsage(days: summary.days, providerID: providerID,
                           recent: summary.cells.filter { sources?.contains($0.key.source.id) != false && UsageLink.includes(model: $0.key.model, providerID: providerID, windowID: nil) },
                           earlier: earlier.filter { $0.value.tokens != 0 }, earliest: tokens.filter { $0.value != 0 }.keys.min().map { Date(milliseconds: Int($0)) })
    }

    /// 每天、每个来源、每种模型、每个项目一行，分天和去重与 `summary` 相同。`names`：设备 ID → 名字。
    /// 近几天的，项目短名按 30 天里的全部项目起；别的按这段时间里的。都和界面一样。
    func export(_ fleet: UsageFleet, scope: UsageMerge.Scope, project: UsageProject?, period: UsagePeriod, now: Date, calendar: Calendar, names: [String: String]) throws -> [UsageExportRow] {
        struct Key: Hashable { let day: Int, member: SyncMember, model: String?, project: UsageProject }
        var (days, end) = period.days(now: now, calendar: calendar), count = days.count
        if case .recent = period { days = QuotaTrend.days(endingAt: now, count: UsageSummary.projectDays, calendar: calendar) }
        let starts = days.map(\.milliseconds)
        var cells: [Key: UsageTotals] = [:], paths = Set<String>()
        try reading {
            try forEachPart(fleet, scope, from: starts[0], to: end?.milliseconds ?? .max, edges: starts) { part in
                if let path = part.project.path { paths.insert(path) }
                let day = starts.partitioningIndex { $0 > part.ts } - 1
                guard day >= days.count - count, project == nil || project == part.project else { return }
                cells[Key(day: day, member: part.member, model: part.model, project: part.project), default: UsageTotals()] += part.totals
            }
        }
        let projectNames = UsageProject.exportNames(Array(paths))
        return cells.filter { $0.value.tokens != 0 }.map { key, totals in
            UsageExportRow(day: days[key.day], device: names[key.member.device]!, source: fleet.sources[key.member]!.display.name, model: key.model,
                           project: key.project.path.map { projectNames[$0]! }, totals: totals)
        }.sorted { ($0.day, $0.device, $0.source, $0.model ?? "", $0.project ?? "") < ($1.day, $1.device, $1.source, $1.model ?? "", $1.project ?? "") }
    }

    /// 各时间段的合计，顺序和 `spans` 一致；各段可以重叠。
    func totals(of spans: [UsageStore.Span], _ fleet: UsageFleet, scope: UsageMerge.Scope) throws -> [UsageTotals] {
        var result = spans.map { _ in UsageTotals() }
        guard let start = spans.map(\.range.lowerBound).min(), let end = spans.map(\.range.upperBound).max() else { return result }
        try reading {
            try forEachPart(fleet, scope, from: start, to: end, edges: spans.flatMap { [$0.range.lowerBound, $0.range.upperBound] }) { part in
                for (index, span) in spans.enumerated() where span.range.contains(part.ts) && span.includes(part.model, fleet.channel(part.channel, of: part.member)) { result[index] += part.totals }
            }
        }
        return result
    }

    /// 各台机器的 token 数，按去重后留下的那一份归属。
    func shares(_ fleet: UsageFleet, scope: UsageMerge.Scope, since: Int64, includes: (String?, UsageChannel) -> Bool) throws -> [String: Int] {
        var result: [String: Int] = [:]
        try reading {
            try forEachPart(fleet, scope, from: since) { part in
                if includes(part.model, fleet.channel(part.channel, of: part.member)) { result[part.member.device, default: 0] += part.totals.tokens }
            }
        }
        return result.filter { $0.value != 0 }
    }

    func unsyncableRequests() throws -> Int {
        var count = 0
        try reading { try store.db.query("SELECT total(requests) FROM main.usage_quarters WHERE syncable = 0") { count = $0.int(0) } }
        return count
    }

    /// 别的机器上一个额度来源的历史。
    func history(_ member: SyncMember, now: Date) throws -> HistoryMerge.Source {
        HistoryMerge.Source(member: member, samples: try devices().samples(device: member.device, source: member.ref).map(QuotaSample.init).filter { $0.isKept(at: now) },
                            cycles: try devices().cycles(device: member.device, source: member.ref))
    }
}

extension Array {
    /// 排好序的数组里，第一个满足条件的位置；都不满足时是 `count`。
    func partitioningIndex(where isAfter: (Element) -> Bool) -> Int {
        var low = 0, high = count
        while low < high {
            let middle = (low + high) / 2
            if isAfter(self[middle]) { high = middle } else { low = middle + 1 }
        }
        return low
    }
}

extension SyncUsageRow {
    var event: UsageEvent {
        UsageEvent(id: id, ts: ts, sessionID: "", model: model, input: input, output: output, cacheRead: cacheRead, cacheWrite5m: cacheWrite5m, cacheWrite1h: cacheWrite1h,
                   channel: channel, generationMs: generationMs)
    }
}
