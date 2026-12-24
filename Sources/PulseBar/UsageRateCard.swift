import Charts
import SwiftUI

/// 近 24 小时的 RPM、TPM。
struct UsageRateCard: View {
    let rates: UsageRates

    private enum Metric: String, CaseIterable, Identifiable {
        case rpm = "RPM"
        case tpm = "TPM"
        var id: String { rawValue }
        var color: Color { self == .rpm ? Theme.emerald : Theme.cyan }

        func value(_ totals: UsageRateTotals) -> Double { self == .rpm ? totals.rpm : totals.tpm }
        func text(_ totals: UsageRateTotals) -> String { format(value(totals)) }
        func format(_ value: Double) -> String {
            self == .rpm ? MetricFormat.rpm(value) : MetricFormat.tpm(value)
        }
    }

    @State private var metric = Metric.rpm
    @State private var selectedTime: Date?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 5) {
                Image(systemName: "speedometer")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.emerald)
                Text(t("rates.title", ["count": UsageRates.windowMinutes]))
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundStyle(Theme.textPrimary)
                Spacer()
                Text(t("rates.asOf", ["time": Self.time(rates.asOf)]))
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Theme.textMuted)
                    .hoverTip(t("rates.asOfHint"))
            }

            HStack(alignment: .top, spacing: 8) {
                headline(.rpm, note: t("rates.requests", ["count": rates.current.requests]), noteValue: Double(rates.current.requests))
                headline(.tpm, note: t("rates.withoutCacheRead", ["tokens": MetricFormat.tokens(Int(rates.current.freshTPM.rounded()))]), noteValue: rates.current.freshTPM)
            }

            HStack {
                Text(chartCaption)
                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(selectedBucket == nil ? Theme.textMuted : metric.color)
                Spacer()
                GeekSegmentedBar(items: Metric.allCases, selection: $metric, title: { $0.rawValue }).frame(width: 112)
            }
            chart

            VStack(alignment: .leading, spacing: 5) {
                Text(t("rates.active")).font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.textMuted)
                if rates.active.isEmpty {
                    Text(t("rates.noActive")).font(.system(size: 10.5)).foregroundStyle(Theme.textSecondary)
                } else {
                    ForEach(rates.active) { activeRow($0) }
                }
            }
            .dataAnimation(value: rates.active.map(\.id))
        }
        .instrumentCard(padding: 12, cornerRadius: 12)
    }

    private func headline(_ metric: Metric, note: String, noteValue: Double) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                RollingText(metric.text(rates.current), value: metric.value(rates.current))
                    .font(.system(size: 19, weight: .heavy, design: .monospaced))
                    .foregroundStyle(Theme.textPrimary)
                Text(metric.rawValue).font(.system(size: 9, weight: .bold, design: .monospaced)).foregroundStyle(metric.color)
            }
            RollingText(note, value: noteValue).font(.system(size: 9.5)).foregroundStyle(Theme.textSecondary)
            let peak = rates.peak(by: metric.value)
            RollingText(
                peak.map { t("rates.peak", ["value": metric.text($0.totals), "time": dayTime($0.start)]) } ?? t("rates.noRequests"),
                value: peak.map { metric.value($0.totals) } ?? 0
            )
                .font(.system(size: 9.5)).foregroundStyle(Theme.textMuted)
        }
        .monospacedDigit()
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var selectedBucket: UsageRates.Bucket? {
        selectedTime.flatMap { time in rates.buckets.last { $0.start <= time } }
    }

    private var chartCaption: String {
        guard let bucket = selectedBucket else { return t("rates.last24Hours") }
        let end = bucket.start.addingTimeInterval(TimeInterval(UsageRates.windowMinutes * 60))
        return "\(dayTime(bucket.start))–\(Self.time(end)) · \(metric.text(bucket.totals)) \(metric.rawValue)"
    }

    private var chart: some View {
        let selected = selectedBucket?.id
        let window = TimeInterval(UsageRates.windowMinutes * 60)
        return Chart(rates.buckets) { bucket in
            // 柱子画在窗口正中，悬停位置才对得上。
            BarMark(
                x: .value(t("usage.chart.time"), bucket.start.addingTimeInterval(window / 2)),
                y: .value(metric.rawValue, metric.value(bucket.totals)),
                width: .fixed(1.8)
            )
            .foregroundStyle(metric.color.opacity(selected == nil || selected == bucket.id ? 0.9 : 0.35))
        }
        .chartXScale(domain: rates.buckets.first!.start...rates.buckets.last!.start.addingTimeInterval(window))
        .chartXSelection(value: $selectedTime)
        .chartXAxis {
            AxisMarks(values: axisTimes) { value in
                if let date = value.as(Date.self) {
                    AxisValueLabel(anchor: .top) { axisLabel(Self.time(date)) } // 默认写在刻度右侧，看着会偏
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.6, dash: [3, 3])).foregroundStyle(Theme.ink(0.07))
                if let number = value.as(Double.self) {
                    AxisValueLabel { axisLabel(metric == .rpm ? String(format: "%g", number) : metric.format(number)) }
                }
            }
        }
        .frame(height: 78)
        .dataAnimation(value: rates.buckets)
        .dataAnimation(value: metric)
    }

    /// 0、6、12、18 点；离两端太近的不标，免得被裁掉。
    private var axisTimes: [Date] {
        rates.buckets.dropFirst(4).dropLast(4).map(\.start).filter {
            let time = Calendar.current.dateComponents([.hour, .minute], from: $0)
            return time.hour! % 6 == 0 && time.minute == 0
        }
    }

    private func axisLabel(_ text: String) -> some View {
        Text(text).font(.system(size: 9, weight: .medium, design: .monospaced)).foregroundStyle(Theme.textMuted)
    }

    private func activeRow(_ row: UsageRates.Row) -> some View {
        HStack(spacing: 7) {
            ProviderLogoBadge(providerID: row.source.brandID, size: 16)
            Text(row.model ?? t("usage.unknownModel"))
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(Theme.textPrimary)
                .layoutPriority(1)
            Text(row.source.name).font(.system(size: 9.5)).foregroundStyle(Theme.textMuted)
            Spacer(minLength: 4)
            RollingText("\(Metric.rpm.text(row.totals)) RPM", value: row.totals.rpm).foregroundStyle(Theme.textSecondary).frame(width: 62, alignment: .trailing)
            RollingText("\(Metric.tpm.text(row.totals)) TPM", value: row.totals.tpm).foregroundStyle(Theme.textSecondary).frame(width: 76, alignment: .trailing)
        }
        .font(.system(size: 9.5, weight: .medium, design: .monospaced))
        .lineLimit(1)
    }

    private func dayTime(_ date: Date) -> String {
        Calendar.current.isDate(date, inSameDayAs: rates.asOf) ? Self.time(date) : t("rates.yesterdayAt", ["time": Self.time(date)])
    }

    private static func time(_ date: Date) -> String { formatter.string(from: date) }

    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()
}
