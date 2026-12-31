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
            let windows: [Window]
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
        let slots = state.quotaSlots(at: now, size: sample.slots, start: sample.turn ?? 0).shown.map {
            Slots.Expected(source: names[$0.entry.id]!, window: $0.reading.window.id, state: "\($0.reading.state)", remaining: $0.reading.remaining)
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
}
