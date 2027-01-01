import Foundation

/// 用户固定在状态栏里的一个窗口：哪个来源、哪个窗口。规则见 docs/status-bar-quota.md 第四节。
struct QuotaPin: Codable, Equatable, Identifiable {
    /// 为什么现在给不出它的数。固定的那格照样留着，不换成别的窗口。
    enum Problem: Equatable {
        /// 来源删掉了，或者它所在的电脑不再同步。
        case removed
        /// 同一个目录登录了别的账号。
        case accountChanged
        /// 来源还在，这次读到的额度里没有这个窗口。
        case windowMissing

        @MainActor var text: String {
            switch self {
            case .removed: t("statusBar.pin.removed")
            case .accountChanged: t("statusBar.pin.accountChanged")
            case .windowMissing: t("statusBar.pin.windowMissing")
            }
        }
    }

    /// 额度来源的 ID：改名、排序都不变。
    let source: UUID
    let window: String
    let label: LocalizedMessage
    let duration: TimeInterval?
    /// 固定的那个来源登录的账号（哈希）；还没读到过时为 nil，读到了再补上。
    var account: String?
    let provider: String
    /// 来源最近一次还在时的称呼，删掉以后靠它说明是哪个。
    var title: String

    /// 编号会换含义，所以带上名称和长短：先固定的每周、后固定的 5 小时，可能都记着 `primary`。
    var id: String { "\(source) \(window) \(label.key) \(duration ?? 0)" }

    /// 还是不是同一个窗口。编号可能换了含义：Codex 的 `primary` 从每周变成过 5 小时，所以长短也要对得上；
    /// 编号变了的，名称和长短都相同、而且只有一个，才认作同一个。
    func find(in windows: [QuotaWindow]) -> QuotaWindow? {
        let sameLength = windows.filter { isSameLength($0.duration) }, sameName = sameLength.filter { $0.label == label }
        return sameLength.first { $0.id == window } ?? (sameName.count == 1 ? sameName[0] : nil)
    }

    private func isSameLength(_ other: TimeInterval?) -> Bool {
        guard let duration, let other else { return duration == nil && other == nil }
        return abs(duration - other) <= max(duration, other) * 0.2 // 厂商给的长短会有零头，自然月有 28 到 31 天
    }

    // MARK: 存取

    private static let key = "pb.statusBarPins"

    static func load(from defaults: UserDefaults) -> [QuotaPin] {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([QuotaPin].self, from: $0) } ?? []
    }

    static func save(_ pins: [QuotaPin], to defaults: UserDefaults) {
        defaults.set(try! JSONEncoder().encode(pins), forKey: key) // 只有文字和数字，不会编码失败
    }
}

extension QuotaStore.Entry {
    /// 这张卡是不是（或者合进了）那个来源。几台电脑的合成一张时，卡的 ID 可能是另一个来源的。
    @MainActor func contains(_ source: UUID, me: String) -> Bool { id == source || member(source, me: me) != nil }

    /// 那个来源自己登录的账号，不管卡上显示的是哪个来源的结果；读不到时为 nil。
    @MainActor func account(of source: UUID, me: String) -> String? {
        merged == nil ? state.snapshot?.accountKey : member(source, me: me).flatMap { merged!.accounts[$0] }
    }

    @MainActor private func member(_ source: UUID, me: String) -> SyncMember? {
        merged?.members.first { $0 == SyncMember(device: me, ref: SyncID.source(device: me, local: source.uuidString)) || QuotaMerger.id($0) == source }
    }
}
