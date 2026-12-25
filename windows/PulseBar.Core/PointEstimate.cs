namespace PulseBar;

public enum PointChange { Less, More, Steady }

/// “1% ≈ Token”：最近用掉的额度平均每 1% 折合多少用量，以及和更早相比的变化。
/// 比的是标准 API 价的折算费用，不直接比 token：缓存读多的时候，同样的额度能用更多 token，那不是额度变了。
/// 口径写在 docs/local-usage.md 第十四节，和 macOS 版的 PointEstimate.swift 一致。
public sealed class PointEstimate
{
    /// 单位都是百分点。
    public const int RecentPoints = 10, MinEarlierPoints = 20, MaxEarlierPoints = 30, DotPoints = 5, MaxPoints = RecentPoints + MaxEarlierPoints;
    /// 相差达到这么多才算变了。
    public const double Threshold = 0.15;

    /// 和更早相比。token 数都按同样的用法折算，所以彼此的比例就是费用的比例。
    /// `EarlierPoints`：“之前”是几个百分点的平均；`Dots`：从旧到新，每 5 个百分点一个，最后两个是“最近”；`Change`：−0.18 表示少了 18%。
    public sealed record Comparison(int EarlierPoints, long EarlierTokens, long[] Dots, double Change)
    {
        public PointChange Direction => Math.Abs(Change) < Threshold ? PointChange.Steady : Change < 0 ? PointChange.Less : PointChange.More;
    }

    /// 大数字实际用了最近几个点，刚开始记录时不到 `RecentPoints` 个。
    public required int UsedPoints { get; init; }
    public required UsageTotals PerPoint { get; init; }
    /// 数据不足时没有。
    public Comparison? Compared { get; init; }

    /// `points`：每涨 1 个百分点的用量，从旧到新，最多 `MaxPoints` 个。
    public static PointEstimate? Of(UsageTotals[] points)
    {
        if (points.Length < QuotaDetails.MinimumGain) return null;
        // 更早的取满 5 的倍数，这样平均线正好是图上那几个点的平均。
        var earlier = (points.Length - RecentPoints) / DotPoints * DotPoints;
        var enough = earlier is >= MinEarlierPoints and <= MaxEarlierPoints;
        var window = enough ? points[^(RecentPoints + earlier)..] : points;
        var recent = window[^Math.Min(RecentPoints, window.Length)..];
        var total = Sum(window);
        if (Sum(recent).Tokens == 0) return null;
        // 费用不全，没法按用法折算，直接平均。
        if (total.Unpriced > 0) return new() { UsedPoints = recent.Length, PerPoint = Sum(recent).DividedBy(recent.Length) };

        // 这几个点平均每 1% 的费用，按整段的平均用法折成 token。
        UsageTotals Adjusted(UsageTotals[] part) => total.DividedBy(total.Cost / Cost(part));
        var before = window[..^recent.Length];
        return new()
        {
            UsedPoints = recent.Length, PerPoint = Adjusted(recent),
            // 之前的费用是 0：全在别处用的，没有可比的。
            Compared = !enough || Cost(before) == 0 ? null
                : new(earlier, Adjusted(before).Tokens, [.. window.Chunk(DotPoints).Select(part => Adjusted(part).Tokens)], Cost(recent) / Cost(before) - 1),
        };
    }

    static UsageTotals Sum(UsageTotals[] part) => part.Aggregate(new UsageTotals(), (sum, x) => sum + x);
    static double Cost(UsageTotals[] part) => Sum(part).Cost / part.Length;
}
