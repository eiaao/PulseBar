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

    /// 定好每张卡最后怎么称呼，保证没有两张一样；用不着区分的不在里面。`order`：来源添加的先后。
    /// 用户起的名字优先：编号和它撞上了，换掉的是编号，别的不动。
    mutating func names(for entries: [QuotaStore.Entry], order: [UUID]) -> [UUID: Name] {
        var result: [UUID: Name] = [:]
        let titles = Dictionary(grouping: entries, by: \.title), bases = Dictionary(uniqueKeysWithValues: entries.map { entry in
            (entry.id, entry.merged.flatMap { $0.isRemote && titles[entry.title]!.count > 1 ? "\(entry.title) · \($0.deviceNames)" : nil } ?? entry.title)
        })
        var taken = Set(titles.keys).union(bases.values)
        for (title, same) in titles.sorted(by: { $0.key < $1.key }) {
            var known = numbers[title] ?? [:]
            for entry in same.sorted(by: { (order.firstIndex(of: $0.id) ?? .max, $0.id.uuidString) < (order.firstIndex(of: $1.id) ?? .max, $1.id.uuidString) }) {
                let base = bases[entry.id]!
                guard same.count(where: { bases[$0.id] == base }) > 1 || base != title && titles[base] != nil else {
                    if base != title { result[entry.id] = Name(base: base) }
                    continue
                }
                // 磁贴上只写名字和编号，也不能撞。
                func names(_ number: Int) -> Set<String> { ["\(base) \(number)", "\(title) \(number)"] }
                var number = known[entry.id] ?? (known.values.max() ?? 0) + 1
                if !taken.isDisjoint(with: names(number)) {
                    number = (known.values.max() ?? 0) + 1
                    while !taken.isDisjoint(with: names(number)) { number += 1 }
                }
                known[entry.id] = number
                numbers[title] = known
                taken.formUnion(names(number))
                result[entry.id] = Name(base: base, number: number)
            }
        }
        return result
    }

    // MARK: 存取

    private static let key = "pb.quotaNumbers"

    static func load(from defaults: UserDefaults) -> QuotaNames { defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(QuotaNames.self, from: $0) } ?? QuotaNames() }

    func save(to defaults: UserDefaults) { defaults.set(try! JSONEncoder().encode(self), forKey: Self.key) } // 只有文字和数字，不会编码失败
}
