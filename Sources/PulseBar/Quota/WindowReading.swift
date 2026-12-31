import Foundation

/// 一个额度窗口的读数，此刻能不能当成现在的余量。规则见 docs/status-bar-quota.md，两端相同。
struct WindowReading: Equatable {
    enum State: Int, Comparable {
        /// 这一轮读到的，还没过重置时间。
        case current
        /// 之后没再读到，周期还没过：只能说上次是多少。
        case lastKnown
        /// 已经过了重置时间，还没读到新的：旧的百分比是上一个周期的，不能再写；也不猜是满的。
        case awaiting

        static func < (a: State, b: State) -> Bool { a.rawValue < b.rawValue }
    }

    let window: QuotaWindow
    let state: State
    /// 上次成功读到的时间。
    let readAt: Date

    /// 待刷新的没有可以写的数。
    var remaining: Double? { state == .awaiting ? nil : window.remainingPercent }
}

extension QuotaWindow {
    /// 过了重置（或到期）时间：百分比是上一个周期的，不能再写，也不能拿来告急。
    func isOver(at now: Date) -> Bool { (resetsAt ?? expiresAt).map { $0 <= now } ?? false }

    /// 越小越先列出；过了重置时间的排在最后，不能挤掉现在的低额度。
    func tightness(at now: Date) -> Double { isOver(at: now) ? 101 : remainingPercent }

    /// 颜色按它定；过了重置时间的没有状态。
    func status(at now: Date) -> QuotaStatus? { isOver(at: now) ? nil : QuotaStatus(remaining: remainingPercent) }

    /// 过了重置时间的写“—”。
    @MainActor func percentText(at now: Date) -> String { isOver(at: now) ? "—" : QuotaFormat.percent(remainingPercent) }
}

extension QuotaStore.Entry {
    /// 自动刷新的间隔最长 15 分钟，超过 20 分钟没更新就是旧的，和 docs/status-file.md 里给脚本的说法一致。
    private static let longestAge: TimeInterval = 20 * 60

    /// 最近一次刷新为什么失败：本机的，或者结果所在的那台电脑的。
    var readingProblem: LocalizedMessage? { state.error ?? merged?.resultProblem }

    /// 同上，失败的种类。
    var readingFailure: SyncState.Failure? { merged?.resultFailure ?? (state.error == nil ? nil : state.failure ?? .other) }

    /// 显示的额度是不是这一轮读到的。
    func isCurrent(at now: Date) -> Bool {
        guard let snapshot = state.snapshot else { return false }
        return readingProblem == nil && staleAt == nil && now.timeIntervalSince(snapshot.fetchedAt) <= Self.longestAge
    }

    func reading(of window: QuotaWindow, at now: Date) -> WindowReading? {
        guard let snapshot = state.snapshot else { return nil }
        return WindowReading(window: window, state: window.isOver(at: now) ? .awaiting : isCurrent(at: now) ? .current : .lastKnown, readAt: snapshot.fetchedAt)
    }

    /// 代表这个来源的那个窗口：现在的值里剩得最少的；一个现在的都没有，才看上次的。
    func tightestReading(at now: Date) -> WindowReading? {
        historyWindows.compactMap { reading(of: $0, at: now) }.min { ($0.state, $0.window.remainingPercent) < ($1.state, $1.window.remainingPercent) }
    }

    /// 充足还是告急，只看现在的值；一个都没有时为 nil。
    func status(at now: Date) -> QuotaStatus? {
        tightestReading(at: now).flatMap { $0.state == .current ? QuotaStatus(remaining: $0.window.remainingPercent) : nil }
    }
}
