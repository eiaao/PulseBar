import Foundation

/// “1% ≈ Token”：最近用掉的额度平均每 1% 折合多少用量，以及和更早相比的变化。
/// 比的是标准 API 价的折算费用，不直接比 token：缓存读多的时候，同样的额度能用更多 token，那不是额度变了。
/// 口径写在 docs/local-usage.md 第十四节，Windows 版照它实现。
struct PointEstimate: Equatable, Sendable {
    /// 单位都是百分点。
    static let recentPoints = 10, earlierPoints = 20...30, dotPoints = 5
    static let maxPoints = recentPoints + earlierPoints.upperBound
    /// 相差达到这么多才算变了。
    static let threshold = 0.15

    enum Direction { case less, more, steady }

    /// 和更早相比；数据不足时没有。token 数都按同样的用法折算，所以彼此的比例就是费用的比例。
    struct Comparison: Equatable, Sendable {
        /// “之前”是几个百分点的平均。
        let earlierPoints: Int
        let earlierTokens: Int
        /// 从旧到新，每 5 个百分点一个；最后两个是“最近”。
        let dots: [Int]
        /// −0.18 表示少了 18%。
        let change: Double

        var direction: Direction { abs(change) < threshold ? .steady : change < 0 ? .less : .more }
    }

    /// 大数字实际用了最近几个点，刚开始记录时不到 `recentPoints` 个。
    let usedPoints: Int
    let perPoint: UsageTotals
    let comparison: Comparison?

    /// `points`：每涨 1 个百分点的用量，从旧到新，最多 `maxPoints` 个。
    init?(_ points: [UsageTotals]) {
        guard Double(points.count) >= QuotaTrendData.minimumGain else { return nil }
        // 更早的取满 5 的倍数，这样平均线正好是图上那几个点的平均。
        let earlier = (points.count - Self.recentPoints) / Self.dotPoints * Self.dotPoints
        let isEnough = Self.earlierPoints.contains(earlier)
        let window = isEnough ? points.suffix(Self.recentPoints + earlier) : points[...]
        let recent = window.suffix(Self.recentPoints), total = window.sum
        guard recent.sum.tokens > 0 else { return nil }
        usedPoints = recent.count
        guard total.unpricedTokens == 0 else {
            // 费用不全，没法按用法折算，直接平均。
            (perPoint, comparison) = (recent.sum.divided(by: Double(recent.count)), nil)
            return
        }

        /// 这几个点平均每 1% 的费用，按整段的平均用法折成 token。
        func adjusted(_ part: ArraySlice<UsageTotals>) -> UsageTotals { total.divided(by: total.cost / part.averageCost) }
        perPoint = adjusted(recent)
        let before = window.dropLast(Self.recentPoints)
        guard isEnough, before.averageCost > 0 else { // 之前全在别处用的，没有可比的
            comparison = nil
            return
        }
        comparison = Comparison(
            earlierPoints: earlier, earlierTokens: adjusted(before).tokens,
            dots: stride(from: window.startIndex, to: window.endIndex, by: Self.dotPoints).map { adjusted(window[$0..<$0 + Self.dotPoints]).tokens },
            change: recent.averageCost / before.averageCost - 1
        )
    }
}

private extension ArraySlice<UsageTotals> {
    var sum: UsageTotals { reduce(into: UsageTotals()) { $0 += $1 } }
    var averageCost: Double { sum.cost / Double(count) }
}
