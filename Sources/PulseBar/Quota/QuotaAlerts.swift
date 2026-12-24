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

    /// 这个周期里已经提醒过。周期用窗口和它的重置时间认。
    struct Sent: Codable, Equatable {
        let windowID: String
        let resetsAt: Date
    }

    /// 要发的一条。
    struct Alert: Equatable {
        let source: UUID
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
            if isOn { Task { await turnedOn() } }
        }
    }
    /// 系统不允许 PulseBar 发通知，提醒发不出去。
    private(set) var isDenied = false
    /// 上次没发出去的原因（下次巡检会再试），或者提醒记录读不出来。
    private(set) var problem: LocalizedMessage?

    @ObservationIgnored var entries: () -> [QuotaStore.Entry] = { [] }
    @ObservationIgnored var calendar: () -> Calendar = { .current }

    private var sent: [UUID: [Kind: Sent]]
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
            sent = [:]
            return
        }
        do {
            sent = try JSONDecoder().decode([UUID: [Kind: Sent]].self, from: data)
        } catch {
            // 损坏，或者是别的版本写的。原样留一份，重新开始记；这个周期里说过的可能再说一次，在设置里写明。
            defaults.set(data, forKey: Self.brokenKey)
            defaults.removeObject(forKey: Self.sentKey)
            sent = [:]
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

    /// 现在要发哪些。同一厂商、同一次重置的只出一条，不管分在几个来源、几个额度池里：“快用完了”优先，同类里取剩得最少的。
    static func pending(_ entries: [QuotaStore.Entry], sent: [UUID: [Kind: Sent]], now: Date) -> [Alert] {
        var result: [(provider: String, alert: Alert)] = []
        let candidates = entries.compactMap { entry in candidate(entry, now: now).map { (entry: entry, alert: $0) } }
            .sorted { Alert.isMoreUrgent($0.alert, $1.alert) }
        for (entry, alert) in candidates {
            let provider = entry.source.providerID
            func isSent(_ kind: Kind) -> Bool {
                entries.contains { peer in
                    guard peer.source.providerID == provider, let last = sent[peer.id]?[kind] else { return false }
                    return resetsTogether(last.resetsAt, alert.resetsAt) || peer.id == entry.id && isRunning(last, entry, now: now)
                }
            }
            // 说过“快用完了”，这个周期就不再说“用得太快”。
            if isSent(.nearlyOut) || alert.kind == .tooFast && isSent(.tooFast) { continue }
            if result.contains(where: { $0.provider == provider && resetsTogether($0.alert.resetsAt, alert.resetsAt) }) { continue }
            result.append((provider, alert))
        }
        return entries.compactMap { entry in result.first { $0.alert.source == entry.id }?.alert } // 照额度页的次序写
    }

    /// 这个来源里最该说的一条。
    private static func candidate(_ entry: QuotaStore.Entry, now: Date) -> Alert? {
        guard entry.state.error == nil, let snapshot = entry.state.snapshot, age.contains(now.timeIntervalSince(snapshot.fetchedAt)) else { return nil }
        let weekly = snapshot.windows.filter(\.isWeekly)
        return weekly.compactMap { window -> Alert? in
            // 速度按读到的那一刻算；还剩多少时间，按要发的这一刻算。
            guard let resetsAt = window.resetsAt, let duration = window.duration, resetsAt.timeIntervalSince(now) * 100 / duration >= 20 else { return nil }
            let left = resetsAt.timeIntervalSince(snapshot.fetchedAt), remaining = window.remainingPercent
            guard let kind = kind(remaining: remaining, timeLeft: left * 100 / duration) else { return nil }
            return Alert(source: entry.id, kind: kind, window: window, resetsAt: resetsAt,
                         runsOutAt: snapshot.fetchedAt.addingTimeInterval(remaining * (duration - left) / (100 - remaining)),
                         name: entry.title, pool: weekly.count > 1 ? QuotaWindowLayout.poolName(of: window) : nil)
        }.min(by: Alert.isMoreUrgent)
    }

    /// 两个来源是不是同一次重置：多半是同一个账号加了两遍。不同账号的重置时间不一样，各提醒各的。
    private static func resetsTogether(_ a: Date, _ b: Date) -> Bool {
        abs(a.timeIntervalSince(b)) <= QuotaCycleProgress.anchorTolerance(for: 7 * 86400)
    }

    /// 提醒过的那个周期还没结束。厂商会校正重置时间，判法和额度历史一样。
    private static func isRunning(_ last: Sent, _ entry: QuotaStore.Entry, now: Date) -> Bool {
        guard let current = currentReset(last, entry) else { return now < last.resetsAt }
        return QuotaCycleProgress.isSameCycle(last.resetsAt, current, duration: 7 * 86400, now: now)
    }

    private static func currentReset(_ last: Sent, _ entry: QuotaStore.Entry) -> Date? {
        entry.state.snapshot?.windows.first { $0.id == last.windowID }?.resetsAt
    }

    /// 同一个周期里校正过重置时间的，跟着改：一次次小的校正加起来，也不能当成换了周期。
    static func following(_ sent: [UUID: [Kind: Sent]], _ entries: [QuotaStore.Entry], now: Date) -> [UUID: [Kind: Sent]] {
        var result = sent
        for entry in entries {
            for (kind, last) in sent[entry.id] ?? [:] {
                if let current = currentReset(last, entry), isRunning(last, entry, now: now) { result[entry.id]![kind] = Sent(windowID: last.windowID, resetsAt: current) }
            }
        }
        return result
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
        let current = entries(), followed = Self.following(sent, current, now: now())
        if followed != sent { remember(followed) }
        guard !Self.pending(current, sent: sent, now: now()).isEmpty else { return }
        isChecking = true
        defer { isChecking = false }
        await updatePermission()
        // 等系统答复期间，用户可能关掉了提醒，额度和时间也在变：照现在的重新算。
        let alerts = Self.pending(entries(), sent: sent, now: now())
        guard isOn, !isDenied, !alerts.isEmpty else { return }
        let calendar = calendar()
        do {
            try await notifier.send(title: t("alerts.title"), body: alerts.map { Self.text($0, calendar: calendar) }.joined(separator: "\n"))
        } catch {
            problem = LocalizedMessage("settings.alerts.failed", ["reason": LocalizedMessage(error)])
            return
        }
        problem = nil
        var updated = sent
        for alert in alerts { updated[alert.source, default: [:]][alert.kind] = Sent(windowID: alert.window.id, resetsAt: alert.resetsAt) }
        remember(updated)
    }

    private func remember(_ sent: [UUID: [Kind: Sent]]) {
        self.sent = sent
        defaults.set(try! JSONEncoder().encode(sent), forKey: Self.sentKey) // 只有文字和时间，不会编码失败
    }

    /// 第一次打开时系统会问用户；以前拒绝过的不会再问，直接得到拒绝。
    private func turnedOn() async {
        do {
            isDenied = try await !notifier.requestPermission()
            problem = nil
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
