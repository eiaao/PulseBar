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

    /// 重名的两个 Codex、过了重置时间的磁贴、窗口不在了和换了账号的固定。
    @Test func rendersIdentities() async throws {
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        func window(_ id: String, _ label: String, _ used: Double, _ hours: Double, _ length: Double) -> QuotaWindow {
            QuotaWindow(id: id, label: LocalizedMessage(label), usedPercent: used, resetsAt: now + hours * 3600, duration: length * 3600)
        }
        func open(_ name: String, _ locals: [(String, String?, [QuotaWindow])], syncs: Bool = false, account: String? = nil, age: Double = 60, error: String? = nil) throws -> AppState {
            let folder = home.appending(path: name), defaults = UserDefaults(suiteName: "pb-test-\(UUID().uuidString)")!, encoder = JSONEncoder()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            encoder.dateEncodingStrategy = .iso8601
            let sources = locals.map { QuotaSource(id: UUID(), providerID: $0.0, nickname: nil, options: [:], addedAt: now) }
            let states = Dictionary(uniqueKeysWithValues: zip(sources, locals).map { source, local in
                var snapshot = ProviderSnapshot(plan: local.1, windows: local.2, fetchedAt: now - age)
                snapshot.accountKey = account ?? source.id.uuidString
                return (source.id, QuotaStore.SourceState(snapshot: snapshot, error: error.map { .verbatim($0) }, failure: error == nil ? nil : .network, lastAttempt: now))
            })
            try encoder.encode(sources).write(to: folder.appending(path: "quota-sources.json"))
            try encoder.encode(states).write(to: folder.appending(path: "quota-cache.json"))
            defaults.set(syncs, forKey: "pb.sync.enabled")
            defaults.set("Mac", forKey: "pb.sync.name")
            let store = QuotaStore(defaults: defaults, directory: folder), usage = folder.appending(path: "usage.sqlite")
            let sync = SyncCenter(me: String(repeating: "a", count: 32), defaults: defaults, usageURL: usage, devicesURL: folder.appending(path: "devices.sqlite"), history: store.historyStore, discovers: false)
            return AppState(defaults: defaults, quotaStore: store, usageSources: UsageSourceConfig(), usageDatabaseURL: usage, sync: sync)
        }
        let weekly = window("secondary", "window.weekly", 68, 70, 168)
        let twins = try open("twins", [
            ("codex", "PLUS", [weekly]), ("codex", "PLUS", [window("secondary", "window.weekly", 43, 90, 168)]), ("claude", "MAX", [window("weekly", "window.weekly", 97, -1, 168)]),
            ("glm", nil, [window("5h", "window.fiveHour", 97, -1, 5), window("weekly", "window.weekly", 88, 50, 168)]),
        ])
        for entry in twins.entries.prefix(2) { twins.pin(entry.historyWindows[0], of: entry) }
        func remote(_ account: String, _ used: Double) -> SyncDevice {
            let snapshot = ProviderSnapshot(windows: [window("secondary", "window.weekly", used, 60, 168)], fetchedAt: now - 10)
            let source = SyncState.Source(ref: "stable", provider: "codex", site: "", account: account, title: nil, links: [], error: nil, snapshot: .init(snapshot))
            return SyncDevice(id: String(repeating: "c", count: 32), name: "Office", os: "windows", app: "1", syncedAt: now - 2, clockOffset: 0, state: SyncState(scannedAt: nil, sources: [source], usage: []))
        }
        // 缺窗口的占位、没固定的另一家、别的电脑换了账号。
        let lost = try open("lost", [("codex", "PLUS", [weekly]), ("claude", "MAX", [window("weekly", "window.weekly", 40, 70, 168)])], syncs: true)
        lost.sync.show(([remote("A", 97)], [:]), hasNews: false)
        let codex = lost.entries.first { $0.source.providerID == "codex" && $0.merged?.isRemote != true }!
        lost.pin(window("gone", "window.fiveHour", 10, 3, 5), of: codex)
        let office = lost.entries.first { $0.merged?.isRemote == true }!
        lost.pin(office.historyWindows[0], of: office)
        lost.sync.show(([remote("B", 16)], [:]), hasNews: false)
        lost.menuBarCount = 3
        // 详情页：同一张卡，结果来自别的电脑，那台先正常、后登录失效、又恢复；再看两台都失败、只有本机失败、过期和真低额混在一起。
        func far(_ error: SyncState.Failure?, _ windows: [QuotaWindow]) -> SyncDevice {
            let source = SyncState.Source(ref: "stable", provider: "codex", site: "", account: "P", title: nil, links: [], error: error, snapshot: .init(ProviderSnapshot(windows: windows, fetchedAt: now - 75)))
            return SyncDevice(id: String(repeating: "c", count: 32), name: "Desk c", os: "windows", app: "1", syncedAt: now - 2, clockOffset: 0, state: SyncState(scannedAt: nil, sources: [source], usage: []))
        }
        let low = [window("secondary", "window.weekly", 97, 3, 168)], mixed = [window("primary", "window.fiveHour", 97, -1, 5), window("secondary", "window.weekly", 92, 40, 168)]
        let details = try [("detail", nil), ("detail-local-failed", "HTTP 503")].map { name, error in
            (name, try open(name, [("codex", "PLUS", [window("secondary", "window.weekly", 70, 3, 168)])], syncs: true, account: "P", age: 150, error: error))
        }
        // 编号给出后，第三个被起名叫“Codex 1”。
        let clash = try open("clash", [("codex", "PLUS", [window("secondary", "window.weekly", 35, 70, 168)]), ("codex", "PLUS", [window("secondary", "window.weekly", 86, 90, 168)])])
        for entry in clash.entries.prefix(2) { clash.pin(entry.historyWindows[0], of: entry) }
        let named = QuotaSource(id: UUID(), providerID: "codex", nickname: "Codex 1", options: [:], addedAt: now)
        try clash.quotaStore.add(named, secret: nil, snapshot: ProviderSnapshot(plan: "PLUS", windows: [window("secondary", "window.weekly", 59, 50, 168)], fetchedAt: now - 30))
        let entry = clash.entries.first { $0.id == named.id }!
        clash.pin(entry.historyWindows[0], of: entry)
        // 到期：本机的 Qoder 套餐，别的电脑上的阶跃点数，都在刚过期的时候；现在的 30% 应该在前。
        func grant(_ provider: String, _ id: String, _ used: Double) -> ProviderSnapshot {
            ProviderSnapshot(windows: [QuotaWindow(id: id, label: LocalizedMessage("window.plan"), usedPercent: used, resetsAt: nil, duration: nil, expiresAt: now - 35, renews: provider == "qoder" ? true : nil)], fetchedAt: now - 70)
        }
        let expired = try open("expired", [("qoder", nil, grant("qoder", "plan", 75).windows), ("codex", "PLUS", [window("secondary", "window.weekly", 70, 70, 168)])], syncs: true)
        let step = SyncState.Source(ref: "step", provider: "stepfun", site: "", account: nil, title: nil, links: [], error: nil, snapshot: .init(grant("stepfun", "subscription", 97)))
        expired.sync.show(([SyncDevice(id: String(repeating: "c", count: 32), name: "Office", os: "windows", app: "1", syncedAt: now - 2, clockOffset: 0, state: SyncState(scannedAt: nil, sources: [step], usage: []))], [:]), hasNews: false)
        for entry in expired.entries where entry.source.providerID != "codex" { expired.pin(entry.historyWindows[0], of: entry) }
        for language in ProcessInfo.processInfo.environment["PB_RENDER_LANGS"].map({ $0.split(separator: ",").map(String.init) }) ?? Catalog.languages {
            I18n.shared.preview(language)
            defer { I18n.shared.preview(nil) }
            for dark in [true, false] {
                for entry in expired.entries where entry.source.providerID != "codex" {
                    try save(QuotasTabView(state: expired, selectedID: entry.id), "expired-\(entry.source.providerID)-\(language)-\(dark ? "dark" : "light")", NSSize(width: 408, height: 300), dark: dark)
                }
            }
            for (name, state) in [("expired", expired), ("twins", twins), ("lost", lost), ("clash", clash)] {
                for dark in [true, false] {
                    let suffix = "\(name)-\(language)-\(dark ? "dark" : "light")"
                    try save(QuotasTabView(state: state), "quotas-\(suffix)", NSSize(width: 408, height: 420), dark: dark)
                    try save(StatusBarPane(state: state) {}, "statusbar-\(suffix)", NSSize(width: 540, height: 860), dark: dark)
                    try save(Image(nsImage: StatusStrip.draw(state.statusStrip, onDark: dark)).padding(8), "strip-\(suffix)", NSSize(width: 408, height: 40), dark: dark)
                }
            }
            for (name, state) in details {
                let steps: [(String, SyncState.Failure?, [QuotaWindow])] = [("1-good", nil, low), ("2-auth", .auth, low), ("3-recovered", nil, low), ("4-mixed-low", nil, mixed), ("5-mixed-auth", .auth, mixed)]
                for dark in [true, false] {
                    state.sync.show(([far(steps[0].1, steps[0].2)], [:]), hasNews: false)
                    let page = QuotasTabView(state: state, selectedID: state.entries[0].id).usesInterfaceTypesetting().environment(\.colorScheme, dark ? .dark : .light)
                    func open() -> NSView {
                        let hosting = NSHostingView(rootView: page.frame(width: 408, height: 300, alignment: .top).background(Theme.canvasTop))
                        hosting.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                        hosting.frame = NSRect(x: 0, y: 0, width: 408, height: 300)
                        return hosting
                    }
                                        for (step, error, windows) in steps {
                        state.sync.show(([far(error, windows)], [:]), hasNews: false)
                        let hosting = open()
                        hosting.layoutSubtreeIfNeeded()
                        try await Task.sleep(for: .milliseconds(10))
                        hosting.layoutSubtreeIfNeeded()
                        let rep = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
                        hosting.cacheDisplay(in: hosting.bounds, to: rep)
                        try #require(rep.representation(using: .png, properties: [:]))
                            .write(to: URL(filePath: ProcessInfo.processInfo.environment["PB_RENDER_DIR"]!).appending(path: "\(name)-\(step)-\(language)-\(dark ? "dark" : "light").png"))
                    }
                }
            }
        }
    }
}
