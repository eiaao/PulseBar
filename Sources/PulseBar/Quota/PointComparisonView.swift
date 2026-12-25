import SwiftUI

extension PointEstimate.Direction {
    var tint: Color {
        switch self {
        case .less: Theme.amber
        case .more: Theme.emerald
        case .steady: Theme.textPrimary
        }
    }
}

/// “1% ≈ Token”数值旁的标记：涨跌的百分比，或“持平”。
struct PointChangeBadge: View {
    let comparison: PointEstimate.Comparison

    var body: some View {
        if comparison.direction == .steady {
            Text(t("trend.change.steady")).font(.system(size: 9.5, weight: .medium)).foregroundStyle(Theme.textMuted)
        } else {
            Text("\(comparison.change < 0 ? "↓" : "↑") \(MetricFormat.percent(abs(comparison.change) * 100))")
                .font(.system(size: 9.5, weight: .bold))
                .monospacedDigit()
                .foregroundStyle(comparison.direction.tint)
                .padding(.horizontal, 4).padding(.vertical, 1)
                .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Theme.ink(0.07)))
        }
    }
}

/// 点“1% ≈ Token”后展开的小图。点之间不连线，免得把起伏看成趋势；纵轴从 0 开始。
struct PointComparisonView: View {
    let comparison: PointEstimate.Comparison
    /// 就是上面那格的大数字。
    let recentTokens: Int

    private static let height: CGFloat = 122, baseline: CGFloat = 90, top: CGFloat = 8, axisWidth: CGFloat = 14, gap: CGFloat = 14
    private static let recentDots = PointEstimate.recentPoints / PointEstimate.dotPoints

    private var headline: String {
        let before = MetricFormat.tokens(comparison.earlierTokens), recent = MetricFormat.tokens(recentTokens)
        return switch comparison.direction {
        case .less: t("trend.change.less", ["before": before, "recent": recent])
        case .more: t("trend.change.more", ["before": before, "recent": recent])
        case .steady: t("trend.change.same")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(headline).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(Theme.textPrimary).fixedSize(horizontal: false, vertical: true)
            GeometryReader { chart(width: $0.size.width) }
                .frame(height: Self.height)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(headline)
            VStack(alignment: .leading, spacing: 2) {
                Text(t("trend.change.how"))
                if comparison.direction != .steady { Text(t("trend.change.elsewhere")) }
            }
            .font(.system(size: 9)).foregroundStyle(Theme.textMuted).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10).padding(.vertical, 9)
        .background {
            let border = Theme.ink(0.3)
            RoundedRectangle(cornerRadius: 8.5, style: .continuous).fill(Theme.cardFill)
                .overlay(RoundedRectangle(cornerRadius: 8.5, style: .continuous).strokeBorder(border, lineWidth: 0.75))
                // 指向上面那一格的小尖角，底边盖住边框。
                .overlay(alignment: .top) {
                    Pointer().fill(Theme.cardFill).overlay(Pointer().stroke(border, lineWidth: 0.75)).frame(width: 11, height: 5.5).offset(y: -4.75)
                }
        }
    }

    private struct Pointer: Shape {
        func path(in rect: CGRect) -> Path {
            Path { $0.addLines([CGPoint(x: rect.minX, y: rect.maxY), CGPoint(x: rect.midX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.maxY)]) }
        }
    }

    private func chart(width: CGFloat) -> some View {
        let dots = comparison.dots, earlier = dots.count - Self.recentDots
        let highest = Double(max(dots.max()!, recentTokens)), limit = max(highest, Double(comparison.earlierTokens) * (1 + PointEstimate.threshold))
        let step = (width - Self.axisWidth - Self.gap) / CGFloat(dots.count)
        func x(_ index: Int) -> CGFloat { Self.axisWidth + step * (CGFloat(index) + 0.5) + (index >= earlier ? Self.gap : 0) }
        func y(_ tokens: Double) -> CGFloat { Self.baseline - (Self.baseline - Self.top) * tokens / limit }
        let before = Double(comparison.earlierTokens), recent = Double(recentTokens), tint = comparison.direction.tint
        let left = x(0) - step / 2 + 3, split = x(earlier - 1) + step / 2 - 3, resume = x(earlier) - step / 2 + 3, right = x(dots.count - 1) + step / 2 - 3
        func line(_ from: CGFloat, _ to: CGFloat, _ height: CGFloat) -> Path {
            Path { $0.move(to: CGPoint(x: from, y: height)); $0.addLine(to: CGPoint(x: to, y: height)) }
        }
        // 数字和名称都在基线下面：平均线可能落在绘图区的任何高度。
        func label(_ center: CGFloat, _ tokens: Int, _ name: String) -> some View {
            ZStack {
                Text(MetricFormat.tokens(tokens)).font(.system(size: 12, weight: .bold, design: .monospaced)).foregroundStyle(Theme.textPrimary)
                    .position(x: center, y: Self.baseline + 12)
                Text(name).font(.system(size: 9, weight: .medium)).foregroundStyle(Theme.textMuted).position(x: center, y: Self.height - 6)
            }
            .lineLimit(1)
        }

        return ZStack(alignment: .topLeading) {
            let band = y(before * (1 + PointEstimate.threshold))
            Rectangle().fill(Theme.ink(0.08)).frame(width: right - left, height: y(before * (1 - PointEstimate.threshold)) - band).offset(x: left, y: band)
            line(Self.axisWidth, width, Self.baseline).stroke(Theme.ink(0.25), lineWidth: 1)
            Text(verbatim: "0").font(.system(size: 9, weight: .medium, design: .monospaced)).foregroundStyle(Theme.textMuted).position(x: 5, y: Self.baseline)

            ForEach(dots.indices, id: \.self) { index in
                Circle().fill(index < earlier ? Theme.textMuted : tint).opacity(0.6).frame(width: 7, height: 7).position(x: x(index), y: y(Double(dots[index])))
            }
            line(left, split, y(before)).stroke(Theme.textSecondary, lineWidth: 2)
            line(split, right, y(before)).stroke(Theme.textSecondary, style: StrokeStyle(lineWidth: 1, dash: [2, 3]))
            line(resume, right, y(recent)).stroke(tint, lineWidth: 2.5)

            label((left + split) / 2, comparison.earlierTokens, t("trend.change.before", ["points": comparison.earlierPoints]))
            label((resume + right) / 2, recentTokens, t("trend.change.recent", ["points": PointEstimate.recentPoints]))

            ForEach(dots.indices, id: \.self) { index in
                Color.clear.frame(width: step - 8, height: Self.baseline - 8)
                    .hoverTip("1% ≈ \(MetricFormat.tokens(dots[index]))")
                    .position(x: x(index), y: Self.baseline / 2)
            }
        }
    }
}
