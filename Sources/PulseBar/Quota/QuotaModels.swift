import Foundation

// MARK: - 一家厂商一次拉取的结果

/// 一个额度窗口：5 小时、每周、某个模型的周额度……
struct QuotaWindow: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let label: LocalizedMessage
    /// 已用百分比，不截断：超额时可能大于 100。
    let usedPercent: Double
    let resetsAt: Date?
    /// 窗口长度（秒），用来算“是否超速”。厂商没给就留空，不猜。
    let duration: TimeInterval?
    /// 过了这个时间，读到的余量就作废，和重置是两回事：到期后不会自动补满。阶跃的点数、Qoder 的套餐有。
    var expiresAt: Date? = nil
    /// 到期的是套餐，续费后还是这个窗口：历史照常记。一次发放的点数没有下一期，为 nil。
    var renews: Bool? = nil
    /// 该有到期时间却没有（厂商没给，或者旧版的电脑没传）：不能确认现在还能不能用。
    var expiryUnknown: Bool? = nil
    /// 没有有效的总量时为 false，百分比只是占位：不当成读数，也不记历史。MiMo 会写，其他厂商为 nil。
    var measured: Bool? = nil

    /// 按周期重置的才记历史。一次发放、到期作废的点数没有下一期，只显示剩余和到期时间。
    var isRecorded: Bool { measured != false && (resetsAt != nil || expiresAt == nil || renews == true) }

    var remainingPercent: Double { max(0, min(100, 100 - usedPercent)) }

    /// 周额度。厂商标的种类和长度都要对得上：Cursor 的月度账期也可能只有 7 天。
    var isWeekly: Bool {
        guard let duration, label.key.hasSuffix(".weekly") else { return false }
        return (6 * 86400...8 * 86400).contains(duration)
    }

    var isFiveHour: Bool { label.key.hasSuffix(".fiveHour") && duration.map(WindowNaming.isFiveHours) == true }

    func pace(now: Date = Date()) -> PaceInfo? {
        guard measured != false, let duration, duration > 0, let resetsAt else { return nil }
        let left = resetsAt.timeIntervalSince(now)
        guard left > 0, left <= duration else { return nil }
        let expected = (duration - left) / duration * 100
        return PaceInfo(expectedUsedPercent: expected, deltaPercent: min(max(usedPercent, 0), 100) - expected)
    }
}

extension QuotaWindow {
    /// 放在扩展里，保留逐项赋值的初始化方法。
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let duration = try c.decodeIfPresent(TimeInterval.self, forKey: .duration)
        try self.init(
            id: c.decode(String.self, forKey: .id),
            label: c.decode(LocalizedMessage.self, forKey: .label).restoringWindowName(duration: duration),
            usedPercent: c.decode(Double.self, forKey: .usedPercent),
            resetsAt: c.decodeIfPresent(Date.self, forKey: .resetsAt),
            duration: duration,
            expiresAt: c.decodeIfPresent(Date.self, forKey: .expiresAt),
            renews: c.decodeIfPresent(Bool.self, forKey: .renews),
            expiryUnknown: c.decodeIfPresent(Bool.self, forKey: .expiryUnknown),
            measured: c.decodeIfPresent(Bool.self, forKey: .measured)
        )
    }
}

/// 重置卡、赠送额度等“一次性可用”的东西。
struct ResetCredit: Codable, Equatable, Identifiable, Sendable {
    var id: LocalizedMessage { label }
    let label: LocalizedMessage
    let count: Int
    /// 最早到期的那一张。
    let expiresAt: Date?
    let refills: LocalizedMessage?
}

/// 余额类数字：DeepSeek 余额、Codex Credits、Claude Extra usage。展示用，格式化在厂商实现里完成。
struct Balance: Codable, Equatable, Identifiable, Sendable {
    var id: LocalizedMessage { label }
    let label: LocalizedMessage
    let value: LocalizedMessage
    let detail: LocalizedMessage?
}

/// 金额和积分从接口、缓存到脚本导出都用十进制，只有记录走势图时才转成 Double。
/// 按量付费账户里一笔余额的数值，用来记录每日花费。
struct BalanceAmount: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case toppedUp = "topped_up", granted, total
    }

    let currency: String
    let kind: Kind
    let value: Decimal
}

/// 可直接读到的剩余数值。和花费统计分开，不能把累计消费、授信或本地化文本当成余额。
struct QuotaBalance: Codable, Equatable, Sendable {
    enum Kind: String, Codable { case total, toppedUp = "topped_up", granted, included }
    let kind: Kind
    let unit: String
    let value: Decimal
    var resetsAt: Date?
    var expiresAt: Date?
}

struct ProviderSnapshot: Codable, Equatable, Sendable {
    var plan: String?
    /// 登录账号，显示在详情页；目前只有 Antigravity 给，旧缓存里没有这一项。
    var account: String? = nil
    var windows: [QuotaWindow] = []
    var resetCredits: [ResetCredit] = []
    var balances: [Balance] = []
    /// 部分失败（比如重置卡没读到）。主数据成功、附加信息失败时写在这里，不让失败看起来像“没有”。
    var notes: [LocalizedMessage] = []
    var fetchedAt: Date
    /// 最近一次实际向服务端查询重置卡的时间（Claude 用来单独限频 `?cedar_ember=1`，平时刷额度沿用缓存）。
    var resetsFetchedAt: Date? = nil
    /// 上次成功读到重置卡的时间，读到零张也算；查询被拒、沿用旧结果时不变。多台机器合并时取最新的那份。
    var resetsReadAt: Date? = nil
    /// 用了重置卡、张数还没补查到时，最早什么时候再查；不在等补查时为 nil（Claude）。
    var resetsRetryAt: Date? = nil
    /// 账号标识（哈希），认出几台机器登录的是不是同一个账号；读不到账号时为 nil。
    var accountKey: String? = nil
    /// 有按量付费余额的厂商才给；旧缓存里没有这一项。
    var balanceAmounts: [BalanceAmount]? = nil
    /// 仅在余额和花费的口径不同时单独存，包括非货币积分。旧缓存没有。
    var quotaBalances: [QuotaBalance]? = nil

    /// 这次没读到重置卡：同一账号的沿用上次成功的结果，读取时间也不变。
    mutating func keepResets(from previous: ProviderSnapshot?) {
        guard let previous, previous.accountKey == accountKey else { return }
        (resetCredits, resetsReadAt) = (previous.resetCredits, previous.resetsReadAt)
    }

    func windowLayout(at now: Date) -> QuotaWindowLayout { QuotaWindowLayout.build(from: windows, at: now) }
}

// MARK: - 5 小时 / 周限额智能配对布局

/// 把各家不同命名的窗口整理成统一的「5h + 周」对照结构，不编造不存在的窗口。
struct QuotaWindowLayout: Equatable, Sendable {
    struct PoolPair: Equatable, Identifiable, Sendable {
        let id: String
        /// nil 代表单池厂商的默认主池；否则是多池/多模型名（如 "Gemini"、"Claude"、"M3"、"Spark"）。
        let poolName: LocalizedMessage?
        var fiveHour: QuotaWindow?
        var weekly: QuotaWindow?

        var isCompletePair: Bool { fiveHour != nil && weekly != nil }

        var displayPoolName: LocalizedMessage { poolName ?? LocalizedMessage("quota.mainPool") }
    }

    enum Mode: Equatable, Sendable {
        /// 两个及以上池同时具备 5h + 周（如 Antigravity 的 Gemini/Claude 双池、MiniMax 多模型）。
        case multiPool(pools: [PoolPair], extras: [QuotaWindow])
        /// 单个主池同时具备 5h + 周（如 Claude、Codex、Kimi、GLM、单模型 MiniMax）。
        case paired(fiveHour: QuotaWindow, weekly: QuotaWindow, poolName: LocalizedMessage?, extras: [QuotaWindow])
        /// 仅单一窗口或非「同池 5h+周」组合（如 Claude Ultra、Codex Pro、Grok Bot 周 + Cursor 月）。
        case list(primary: [QuotaWindow], extras: [QuotaWindow])
    }

    let mode: Mode
    /// 供同心环绘制的窗口顺序：成对模式下固定外环 = 5h、次环 = 周，第三环取最紧附加项。
    let ringWindows: [QuotaWindow]

    /// 主要窗口的名称，磁贴和详情页都用它：成对时固定是 5 小时和每周，否则是各窗口自己的名称。
    var headings: [LocalizedMessage] {
        switch mode {
        case .multiPool, .paired: [LocalizedMessage("window.fiveHour"), LocalizedMessage("window.weekly")]
        case let .list(primary, _): primary.map(\.label)
        }
    }

    private enum Kind { case fiveHour, weekly, other }

    static func build(from windows: [QuotaWindow], at now: Date) -> QuotaWindowLayout {
        guard !windows.isEmpty else {
            return QuotaWindowLayout(mode: .list(primary: [], extras: []), ringWindows: [])
        }

        var poolOrder: [LocalizedMessage?] = []
        var poolsByKey: [LocalizedMessage?: PoolPair] = [:]
        var nonPoolWindows: [QuotaWindow] = []

        for w in windows {
            let (kind, key) = classify(w)
            switch kind {
            case .fiveHour:
                if poolsByKey[key] == nil {
                    poolOrder.append(key)
                    poolsByKey[key] = PoolPair(id: key?.encoded ?? "main", poolName: key)
                }
                if poolsByKey[key]?.fiveHour == nil {
                    poolsByKey[key]?.fiveHour = w
                } else {
                    nonPoolWindows.append(w)
                }
            case .weekly:
                if poolsByKey[key] == nil {
                    poolOrder.append(key)
                    poolsByKey[key] = PoolPair(id: key?.encoded ?? "main", poolName: key)
                }
                if poolsByKey[key]?.weekly == nil {
                    poolsByKey[key]?.weekly = w
                } else {
                    nonPoolWindows.append(w)
                }
            case .other:
                nonPoolWindows.append(w)
            }
        }

        let orderedPools = poolOrder.compactMap { poolsByKey[$0] }
        let completePairs = orderedPools.filter(\.isCompletePair)

        // 1. 多池成对（>= 2 个完整 5h+周 池）：按「池名 · 5h | 周」矩阵展示
        if completePairs.count >= 2 {
            var unpaired: [QuotaWindow] = nonPoolWindows
            for p in orderedPools where !p.isCompletePair {
                if let fh = p.fiveHour { unpaired.append(fh) }
                if let wk = p.weekly { unpaired.append(wk) }
            }
            let sortedExtras = unpaired.sorted { $0.tightness(at: now) < $1.tightness(at: now) }
            let pairWindows = completePairs.flatMap { [$0.fiveHour, $0.weekly].compactMap { $0 } }
            return QuotaWindowLayout(
                mode: .multiPool(pools: completePairs, extras: sortedExtras),
                ringWindows: selectRings(from: pairWindows + sortedExtras, at: now)
            )
        }

        // 2. 单池成对（正好 1 个完整 5h+周 池）：突出展示 5h 与 周
        if let pair = completePairs.first, let fh = pair.fiveHour, let wk = pair.weekly {
            var unpaired: [QuotaWindow] = nonPoolWindows
            for p in orderedPools where p.id != pair.id {
                if let extraFH = p.fiveHour { unpaired.append(extraFH) }
                if let extraWK = p.weekly { unpaired.append(extraWK) }
            }
            let sortedExtras = unpaired.sorted { $0.tightness(at: now) < $1.tightness(at: now) }
            let rings = [fh, wk] + Array(sortedExtras.prefix(1))
            return QuotaWindowLayout(
                mode: .paired(
                    fiveHour: fh,
                    weekly: wk,
                    poolName: pair.poolName,
                    extras: sortedExtras
                ),
                ringWindows: rings
            )
        }

        // 3. 没有同池的 5h+周 成对：保留原顺序前两项为主展示，其余按紧迫度排入 extras
        let primary = Array(windows.prefix(2))
        let primaryIDs = Set(primary.map(\.id))
        let extras = windows.filter { !primaryIDs.contains($0.id) }.sorted { $0.tightness(at: now) < $1.tightness(at: now) }
        return QuotaWindowLayout(
            mode: .list(primary: primary, extras: extras),
            ringWindows: selectRings(from: primary + extras, at: now)
        )
    }

    private static func classify(_ w: QuotaWindow) -> (Kind, LocalizedMessage?) {
        // Claude 的模型独立周限额（如 Opus 周 / Fable 周）属于主周额度之外的附加子限额，不单独拆池
        if w.id.hasPrefix("model:") {
            return (.other, nil)
        }
        // 有时长就只看时长：3 小时的窗口不能放进写着“5 小时”的列，按自己的名称列出来。
        let isFiveHour = w.duration.map(WindowNaming.isFiveHours) ?? (w.id == "5h" || w.id.hasSuffix("-5h"))
        if isFiveHour {
            return (.fiveHour, poolName(of: w))
        }
        let isWeekly: Bool = {
            if let d = w.duration, d >= 6 * 86400, d <= 8 * 86400 { return true }
            return w.id == "weekly" || w.id.hasSuffix("-weekly")
        }()
        if isWeekly {
            return (.weekly, poolName(of: w))
        }
        return (.other, nil)
    }

    /// 窗口名称里的 `name` 参数就是额度池；没有这个参数的是主额度。
    static func poolName(of window: QuotaWindow) -> LocalizedMessage? {
        let name: String
        switch window.label.params["name"] {
        case nil: return nil
        case let .text(text)?: name = text
        case let .message(message)?:
            guard message.isVerbatim else { return message }
            name = message.text(in: Catalog.source)
        }
        return .verbatim(shortPoolName(name))
    }

    /// MiniMax 模型名形如 "MiniMax-M3"，缩成 "M3"，窄的地方才放得下。
    static func shortPoolName(_ name: String) -> String {
        let prefix = "minimax-"
        return name.lowercased().hasPrefix(prefix) && name.count > prefix.count ? String(name.dropFirst(prefix.count)) : name
    }

    private static func selectRings(from windows: [QuotaWindow], at now: Date) -> [QuotaWindow] {
        guard windows.count > 3 else { return windows }
        let keep = Set(windows.sorted { $0.tightness(at: now) < $1.tightness(at: now) }.prefix(3).map(\.id))
        return windows.filter { keep.contains($0.id) }
    }
}

// MARK: - 错误

enum ProviderError: LocalizedMessageError, Equatable {
    /// 本机没有凭据 / 没装 CLI / 没填 key。
    case notConfigured(LocalizedMessage)
    /// 凭据过期或被拒绝。只提示，不自己刷新。
    case authExpired(LocalizedMessage)
    case rateLimited(retryAt: Date)
    case http(status: Int, host: String)
    /// 返回格式和预期不一致，多半是厂商改了接口。
    case responseChanged(LocalizedMessage)
    /// CLI 退出码非 0 或超时。
    case toolFailed(LocalizedMessage)
    /// 厂商明确返回了业务错误。
    case vendor(LocalizedMessage)
    case network(LocalizedMessage)

    var kind: SyncState.Failure {
        switch self {
        case .notConfigured: .setup
        case .authExpired: .auth
        case .rateLimited: .limited
        case .network: .network
        case .responseChanged: .changed
        case .http, .toolFailed, .vendor: .other
        }
    }

    var message: LocalizedMessage {
        switch self {
        case .notConfigured(let m), .authExpired(let m), .toolFailed(let m), .vendor(let m), .network(let m):
            return m
        case .rateLimited(let at):
            return LocalizedMessage("error.rateLimited", ["time": Self.timeFormatter.string(from: at)])
        case .http(let status, let host):
            return LocalizedMessage("error.http", ["host": host, "status": status])
        case .responseChanged(let m):
            return LocalizedMessage("error.responseChanged", ["what": m])
        }
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()
}

// MARK: - 用户添加的一个“额度来源”

/// 管理页里的一行。同一家可以添加多次（比如两个 GLM key，中国站和国际站各一个）。
struct QuotaSource: Codable, Equatable, Identifiable, Sendable {
    static let refreshMinutesRange = 1...15

    let id: UUID
    let providerID: String
    /// 用户起的名字，空就用厂商名。
    var nickname: String?
    /// 站点（区域）选项的 id；单站点厂商为空。
    var regionID: String?
    /// 厂商自定义开关，比如 Claude 的“读取重置卡”。
    var options: [String: Bool]
    /// 自定义 CLI 路径（Antigravity、火山方舟、GitHub Copilot）。
    var toolPath: String?
    /// Claude、Codex 的数据目录，绝对路径；nil 表示默认目录。
    var root: String? = nil
    /// 单来源自定义自动刷新间隔（1–15 分钟）；nil 表示跟随配置页的全局后台同步周期。
    var refreshMinutes: Int? = nil
    /// 关联的用量来源；nil 表示没改过，用 `UsageLink` 里的默认值。
    var usageSourceIDs: [String]? = nil
    let addedAt: Date
    /// 读取本机凭据类：用户同意的时间。填 key 类为空。
    var consentedAt: Date?

    static func clampMinutes(_ minutes: Int) -> Int {
        min(max(minutes, refreshMinutesRange.lowerBound), refreshMinutesRange.upperBound)
    }

    func option(_ id: String, default value: Bool) -> Bool { options[id] ?? value }
}

// MARK: - 厂商描述（管理页、授权弹框、调度器都靠它）

struct RegionOption: Equatable, Sendable, Identifiable {
    let id: String
    let name: LocalizedMessage
    let host: String
}

struct ProviderOption: Equatable, Sendable, Identifiable {
    let id: String
    let title: LocalizedMessage
    let detail: LocalizedMessage
    let defaultValue: Bool
}

/// 授权弹框里逐条告诉用户“会做什么”。
struct AccessDisclosure: Equatable, Sendable, Identifiable {
    enum Kind: Sendable { case file, keychain, database, command, network }
    var id: LocalizedMessage { title }
    let kind: Kind
    let title: LocalizedMessage
    let detail: LocalizedMessage
}

enum AccessMode: Sendable {
    /// 用户自己填 key，不需要授权弹框。
    case apiKey(fieldLabel: LocalizedMessage, placeholder: String, helpURL: URL?)
    /// 读本机凭据或跑 CLI，添加前必须弹框说明并取得同意。参数是登录所在目录，不能选目录的厂商不看它。
    case localCredential(disclosures: @Sendable (String) -> [AccessDisclosure])
}

struct ProviderDescriptor: Sendable {
    /// `spending`：只查得到花了多少，没有余额和上限（OpenAI API、Claude API）。不画环，不算剩余，不提醒；
    /// 也不能填 `balanceAmounts`，走势是按余额下降推算花费的。
    enum Kind: Sendable { case subscription, balance, spending }

    /// 在添加页归到哪一类。
    enum Category: String, Sendable, CaseIterable { case codingTool, chinaPlan, modelAPI }

    let id: String
    let name: String
    /// ProviderBrands 里的 id，用来取 logo 和主题色。
    let brandID: String
    let kind: Kind
    let category: Category
    let summary: LocalizedMessage
    let access: AccessMode
    let regions: [RegionOption]
    let options: [ProviderOption]
    /// 需要用户指定 CLI 路径时的默认候选。
    let toolCandidates: [String]
    /// key 发往哪个网址，写在 key 输入框下面；没写的用所选站点的。填 key 的来源两者必须有一个。
    var apiHost: String? = nil
    /// 要用哪种 key、权限有多大，写在 key 输入框下面。
    var keyNote: LocalizedMessage? = nil
    /// 默认的登录所在目录；nil 表示这家不能选目录。
    var defaultRoot: String? = nil
    /// 装了这个工具就会有的目录。能从 `defaultRoot`、`toolCandidates` 看出来的不用写。
    var installPaths: [String] = []
    /// 搜索用的别名：公司名、产品名，和名称不同但用户会输入的。
    var keywords: [String] = []
    /// 添加时预先填好的刷新间隔（分钟），用户可以改；nil 表示跟随全局。
    var suggestedRefreshMinutes: Int? = nil
    /// 哪些不重置的窗口该有到期时间；没有就不能当成现在的余量。
    var needsExpiry: @Sendable (QuotaWindow) -> Bool = { _ in false }
    /// 会写明百分比是不是占位；剩 0% 又没写的，是旧版的电脑传来的。
    var marksMeasured = false

    var readsLocalLogin: Bool {
        if case .localCredential = access { return true }
        return false
    }

    /// 这台电脑上有没有装：只看默认目录和程序文件在不在，不打开，也不运行。
    var isInstalled: Bool {
        if ([defaultRoot].compactMap(\.self) + installPaths).contains(where: { FileManager.default.fileExists(atPath: QuotaPaths.expand($0)) }) { return true }
        guard let tool = toolCandidates.first else { return false }
        return CLIRunner.findTool(custom: nil, candidates: toolCandidates + CLIRunner.nvmCandidates((tool as NSString).lastPathComponent)) != nil
    }

    func region(_ id: String?) -> RegionOption? {
        regions.first { $0.id == id } ?? regions.first
    }

    /// 按空格拆成几个词，每个词都要在名称、别名或站点里出现；不分大小写和全半角。没输入时都算匹配。
    @MainActor func matches(_ query: String) -> Bool {
        let texts = [name] + keywords + regions.map(\.name.text)
        return query.split(whereSeparator: \.isWhitespace).allSatisfy { word in
            texts.contains { $0.range(of: word, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) != nil }
        }
    }
}
