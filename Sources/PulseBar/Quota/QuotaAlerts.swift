import AppKit
import Observation
import UserNotifications

/// 周额度提醒：只看这台电脑自己读到的额度，默认关闭。规则和理由见 docs/weekly-alerts.md。
@MainActor
@Observable
final class QuotaAlerts {
    enum Kind: String, Codable {
        case tooFast, nearlyOut
    }

    /// 发出去的一条提醒，删掉来源也还在。
    struct Record: Codable, Equatable {
        /// 某个来源的那个周期，跟着厂商的校正改。
        struct Cycle: Codable, Equatable {
            let windowID: String
            var resetsAt: Date
            /// 比提醒的那一次重置晚多少，最多差 6 小时；记下以后不变。
            let gap: TimeInterval
        }

        let provider: String
        let kind: Kind
        /// 提醒里写的来源。
        let source: UUID
        /// 当时那一次重置，不再改。
        let resetsAt: Date
        /// 同一次重置的来源，包括后来才读到的。
        var sources: [UUID: Cycle]

        /// 这一次重置可能写成的时间：当时的，和照各来源的校正推算到现在的。
        var resets: [Date] { [resetsAt] + sources.values.map { $0.resetsAt.addingTimeInterval(-$0.gap) } }
    }

    /// 要发的一条。
    struct Alert: Equatable {
        let source: UUID
        let provider: String
        let kind: Kind
        let window: QuotaWindow
        let resetsAt: Date
        /// 按本周期的平均速度，什么时候用完。
        let runsOutAt: Date
        /// 界面上的名字；来源有几个周额度时带上额度池。
        let name: String
        let pool: LocalizedMessage?

        /// 该先说哪一条：“快用完了”优先，同类里剩得少的在前。
        static func isMoreUrgent(_ a: Alert, _ b: Alert) -> Bool {
            (a.kind == .nearlyOut ? 0 : 1, a.window.remainingPercent) < (b.kind == .nearlyOut ? 0 : 1, b.window.remainingPercent)
        }
    }

    var isOn: Bool {
        didSet {
            defaults.set(isOn, forKey: Self.isOnKey)
            if isOn {
                problem = nil
                Task { await turnedOn() }
            }
        }
    }
    /// 系统不允许 PulseBar 发通知，提醒发不出去。
    private(set) var isDenied = false
    /// 上次没发出去的原因（下次巡检会再试），或者提醒记录读不出来。
    private(set) var problem: LocalizedMessage?

    @ObservationIgnored var entries: () -> [QuotaStore.Entry] = { [] }
    @ObservationIgnored var calendar: () -> Calendar = { .current }

    private var sent: [Record]
    private var isChecking = false
    private let defaults: UserDefaults
    private let notifier: any Notifier
    private static let isOnKey = "pb.weeklyAlerts"
    private static let sentKey = "pb.weeklyAlertsSent"
    private static let brokenKey = "pb.weeklyAlertsSent.broken"

    init(defaults: UserDefaults, notifier: any Notifier) {
        self.defaults = defaults
        self.notifier = notifier
        isOn = defaults.bool(forKey: Self.isOnKey)
        guard let data = defaults.data(forKey: Self.sentKey) else {
            sent = []
            return
        }
        do {
            sent = try JSONDecoder().decode([Record].self, from: data)
        } catch {
            // 损坏，或者是别的版本写的。原样留一份，重新开始记；这个周期里说过的可能再说一次，在设置里写明。
            defaults.set(data, forKey: Self.brokenKey)
            defaults.removeObject(forKey: Self.sentKey)
            sent = []
            problem = LocalizedMessage("settings.alerts.recordLost")
        }
    }

    // MARK: 规则

    /// `remaining`、`timeLeft`：读到额度的那一刻，剩余额度和剩余时间的百分比。
    nonisolated static func kind(remaining: Double, timeLeft: Double) -> Kind? {
        guard timeLeft >= 20 else { return nil }
        if remaining <= 10 { return .nearlyOut }
        // 周期刚开始、一点时间都没过，算不出速度。
        guard remaining < 40, timeLeft < 100 else { return nil }
        // 照本周期的平均速度，撑不过剩余时间的一半。
        return remaining * (100 - timeLeft) / (100 - remaining) < timeLeft / 2 ? .tooFast : nil
    }

    /// 刷新间隔最长 15 分钟，更早的结果不是这一轮读到的。比现在还晚的，是读完以后时钟往回调过。
    private nonisolated static let age: ClosedRange<TimeInterval> = 0...16 * 60

    /// 这一刻可以拿来判断的周额度。刷新失败的、不是这一轮读到的、已经过了重置时间的，什么都不能从里面得出。
    private static func weekly(_ entry: QuotaStore.Entry, now: Date) -> [QuotaWindow] {
        guard entry.state.error == nil, let snapshot = entry.state.snapshot, age.contains(now.timeIntervalSince(snapshot.fetchedAt)) else { return [] }
        return snapshot.windows.filter { window in window.isWeekly && window.resetsAt.map { $0 > now } == true }
    }

    /// 现在要发哪些。同一厂商、同一次重置的只出一条，不管分在几个来源、几个额度池里：“快用完了”优先，同类里取剩得最少的。
    /// 一个来源也只出一条；说过的、合并掉的额度池不占这个名额。
    static func pending(_ entries: [QuotaStore.Entry], sent: [Record], now: Date) -> [Alert] {
        var result: [Alert] = []
        for alert in entries.flatMap({ candidates($0, now: now) }).sorted(by: Alert.isMoreUrgent) {
            // 说过“快用完了”，这个周期就不再说“用得太快”。
            let isSaid = sent.contains { ($0.kind == .nearlyOut || $0.kind == alert.kind) && covers($0, alert, entries, now: now) }
            let isMerged = result.contains { $0.source == alert.source || $0.provider == alert.provider && resetsTogether($0.resetsAt, alert.resetsAt) }
            if !isSaid, !isMerged { result.append(alert) }
        }
        return entries.compactMap { entry in result.first { $0.source == entry.id } } // 照额度页的次序写
    }

    /// 这个来源里够条件的额度池，每个一条。
    private static func candidates(_ entry: QuotaStore.Entry, now: Date) -> [Alert] {
        weekly(entry, now: now).compactMap { window in
            // 速度按读到的那一刻算；还剩多少时间，按要发的这一刻算。
            let resetsAt = window.resetsAt!, duration = window.duration!, snapshot = entry.state.snapshot!, fetchedAt = snapshot.fetchedAt // `weekly` 里都有
            guard resetsAt.timeIntervalSince(now) * 100 / duration >= 20 else { return nil }
            let left = resetsAt.timeIntervalSince(fetchedAt), remaining = window.remainingPercent
            guard let kind = kind(remaining: remaining, timeLeft: left * 100 / duration) else { return nil }
            return Alert(source: entry.id, provider: entry.source.providerID, kind: kind, window: window, resetsAt: resetsAt,
                         runsOutAt: fetchedAt.addingTimeInterval(remaining * (duration - left) / (100 - remaining)),
                         name: entry.title, pool: snapshot.windows.count(where: \.isWeekly) > 1 ? QuotaWindowLayout.poolName(of: window) : nil)
        }
    }

    /// 两个窗口是不是同一次重置：多半是同一个账号加了两遍。不同账号的重置时间不一样，各提醒各的。
    private static func resetsTogether(_ a: Date, _ b: Date) -> Bool { abs(a.timeIntervalSince(b)) <= 6 * 3600 }

    /// 这条提醒说的是不是这个周期：同一次重置，或者提醒里写的就是这个来源，那个周期还没结束。
    private static func covers(_ record: Record, _ alert: Alert, _ entries: [QuotaStore.Entry], now: Date) -> Bool {
        guard record.provider == alert.provider else { return false }
        if record.resets.contains(where: { resetsTogether($0, alert.resetsAt) }) { return true }
        guard record.source == alert.source, let cycle = record.sources[alert.source], let entry = entries.first(where: { $0.id == alert.source }) else { return false }
        guard let current = currentReset(cycle, entry, now: now) else { return now < cycle.resetsAt }
        return QuotaCycleProgress.isSameCycle(cycle.resetsAt, current, duration: 7 * 86400, now: now)
    }

    private static func currentReset(_ cycle: Record.Cycle, _ entry: QuotaStore.Entry, now: Date) -> Date? {
        weekly(entry, now: now).first { $0.id == cycle.windowID }?.resetsAt
    }

    /// 同一个周期里校正过重置时间的，跟着改：一次次小的校正加起来，也不能当成换了周期。
    /// 后来才读到的来源，是同一次重置的也记进来，以后一样跟着改。过完的不留。
    private static func following(_ sent: [Record], _ entries: [QuotaStore.Entry], now: Date) -> [Record] {
        sent.map { record in
            var record = record
            for entry in entries {
                guard let cycle = record.sources[entry.id], let current = currentReset(cycle, entry, now: now),
                      QuotaCycleProgress.isSameCycle(cycle.resetsAt, current, duration: 7 * 86400, now: now) else { continue }
                record.sources[entry.id]!.resetsAt = current
            }
            let resets = record.resets
            for entry in entries where entry.source.providerID == record.provider && record.sources[entry.id] == nil {
                record.sources[entry.id] = cycle(of: entry, resettingAt: resets, now: now)
            }
            return record
        }.filter { record in record.resetsAt > now || record.sources.values.contains { $0.resetsAt > now } }
    }

    /// 这个来源里和 `resets` 之一是同一次重置的周额度，取最接近的。
    private static func cycle(of entry: QuotaStore.Entry, resettingAt resets: [Date], now: Date) -> Record.Cycle? {
        weekly(entry, now: now).flatMap { window in
            resets.filter { resetsTogether($0, window.resetsAt!) }
                .map { Record.Cycle(windowID: window.id, resetsAt: window.resetsAt!, gap: window.resetsAt!.timeIntervalSince($0)) }
        }.min { abs($0.gap) < abs($1.gap) }
    }

    /// 发出去以后要记下的。合并进来的来源一起记，以后删掉哪一个都不会重发。
    private static func record(_ alert: Alert, _ entries: [QuotaStore.Entry], now: Date) -> Record {
        let winner = Record.Cycle(windowID: alert.window.id, resetsAt: alert.resetsAt, gap: 0)
        let record = Record(provider: alert.provider, kind: alert.kind, source: alert.source, resetsAt: alert.resetsAt, sources: [alert.source: winner])
        return following([record], entries, now: now)[0] // 还没到重置时间，不会被去掉
    }

    static func text(_ alert: Alert, calendar: Calendar) -> String {
        let weekday = Date.FormatStyle().weekday(I18n.shared.current.hasPrefix("zh") ? .abbreviated : .wide)
        let name = alert.pool.map { "\(alert.name) · \($0.text)" } ?? alert.name
        let percent = Int(alert.window.remainingPercent.rounded()), reset = DateText.localized(alert.resetsAt, weekday, calendar)
        switch alert.kind {
        case .nearlyOut:
            return t("alerts.nearlyOut", ["name": name, "percent": percent, "reset": "\(reset) \(DateText.time(alert.resetsAt, calendar))"])
        case .tooFast:
            return t("alerts.tooFast", ["name": name, "percent": percent, "empty": DateText.localized(alert.runsOutAt, weekday, calendar), "reset": reset])
        }
    }

    // MARK: 发送

    /// 每轮额度刷新之后调用。同时满足的合成一条通知；发出去了才记下来。
    func check(now: @autoclosure () -> Date = Date()) async {
        guard isOn, !isChecking else { return }
        guard !pending(entries(), now: now()).isEmpty else { return }
        isChecking = true
        defer { isChecking = false }
        await updatePermission()
        // 等系统答复期间，用户可能关掉了提醒，额度和时间也在变：照现在的重新算。
        let entries = entries(), sentAt = now(), alerts = pending(entries, now: sentAt)
        guard isOn, !isDenied, !alerts.isEmpty else { return }
        let calendar = calendar()
        do {
            try await notifier.send(title: t("alerts.title"), body: alerts.map { Self.text($0, calendar: calendar) }.joined(separator: "\n"))
        } catch {
            problem = LocalizedMessage("settings.alerts.failed", ["reason": LocalizedMessage(error)])
            return
        }
        problem = nil
        remember(sent + alerts.map { Self.record($0, entries, now: sentAt) })
    }

    private func pending(_ entries: [QuotaStore.Entry], now: Date) -> [Alert] {
        let followed = Self.following(sent, entries, now: now)
        if followed != sent { remember(followed) }
        return Self.pending(entries, sent: sent, now: now)
    }

    private func remember(_ sent: [Record]) {
        self.sent = sent
        defaults.set(try! JSONEncoder().encode(sent), forKey: Self.sentKey) // 只有文字和时间，不会编码失败
    }

    /// 启动时：设置可能是从旧的应用标识带过来的，系统的许可带不过来，要重新问。答复过的，系统不会再问。
    func resume() async {
        if isOn { await turnedOn() }
    }

    /// 第一次打开时系统会问用户；以前拒绝过的不会再问，直接得到拒绝。
    private func turnedOn() async {
        do {
            isDenied = try await !notifier.requestPermission()
        } catch {
            await updatePermission()
            if !isDenied { problem = LocalizedMessage("settings.alerts.failed", ["reason": LocalizedMessage(error)]) }
        }
        await check()
    }

    /// 用户可能在系统设置里改过。
    func updatePermission() async {
        guard isOn else { return }
        isDenied = await !notifier.isAllowed()
    }
}

/// 发系统通知。测试里换成假的。
@MainActor
protocol Notifier {
    func isAllowed() async -> Bool
    func requestPermission() async throws -> Bool
    func send(title: String, body: String) async throws
}

/// 不打开提醒就不碰通知中心。
final class SystemNotifier: NSObject, Notifier, UNUserNotificationCenterDelegate {
    static let shared = SystemNotifier()

    /// `swift run` 出来的不是应用包，系统的通知中心一用就崩。
    private lazy var center: UNUserNotificationCenter? = {
        guard Bundle.main.bundleIdentifier != nil else { return nil }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        return center
    }()

    func isAllowed() async -> Bool {
        guard let status = await center?.notificationSettings().authorizationStatus else { return false }
        return status == .authorized || status == .provisional
    }

    func requestPermission() async throws -> Bool { try await center?.requestAuthorization(options: [.alert, .sound]) ?? false }

    func send(title: String, body: String) async throws {
        let content = UNMutableNotificationContent()
        (content.title, content.body, content.sound) = (title, body, .default)
        try await center?.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    /// 配置窗口在前台时也弹出来。
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }
}
