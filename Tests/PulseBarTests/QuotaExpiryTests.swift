import Foundation
import Testing
@testable import PulseBar

/// 额度的期限：到了就不能当成现在的余量，不管结果来自本机还是别的电脑。
@MainActor @Suite struct QuotaExpiryTests {
    private let defaults = UserDefaults(suiteName: "pb-test-\(UUID().uuidString)")!
    private let home = FileManager.default.temporaryDirectory.appending(path: "pb-expiry-\(UUID().uuidString)")
    private let now = Date()

    private func entry(_ provider: String, _ snapshot: ProviderSnapshot, name: String? = nil) -> QuotaStore.Entry {
        QuotaStore.Entry(source: QuotaSource(id: UUID(), providerID: provider, nickname: name, options: [:], addedAt: now), provider: ProviderRegistry.provider(provider)!,
                         state: .init(snapshot: snapshot), effectiveRefreshMinutes: 2)
    }

    /// 和真的同步一样：转成 JSON 再读回来。
    private func device(_ provider: String, _ snapshot: ProviderSnapshot, error: SyncState.Failure? = nil) throws -> SyncDevice {
        let source = SyncState.Source(ref: "r", provider: provider, site: "", account: nil, title: nil, links: [], error: error, snapshot: .init(snapshot))
        let state = try JSONDecoder().decode(SyncState.self, from: JSONEncoder().encode(SyncState(scannedAt: nil, sources: [source], usage: [])))
        return SyncDevice(id: String(repeating: "c", count: 32), name: "Office", os: "windows", app: "1", syncedAt: now - 2, clockOffset: 0, state: state)
    }

    private func received(_ provider: String, _ snapshot: ProviderSnapshot, at time: Date) throws -> QuotaStore.Entry {
        try #require(QuotaMerger(me: "a", localName: "Mac", devices: [device(provider, snapshot)], links: [:], overrides: [:], now: time).entries([], usageLinks: [:]).first)
    }

    private func open(_ locals: [QuotaStore.Entry], remotes: [SyncDevice] = []) throws -> AppState {
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(locals.map(\.source)).write(to: home.appending(path: "quota-sources.json"))
        try encoder.encode(Dictionary(uniqueKeysWithValues: locals.map { ($0.id, $0.state) })).write(to: home.appending(path: "quota-cache.json"))
        defaults.set(!remotes.isEmpty, forKey: "pb.sync.enabled")
        defaults.set("Mac", forKey: "pb.sync.name")
        let store = QuotaStore(defaults: defaults, directory: home), usage = home.appending(path: "usage.sqlite")
        let center = SyncCenter(me: String(repeating: "a", count: 32), defaults: defaults, usageURL: usage, devicesURL: home.appending(path: "devices.sqlite"), history: store.historyStore, discovers: false)
        let state = AppState(defaults: defaults, quotaStore: store, usageSources: UsageSourceConfig(), usageDatabaseURL: usage, sync: center)
        if center.isOn { center.show((remotes, [:]), hasNews: false) }
        return state
    }

    /// 真的解析出来的。`expires`：各桶多久以后到期，剩余 3%、8%……
    private func stepFun(_ buckets: [(remaining: Int, expiresIn: TimeInterval)]) throws -> ProviderSnapshot {
        let list = buckets.enumerated().map { index, bucket in
            #"{"type":"\#(index == 0 ? "subscription" : "topup")","total":"100","remaining":"\#(bucket.remaining)","used_percent":\#(100 - bucket.remaining),"resets_at_ms":null,"expires_at_ms":\#((now + bucket.expiresIn).milliseconds)}"#
        }.joined(separator: ",")
        let data = Data(#"{"account":{"id":"acct"},"plan":{"name":"Plus"},"quota":{"state":"known","credit_buckets":[\#(list)]}}"#.utf8)
        return try StepFunProvider().parse(data, now: now - 70).0
    }

    private func qoder(remaining: Int, expiresIn: TimeInterval, readAgo: TimeInterval = 70) throws -> ProviderSnapshot {
        let data = Data(#"{"response":{"response":{"usage":{"userId":"u","expiresAt":\#((now + expiresIn).milliseconds),"userQuota":{"total":2000,"remaining":\#(remaining)}}}}}"#.utf8)
        return try QoderProvider().parse(data, now: now - readAgo).0
    }

    private var current: QuotaStore.Entry {
        entry("codex", ProviderSnapshot(windows: [QuotaWindow(id: "weekly", label: LocalizedMessage("window.weekly"), usedPercent: 70, resetsAt: now + 86400, duration: 604_800)], fetchedAt: now - 60), name: "Current")
    }

    // MARK: 样例

    /// 协议样例，Windows 版用同一份。
    @Test func windowsMatchTheSamples() throws {
        let url = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../Fixtures/sync/window-expiry.json")
        let file = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let time = Date(milliseconds: file["now"] as! Int), readAt = file["readAt"] as! Int
        for item in file["cases"] as! [[String: Any]] {
            let name = item["name"] as! String, provider = item["provider"] as! String
            let snapshot: [String: Any] = ["at": readAt, "plan": NSNull(), "windows": [item["window"]!], "resets": [], "resetsAt": NSNull(), "balances": [], "notes": []]
            let source: [String: Any] = ["ref": "r", "provider": provider, "site": "", "account": NSNull(), "title": NSNull(), "links": [], "error": NSNull(), "snapshot": snapshot]
            let decoded = try? JSONDecoder().decode(SyncState.Source.self, from: JSONSerialization.data(withJSONObject: source))
            #expect((decoded?.isValid == true) == (item["valid"] as! Bool), "\(name)")
            guard item["valid"] as! Bool, let decoded else { continue }
            let device = SyncDevice(id: "b", name: "PC", os: "windows", app: "1", syncedAt: time, clockOffset: 0, state: SyncState(scannedAt: nil, sources: [decoded], usage: []))
            let entry = try #require(QuotaMerger(me: "a", localName: "Mac", devices: [device], links: [:], overrides: [:], now: time).entries([], usageLinks: [:]).first)
            let reading = try #require(entry.tightestReading(at: time))
            #expect("\(reading.state)" == item["state"] as! String, "\(name)")
            let reset = QuotaFormat.resetText(reading.window, now: time)
            switch item["until"] as? String {
            case "expired": #expect(reset == t("quota.credit.expired"), "\(name)")
            case "reset": #expect(reset == t("quota.reset.due"), "\(name)")
            case "unknown": #expect(reset == t("quota.credit.expiryUnknown"), "\(name)")
            case "unmeasured": #expect(reading.remaining == nil && reading.window.percentText(at: time) == "—", "\(name)")
            default: #expect(![t("quota.credit.expired"), t("quota.reset.due"), t("quota.credit.expiryUnknown")].contains(reset), "\(name)")
            }
        }
    }

    // MARK: 一次性额度

    @Test func bothMachinesAgreeOnTheMoment() throws {
        let snapshot = try stepFun([(3, 10)]), local = entry("stepfun", snapshot)
        for (offset, state) in [(9.0, WindowReading.State.current), (10, .awaiting), (11, .awaiting)] {
            let time = Date(milliseconds: Int((now + offset).milliseconds)) // 协议精确到毫秒
            #expect(local.tightestReading(at: time)?.state == state)
            #expect(try received("stepfun", snapshot, at: time).tightestReading(at: time)?.state == state, "+\(offset)")
        }
    }

    /// 收到的 3% 已经作废：现在的 30% 在前，固定的提示说的是到期，不是重置。
    @Test func anExpiredGrantGivesWay() throws {
        let state = try open([current], remotes: [device("stepfun", stepFun([(3, -5)]))])
        #expect(state.subscriptionEntries.map(\.title) == ["Current", "StepFun"])
        let grant = try #require(state.entries.first { $0.source.providerID == "stepfun" })
        #expect(grant.status(at: now) == nil)
        #expect(grant.kind == .subscription) // 不变成余额卡
        #expect(state.quotaSlots(at: now, size: 1, start: 0).shown.first?.reading?.remaining == 30)
        state.pin(grant.historyWindows[0], of: grant)
        let slot = try #require(state.pinnedSlots(at: now).first)
        guard case let .quota(_, remaining, note, isCurrent) = slot.segment(at: now, among: state.statusBarPins) else { return }
        #expect(remaining == nil && !isCurrent)
        #expect(note?.contains(t("quota.credit.expired")) == true && note?.contains(t("statusBar.awaiting")) == false)
        #expect(slot.summary(at: now) == t("statusBar.tip.expired", ["name": slot.title, "ago": QuotaFormat.shortAgo(now - 70, now: now)]))
    }

    /// 两桶只有一桶到期：看没到期的那桶。
    @Test func onlyTheExpiredBucketIsIgnored() throws {
        let snapshot = try stepFun([(3, -5), (8, 86400)])
        for card in [entry("stepfun", snapshot), try received("stepfun", snapshot, at: now)] {
            #expect(card.tightestReading(at: now)?.remaining == 8)
            #expect(card.status(at: now) == .critical)
            #expect(card.historyWindows.count == 2)
        }
    }

    /// 旧版没有传到期时间：数还在，写明是上次的，不告急，也不挤掉现在的 30%。
    @Test func anOldPeersGrantIsNotTrusted() throws {
        var snapshot = try stepFun([(3, 86400)])
        snapshot.windows = snapshot.windows.map { QuotaWindow(id: $0.id, label: $0.label, usedPercent: $0.usedPercent, resetsAt: nil, duration: nil) }
        let state = try open([current], remotes: [device("stepfun", snapshot)])
        #expect(state.subscriptionEntries.map(\.title) == ["Current", "StepFun"])
        let grant = try #require(state.entries.first { $0.source.providerID == "stepfun" })
        #expect(grant.tightestReading(at: now)?.state == .lastKnown && grant.status(at: now) == nil)
        #expect(!grant.isCurrent(at: now))
        #expect(state.quotaSlots(at: now, size: 1, start: 0).shown.first?.reading?.remaining == 30)
    }

    // MARK: 套餐有效期

    /// 套餐到期不是重置，也不是一次性额度：到期后不能当现在的，历史一直记。
    @Test func aPlanThatEndsKeepsItsHistory() async throws {
        let before = try qoder(remaining: 1500, expiresIn: -5, readAgo: 90), after = try qoder(remaining: 500, expiresIn: -5)
        let local = entry("qoder", after), window = try #require(after.windows.first)
        #expect(window.resetsAt == nil)
        #expect(local.tightestReading(at: now)?.state == .awaiting)
        #expect(local.tightestReading(at: now - 10)?.remaining == 25) // 到期之前
        #expect(try received("qoder", after, at: now).tightestReading(at: now)?.state == .awaiting)
        #expect(after.recordedWindows.map(\.id) == ["plan"])

        let state = try open([local, current]), card = try #require(state.entries.first { $0.id == local.id })
        #expect(state.subscriptionEntries.map(\.title) == ["Current", "Qoder"])
        #expect(state.quotaSlots(at: now, size: 1, start: 0).shown.first?.reading?.remaining == 30)
        #expect(card.state.snapshot?.recordedWindows.map(\.id) == ["plan"]) // 重启以后也一样
        let history = QuotaHistoryStore(databaseURL: home.appending(path: "record.sqlite"))
        for snapshot in [before, after] { try await history.record(sourceID: local.id, providerID: "qoder", snapshot: snapshot, at: snapshot.fetchedAt) }
        let samples = try await history.samples(local.id, now: now), used: [Double] = samples.values.flatMap(\.self).filter { $0.unit == "percent" }.map(\.value)
        #expect(used == [25, 75])

        // 续费后读到新的：马上恢复。
        #expect(entry("qoder", try qoder(remaining: 2000, expiresIn: 86400)).tightestReading(at: now)?.remaining == 100)
    }

    /// 套餐没给到期时间：25% 只算上次的，不挤掉现在的 30%；历史照记，重启后一样。
    @Test func aPlanWithoutAnEndIsNotTrusted() throws {
        let data = Data(#"{"response":{"response":{"usage":{"userId":"u","userQuota":{"total":2000,"remaining":500}}}}}"#.utf8)
        let snapshot = try QoderProvider().parse(data, now: now - 70).0
        #expect(snapshot.recordedWindows.map(\.id) == ["plan"])
        for state in [try open([entry("qoder", snapshot), current]), try open([current], remotes: [device("qoder", snapshot)])] {
            #expect(state.quotaSlots(at: now, size: 1, start: 0).shown.first?.reading?.remaining == 30)
            #expect(state.entries.first { $0.source.providerID == "qoder" }?.tightestReading(at: now)?.state == .lastKnown)
        }
    }

    // MARK: 占位的百分比

    /// MiMo 没给有效总量时 0% 是占位：不排在前面、不记历史。真的用完了照常是 0%。
    @Test func aPlaceholderIsNotAReading() throws {
        func plan(_ total: Int) throws -> ProviderSnapshot {
            func text(_ date: Date) -> String { String(date.formatted(.iso8601).dropLast()).replacingOccurrences(of: "T", with: " ") }
            let data = Data(#"{"plan_code":"pro","period":{"start_at":"\#(text(now - 864_000))","end_at":"\#(text(now + 864_000))"},"auto_renew":true,"quota":{"total_credits":\#(total),"used_credits":\#(total),"remaining_credits":0}}"#.utf8)
            return try MiMoProvider().parsePlan(data, now: now - 70)
        }
        for (total, first) in [(0, 30.0), (1000, 0)] {
            let snapshot = try plan(total)
            #expect(snapshot.recordedWindows.isEmpty == (total == 0))
            for state in [try open([entry("mimo", snapshot), current]), try open([current], remotes: [device("mimo", snapshot)])] {
                #expect(state.quotaSlots(at: now, size: 1, start: 0).shown.first?.reading?.remaining == first, "\(total)")
                #expect(state.entries.first { $0.source.providerID == "mimo" }?.status(at: now) == (total == 0 ? nil : .critical))
            }
        }
    }

    /// 一次性额度仍然不记历史。
    @Test func grantsAreNotRecorded() throws {
        #expect(try stepFun([(3, 86400), (8, -5)]).recordedWindows.isEmpty)
    }
}
