import SwiftUI

/// 缓存命中率和输出速度。口径见 docs/local-usage.md 第十九节；没有数据写“—”并说明原因，不写 0。
struct UsageEfficiency: View {
    let totals: UsageTotals

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                MiniMetricTile(label: t("usage.cacheHitRate"), text: Self.hitRate(totals), value: totals.cacheHitRate ?? 0, sub: "", accent: Theme.indigo)
                    .hoverTip(t("usage.cacheHitRate.detail"))
                MiniMetricTile(label: t("usage.outputSpeed"), text: Self.speed(totals), value: totals.outputSpeed ?? 0, sub: "", accent: Theme.emerald)
                    .hoverTip(t("usage.outputSpeed.detail"))
            }
            Text(notes).font(.system(size: 9)).foregroundStyle(Theme.textMuted).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var notes: String {
        let speed = totals.outputSpeed == nil ? t("usage.outputSpeed.missing")
            : t("usage.outputSpeed.coverage", ["percent": MetricFormat.hitRate(Double(totals.timedOutput) / Double(totals.output))])
        return (totals.cacheHitRate == nil ? [t("usage.cacheHitRate.missing"), speed] : [speed]).joined(separator: "\n")
    }

    private static func hitRate(_ totals: UsageTotals) -> String { totals.cacheHitRate.map(MetricFormat.hitRate) ?? "—" }
    private static func speed(_ totals: UsageTotals) -> String { totals.outputSpeed.map(MetricFormat.speed) ?? "—" }

    /// 单个模型的，悬停时看。
    @MainActor static func tip(_ totals: UsageTotals) -> String { "\(t("usage.cacheHitRate")) \(hitRate(totals))\n\(t("usage.outputSpeed")) \(speed(totals))" }
}
