import Foundation

/// 一个额度窗口的读数，此刻能不能当成现在的余量。规则见 docs/status-bar-quota.md，两端相同。
struct WindowReading: Equatable {
    enum State: Int, Comparable {
        /// 这一轮读到的，还没过重置时间。
        case current
        /// 之后没再读到，或者不知道什么时候到期：只能说上次是多少。
        case lastKnown
        /// 没有可以写的百分比：过了重置或到期时间、还没读到新的，或者厂商没给有效的总量。不猜是满的，也不猜用完了。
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
    /// 已经到期作废。重置时间还没到、或者也过了，都一样：等不到补满。
    func isExpired(at now: Date) -> Bool { expiresAt.map { $0 <= now } ?? false }

    /// 过了重置或到期时间，或者百分比只是占位：不能写，也不能拿来告急。
    func isOver(at now: Date) -> Bool { measured == false || isExpired(at: now) || (resetsAt.map { $0 <= now } ?? false) }

    /// 为什么没有数。
    @MainActor func overText(at now: Date) -> String { t(isExpired(at: now) ? "quota.credit.expired" : measured == false ? "statusBar.unavailable" : "statusBar.awaiting") }

    /// 能不能拿来排序、告急：没过期限，期限也不是不清楚的。
    private func counts(at now: Date) -> Bool { !isOver(at: now) && expiryUnknown != true }

    /// 越小越先列出；不能当成现在的余量的排在最后，不能挤掉现在的低额度。
    func tightness(at now: Date) -> Double { counts(at: now) ? remainingPercent : 101 }

    /// 颜色按它定；不能当成现在的余量的没有状态。
    func status(at now: Date) -> QuotaStatus? { counts(at: now) ? QuotaStatus(remaining: remainingPercent) : nil }

    /// 过了重置或到期时间的写“—”。
    @MainActor func percentText(at now: Date) -> String { isOver(at: now) ? "—" : QuotaFormat.percent(remainingPercent) }
}

extension ProviderSnapshot {
    /// 标出靠不住的窗口：该有到期时间却没有的，和没写明是不是占位的 0%。
    mutating func markUnreliable(_ descriptor: ProviderDescriptor) {
        for index in windows.indices {
            let window = windows[index]
            if window.resetsAt == nil, window.expiresAt == nil, descriptor.needsExpiry(window) { windows[index].expiryUnknown = true }
            if window.measured == nil, window.remainingPercent == 0, descriptor.marksMeasured { windows[index].measured = false }
        }
    }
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
        if !snapshot.windows.isEmpty, snapshot.windows.allSatisfy({ $0.expiryUnknown == true }) { return false }
        return readingProblem == nil && staleAt == nil && now.timeIntervalSince(snapshot.fetchedAt) <= Self.longestAge
    }

    func reading(of window: QuotaWindow, at now: Date) -> WindowReading? {
        guard let snapshot = state.snapshot else { return nil }
        return WindowReading(window: window, state: window.isOver(at: now) ? .awaiting : isCurrent(at: now) && window.expiryUnknown != true ? .current : .lastKnown, readAt: snapshot.fetchedAt)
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
