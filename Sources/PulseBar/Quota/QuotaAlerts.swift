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
    }

    var isOn: Bool {
        didSet {
            defaults.set(isOn, forKey: Self.isOnKey)
            if isOn { Task { await turnedOn() } }
        }
    }
    /// 系统不允许 PulseBar 发通知，提醒发不出去。
    private(set) var isDenied = false
    /// 上次没发出去的原因；下次巡检会再试。
    private(set) var problem: LocalizedMessage?

    @ObservationIgnored var entries: () -> [QuotaStore.Entry] = { [] }
    @ObservationIgnored var calendar: () -> Calendar = { .current }

    private var sent: [UUID: [Kind: Sent]]
    private var isChecking = false
    private let defaults: UserDefaults
    private let notifier: any Notifier
    private static let isOnKey = "pb.weeklyAlerts"
    private static let sentKey = "pb.weeklyAlertsSent"

    init(defaults: UserDefaults, notifier: any Notifier) {
        self.defaults = defaults
        self.notifier = notifier
        isOn = defaults.bool(forKey: Self.isOnKey)
        sent = defaults.data(forKey: Self.sentKey).map { try! JSONDecoder().decode([UUID: [Kind: Sent]].self, from: $0) } ?? [:] // 只有这里写它
    }

    // MARK: 规则

    /// 剩余额度和剩余时间都是百分比。
    nonisolated static func kind(remaining: Double, timeLeft: Double) -> Kind? {
        guard timeLeft >= 20 else { return nil }
        if remaining <= 10 { return .nearlyOut }
        // 照本周期的平均速度，撑不过剩余时间的一半。
        return remaining < 40 && remaining * (100 - timeLeft) / (100 - remaining) < timeLeft / 2 ? .tooFast : nil
    }

    /// 刷新间隔最长 15 分钟，更早的结果不是这一轮读到的。
    private nonisolated static let maxAge: TimeInterval = 16 * 60
    /// 有的厂商每次给的重置时间差几秒到几小时，还是同一个周期。
    private nonisolated static let sameCycle = QuotaCycleProgress.anchorTolerance(for: 7 * 86400)

    /// 每个来源最多一条：“快用完了”优先，同类里取剩得最少的窗口。
    static func pending(_ entries: [QuotaStore.Entry], sent: [UUID: [Kind: Sent]], now: Date) -> [Alert] {
        entries.compactMap { entry in
            guard entry.state.error == nil, let snapshot = entry.state.snapshot, now.timeIntervalSince(snapshot.fetchedAt) <= maxAge else { return nil }
            let weekly = snapshot.windows.filter { (6 * 86400...8 * 86400).contains($0.duration ?? 0) }
            let candidates = weekly.compactMap { window -> Alert? in
                guard let resetsAt = window.resetsAt, resetsAt > now else { return nil }
                let left = resetsAt.timeIntervalSince(snapshot.fetchedAt), remaining = window.remainingPercent
                let timeLeft = min(100, left / window.duration! * 100)
                guard let kind = kind(remaining: remaining, timeLeft: timeLeft) else { return nil }
                let elapsed = window.duration! * (100 - timeLeft) / 100
                return Alert(source: entry.id, kind: kind, window: window, resetsAt: resetsAt,
                             runsOutAt: snapshot.fetchedAt.addingTimeInterval(remaining * elapsed / (100 - remaining)),
                             name: entry.title, pool: weekly.count > 1 ? QuotaWindowLayout.poolName(of: window) : nil)
            }
            func isSent(_ kind: Kind) -> Bool {
                guard let last = sent[entry.id]?[kind] else { return false }
                guard let current = weekly.first(where: { $0.id == last.windowID })?.resetsAt else { return now < last.resetsAt }
                return abs(current.timeIntervalSince(last.resetsAt)) <= sameCycle
            }
            guard let worst = candidates.min(by: { ($0.kind == .nearlyOut ? 0 : 1, $0.window.remainingPercent) < ($1.kind == .nearlyOut ? 0 : 1, $1.window.remainingPercent) })
            else { return nil }
            // 说过“快用完了”，这个周期就不再说“用得太快”。
            return isSent(.nearlyOut) || worst.kind == .tooFast && isSent(.tooFast) ? nil : worst
        }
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
    func check(now: Date = Date()) async {
        guard isOn, !isChecking else { return }
        let alerts = Self.pending(entries(), sent: sent, now: now)
        guard !alerts.isEmpty else { return }
        isChecking = true
        defer { isChecking = false }
        await updatePermission()
        guard !isDenied else { return }
        let calendar = calendar()
        do {
            try await notifier.send(title: t("alerts.title"), body: alerts.map { Self.text($0, calendar: calendar) }.joined(separator: "\n"))
        } catch {
            problem = LocalizedMessage(error)
            return
        }
        problem = nil
        for alert in alerts { sent[alert.source, default: [:]][alert.kind] = Sent(windowID: alert.window.id, resetsAt: alert.resetsAt) }
        defaults.set(try! JSONEncoder().encode(sent), forKey: Self.sentKey) // 只有文字和时间，不会编码失败
    }

    /// 第一次打开时系统会问用户；以前拒绝过的不会再问，直接得到拒绝。
    private func turnedOn() async {
        do {
            isDenied = try await !notifier.requestPermission()
            problem = nil
        } catch {
            await updatePermission()
            if !isDenied { problem = LocalizedMessage(error) }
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
