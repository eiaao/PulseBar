import Foundation

/// 一个 10 分钟窗口里的量；`rpm`、`tpm` 是折算到每分钟的平均值。
struct UsageRateTotals: Equatable, Sendable {
    var requests = 0
    var tokens = 0
    /// 不含缓存读。
    var freshTokens = 0

    var rpm: Double { Double(requests) / Double(UsageRates.windowMinutes) }
    var tpm: Double { Double(tokens) / Double(UsageRates.windowMinutes) }
    var freshTPM: Double { Double(freshTokens) / Double(UsageRates.windowMinutes) }

    mutating func add(_ event: UsageEvent) {
        requests += 1
        let fresh = event.input + event.output + event.cacheWrite5m + event.cacheWrite1h
        freshTokens += fresh
        tokens += fresh + event.cacheRead
    }
}

/// 近 24 小时的请求速率。历史按整 10 分钟切成固定窗口；当前值取 `asOf` 之前的 10 分钟，免得每到整点归零。
struct UsageRates: Equatable, Sendable {
    static let windowMinutes = 10
    static let bucketCount = 24 * 60 / windowMinutes
    private static let windowMS = Int64(windowMinutes) * 60_000

    struct Bucket: Identifiable, Equatable, Sendable {
        let start: Date
        var totals = UsageRateTotals()
        var id: Date { start }
    }

    struct Row: Identifiable, Equatable, Sendable {
        let source: UsageSource
        let model: String?
        var totals = UsageRateTotals()
        var id: String { "\(source.id):\(model ?? "")" }
    }

    /// 数据完整到这一刻，之后的请求下轮再算。
    let asOf: Date
    /// 从旧到新，最后一个是 `asOf` 所在、还没走完的窗口。
    private(set) var buckets: [Bucket]
    private(set) var current = UsageRateTotals()
    private var rows: [String: Row] = [:]
    private let asOfMS: Int64
    private let firstIndex: Int64

    init(asOf: Date) {
        self.asOf = asOf
        asOfMS = Int64(asOf.timeIntervalSince1970 * 1000)
        let first = asOfMS / Self.windowMS - Int64(Self.bucketCount) + 1
        firstIndex = first
        buckets = (0..<Self.bucketCount).map { Bucket(start: Date(timeIntervalSince1970: Double((first + Int64($0)) * Self.windowMS) / 1000)) }
    }

    /// 要数的请求在哪段时间里，UTC 毫秒。
    var range: Range<Int64> { firstIndex * Self.windowMS..<asOfMS + 1 }

    mutating func add(_ event: UsageEvent, source: UsageSource) {
        guard event.ts <= asOfMS else { return }
        let index = Int(event.ts / Self.windowMS - firstIndex)
        guard index >= 0 else { return }
        buckets[index].totals.add(event)
        if event.ts > asOfMS - Self.windowMS {
            current.add(event)
            let row = Row(source: source, model: event.model)
            rows[row.id, default: row].totals.add(event)
        }
    }

    /// 最近 10 分钟有请求的来源和模型，请求多的在前。
    var active: [Row] {
        rows.values.sorted { ($0.totals.requests, $0.totals.tokens, $1.id) > ($1.totals.requests, $1.totals.tokens, $0.id) }
    }

    /// 图上标哪些时刻：当地的 0、6、12、18 点。离两端太近的不标，免得被裁掉。
    /// 不从 `buckets` 里挑：它们按 UTC 的整 10 分钟切，在 +5:45、+12:45 永远对不上当地的整点。
    func axisTimes(_ calendar: Calendar) -> [Date] {
        let shown = buckets[4].start...buckets[buckets.count - 5].start
        let days = [shown.lowerBound, shown.upperBound].map(calendar.startOfDay)
        return Set(days).sorted().flatMap { day in [0, 6, 12, 18].compactMap { calendar.date(bySettingHour: $0, minute: 0, second: 0, of: day) } }.filter(shown.contains)
    }

    /// 近 24 小时最高的固定窗口；没有请求时为 nil。
    func peak(by value: (UsageRateTotals) -> Double) -> Bucket? {
        buckets.max { value($0.totals) < value($1.totals) }.flatMap { value($0.totals) > 0 ? $0 : nil }
    }
}
