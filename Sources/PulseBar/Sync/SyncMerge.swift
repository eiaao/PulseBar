import Foundation

/// 某台机器上的一个来源。
struct SyncMember: Hashable, Comparable, Sendable {
    let device: String
    /// 协议里的来源编号，不是本机的来源 ID。
    let ref: String

    static func < (a: SyncMember, b: SyncMember) -> Bool { (a.device, a.ref) < (b.device, b.ref) }
}

/// 几台机器的用量合并，见协议第七节“用量”。
enum UsageMerge {
    struct Item: Sendable {
        let member: SyncMember
        /// 自动发现的来源是哪种工具；用户自己添加的目录为 nil，各算各的。
        let kind: String?
        let row: SyncUsageRow
    }

    /// 只看哪些来源。要先定范围再去重：被拷贝的日志归了另一台，也不能从这一台里消失。
    enum Scope: Equatable, Sendable {
        case all
        case device(String)
        case members(Set<SyncMember>)

        func contains(_ member: SyncMember) -> Bool {
            switch self {
            case .all: true
            case let .device(id): member.device == id
            case let .members(members): members.contains(member)
            }
        }
    }

    /// 同一种工具的同一个请求只留一份：token 最多的，相同时取排在前面的来源。
    /// `items` 里每个来源的请求 ID 已经不重复，并且已经按范围筛过。
    static func deduplicated(_ items: [Item]) -> [Item] {
        // 只有一个来源的工具不会重复，不用逐条比较。
        var members: [String: Set<SyncMember>] = [:]
        for item in items { if let kind = item.kind { members[kind, default: []].insert(item.member) } }
        let shared = Set(members.filter { $0.value.count > 1 }.keys)
        guard !shared.isEmpty else { return items }

        struct Key: Hashable { let kind: String, id: String }
        var kept: [Item] = [], index: [Key: Int] = [:]
        kept.reserveCapacity(items.count)
        for item in items {
            guard let kind = item.kind, shared.contains(kind) else {
                kept.append(item)
                continue
            }
            let key = Key(kind: kind, id: item.row.id)
            guard let position = index[key] else {
                index[key] = kept.count
                kept.append(item)
                continue
            }
            let old = kept[position]
            if (item.row.tokens, old.member) > (old.row.tokens, item.member) { kept[position] = item }
        }
        return kept
    }
}

extension SyncUsageRow {
    var tokens: Int { input + output + cacheRead + cacheWrite5m + cacheWrite1h }
}

/// 同一账号的几个额度来源合成一张卡，见协议第七节“账号”。
enum AccountMerge {
    struct Source: Equatable, Sendable {
        let member: SyncMember
        let provider: String
        let account: String?
        /// 收到额度的时刻；还没有结果时为 nil。
        let at: Int64?
        /// 上次成功读到重置卡的时刻。
        let resetsAt: Int64?
        let title: String?
        /// 关联的用量来源编号。
        let links: [String]
    }

    struct Card: Equatable, Sendable {
        /// 本机的在前。
        let members: [SyncMember]
        /// 额度用哪个来源的结果；都没有时为 nil。
        let result: SyncMember?
        let resets: SyncMember?
        let title: String?
        let links: Set<SyncMember>
    }

    /// `overrides`：用户手动合并或拆开的来源，值相同的归一张卡；只存在本机。
    static func cards(_ sources: [Source], local: String, overrides: [SyncMember: String] = [:]) -> [Card] {
        Dictionary(grouping: sources) { overrides[$0.member] ?? key(for: $0) }.values.map { group in
            let ordered = group.sorted { ($0.member.device == local ? 0 : 1, $0.member) < ($1.member.device == local ? 0 : 1, $1.member) }
            func newest(_ time: (Source) -> Int64?) -> Source? {
                ordered.reduce(nil) { best, source in time(source).map { $0 > best.flatMap(time) ?? .min } == true ? source : best }
            }
            let result = newest(\.at)
            return Card(
                members: ordered.map(\.member), result: result?.member, resets: newest(\.resetsAt)?.member,
                title: ordered.first { $0.member.device == local && $0.title != nil }?.title ?? (result ?? ordered[0]).title,
                links: Set(group.flatMap { source in source.links.map { SyncMember(device: source.member.device, ref: $0) } })
            )
        }.sorted { $0.members[0] < $1.members[0] }
    }

    /// 自动归卡用的键；认不出账号的各自一张。
    static func key(for source: Source) -> String {
        source.account.map { "\(source.provider) \($0)" } ?? "\(source.member.device) \(source.member.ref)"
    }
}
