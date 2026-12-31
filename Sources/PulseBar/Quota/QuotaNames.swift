import Foundation

/// 重名的来源怎么称呼。用户起了名字的照用；几张卡同名时，别的电脑上的加电脑名，还分不清的加编号：“Codex 1”“Codex 2”。
/// 编号只存在本机，和账号、目录、邮箱都没有关系；同步、通知里仍是原来的名字。
struct QuotaNames: Codable, Equatable {
    struct Name: Equatable {
        /// 名字，或者“名字 · 电脑名”。
        let base: String
        var number: Int?
    }

    /// 名字 → 卡的 ID → 编号。给过的不收回：删掉一个来源，剩下的不能改用它的编号，留在状态栏的固定还写着那个号。
    private var numbers: [String: [UUID: Int]] = [:]

    /// 给同名的卡都定好称呼，不重名的不在里面。`order`：来源添加的先后。
    mutating func names(for entries: [QuotaStore.Entry], order: [UUID]) -> [UUID: Name] {
        var result: [UUID: Name] = [:]
        let titles = Dictionary(grouping: entries, by: \.title)
        for (title, same) in titles where same.count > 1 {
            let groups = Dictionary(grouping: same) { entry in entry.merged.flatMap { $0.isRemote ? "\(title) · \($0.deviceNames)" : nil } ?? title }
            for (name, group) in groups {
                guard group.count > 1 else {
                    result[group[0].id] = Name(base: name)
                    continue
                }
                for entry in group.sorted(by: { (order.firstIndex(of: $0.id) ?? .max, $0.id.uuidString) < (order.firstIndex(of: $1.id) ?? .max, $1.id.uuidString) }) {
                    var known = numbers[name] ?? [:], number = known[entry.id] ?? (known.values.max() ?? 0) + 1
                    while known[entry.id] == nil, titles["\(name) \(number)"] != nil { number += 1 } // 用户正好起过这个名字
                    known[entry.id] = number
                    numbers[name] = known
                    result[entry.id] = Name(base: name, number: number)
                }
            }
        }
        return result
    }

    // MARK: 存取

    private static let key = "pb.quotaNumbers"

    static func load(from defaults: UserDefaults) -> QuotaNames { defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(QuotaNames.self, from: $0) } ?? QuotaNames() }

    func save(to defaults: UserDefaults) { defaults.set(try! JSONEncoder().encode(self), forKey: Self.key) } // 只有文字和数字，不会编码失败
}
