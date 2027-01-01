import Foundation

// 两台机器之间的消息，见 docs/sync-protocol.md 第四、六节。
// 收到的内容只在解码时检查一次，任何一项不对就整个拒绝；发送方用同一套 `isValid` 先滤掉不合规的行。

/// 必须出现、但可以是 null 的字段。Swift 默认会省略 nil，协议不允许省略。
@propertyWrapper
struct Nullable<Value: Codable & Equatable & Sendable>: Codable, Equatable, Sendable {
    var wrappedValue: Value?

    init(wrappedValue: Value?) { self.wrappedValue = wrappedValue }

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        wrappedValue = container.decodeNil() ? nil : try container.decode(Value.self)
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        if let wrappedValue { try container.encode(wrappedValue) } else { try container.encodeNil() }
    }
}

enum SyncLimits {
    static let version = 1
    static let usagePage = 5000
    static let historyPage = 2000
    static let maxTokens = 1_000_000_000_000
    static let maxTime: Int64 = 4_102_444_800_000

    static func time(_ value: Int64?) -> Bool { value.map { (0...maxTime).contains($0) } ?? true }
    static func id(_ value: String?) -> Bool { (value?.unicodeScalars.count ?? 0) <= 200 }
    static func name(_ value: String?) -> Bool { (value?.unicodeScalars.count ?? 0) <= 100 }
    static func label(_ value: LocalizedMessage?) -> Bool { (value?.encoded.unicodeScalars.count ?? 0) <= 4000 }
    static func number(_ value: Double?) -> Bool { value?.isFinite ?? true }
    static func tokens(_ values: Int...) -> Bool { values.allSatisfy { (0...maxTokens).contains($0) } }

    /// 太长的名字由发送方截短。
    static func clipped(_ name: String) -> String { String(String.UnicodeScalarView(name.unicodeScalars.prefix(100))) }
}

// MARK: - 握手后的往来

/// 除了拉取的回复，每条消息都是这几项里的一项。
struct SyncMessage: Codable {
    var hello: SyncHello?
    var pull: SyncPull?
    var error: String?
    var v: Int?
}

struct SyncHello: Codable, Equatable, Sendable {
    var v = SyncLimits.version
    let id: String
    let name: String
    let os: String
    let app: String
    let now: Int64

    var isValid: Bool {
        id.count == 32 && id.allSatisfy { $0.isHexDigit && !$0.isUppercase } && SyncLimits.name(name) && SyncLimits.name(os) && SyncLimits.name(app) && SyncLimits.time(now)
    }
}

/// 上次收到哪里。
struct SyncCursor: Codable, Equatable, Sendable {
    @Nullable var store: String?
    var after: Int64

    static let start = SyncCursor(store: nil, after: 0)
}

struct SyncPull: Codable, Equatable, Sendable {
    @Nullable var state: String?
    var usage: SyncCursor
    var history: SyncCursor
}

struct SyncReply: Codable, Sendable {
    let stateHash: String
    /// 和对方已有的相同就省略。
    var state: SyncState?
    let usage: SyncPage<SyncUsageRow, SyncUsageKey>
    let history: SyncPage<SyncHistoryRow, SyncHistoryKey>

    private enum CodingKeys: String, CodingKey { case stateHash, state, usage, usageDetails, history }

    /// `usage.rows` 里一行的渠道和生成耗时，两样都没有的不写。旧版的行只认九项，多一项就整个拒绝，所以另放一处，它会忽略。
    private struct Detail: Codable {
        let row: Int
        let channel: String?
        let generationMs: Int?

        init(row: Int, _ usage: SyncUsageRow) { (self.row, channel, generationMs) = (row, usage.channel, usage.generationMs) }

        /// 以后的版本可能在后面再加，多出来的不看。
        init(from decoder: any Decoder) throws {
            var item = try decoder.unkeyedContainer()
            (row, channel, generationMs) = try (item.decode(Int.self), item.decode(String?.self), item.decode(Int?.self))
            guard SyncLimits.id(channel), generationMs.map({ SyncLimits.tokens($0) }) ?? true else { throw SyncError.invalid("usageDetails") }
        }

        func encode(to encoder: any Encoder) throws {
            var item = encoder.unkeyedContainer()
            try item.encode(row)
            try item.encode(channel)
            try item.encode(generationMs)
        }
    }

    init(stateHash: String, state: SyncState?, usage: SyncPage<SyncUsageRow, SyncUsageKey>, history: SyncPage<SyncHistoryRow, SyncHistoryKey>) {
        (self.stateHash, self.state, self.usage, self.history) = (stateHash, state, usage, history)
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        stateHash = try c.decode(String.self, forKey: .stateHash)
        state = try c.decodeIfPresent(SyncState.self, forKey: .state)
        history = try c.decode(SyncPage<SyncHistoryRow, SyncHistoryKey>.self, forKey: .history)
        var page = try c.decode(SyncPage<SyncUsageRow, SyncUsageKey>.self, forKey: .usage)
        for detail in try c.decodeIfPresent([Detail].self, forKey: .usageDetails) ?? [] {
            guard page.rows.indices.contains(detail.row) else { throw SyncError.invalid("usageDetails") }
            (page.rows[detail.row].channel, page.rows[detail.row].generationMs) = (detail.channel, detail.generationMs)
        }
        usage = page
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(stateHash, forKey: .stateHash)
        try c.encodeIfPresent(state, forKey: .state)
        try c.encode(usage, forKey: .usage)
        try c.encode(history, forKey: .history)
        let details = usage.rows.enumerated().filter { $1.channel != nil || $1.generationMs != nil }.map { Detail(row: $0, $1) }
        if !details.isEmpty { try c.encode(details, forKey: .usageDetails) }
    }
}

struct SyncPage<Item: Codable & Sendable, Key: Codable & Sendable>: Codable, Sendable {
    let store: String
    var rows: [Item]
    let gone: [Key]
    let next: Int64
    let more: Bool

    /// `cursor` 是请求里带去的。换过库时是从头发的，不和旧游标比较。
    func check(after cursor: SyncCursor, limit: Int) throws {
        let start = store == cursor.store ? cursor.after : 0
        guard SyncLimits.id(store), rows.count + gone.count <= limit, next >= start, !more || next > start else { throw SyncError.invalid("page") }
    }
}

// MARK: - 状态

struct SyncState: Codable, Equatable, Sendable {
    /// 协议里的错误种类；原文里有目录名，不外传。
    enum Failure: String, Codable, Sendable { case auth, setup, limited, network, changed, other }

    struct Window: Codable, Equatable, Sendable {
        let id: String
        let label: LocalizedMessage
        let used: Double
        @Nullable var resetsAt: Int64?
        @Nullable var duration: Double?
        /// 到期作废的时间；没有就不写，旧版也没有。
        var expiresAt: Int64?
        /// 百分比是量出来的，还是没有有效总量时的占位；只有会区分的厂商写。
        var measured: Bool?
    }

    struct Reset: Codable, Equatable, Sendable {
        let label: LocalizedMessage
        let count: Int
        @Nullable var expiresAt: Int64?
        @Nullable var refills: LocalizedMessage?
    }

    struct Money: Codable, Equatable, Sendable {
        let label: LocalizedMessage
        let value: LocalizedMessage
        @Nullable var detail: LocalizedMessage?
    }

    struct Snapshot: Codable, Equatable, Sendable {
        let at: Int64
        @Nullable var plan: String?
        let windows: [Window]
        let resets: [Reset]
        @Nullable var resetsAt: Int64?
        let balances: [Money]
        let notes: [LocalizedMessage]

        var isValid: Bool {
            SyncLimits.time(at) && SyncLimits.name(plan) && SyncLimits.time(resetsAt) && notes.allSatisfy(SyncLimits.label)
                && windows.allSatisfy { SyncLimits.id($0.id) && SyncLimits.label($0.label) && SyncLimits.number($0.used) && SyncLimits.time($0.resetsAt) && SyncLimits.number($0.duration) && SyncLimits.time($0.expiresAt) }
                && resets.allSatisfy { SyncLimits.label($0.label) && $0.count >= 0 && SyncLimits.time($0.expiresAt) && SyncLimits.label($0.refills) }
                && balances.allSatisfy { SyncLimits.label($0.label) && SyncLimits.label($0.value) && SyncLimits.label($0.detail) }
        }
    }

    /// 一个额度来源。
    struct Source: Codable, Equatable, Sendable {
        let ref: String
        let provider: String
        let site: String
        @Nullable var account: String?
        @Nullable var title: String?
        let links: [String]
        /// `links` 是用户自己选的，不是默认的；默认的不写，旧版也没有。
        var linksChosen: Bool?
        @Nullable var error: Failure?
        @Nullable var snapshot: Snapshot?

        var isValid: Bool {
            [ref, provider, site, account].allSatisfy(SyncLimits.id) && SyncLimits.name(title) && links.allSatisfy(SyncLimits.id) && snapshot?.isValid ?? true
        }
    }

    /// 一个用量来源。
    struct Usage: Codable, Equatable, Sendable {
        let ref: String
        let kind: String
        let name: String
        let brand: String
        let enabled: Bool
        let builtIn: Bool
        let wsl: Bool
        @Nullable var asOf: Int64?

        var isValid: Bool { [ref, kind, brand].allSatisfy(SyncLimits.id) && SyncLimits.name(name) && SyncLimits.time(asOf) }
    }

    @Nullable var scannedAt: Int64?
    let sources: [Source]
    let usage: [Usage]

    func check() throws {
        guard SyncLimits.time(scannedAt), sources.allSatisfy(\.isValid), usage.allSatisfy(\.isValid) else { throw SyncError.invalid("state") }
    }
}

// MARK: - 用量

struct SyncUsageKey: Codable, Hashable, Sendable {
    let source: String
    let id: String

    init(source: String, id: String) { (self.source, self.id) = (source, id) }

    init(from decoder: any Decoder) throws {
        var row = try decoder.unkeyedContainer()
        (source, id) = try (row.decode(String.self), row.decode(String.self))
        guard row.isAtEnd, SyncLimits.id(source), SyncLimits.id(id) else { throw SyncError.invalid("usage.gone") }
    }

    func encode(to encoder: any Encoder) throws {
        var row = encoder.unkeyedContainer()
        try row.encode(source)
        try row.encode(id)
    }
}

struct SyncUsageRow: Codable, Equatable, Sendable {
    let source: String
    let id: String
    let ts: Int64
    let model: String?
    let input: Int
    let output: Int
    let cacheRead: Int
    let cacheWrite5m: Int
    let cacheWrite1h: Int
    /// 这两项不在行里，见 `SyncReply`。
    var channel: String?
    var generationMs: Int?

    init(source: String, event: UsageEvent) {
        self.source = source
        (id, ts, model) = (event.id, event.ts, event.model)
        (input, output, cacheRead, cacheWrite5m, cacheWrite1h) = (event.input, event.output, event.cacheRead, event.cacheWrite5m, event.cacheWrite1h)
        (channel, generationMs) = (event.channel, event.generationMs)
    }

    var key: SyncUsageKey { SyncUsageKey(source: source, id: id) }

    var isValid: Bool {
        SyncLimits.id(source) && SyncLimits.id(id) && SyncLimits.id(model) && SyncLimits.time(ts)
            && SyncLimits.tokens(input, output, cacheRead, cacheWrite5m, cacheWrite1h)
    }

    init(from decoder: any Decoder) throws {
        var row = try decoder.unkeyedContainer()
        (source, id, ts) = try (row.decode(String.self), row.decode(String.self), row.decode(Int64.self))
        model = try row.decode(String?.self)
        (input, output, cacheRead) = try (row.decode(Int.self), row.decode(Int.self), row.decode(Int.self))
        (cacheWrite5m, cacheWrite1h) = try (row.decode(Int.self), row.decode(Int.self))
        guard row.isAtEnd, isValid else { throw SyncError.invalid("usage.rows") }
    }

    func encode(to encoder: any Encoder) throws {
        var row = encoder.unkeyedContainer()
        try row.encode(source)
        try row.encode(id)
        try row.encode(ts)
        try row.encode(model)
        for count in [input, output, cacheRead, cacheWrite5m, cacheWrite1h] { try row.encode(count) }
    }
}

// MARK: - 额度历史

/// 一个变化点，对应 `quota_samples` 的一行。
struct SyncSample: Equatable, Sendable {
    let source: String
    let series: String
    let unit: String
    let first: Int64
    let last: Int64
    let value: Double
    let resetsAt: Int64?
    let duration: Double?
}

/// 一个重置周期，对应 `quota_cycles` 的一行。
struct SyncCycle: Equatable, Sendable {
    let source: String
    let id: Int64
    let window: String
    let label: LocalizedMessage
    let duration: Double?
    let resetsAt: Int64?
    let first: Int64
    let last: Int64
    let total: Double
    let peak: Double
    let resets: Int
    let samples: Int
    let closed: Bool
}

enum SyncHistoryKey: Codable, Hashable, Sendable {
    case sample(source: String, series: String, first: Int64)
    case cycle(source: String, id: Int64)

    init(from decoder: any Decoder) throws {
        var row = try decoder.unkeyedContainer()
        let kind = try row.decode(String.self), source = try row.decode(String.self)
        switch kind {
        case "s": self = try .sample(source: source, series: row.decode(String.self), first: row.decode(Int64.self))
        case "c": self = try .cycle(source: source, id: row.decode(Int64.self))
        default: throw SyncError.invalid("history.gone")
        }
        guard row.isAtEnd, SyncLimits.id(source) else { throw SyncError.invalid("history.gone") }
    }

    func encode(to encoder: any Encoder) throws {
        var row = encoder.unkeyedContainer()
        switch self {
        case let .sample(source, series, first):
            try row.encode("s")
            try row.encode(source)
            try row.encode(series)
            try row.encode(first)
        case let .cycle(source, id):
            try row.encode("c")
            try row.encode(source)
            try row.encode(id)
        }
    }
}

enum SyncHistoryRow: Codable, Equatable, Sendable {
    case sample(SyncSample)
    case cycle(SyncCycle)

    var isValid: Bool {
        switch self {
        case let .sample(s):
            [s.source, s.series, s.unit].allSatisfy(SyncLimits.id) && [s.first, s.last, s.resetsAt].allSatisfy(SyncLimits.time) && s.first <= s.last
                && SyncLimits.number(s.value) && SyncLimits.number(s.duration)
        case let .cycle(c):
            [c.source, c.window].allSatisfy(SyncLimits.id) && SyncLimits.label(c.label) && [c.first, c.last, c.resetsAt].allSatisfy(SyncLimits.time) && c.first <= c.last
                && [c.duration, c.total, c.peak].allSatisfy(SyncLimits.number) && c.resets >= 0 && c.samples >= 0
        }
    }

    init(from decoder: any Decoder) throws {
        var row = try decoder.unkeyedContainer()
        let kind = try row.decode(String.self), source = try row.decode(String.self)
        switch kind {
        case "s":
            self = try .sample(SyncSample(
                source: source, series: row.decode(String.self), unit: row.decode(String.self), first: row.decode(Int64.self), last: row.decode(Int64.self),
                value: row.decode(Double.self), resetsAt: row.decode(Int64?.self), duration: row.decode(Double?.self)
            ))
        case "c":
            self = try .cycle(SyncCycle(
                source: source, id: row.decode(Int64.self), window: row.decode(String.self), label: row.decode(LocalizedMessage.self), duration: row.decode(Double?.self),
                resetsAt: row.decode(Int64?.self), first: row.decode(Int64.self), last: row.decode(Int64.self), total: row.decode(Double.self), peak: row.decode(Double.self),
                resets: row.decode(Int.self), samples: row.decode(Int.self), closed: row.decode(Bool.self)
            ))
        default: throw SyncError.invalid("history.rows")
        }
        guard row.isAtEnd, isValid else { throw SyncError.invalid("history.rows") }
    }

    func encode(to encoder: any Encoder) throws {
        var row = encoder.unkeyedContainer()
        switch self {
        case let .sample(s):
            try row.encode("s")
            try row.encode(s.source)
            try row.encode(s.series)
            try row.encode(s.unit)
            try row.encode(s.first)
            try row.encode(s.last)
            try row.encode(s.value)
            try row.encode(s.resetsAt)
            try row.encode(s.duration)
        case let .cycle(c):
            try row.encode("c")
            try row.encode(c.source)
            try row.encode(c.id)
            try row.encode(c.window)
            try row.encode(c.label)
            try row.encode(c.duration)
            try row.encode(c.resetsAt)
            try row.encode(c.first)
            try row.encode(c.last)
            try row.encode(c.total)
            try row.encode(c.peak)
            try row.encode(c.resets)
            try row.encode(c.samples)
            try row.encode(c.closed)
        }
    }
}
