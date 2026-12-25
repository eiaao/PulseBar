import Foundation
import Testing
@testable import PulseBar

private let week: TimeInterval = 7 * 86400
private let start = try! Date("2026-12-20T14:00:00Z", strategy: .iso8601) // 周日

@MainActor
private final class FakeNotifier: Notifier {
    var allowed = true
    /// 等系统答复权限期间发生的事。
    var whileAsking: () -> Void = {}
    var failure: LocalizedMessage?
    var bodies: [String] = []

    struct Failed: LocalizedMessageError { let message: LocalizedMessage }

    func isAllowed() async -> Bool {
        whileAsking()
        return allowed
    }
    /// 系统问用户时，用户怎么答。
    var whenRequested: () -> Void = {}
    func requestPermission() async throws -> Bool {
        whenRequested()
        return allowed
    }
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
        (10, 19.9, nil), (10.1, 90, .tooFast), (0, 50, .nearlyOut), (39.9, 99.9, .tooFast), (39.9, 100, nil), (30, 100.6, nil), (8, 100, .nearlyOut),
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

    /// 重置时间一下子晚了 6 小时以上，例如换登了另一个账号：按新的周期算，不漏掉。
    @Test func alertsAgainWhenTheResetJumpsLater() async {
        let desk = Desk(), now = moment(left: 50), later = now.addingTimeInterval(7200)
        #expect(await desk.see(entry(at: now, Reading(remaining: 8)), at: now).count == 1)
        let other = entry(at: later, Reading(remaining: 8, resetsAt: start.addingTimeInterval(week + 48 * 3600)))
        #expect(await desk.see(other, at: later).count == 1)
        #expect(await desk.see(other, at: later) == [])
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

    /// 两端共用的样例，两种提醒都打开。
    @Test(arguments: try AlertSamples.load().cases) func sharedSamples(sample: AlertSamples.Case) async throws {
        let desk = Desk(), start = try AlertSamples.load().start
        desk.defaults.set(true, forKey: "pb.fiveHourAlerts")
        var ids: [String: UUID] = [:]
        for step in sample.steps {
            func time(_ minutes: Double) -> Date { start.addingTimeInterval(minutes * 60) }
            desk.entries = step.sources.map { source in
                let id = ids[source.id] ?? UUID()
                ids[source.id] = id
                var snapshot = ProviderSnapshot(fetchedAt: time(source.fetchedAt ?? step.at))
                snapshot.accountKey = source.account
                snapshot.windows = source.windows.map {
                    QuotaWindow(id: $0.id, label: $0.pool.map { [kind = $0.kind] in LocalizedMessage("window.scoped.\(kind)", ["name": $0, "hours": 3]) } ?? LocalizedMessage("window.\($0.kind)"),
                                usedPercent: 100 - $0.remaining, resetsAt: time($0.resetsAt), duration: $0.minutes * 60)
                }
                return QuotaStore.Entry(source: QuotaSource(id: id, providerID: source.provider, options: [:], addedAt: start), provider: ProviderRegistry.provider(source.provider)!,
                                        state: QuotaStore.SourceState(snapshot: snapshot, error: source.isFailed == true ? .verbatim("x") : nil), effectiveRefreshMinutes: 2)
            }
            desk.restart()
            let sent = await desk.alerts.check(now: time(step.at)).map { alert in "\(ids.first { $0.value == alert.source }!.key) \(alert.kind.period)" }
            #expect(sent == step.sent, "第 \(step.at) 分钟")
        }
    }

    /// 两个开关各管各的，都默认关。
    @Test func switchesAreSeparate() async {
        let now = moment(left: 50), five = Reading(id: "5h", label: LocalizedMessage("window.fiveHour"), remaining: 5, resetsAt: now.addingTimeInterval(7200), duration: 5 * 3600)
        for (weekly, fiveHour, kinds) in [(false, false, []), (true, false, [.nearlyOut]), (false, true, [.fiveHour]), (true, true, [.nearlyOut, .fiveHour])] as [(Bool, Bool, [QuotaAlerts.Kind])] {
            let desk = Desk()
            desk.defaults.set(weekly, forKey: "pb.weeklyAlerts")
            if fiveHour { desk.defaults.set(true, forKey: "pb.fiveHourAlerts") }
            desk.restart()
            desk.entries = [entry(at: now, Reading(remaining: 5), five)]
            #expect(await desk.alerts.check(now: now).map(\.kind) == kinds)
        }
    }

    // MARK: 时点

    /// 剩余时间按要发的这一刻算：读到时还剩 20%，10 分钟后就不够了。恰好 20% 照发。
    @Test func timeLeftIsMeasuredWhenSending() async {
        let desk = Desk(), now = moment(left: 20), reading = Reading(remaining: 8)
        #expect(await desk.see(entry(at: now, fetchedAt: now, reading), at: now.addingTimeInterval(600)) == [])
        #expect(await desk.see(entry(at: now, fetchedAt: now.addingTimeInterval(-600), reading), at: now).count == 1)
    }

    /// 时钟往回调过，读数的时间在将来。
    @Test func ignoresReadingsFromTheFuture() async {
        let desk = Desk(), now = moment(left: 50)
        #expect(await desk.see(entry(at: now, fetchedAt: now.addingTimeInterval(3600), Reading(remaining: 8)), at: now) == [])
    }

    /// 等系统答复权限期间关掉了提醒、额度变了、时间过了，都照答复之后的算。
    @Test func checksAgainAfterWaitingForPermission() async {
        let now = moment(left: 50)
        var desk = Desk()
        desk.notifier.whileAsking = { [desk] in desk.alerts.isOn = false }
        #expect(await desk.see(entry(at: now, Reading(remaining: 8)), at: now) == [])

        desk = Desk()
        desk.notifier.whileAsking = { [desk] in desk.entries = [entry(at: now, Reading(remaining: 90))] }
        #expect(await desk.see(entry(at: now, Reading(remaining: 8)), at: now) == [])

        desk = Desk()
        var clock = moment(left: 20)
        desk.notifier.whileAsking = { clock += 60 }
        desk.entries = [entry(at: clock, Reading(remaining: 8))]
        await desk.alerts.check(now: clock)
        #expect(desk.notifier.bodies == [])
    }

    // MARK: 周期

    /// 周期刚开始，或者重置时间比一整周还远：没有过去的时间，算不出速度。剩余额度照样看。
    @Test(arguments: [0, 3600.0]) func noSpeedBeforeTheCycleStarts(ahead: TimeInterval) async {
        let desk = Desk(), resetsAt = start.addingTimeInterval(week + ahead)
        #expect(await desk.see(entry(at: start, Reading(remaining: 30, resetsAt: resetsAt)), at: start) == [])
        #expect(await desk.see(entry(at: start, Reading(remaining: 8, resetsAt: resetsAt)), at: start).count == 1)
    }

    /// 厂商校正重置时间，和额度历史一样算同一个周期；一次次小的校正加起来、校正了又改回来也是。
    @Test(arguments: [[-7.0], [-30], [-7, 0], [5, 10, 15, 20], [-5, -10, -15]]) func correctedResetTimeIsTheSameCycle(hours: [Double]) async {
        let desk = Desk(), first = moment(left: 60)
        #expect(await desk.see(entry(at: first, Reading(remaining: 8)), at: first).count == 1)
        for (step, hour) in hours.enumerated() {
            let now = first.addingTimeInterval(Double(step + 1) * 600), resetsAt = start.addingTimeInterval(week + hour * 3600)
            desk.restart()
            #expect(await desk.see(entry(at: now, Reading(remaining: 8, resetsAt: resetsAt)), at: now) == [])
        }
    }

    // MARK: 哪些算周额度、怎么合并

    /// Cursor 的月度账期只有 7 天时，还是月度额度。
    @Test func shortMonthlyCycleIsNotWeekly() throws {
        let now = try Date("2027-01-03T00:00:00Z", strategy: .iso8601)
        let data = Data(#"{"membershipType":"pro","billingCycleStart":"2027-01-01T00:00:00.000Z","billingCycleEnd":"2027-01-08T00:00:00.000Z","individualUsage":{"plan":{"totalPercentUsed":95}}}"#.utf8)
        let snapshot = try GrokBotProvider().parse(GrokBotProvider().decodeSummary(data), now: now)
        #expect(snapshot.windows.map(\.duration) == [week])
        let item = QuotaStore.Entry(source: QuotaSource(id: codex, providerID: "grokbot", options: [:], addedAt: now), provider: ProviderRegistry.provider("grokbot")!,
                                    state: QuotaStore.SourceState(snapshot: snapshot), effectiveRefreshMinutes: 2)
        #expect(QuotaAlerts.pending([item], period: .weekly, sent: [], now: now) == [])
    }

    /// 同一个账号加了两遍：同一次重置只说一次，两个来源先后刷新也一样。
    @Test func sameProviderSameResetIsOneAlert() async {
        let now = moment(left: 50), other = UUID()
        var desk = Desk()
        #expect(await desk.see(entry(at: now, Reading(remaining: 7)), entry(other, at: now, Reading(remaining: 6)), at: now).map { $0.split(separator: "\n").count } == [1])
        #expect(await desk.see(entry(at: now, Reading(remaining: 7)), entry(other, at: now, Reading(remaining: 6)), at: now) == [])

        desk = Desk()
        #expect(await desk.see(entry(at: now, Reading(remaining: 33)), entry(other, at: now, Reading(remaining: 90)), at: now).count == 1)
        #expect(await desk.see(entry(at: now, Reading(remaining: 90)), entry(other, at: now, Reading(remaining: 33)), at: now) == [])
        #expect(await desk.see(entry(at: now, Reading(remaining: 90)), entry(other, at: now, Reading(remaining: 9)), at: now).count == 1) // 更急的还要说
    }

    /// 合并时写的是哪个来源，以后删掉它，剩下的也不重发；一起记下的来源，重置时间再校正也认得。
    @Test func removingASourceDoesNotRepeat() async {
        let now = moment(left: 50), later = now.addingTimeInterval(600), other = UUID()
        for (kind, low, lower) in [("nearlyOut", 7.0, 6.0), ("tooFast", 33, 32)] {
            for steps in [[0.0], [-30], [5, 10], [-5, -10]] {
                let desk = Desk()
                #expect(await desk.see(entry(at: now, Reading(remaining: lower)), entry(other, at: now, Reading(remaining: low)), at: now).count == 1)
                desk.restart()
                for hours in steps {
                    let rest = Reading(remaining: lower, resetsAt: start.addingTimeInterval(week + hours * 3600))
                    #expect(await desk.see(entry(other, at: later, rest), at: later) == [], "\(kind) \(hours)")
                }
            }
        }
        // 全删了，换一个来源重新添加同一个账号，也还是这一次重置
        let desk = Desk()
        #expect(await desk.see(entry(at: now, Reading(remaining: 6)), at: now).count == 1)
        #expect(await desk.see(at: later) == [])
        #expect(await desk.see(entry(other, at: later, Reading(remaining: 6)), at: later) == [])
        // 到了下个周期照常提醒
        let next = moment(left: -50)
        #expect(await desk.see(entry(other, at: next, Reading(remaining: 6, resetsAt: start.addingTimeInterval(2 * week))), at: next).count == 1)
    }

    /// 同一个账号的第二个来源晚一轮才读到，之后两边的重置时间一起校正：还是只说一次，删掉先来的那个也一样。
    @Test(arguments: [[0.0, -7], [0, 5, 10], [0, -30], [0, -5, -10], [-7], [5, 10], [5, 10, 15]], [false, true]) func lateSourceFollowsCorrections(hours: [Double], isRemoved: Bool) async {
        let first = moment(left: 60), other = UUID()
        for skipped in 0..<hours.count { // 第二个来源在第几次校正时才出现
            for gap in [0.0, 5] {
                let desk = Desk()
                #expect(await desk.see(entry(at: first, Reading(remaining: 8)), at: first).count == 1)
                for (step, hour) in hours.enumerated() {
                    let now = first.addingTimeInterval(Double(step + 1) * 120), resetsAt = start.addingTimeInterval(week + hour * 3600)
                    let a = entry(at: now, Reading(remaining: 7, resetsAt: resetsAt)), b = entry(other, at: now, Reading(remaining: 6, resetsAt: resetsAt.addingTimeInterval(gap * 3600)))
                    // 晚来的先有一次过时的读数，不算读到
                    let old = entry(other, at: now, fetchedAt: now.addingTimeInterval(-3600), Reading(remaining: 6, resetsAt: resetsAt.addingTimeInterval(86400)))
                    desk.restart()
                    #expect(await desk.see(a, step < skipped ? old : b, at: now) == [], "\(skipped) \(gap) \(hour)")
                    // 同一轮之后再删，剩下的自己跟着校正
                    if isRemoved, step >= skipped { #expect(await desk.see(b, at: now) == []) }
                }
            }
        }
    }

    /// 先来的删掉以后，剩下的继续校正，再加进来的也认得。
    @Test func correctionsOutliveTheFirstSource() async {
        let desk = Desk(), now = moment(left: 60), second = UUID(), third = UUID()
        func low(_ hour: Double) -> Reading { Reading(remaining: 6, resetsAt: start.addingTimeInterval(week + hour * 3600)) }
        #expect(await desk.see(entry(at: now, low(0)), at: now).count == 1)
        #expect(await desk.see(entry(at: now, low(0)), entry(second, at: now, low(0)), at: now) == [])
        for hour in [5.0, 10] { #expect(await desk.see(entry(second, at: now, low(hour)), at: now) == []) }
        #expect(await desk.see(entry(third, at: now, low(10)), at: now) == [])
    }

    /// 晚来的来源只跟着，不扩大范围：和提醒的那一次相差超过 6 小时的账号、同一来源里别的额度池，照样提醒。
    @Test func lateSourcesDoNotWidenTheCycle() async {
        let now = moment(left: 60), second = UUID(), third = UUID()
        func low(_ hour: Double, _ remaining: Double = 6, id: String = "weekly") -> Reading { Reading(id: id, remaining: remaining, resetsAt: start.addingTimeInterval(week + hour * 3600)) }
        var desk = Desk()
        #expect(await desk.see(entry(at: now, low(0)), at: now).count == 1)
        #expect(await desk.see(entry(at: now, low(0)), entry(second, at: now, low(5)), at: now) == [])
        #expect(await desk.see(entry(at: now, low(0)), entry(second, at: now, low(5)), entry(third, at: now, low(10)), at: now).count == 1)

        desk = Desk()
        #expect(await desk.see(entry(at: now, low(0)), at: now).count == 1)
        #expect(await desk.see(entry(second, at: now, low(0, 90), low(48, 90, id: "other")), at: now) == [])
        #expect(await desk.see(entry(second, at: now, low(0, 90), low(48, id: "other")), at: now).count == 1)
    }

    /// 一个来源的主池已经说过或者合并掉了，剩得再少也不能挤掉它另一个独立重置的池。
    @Test func aCoveredPoolDoesNotHideAnother() async {
        let now = moment(left: 60), other = UUID()
        func main(_ remaining: Double) -> Reading { Reading(remaining: remaining) }
        func opus(_ remaining: Double) -> Reading { Reading(id: "opus-weekly", label: LocalizedMessage("window.scoped.weekly", ["name": "Opus"]), remaining: remaining, resetsAt: start.addingTimeInterval(week + 48 * 3600)) }
        for covered in [90.0, 9, 5] {
            let desk = Desk()
            #expect(await desk.see(entry(at: now, main(6)), at: now).count == 1)
            #expect(await desk.see(entry(at: now, main(6)), entry(other, at: now, main(covered), opus(90)), at: now) == [])
            let sent = await desk.see(entry(at: now, main(6)), entry(other, at: now, main(covered), opus(8)), at: now)
            #expect(sent.count == 1 && sent[0].contains("Opus") && !sent[0].contains("\n"), "\(covered)")
            #expect(await desk.see(entry(at: now, main(6)), entry(other, at: now, main(covered), opus(7)), at: now) == [])
        }
        // 同一轮里合并掉的也一样；次序不影响
        for isFirst in [false, true] {
            let desk = Desk(), one = entry(at: now, main(3)), two = entry(other, at: now, main(5), opus(8))
            let sent = isFirst ? await desk.see(two, one, at: now) : await desk.see(one, two, at: now)
            #expect(sent.map { $0.split(separator: "\n").count } == [2])
            #expect(await desk.see(one, two, at: now) == [])
        }
        // 同一个来源的两个池都够条件，还是只说更急的一条，之后另一个也不再说
        let desk = Desk(), both = entry(at: now, main(5), opus(8))
        #expect(await desk.see(both, at: now).map { $0.split(separator: "\n").count } == [1])
        #expect(await desk.see(both, at: now) == [])
        // 因为名额没说成的池，也不能挡住别的来源里同一次重置的池
        #expect(await Desk().see(both, entry(other, at: now, opus(9)), at: now).map { $0.split(separator: "\n").count } == [2])
    }

    /// 快照是刚读的，里面的窗口却已经过了重置时间：不能改记录，也不能把新来源记进来。没过期的照常跟着改，哪怕剩余时间不够 20%。
    @Test func expiredWindowsDoNotMoveTheRecord() async {
        let desk = Desk(), now = moment(left: 50), late = start.addingTimeInterval(week - 3600), other = UUID()
        func low(_ hour: Double) -> Reading { Reading(remaining: 6, resetsAt: late.addingTimeInterval(hour * 3600)) }
        func record() -> Data? { desk.defaults.data(forKey: "pb.weeklyAlertsSent") }
        #expect(await desk.see(entry(at: now, Reading(remaining: 6)), at: now).count == 1)
        let original = record()
        for hour in [-1.0, 0] {
            #expect(await desk.see(entry(at: late, low(hour)), entry(other, at: late, low(hour)), at: late) == [])
            #expect(record() == original)
        }
        #expect(await desk.see(entry(at: late, low(3)), entry(other, at: late, low(3)), at: late) == [])
        #expect(record() != original)
        // 主池过期了，说的是另一个池，照样写明是哪个
        let opus = Reading(id: "opus-weekly", label: LocalizedMessage("window.scoped.weekly", ["name": "Opus"]), remaining: 8, resetsAt: late.addingTimeInterval(60 * 3600))
        #expect(await desk.see(entry(other, at: late, low(-1), opus), at: late).map { $0.contains("Opus") } == [true])
    }

    /// 晚来的来源也守优先级：说过“快用完了”不再说“用得太快”；反过来还能说更急的，只说一次。
    @Test func lateSourceKeepsThePriority() async {
        let now = moment(left: 60), other = UUID()
        func see(_ desk: Desk, _ hour: Double, _ first: Double, _ late: Double) async -> Int {
            let resetsAt = start.addingTimeInterval(week + hour * 3600)
            return await desk.see(entry(at: now, Reading(remaining: first, resetsAt: resetsAt)), entry(other, at: now, Reading(remaining: late, resetsAt: resetsAt)), at: now).count
        }
        for (first, late, last) in [(8.0, 30.0, 0), (30, 30, 0), (30, 9, 1)] {
            let desk = Desk()
            #expect(await desk.see(entry(at: now, Reading(remaining: first)), at: now).count == 1)
            #expect(await see(desk, 0, first, 90) == 0)
            #expect(await see(desk, -7, first, late) == last)
            #expect(await see(desk, -14, first, late) == 0)
        }
    }

    /// 刷新失败的、过时的、来自将来的读数，不能改动记下的周期。
    @Test func unusableReadingsDoNotMoveTheRecord() async {
        let now = moment(left: 50), second = now.addingTimeInterval(60), third = now.addingTimeInterval(120)
        for (age, error) in [(3600, nil), (-3600, nil), (0, .verbatim("x"))] as [(Double, LocalizedMessage?)] {
            for hours in [-7.0, 5, 7, 168] {
                let desk = Desk(), moved = Reading(remaining: 6, resetsAt: start.addingTimeInterval(week + hours * 3600))
                #expect(await desk.see(entry(at: now, Reading(remaining: 6)), at: now).count == 1)
                let record = desk.defaults.data(forKey: "pb.weeklyAlertsSent")
                #expect(await desk.see(entry(at: second, fetchedAt: second.addingTimeInterval(-age), error: error, moved), at: second) == [])
                #expect(desk.defaults.data(forKey: "pb.weeklyAlertsSent") == record)
                // 同一次重置的另一个来源，读数不能用时也不记进来
                let late = entry(UUID(), at: second, fetchedAt: second.addingTimeInterval(-age), error: error, Reading(remaining: 6))
                #expect(await desk.see(late, at: second) == [])
                #expect(desk.defaults.data(forKey: "pb.weeklyAlertsSent") == record)
                desk.restart()
                #expect(await desk.see(entry(at: third, Reading(remaining: 6)), at: third) == [], "\(age) \(hours)")
            }
        }
    }

    /// 两个账号的重置时间不同，各提醒各的；不同厂商同时重置也是。
    @Test func otherAccountsAndProvidersAreSeparate() async {
        let desk = Desk(), now = moment(left: 50)
        let later = Reading(remaining: 6, resetsAt: start.addingTimeInterval(week + 86400))
        let sent = await desk.see(entry(at: now, Reading(remaining: 6)), entry(UUID(), at: now, later), entry(codex, "codex", at: now, Reading(remaining: 6)), at: now)
        #expect(sent.map { $0.split(separator: "\n").count } == [3])
    }

    /// 提醒记录读不出来：照常启动，重新记，留下原样的一份并写明。
    @Test func unreadableRecordStartsOver() async {
        let desk = Desk(), now = moment(left: 50), broken = Data("not json".utf8)
        desk.defaults.set(broken, forKey: "pb.weeklyAlertsSent")
        desk.restart()
        #expect(desk.alerts.problem?.key == "settings.alerts.recordLost")
        #expect(desk.defaults.data(forKey: "pb.weeklyAlertsSent.broken") == broken)
        #expect(await desk.see(entry(at: now, Reading(remaining: 5)), at: now).count == 1)
        desk.restart()
        #expect(desk.alerts.problem == nil)
        #expect(await desk.see(entry(at: now, Reading(remaining: 5)), at: now) == [])
    }

    /// 没发出去的不算提醒过。
    @Test func retriesWhatWasNotSent() async {
        let desk = Desk(), now = moment(left: 50), low = entry(at: now, Reading(remaining: 5))
        desk.notifier.allowed = false
        #expect(await desk.see(low, at: now) == [])
        #expect(desk.alerts.isDenied)
        (desk.notifier.allowed, desk.notifier.failure) = (true, .verbatim("boom"))
        #expect(await desk.see(low, at: now) == [])
        #expect(desk.alerts.problem == LocalizedMessage("settings.alerts.failed", ["reason": .verbatim("boom") as LocalizedMessage]))
        desk.notifier.failure = nil
        #expect(await desk.see(low, at: now).count == 1)
        #expect(desk.alerts.problem == nil && !desk.alerts.isDenied)
    }

    /// 换了应用标识，开关带过来了，系统的许可没有：启动时重新问，答应了马上能提醒。
    @Test func asksAgainAtLaunch() async {
        let desk = Desk()
        desk.notifier.allowed = false
        desk.notifier.whenRequested = { desk.notifier.allowed = true }
        desk.entries = [entry(at: Date(), Reading(remaining: 5, resetsAt: Date().addingTimeInterval(week / 2)))]
        await desk.alerts.resume()
        #expect(!desk.alerts.isDenied && desk.notifier.bodies.count == 1)
    }

    @Test func showsDenialAtLaunch() async {
        let desk = Desk()
        desk.notifier.allowed = false
        await desk.alerts.resume()
        #expect(desk.alerts.isDenied)
    }

    /// 没打开提醒的不问；记录读不出来的说明不能被启动时这一问清掉。
    @Test func launchLeavesTheRestAlone() async {
        let desk = Desk()
        var requests = 0
        desk.notifier.whenRequested = { requests += 1 }
        desk.defaults.set(Data("not json".utf8), forKey: "pb.weeklyAlertsSent")
        desk.restart()
        await desk.alerts.resume()
        #expect(requests == 1 && desk.alerts.problem?.key == "settings.alerts.recordLost")
        desk.defaults.set(false, forKey: "pb.weeklyAlerts")
        desk.restart()
        await desk.alerts.resume()
        #expect(requests == 1)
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
            return QuotaAlerts.text((QuotaAlerts.pending([entry], period: .weekly, sent: [], now: now) + QuotaAlerts.pending([entry], period: .fiveHour, sent: [], now: now))[0], calendar: calendar)
        }
        let now = moment(left: 50)
        // 过了 84 小时、还剩 33%：再过 41 小时用完，是周五。
        #expect(text(entry(at: now, Reading(remaining: 33))) == "Claude 周额度用得偏快，还剩 33%，按目前速度周五用完，周日才重置")
        #expect(text(entry(at: now, Reading(remaining: 10))) == "Claude 周额度只剩 10%，周日 14:00 重置")
        #expect(text(entry(at: now, Reading(remaining: 10)), "Asia/Tokyo") == "Claude 周额度只剩 10%，周日 23:00 重置")
        let pools = entry(codex, "antigravity", at: now, Reading(id: "gemini-weekly", label: LocalizedMessage("window.scoped.weekly", ["name": "Gemini"]), remaining: 30),
                          Reading(id: "3p-weekly", label: LocalizedMessage("window.pool.weekly", ["name": "Claude"]), remaining: 6))
        #expect(text(pools) == "Antigravity · Claude 周额度只剩 6%，周日 14:00 重置")
        let five = Reading(id: "5h", label: LocalizedMessage("window.fiveHour"), remaining: 8, resetsAt: now.addingTimeInterval(7200), duration: 5 * 3600)
        #expect(text(entry(at: now, five)) == "Claude 5 小时额度只剩 8%，04:00 重置")
        for language in Catalog.languages {
            I18n.shared.preview(language)
            #expect(!text(entry(at: now, five)).contains("{"))
            for remaining in [33.0, 5] { #expect(!text(entry(at: now, Reading(remaining: remaining))).contains("{")) }
        }
    }
}

struct AlertSamples: Decodable {
    struct Case: Decodable, CustomTestStringConvertible {
        let name: String
        let steps: [Step]
        var testDescription: String { name }
    }
    struct Step: Decodable { let at: Double; let sources: [Source]; let sent: [String] }
    struct Source: Decodable { let id: String; let provider: String; let account: String?; let fetchedAt: Double?; let isFailed: Bool?; let windows: [Window] }
    struct Window: Decodable { let id: String; let kind: String; let pool: String?; let minutes: Double; let remaining: Double; let resetsAt: Double }

    let start: Date
    let cases: [Case]

    static func load() throws -> AlertSamples {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(AlertSamples.self, from: Data(contentsOf: URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../Fixtures/alerts/alerts.json")))
    }
}
