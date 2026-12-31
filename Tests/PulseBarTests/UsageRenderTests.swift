import AppKit
import SwiftUI
import Testing
@testable import PulseBar

/// 人工看排版：设 `PB_RENDER_DIR` 时，用合成数据画出自选时间、缓存命中率和输出速度、渠道说明、固定额度。
/// `PB_RENDER_LANGS` 用逗号隔开语种，不设就是全部。
@MainActor @Suite(.enabled(if: ProcessInfo.processInfo.environment["PB_RENDER_DIR"] != nil), .serialized) struct UsageRenderTests {
    private let home = FileManager.default.temporaryDirectory.appending(path: "pb-render-\(UUID().uuidString)"), now = Date()

    private func state() throws -> AppState {
        let defaults = UserDefaults(suiteName: "pb-test-\(UUID().uuidString)")!
        let store = try UsageStore(url: home.appending(path: "usage.sqlite"))
        // 420 天，每天几条：Claude Code 没有耗时，OpenCode 有渠道和耗时。
        let kinds: [(source: String, project: String, model: String, channel: String?, time: Int64?)] = [
            ("claude", "/w/shop/web", "claude-opus-5-6", nil, nil), ("codex", "/w/blog", "gpt-6.2-sol", nil, nil), ("opencode", "/w/a-rather-long-project-directory-name", "glm-5.4", "glm", 40_000),
            ("opencode", "/w/shop/web", "glm-5.4", "other", 30_000), ("opencode", "/w/blog", "glm-5.4", nil, nil), ("kimi", "/w/shop/web", "kimi-for-coding", nil, 25_000),
        ]
        for day in 0..<420 {
            let ts = now.milliseconds - Int64(day) * 86_400_000 - 3_600_000, size = Int64(1 + (day * 7919) % 11)
            for (index, kind) in kinds.enumerated() {
                let values: [SQLiteConnection.Value] = [
                    .text(kind.source), .text("\(day)-\(index)"), .int(ts - Int64(index)), .text(kind.project), .text(kind.model), .int(size * 21_000), .int(size * 1700),
                    .int(size * 410_000), .int(size * 9000), .text(kind.channel), .int(kind.time),
                ]
                try store.db.run("INSERT INTO usage_events VALUES (?,'l',?,?,'s',?,?,NULL,?,?,NULL,?,?,0,?,?)", values)
            }
        }
        func window(_ id: String, _ label: String, _ used: Double, _ hours: Double, _ length: Double) -> QuotaWindow {
            QuotaWindow(id: id, label: LocalizedMessage(label), usedPercent: used, resetsAt: now + hours * 3600, duration: length * 3600)
        }
        let sources = [("claude", "Work"), ("codex", nil), ("glm", nil), ("claude", "Personal")].map { QuotaSource(id: UUID(), providerID: $0.0, nickname: $0.1, options: [:], addedAt: now) }
        var states: [UUID: QuotaStore.SourceState] = [:]
        for (source, (age, error, windows)) in zip(sources, [
            (60, nil, [window("5h", "window.fiveHour", 38, 2, 5), window("weekly", "window.weekly", 61, 70, 168)]),
            (7200, "network", [window("weekly", "window.weekly", 70, 40, 168)]),
            (60, nil, [window("weekly", "window.weekly", 22, 90, 168)]),
            (90_000, "network", [window("5h", "window.fiveHour", 97, -3, 5)]),
        ] as [(Double, String?, [QuotaWindow])]) {
            var snapshot = ProviderSnapshot(fetchedAt: now - age)
            snapshot.windows = windows
            states[source.id] = .init(snapshot: snapshot, error: error.map { _ in .verbatim("HTTP 503") }, failure: error.flatMap(SyncState.Failure.init), lastAttempt: now)
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(sources).write(to: home.appending(path: "quota-sources.json"))
        try encoder.encode(states).write(to: home.appending(path: "quota-cache.json"))
        let state = AppState(defaults: defaults, quotaStore: QuotaStore(defaults: defaults, directory: home), usageSources: UsageSourceConfig(), usageDatabaseURL: home.appending(path: "usage.sqlite"))
        state.menuBarCount = 4
        return state
    }

    private func save(_ view: some View, _ name: String, _ size: NSSize, dark: Bool) throws {
        let hosting = NSHostingView(rootView: view.usesInterfaceTypesetting().environment(\.colorScheme, dark ? .dark : .light).frame(width: size.width, height: size.height, alignment: .top).background(Theme.canvasTop))
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        hosting.layoutSubtreeIfNeeded()
        let rep = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        try #require(rep.representation(using: .png, properties: [:])).write(to: URL(filePath: ProcessInfo.processInfo.environment["PB_RENDER_DIR"]!).appending(path: "\(name).png"))
    }

    @Test func rendersNewScreens() async throws {
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let state = try state(), calendar = state.calendar, entries = state.quotaStore.entries
        for (entry, index) in [(entries[1], 0), (entries[0], 0), (entries[3], 0)] { state.pin(entry.historyWindows[index], of: entry) }
        let glm = entries[2]
        await state.loadTrend(for: glm, now: now)
        let trend = try #require(state.trends[glm.id])
        func day(_ back: Int) -> CalendarDay { CalendarDay(now - Double(back) * 86400, calendar) }
        for language in ProcessInfo.processInfo.environment["PB_RENDER_LANGS"].map({ $0.split(separator: ",").map(String.init) }) ?? Catalog.languages {
            I18n.shared.preview(language)
            defer { I18n.shared.preview(nil) }
            for dark in [true, false] {
                let suffix = "\(language)-\(dark ? "dark" : "light")"
                for (name, period, height) in [("custom", .custom(day(29), day(0)), 1500), ("custom-year", .custom(day(364), day(0)), 640), ("last-month", .lastMonth, 640), ("one-day", .custom(day(40), day(40)), 640)] as [(String, UsagePeriod, CGFloat)] {
                    state.usagePeriod = period
                    for _ in 0..<500 where state.shownUsage == nil { try await Task.sleep(for: .milliseconds(5)) }
                    try save(UsageTabView(state: state), "usage-\(name)-\(suffix)", NSSize(width: 408, height: height), dark: dark)
                }
                try save(LinkedUsageCard(state: state, entry: glm, data: trend, now: now).padding(14), "linked-\(suffix)", NSSize(width: 408, height: 440), dark: dark)
                try save(QuotasTabView(state: state), "quotas-\(suffix)", NSSize(width: 408, height: 560), dark: dark)
                try save(StatusBarPane(state: state) {}, "statusbar-\(suffix)", NSSize(width: 540, height: 860), dark: dark)
                try save(Image(nsImage: StatusStrip.draw(state.statusStrip, onDark: dark)).padding(8), "strip-\(suffix)", NSSize(width: 408, height: 40), dark: dark)
            }
        }
    }
}
