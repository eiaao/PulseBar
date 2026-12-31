import AppKit
import SwiftUI
import Testing
@testable import PulseBar

@MainActor @Suite struct QuotaAttentionTests {
    private let defaults = UserDefaults(suiteName: "pb-test-\(UUID().uuidString)")!
    private let home = FileManager.default.temporaryDirectory.appending(path: "pb-attention-\(UUID().uuidString)")
    private let now = Date()

    private var snapshot: ProviderSnapshot {
        ProviderSnapshot(windows: [QuotaWindow(id: "weekly", label: LocalizedMessage("window.weekly"), usedPercent: 70, resetsAt: now + 86400, duration: 604_800)], fetchedAt: now - 60)
    }

    private func open(_ locals: [QuotaStore.Entry], _ remote: SyncDevice) throws -> AppState {
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(locals.map(\.source)).write(to: home.appending(path: "quota-sources.json"))
        try encoder.encode(Dictionary(uniqueKeysWithValues: locals.map { ($0.id, $0.state) })).write(to: home.appending(path: "quota-cache.json"))
        defaults.set(true, forKey: "pb.sync.enabled")
        defaults.set("Mac", forKey: "pb.sync.name")
        let store = QuotaStore(defaults: defaults, directory: home), usage = home.appending(path: "usage.sqlite")
        let center = SyncCenter(me: String(repeating: "a", count: 32), defaults: defaults, usageURL: usage, devicesURL: home.appending(path: "devices.sqlite"), history: store.historyStore, discovers: false)
        let state = AppState(defaults: defaults, quotaStore: store, usageSources: UsageSourceConfig(), usageDatabaseURL: usage, sync: center)
        center.show(([remote], [:]), hasNews: false)
        return state
    }

    /// 点“需处理”去的是本机的订阅页，数的也只能是那里能处理的。
    @Test func attentionCountsWhatThePageCanFix() throws {
        func local(_ name: String, _ account: String, fails: Bool) -> QuotaStore.Entry {
            var snapshot = self.snapshot
            snapshot.accountKey = account
            return QuotaStore.Entry(source: QuotaSource(id: UUID(), providerID: "codex", nickname: name, options: [:], addedAt: now), provider: ProviderRegistry.provider("codex")!,
                                    state: .init(snapshot: snapshot, error: fails ? .verbatim("expired") : nil, failure: fails ? .auth : nil), effectiveRefreshMinutes: 2)
        }
        var theirs = snapshot
        theirs.fetchedAt = now - 10
        let source = SyncState.Source(ref: "r", provider: "codex", site: "", account: "P", title: "Far", links: [], error: .auth, snapshot: .init(theirs))
        let far = SyncDevice(id: String(repeating: "c", count: 32), name: "Office", os: "windows", app: "1", syncedAt: now - 2, clockOffset: 0, state: SyncState(scannedAt: nil, sources: [source], usage: []))
        /// 总览右上角有没有“需处理”：那一块里只有它是彩色的。
        func isShown(_ state: AppState) throws -> Bool {
            let view = NSHostingView(rootView: QuotasTabView(state: state).environment(\.colorScheme, .dark).frame(width: 408, height: 300, alignment: .top).background(Color.black))
            view.frame = NSRect(x: 0, y: 0, width: 408, height: 300)
            view.layoutSubtreeIfNeeded()
            let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: image)
            let scale = image.pixelsWide / 408
            for x in stride(from: 260 * scale, to: 390 * scale, by: 1) {
                for y in stride(from: 16 * scale, to: 34 * scale, by: 1) {
                    if let color = image.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB), color.saturationComponent > 0.6, color.brightnessComponent > 0.6 { return true }
                }
            }
            return false
        }
        let cases: [(String, [QuotaStore.Entry], Int)] = [
            ("只有远端出错", [local("Current", "Q", fails: false)], 0),
            ("另有本机出错", [local("Current", "Q", fails: false), local("Local-F", "F", fails: true)], 1),
            ("合卡，本机正常", [local("A", "P", fails: false)], 0),
            ("合卡，本机正常，另有本机出错", [local("A", "P", fails: false), local("Local-F", "F", fails: true)], 1),
            ("合卡，两边都出错", [local("A", "P", fails: true)], 1),
        ]
        for (name, locals, expected) in cases {
            let state = try open(locals, far)
            #expect(state.settingsProblems(.subscriptions) == expected, "\(name)")
            #expect(try isShown(state) == (expected > 0), "\(name)")
        }
    }
}
