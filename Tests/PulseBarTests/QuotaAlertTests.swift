import Foundation
import Testing
@testable import PulseBar

private let week: TimeInterval = 7 * 86400
private let start = try! Date("2026-12-20T14:00:00Z", strategy: .iso8601) // 周日

@MainActor
private final class FakeNotifier: Notifier {
    var allowed = true
    var failure: LocalizedMessage?
    var bodies: [String] = []

    struct Failed: LocalizedMessageError { let message: LocalizedMessage }

    func isAllowed() async -> Bool { allowed }
    func requestPermission() async throws -> Bool { allowed }
    func send(title: String, body: String) async throws {
        if let failure { throw Failed(message: failure) }
        bodies.append(body)
    }
}

/// 几个来源、一份设置、一个假的通知中心；`restart` 相当于重新打开应用。
@MainActor
private final class Desk {
    let defaults = UserDefaults(suiteName: "pb-alerts-\(UUID().uuidString)")!
    let notifier = FakeNotifier()
    var alerts: QuotaAlerts
    var entries: [QuotaStore.Entry] = []

    init() {
        defaults.set(true, forKey: "pb.weeklyAlerts")
        alerts = QuotaAlerts(defaults: defaults, notifier: notifier)
        connect()
    }

    func restart() {
        alerts = QuotaAlerts(defaults: defaults, notifier: notifier)
        connect()
    }

    private func connect() {
        alerts.entries = { [unowned self] in entries }
        alerts.calendar = { var calendar = Calendar(identifier: .gregorian); calendar.timeZone = .gmt; return calendar }
    }

    /// 刷新一轮，返回这轮发出的通知。
    func see(_ entries: QuotaStore.Entry..., at now: Date) async -> [String] {
        self.entries = entries
        let before = notifier.bodies.count
        await alerts.check(now: now)
        return Array(notifier.bodies[before...])
    }
}

private struct Reading {
    var id = "weekly"
    var label = LocalizedMessage("window.weekly")
    let remaining: Double
    var resetsAt = start.addingTimeInterval(week)
    var duration: TimeInterval? = week
}

private let claude = UUID(), codex = UUID()

private func entry(_ id: UUID = claude, _ provider: String = "claude", at now: Date, fetchedAt: Date? = nil, error: LocalizedMessage? = nil, _ readings: Reading...) -> QuotaStore.Entry {
    var snapshot = ProviderSnapshot(fetchedAt: fetchedAt ?? now)
    snapshot.windows = readings.map { QuotaWindow(id: $0.id, label: $0.label, usedPercent: 100 - $0.remaining, resetsAt: $0.resetsAt, duration: $0.duration) }
    return QuotaStore.Entry(source: QuotaSource(id: id, providerID: provider, options: [:], addedAt: start), provider: ProviderRegistry.provider(provider)!,
                            state: QuotaStore.SourceState(snapshot: snapshot, error: error), effectiveRefreshMinutes: 2)
}

/// 本周期还剩这么多时间的时刻。
private func moment(left percent: Double) -> Date { start.addingTimeInterval(week * (100 - percent) / 100) }

@Suite(.serialized) @MainActor
struct QuotaAlertTests {
    @Test(arguments: [
        (70, 86, nil), (38, 71, .tooFast), (38, 50, nil), (33, 50, .tooFast), (40, 80, nil), (10, 36, .nearlyOut), (10, 20, .nearlyOut), (5, 14, nil),
        (10, 19.9, nil), (10.1, 90, .tooFast), (39.9, 100, .tooFast), (0, 50, .nearlyOut),
    ] as [(Double, Double, QuotaAlerts.Kind?)])
    func rule(remaining: Double, timeLeft: Double, expected: QuotaAlerts.Kind?) {
        #expect(QuotaAlerts.kind(remaining: remaining, timeLeft: timeLeft) == expected)
    }

    @Test func eachKindOncePerCycle() async {
        let desk = Desk()
        #expect(await desk.see(entry(at: moment(left: 71), Reading(remaining: 60)), at: moment(left: 71)) == [])
        #expect(await desk.see(entry(at: moment(left: 50), Reading(remaining: 33)), at: moment(left: 50)).count == 1)
        #expect(await desk.see(entry(at: moment(left: 48), Reading(remaining: 28)), at: moment(left: 48)) == [])
        #expect(await desk.see(entry(at: moment(left: 40), Reading(remaining: 10)), at: moment(left: 40)).count == 1)
        #expect(await desk.see(entry(at: moment(left: 39), Reading(remaining: 4)), at: moment(left: 39)) == [])
    }

    @Test func nearlyOutSilencesTooFast() async {
        let desk = Desk()
        #expect(await desk.see(entry(at: moment(left: 60), Reading(remaining: 9)), at: moment(left: 60)).count == 1)
        // 厂商把数字调回来一点，或者用了重置卡
        #expect(await desk.see(entry(at: moment(left: 59), Reading(remaining: 20)), at: moment(left: 59)) == [])
    }

    @Test func remembersAcrossRestarts() async {
        let desk = Desk()
        #expect(await desk.see(entry(at: moment(left: 50), Reading(remaining: 33)), at: moment(left: 50)).count == 1)
        desk.restart()
        #expect(await desk.see(entry(at: moment(left: 49), Reading(remaining: 32)), at: moment(left: 49)) == [])
        #expect(await desk.see(entry(at: moment(left: 40), Reading(remaining: 8)), at: moment(left: 40)).count == 1)
        desk.restart()
        #expect(await desk.see(entry(at: moment(left: 39), Reading(remaining: 7)), at: moment(left: 39)) == [])
    }

    @Test func alertsAgainAfterTheReset() async {
        let desk = Desk()
        #expect(await desk.see(entry(at: moment(left: 40), Reading(remaining: 8)), at: moment(left: 40)).count == 1)
        // 重置时间差几分钟，还是这个周期
        #expect(await desk.see(entry(at: moment(left: 39), Reading(remaining: 8, resetsAt: start.addingTimeInterval(week + 300))), at: moment(left: 39)) == [])
        let next = moment(left: -50) // 下个周期过了一半
        #expect(await desk.see(entry(at: next, Reading(remaining: 33, resetsAt: start.addingTimeInterval(2 * week))), at: next).count == 1)
    }

    /// 用了会重开一周的重置卡：没到原来的重置时间就换了周期。
    @Test func alertsAgainWhenTheCycleRestartsEarly() async {
        let desk = Desk()
        #expect(await desk.see(entry(at: moment(left: 60), Reading(remaining: 8)), at: moment(left: 60)).count == 1)
        let restarted = moment(left: 60), later = restarted.addingTimeInterval(week * 0.3)
        #expect(await desk.see(entry(at: later, Reading(remaining: 9, resetsAt: restarted.addingTimeInterval(week))), at: later).count == 1)
    }

    @Test func ignoresFailedAndOldResults() async {
        let desk = Desk(), now = moment(left: 50)
        #expect(await desk.see(entry(at: now, error: .verbatim("x"), Reading(remaining: 5)), at: now) == [])
        #expect(await desk.see(entry(at: now, fetchedAt: now.addingTimeInterval(-3600), Reading(remaining: 5)), at: now) == [])
        #expect(await desk.see(entry(at: now, fetchedAt: now.addingTimeInterval(-600), Reading(remaining: 5)), at: now).count == 1)
    }

    @Test func onlyWeeklyQuotas() async {
        let desk = Desk(), now = moment(left: 50)
        let soon = now.addingTimeInterval(3 * 3600), month = now.addingTimeInterval(15 * 86400)
        #expect(await desk.see(entry(at: now, Reading(id: "5h", remaining: 2, resetsAt: soon, duration: 5 * 3600), Reading(id: "month", remaining: 2, resetsAt: month, duration: 30 * 86400),
                                     Reading(id: "plan", remaining: 2, duration: nil)), at: now) == [])
    }

    @Test func mergesSourcesAndPools() async {
        let desk = Desk(), now = moment(left: 50)
        let gemini = Reading(id: "gemini-weekly", label: LocalizedMessage("window.scoped.weekly", ["name": "Gemini"]), remaining: 30)
        let pool = Reading(id: "3p-weekly", label: LocalizedMessage("window.pool.weekly", ["name": "Claude"]), remaining: 6)
        let sent = await desk.see(entry(at: now, Reading(remaining: 33)), entry(codex, "antigravity", at: now, gemini, pool), at: now)
        #expect(sent.count == 1 && sent[0].split(separator: "\n").count == 2)
    }

    /// 没发出去的不算提醒过。
    @Test func retriesWhatWasNotSent() async {
        let desk = Desk(), now = moment(left: 50), low = entry(at: now, Reading(remaining: 5))
        desk.notifier.allowed = false
        #expect(await desk.see(low, at: now) == [])
        #expect(desk.alerts.isDenied)
        (desk.notifier.allowed, desk.notifier.failure) = (true, .verbatim("boom"))
        #expect(await desk.see(low, at: now) == [])
        #expect(desk.alerts.problem == .verbatim("boom"))
        desk.notifier.failure = nil
        #expect(await desk.see(low, at: now).count == 1)
        #expect(desk.alerts.problem == nil && !desk.alerts.isDenied)
    }

    @Test func offByDefault() async {
        let defaults = UserDefaults(suiteName: "pb-alerts-\(UUID().uuidString)")!, notifier = FakeNotifier(), now = moment(left: 50)
        let alerts = QuotaAlerts(defaults: defaults, notifier: notifier)
        alerts.entries = { [entry(at: now, Reading(remaining: 5))] }
        await alerts.check(now: now)
        #expect(!alerts.isOn && notifier.bodies.isEmpty)
    }

    /// 真的从一轮刷新走到通知：本机来源没有要刷新的也会检查。
    @Test func checksAfterEveryRefresh() async throws {
        let store = QuotaStore(defaults: UserDefaults(suiteName: "pb-alerts-\(UUID().uuidString)")!, directory: FileManager.default.temporaryDirectory.appending(path: "pb-alerts-\(UUID().uuidString)"))
        var count = 0
        store.onRefreshed = { count += 1 }
        await store.refreshAll(force: false)
        #expect(count == 1)
    }

    /// 不等待别的任务，免得别的测试中途换了语言。
    @Test func wording() {
        I18n.shared.preview("zh-CN")
        defer { I18n.shared.preview(nil) }
        func text(_ entry: QuotaStore.Entry, _ zone: String = "UTC") -> String {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: zone)!
            return QuotaAlerts.text(QuotaAlerts.pending([entry], sent: [:], now: now)[0], calendar: calendar)
        }
        let now = moment(left: 50)
        // 过了 84 小时、还剩 33%：再过 41 小时用完，是周五。
        #expect(text(entry(at: now, Reading(remaining: 33))) == "Claude 周额度用得偏快，还剩 33%，按目前速度周五用完，周日才重置")
        #expect(text(entry(at: now, Reading(remaining: 10))) == "Claude 周额度只剩 10%，周日 14:00 重置")
        #expect(text(entry(at: now, Reading(remaining: 10)), "Asia/Tokyo") == "Claude 周额度只剩 10%，周日 23:00 重置")
        let pools = entry(codex, "antigravity", at: now, Reading(id: "gemini-weekly", label: LocalizedMessage("window.scoped.weekly", ["name": "Gemini"]), remaining: 30),
                          Reading(id: "3p-weekly", label: LocalizedMessage("window.pool.weekly", ["name": "Claude"]), remaining: 6))
        #expect(text(pools) == "Antigravity · Claude 周额度只剩 6%，周日 14:00 重置")
        for language in Catalog.languages {
            I18n.shared.preview(language)
            for remaining in [33.0, 5] { #expect(!text(entry(at: now, Reading(remaining: remaining))).contains("{")) }
        }
    }
}
