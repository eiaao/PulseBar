import AppKit
import Foundation
import Testing
@testable import PulseBar

/// 状态栏的额度位：只有这一轮读到、还没过重置时间的才算现在的值。
@MainActor @Suite struct QuotaReadingTests {
    struct Slots: Decodable {
        struct Window: Decodable {
            let id, label: String
            let used: Double
            let resetsIn, duration: TimeInterval?
        }

        struct Source: Decodable {
            let id, provider: String
            let readAgo: TimeInterval
            let error: SyncState.Failure?
            let account: String?
            let windows: [Window]
        }

        struct Pin: Decodable {
            let source, window, label: String
            let duration: TimeInterval?
            let account: String?
        }

        struct Expected: Decodable, Equatable {
            let source, window: String
            let state: String
            let remaining: Double?
        }

        struct Case: Decodable, CustomTestStringConvertible {
            let name: String
            let slots: Int
            let turn: Int?
            let pins: [Pin]?
            let sources: [Source]
            let expect: [Expected]
            var testDescription: String { name }
        }

        let cases: [Case]

        static let samples = try! JSONDecoder().decode(Slots.self, from: Data(contentsOf: URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../Fixtures/status-bar/slots.json"))).cases
    }

    private let defaults = UserDefaults(suiteName: "pb-test-\(UUID().uuidString)")!
    private let home = FileManager.default.temporaryDirectory.appending(path: "pb-reading-\(UUID().uuidString)")
    private let now = Date()

    /// 按上次成功的结果和之后的错误写好缓存再打开，和重新启动应用一样。
    private func open(_ items: [Slots.Source]) throws -> (state: AppState, names: [UUID: String]) {
        let sources = items.map { QuotaSource(id: UUID(), providerID: $0.provider, options: [:], addedAt: now) }
        var states: [UUID: QuotaStore.SourceState] = [:]
        for (item, source) in zip(items, sources) {
            var snapshot = ProviderSnapshot(fetchedAt: now.addingTimeInterval(-item.readAgo))
            snapshot.windows = item.windows.map {
                QuotaWindow(id: $0.id, label: LocalizedMessage($0.label), usedPercent: $0.used, resetsAt: $0.resetsIn.map(now.addingTimeInterval), duration: $0.duration)
            }
            snapshot.accountKey = item.account
            states[source.id] = QuotaStore.SourceState(snapshot: snapshot, error: item.error.map { .verbatim($0.rawValue) }, failure: item.error, lastAttempt: now)
        }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(sources).write(to: home.appending(path: "quota-sources.json"))
        try encoder.encode(states).write(to: home.appending(path: "quota-cache.json"))
        let state = AppState(defaults: defaults, quotaStore: QuotaStore(defaults: defaults, directory: home), usageSources: UsageSourceConfig(), usageDatabaseURL: home.appending(path: "usage.sqlite"))
        return (state, Dictionary(uniqueKeysWithValues: zip(sources.map(\.id), items.map(\.id))))
    }

    @Test(arguments: Slots.samples) func slotsMatchTheSamples(sample: Slots.Case) throws {
        let (state, names) = try open(sample.sources)
        state.statusBarPins = (sample.pins ?? []).map { pin in
            let source = names.first { $0.value == pin.source }?.key ?? UUID()
            return QuotaPin(source: source, window: pin.window, label: LocalizedMessage(pin.label), duration: pin.duration, account: pin.account, provider: "claude", title: pin.source)
        }
        let slots = state.quotaSlots(at: now, size: sample.slots, start: sample.turn ?? 0).shown.map { slot in
            Slots.Expected(source: slot.entry.map { names[$0.id]! } ?? slot.pin!.title, window: slot.reading?.window.id ?? slot.pin!.window,
                           state: slot.problem.map { "\($0)" } ?? "\(slot.reading!.state)", remaining: slot.reading?.remaining)
        }
        #expect(slots == sample.expect)
    }

    /// 报告里的例子，看最后画出来的那一格。
    @Test func aFailedReadingIsNotDrawnAsTheCurrentValue() throws {
        let (state, _) = try open(Slots.samples[3].sources)
        #expect(state.statusStrip.prefix(2) == [
            .quota(providerID: "codex", remaining: 30),
            .quota(providerID: "claude", remaining: nil, note: t("statusBar.awaiting"), isCurrent: false),
        ])
        #expect(state.statusStripTip?.contains("network") == true) // 没更新的原因
        #expect(state.statusStripTip?.contains("3%") == false)
    }

    /// 几台电脑：本机失败、另一台读得到，是现在的；另一台自己也失败了，就不是。
    @Test func readingsFromAnotherMachineAreJudgedByItsOwnResult() throws {
        func card(error: SyncState.Failure?, readAgo: TimeInterval) throws -> QuotaStore.Entry {
            var mine = ProviderSnapshot(fetchedAt: now - 7200), theirs = ProviderSnapshot(fetchedAt: now - readAgo)
            mine.accountKey = "x"
            theirs.accountKey = "x"
            theirs.windows = [QuotaWindow(id: "weekly", label: LocalizedMessage("window.weekly"), usedPercent: 40, resetsAt: now + 86400, duration: 7 * 86400)]
            let local = QuotaStore.Entry(source: QuotaSource(id: UUID(), providerID: "claude", options: [:], addedAt: now), provider: ProviderRegistry.provider("claude")!,
                                         state: .init(snapshot: mine, error: .verbatim("offline")), effectiveRefreshMinutes: 2)
            let remote = SyncState.Source(ref: "r", provider: "claude", site: "", account: "x", title: nil, links: [], error: error, snapshot: .init(theirs))
            let device = SyncDevice(id: "b", name: "PC", os: "windows", app: "1", clockOffset: 0, state: SyncState(scannedAt: nil, sources: [remote], usage: []))
            return try #require(QuotaMerger(me: "a", localName: "Mac", devices: [device], links: ["b": .online], overrides: [:], now: now).entries([local], usageLinks: [:]).first)
        }
        #expect(try card(error: nil, readAgo: 60).tightestReading(at: now)?.state == .current)
        #expect(try card(error: .network, readAgo: 60).tightestReading(at: now)?.state == .lastKnown)
        #expect(try card(error: .network, readAgo: 60).readingProblem == LocalizedMessage("sync.failure.network"))
        #expect(try card(error: nil, readAgo: 1800).tightestReading(at: now)?.state == .lastKnown)
    }

    // MARK: - 固定

    /// 直接改存下的名字：用 `update` 会马上去刷新，那要读本机的登录。
    private func rename(_ names: [UUID: String], in store: QuotaStore) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(store.sources.map { source in
            var source = source
            source.nickname = names[source.id] ?? source.nickname
            return source
        }).write(to: home.appending(path: "quota-sources.json"))
    }

    private func reopen() -> AppState {
        AppState(defaults: defaults, quotaStore: QuotaStore(defaults: defaults, directory: home), usageSources: UsageSourceConfig(), usageDatabaseURL: home.appending(path: "usage.sqlite"))
    }

    /// 固定、改名、重启、删除来源、取消：身份一直是那个来源，不会悄悄换人。
    @Test func aPinKeepsItsIdentity() throws {
        let (state, names) = try open(Slots.samples.first { $0.pins?.count == 2 && $0.slots == 3 }!.sources), store = state.quotaStore
        let codex = try #require(store.entries.first { names[$0.id] == "B" }), claude = try #require(store.entries.first { names[$0.id] == "A" })
        state.pin(codex.historyWindows[1], of: codex)
        state.pin(codex.historyWindows[1], of: codex) // 不会重复
        state.pin(claude.historyWindows[0], of: claude)
        #expect(state.statusStrip.prefix(2) == [.quota(providerID: "codex", remaining: 60, note: LocalizedMessage("window.weekly").short.text), .quota(providerID: "claude", remaining: 62, note: "5h")])
        state.movePin(state.statusBarPins[1].id, by: -1)
        state.movePin(state.statusBarPins[0].id, by: -1) // 到头了

        try rename([codex.id: "Work"], in: store)
        #expect(reopen().pinnedSlots(at: now).map(\.name).last?.hasPrefix("Work") == true)
        let renamed = reopen()
        renamed.quotaStore.onChange?()
        #expect(reopen().statusBarPins.map(\.title) == ["Claude", "Work"])

        renamed.quotaStore.remove(codex.id)
        let slot = try #require(reopen().pinnedSlots(at: now).last)
        #expect(slot.problem == .removed && slot.reading == nil)
        #expect(slot.tip(at: now).contains("Work"))
        #expect(slot.segment(at: now, among: []) == .quota(providerID: "codex", remaining: nil, note: "\(LocalizedMessage("window.weekly").short.text) · \(t("statusBar.unavailable"))", isCurrent: false))
        #expect(reopen().settingsProblems(.statusBar) == 1)

        state.statusBarPins = []
        #expect(reopen().statusBarPins.isEmpty)
        #expect(reopen().quotaSlots(at: now).shown.map { names[$0.entry!.id]! } == ["C", "A"]) // 回到自动
    }

    /// 同一家两个账号固定同一种窗口：格子里写得出是哪个。
    @Test func pinsOfTheSameProviderAreTold() throws {
        let (first, names) = try open(Slots.samples.first { $0.name.hasPrefix("同一家两个账号") }!.sources)
        try rename(names.mapValues { $0 == "A" ? "Home" : "Work" }, in: first.quotaStore)
        let state = reopen()
        for entry in state.quotaStore.entries { state.pin(entry.historyWindows[1], of: entry) }
        let week = LocalizedMessage("window.weekly").short.text
        #expect(state.pinnedSlots(at: now).map { $0.segment(at: now, among: state.statusBarPins) }
            == [.quota(providerID: "claude", remaining: 39, note: "Home · \(week)"), .quota(providerID: "claude", remaining: 80, note: "Work · \(week)")])
    }

    /// 几台电脑的卡合并、拆开以后 ID 会换，固定的仍认得出。
    @Test func aPinSurvivesMergingWithAnotherMachine() throws {
        var theirs = ProviderSnapshot(fetchedAt: now)
        theirs.accountKey = "x"
        theirs.windows = [QuotaWindow(id: "weekly", label: LocalizedMessage("window.weekly"), usedPercent: 40, resetsAt: now + 86400, duration: 7 * 86400)]
        let remote = SyncState.Source(ref: "r", provider: "claude", site: "", account: "x", title: nil, links: [], error: nil, snapshot: .init(theirs))
        let device = SyncDevice(id: "b", name: "PC", os: "windows", app: "1", clockOffset: 0, state: SyncState(scannedAt: nil, sources: [remote], usage: []))
        func cards(_ locals: [QuotaStore.Entry]) -> [QuotaStore.Entry] { QuotaMerger(me: "a", localName: "Mac", devices: [device], links: ["b": .online], overrides: [:], now: now).entries(locals, usageLinks: [:]) }
        let locals = [UUID(), UUID()].map { QuotaStore.Entry(source: QuotaSource(id: $0, providerID: "claude", options: [:], addedAt: now), provider: ProviderRegistry.provider("claude")!, state: .init(snapshot: theirs), effectiveRefreshMinutes: 2) }
        let alone = try #require(cards([]).first), merged = try #require(cards(locals).first)
        #expect(alone.id != merged.id)
        #expect(merged.contains(alone.id, me: "a")) // 只有别的电脑有时固定的
        #expect(locals.allSatisfy { merged.contains($0.id, me: "a") })
        #expect(!merged.contains(UUID(), me: "a"))
    }
}
