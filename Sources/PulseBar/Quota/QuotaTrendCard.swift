import Charts
import SwiftUI

/// 详情页“每日变化”：上图是额度或余额的连续曲线，下图是同一时间轴上的每日柱。
struct QuotaTrendCard: View {
    let state: AppState
    let entry: QuotaStore.Entry
    let data: QuotaTrendData
    let now: Date

    private enum Metric: String, Identifiable {
        case quota, tokens, cost, spend
        var id: String { rawValue }
    }

    @State private var range: UsageRange
    /// nil 表示用户没选过，用第一项。
    @State private var pickedMetric: Metric?
    @State private var pickedSeries: String?
    @State private var hoveredTime: Date?
    /// 展开“1%”和之前相比的小图。
    @State private var showsComparison: Bool

    private static let axisWidth: CGFloat = 38

    /// 后四个是初始状态，截图时用来展示 30 天、悬停、费用图和展开的“1%”。
    init(state: AppState, entry: QuotaStore.Entry, data: QuotaTrendData, now: Date, range: UsageRange = .sevenDays, hoveredTime: Date? = nil, showsCost: Bool = false, showsComparison: Bool = false) {
        self.state = state
        self.entry = entry
        self.data = data
        self.now = now
        _range = State(initialValue: range)
        _hoveredTime = State(initialValue: hoveredTime)
        _pickedMetric = State(initialValue: showsCost ? .cost : nil)
        _showsComparison = State(initialValue: showsComparison)
    }

    private struct Bar: Identifiable {
        let date: Date
        let quota: QuotaTrend.Day?
        let usage: UsageTotals
        var id: Date { date }
        /// 柱子和日期标签都放在当天正中。
        var middle: Date { date.addingTimeInterval(12 * 3600) }
    }

    /// 这次要画的内容，body 开头算一次。
    private struct Content {
        /// 可选的窗口或币种。
        var series: [(id: String, label: String)] = []
        var selected: String?
        var window: QuotaWindow?
        var trend: QuotaTrend?
        var currency: String?
        var hasUsage = false
        var bars: [Bar] = []
        /// 图上这几天的合计。
        var total: UsageTotals { bars.reduce(into: UsageTotals()) { $0 += $1.usage } }

        var metrics: [Metric] {
            if currency != nil { return trend == nil ? [] : [.spend] }
            return (trend == nil ? [] : [.quota]) + (hasUsage ? [.tokens, .cost] : [])
        }
    }

    /// 能画趋势的窗口。到期作废的点数不记历史；从别的电脑同步来的没有到期时间，靠“没有记录，也没有重置时间和周期长度”认出来。
    static func windows(_ entry: QuotaStore.Entry, _ data: QuotaTrendData) -> [QuotaWindow] {
        UsageLink.trendWindows(entry.historyWindows, providerID: entry.source.providerID)
            .filter { data.windows[$0.id] != nil || $0.isRecorded && ($0.resetsAt != nil || $0.duration != nil) }
    }

    /// 没有可画的窗口，也不能关联本机用量：等多久都是空的，整张卡片不显示。
    static func isEmpty(_ entry: QuotaStore.Entry, _ data: QuotaTrendData) -> Bool {
        entry.kind == .subscription && windows(entry, data).isEmpty && !UsageLink.isSupported(entry.source.providerID)
    }

    private var content: Content {
        var content = Content()
        if entry.kind == .balance {
            content.series = data.money.map { ($0.currency, $0.currency) }
            let money = data.money.first { $0.currency == pickedSeries } ?? data.money.first
            content.selected = money?.currency
            content.currency = money?.currency ?? ""
            content.trend = money?.trend
        } else {
            let windows = Self.windows(entry, data)
            content.series = windows.map { ($0.id, $0.label.text) }
            // 默认看主周额度；没有就看第一个长周期窗口。
            content.window = windows.first { $0.id == pickedSeries }
                ?? windows.first { !$0.id.hasPrefix("model:") && (6 * 86400...8 * 86400).contains($0.duration ?? 0) } ?? windows.first
            content.selected = content.window?.id
            content.trend = content.window.flatMap { data.windows[$0.id] }
        }
        let usage = data.usage[content.window?.id ?? ""] ?? [:]
        content.hasUsage = !usage.isEmpty
        let quota = Dictionary(uniqueKeysWithValues: (content.trend?.days ?? []).map { ($0.date, $0) })
        content.bars = data.days.suffix(range.dayCount).map {
            Bar(date: $0, quota: quota[$0], usage: usage[$0] ?? UsageTotals())
        }
        return content
    }

    private var accent: Color { ProviderBrands.brand(for: entry.descriptor.brandID).accent }

    var body: some View {
        // 刚过零点或刚换时区时，手上还是按旧零点分的天，等重新算好再画。
        if data.context == DayContext(now: now, calendar: state.calendar) {
            card(content)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                titleRow
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, minHeight: 84)
            }
            .instrumentCard(padding: 12, cornerRadius: 12)
        }
    }

    private func card(_ content: Content) -> some View {
        let hovered = hoveredTime.flatMap { time in content.bars.last { $0.date <= time } }
        let canLink = entry.merged?.isRemote != true && UsageLink.isSupported(entry.source.providerID) && state.linkedUsageSources(entry).isEmpty
        return VStack(alignment: .leading, spacing: 10) {
            titleRow
            if let error = data.error { problem(t("trend.loadFailed", ["reason": error])) }
            if let error = state.quotaStore.recordErrors[entry.id] { problem(t("trend.recordFailed", ["reason": error])) }
            if let metric = pickedMetric.flatMap({ content.metrics.contains($0) ? $0 : nil }) ?? content.metrics.first {
                kpiRow(content)
                if showsComparison, let estimate = content.window.flatMap({ data.pointEstimates[$0.id] }), let comparison = estimate.comparison {
                    PointComparisonView(comparison: comparison, recentTokens: estimate.perPoint.tokens)
                }
                captionRow(content, hovered: hovered)
                if let trend = content.trend { levelChart(trend, content: content, hovered: hovered) }
                if content.metrics.count > 1 {
                    HStack {
                        // 没有上图时，这句已经写在上面那行了。
                        Text(content.trend == nil ? "" : t("trend.daily")).font(.system(size: 9.5, weight: .semibold)).foregroundStyle(Theme.textMuted)
                        Spacer(minLength: 4)
                        GeekSegmentedBar(items: content.metrics, selection: Binding(get: { metric }, set: { pickedMetric = $0 }),
                                         title: { t("trend.metric.\($0.rawValue)") })
                            .frame(width: CGFloat(content.metrics.count) * 78)
                    }
                } else {
                    Text(t("trend.metric.\(metric.rawValue)")).font(.system(size: 9.5, weight: .semibold)).foregroundStyle(Theme.textMuted)
                }
                if metric == .cost, content.total.priceCoverage == .none {
                    placeholder(t("trend.costUnpriced")).frame(maxWidth: .infinity, minHeight: 84)
                } else {
                    dailyChart(content, metric: metric, hovered: hovered)
                }
                notes(content, metric: metric)
            } else if let message = Self.emptyMessage(hasLevel: content.window != nil || entry.kind == .balance, canLink: canLink) {
                placeholder(message.text)
            }
            if canLink { linkHint }
        }
        .instrumentCard(padding: 12, cornerRadius: 12)
    }

    // MARK: 文字部分

    /// 什么都画不出来时的说明。`hasLevel`：有可以记录的额度或余额，只是还没记下第一次。
    /// 没有额度可记、又没关联用量来源时，等多久都不会有数据，只显示关联提示。
    static func emptyMessage(hasLevel: Bool, canLink: Bool) -> LocalizedMessage? {
        if hasLevel { return LocalizedMessage("trend.empty") }
        return canLink ? nil : LocalizedMessage("trend.noUsage")
    }

    private func placeholder(_ text: String) -> some View {
        Text(text).font(.system(size: 10.5)).foregroundStyle(Theme.textMuted).fixedSize(horizontal: false, vertical: true)
    }

    private var titleRow: some View {
        HStack(spacing: 6) {
            Image(systemName: "chart.line.uptrend.xyaxis").font(.system(size: 10, weight: .semibold)).foregroundStyle(accent)
            Text(t("trend.title")).font(.system(size: 11.5, weight: .bold)).foregroundStyle(Theme.textPrimary)
            Spacer(minLength: 4)
            GeekSegmentedBar(items: [UsageRange.sevenDays, .thirtyDays], selection: $range, title: \.title).frame(width: 136)
        }
    }

    /// 左边：悬停的那天，没悬停时说明曲线是什么；右边：有多个窗口或币种时的选择菜单。
    private func captionRow(_ content: Content, hovered: Bar?) -> some View {
        HStack(spacing: 6) {
            Text(hovered.map { summary(of: $0, content: content) } ?? idleCaption(content))
                .font(.system(size: 9.5, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(hovered == nil ? Theme.textMuted : Theme.cyan)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Spacer(minLength: 4)
            if content.series.count > 1, let selected = content.selected {
                WindowMenu(windows: content.series, selected: selected) {
                    pickedSeries = $0
                    hoveredTime = nil
                }
            }
        }
        .frame(height: 18)
    }

    private func idleCaption(_ content: Content) -> String {
        if content.currency != nil { return t("trend.level.balance") }
        return content.trend == nil ? t("trend.daily") : t("trend.level.quota")
    }

    private func summary(of bar: Bar, content: Content) -> String {
        var parts = [dayText(bar.date)]
        if let day = bar.quota {
            if let currency = content.currency {
                parts.append(t("trend.day.spent", ["amount": Self.money(day.amount, currency)]))
                if day.topUp > 0 { parts.append(t("trend.toppedUp", ["amount": Self.money(day.topUp, currency)])) }
            } else {
                parts.append(t("trend.day.used", ["percent": Self.points(day.amount)]))
            }
        }
        if content.hasUsage { parts += [MetricFormat.tokens(bar.usage.tokens), MetricFormat.cost(bar.usage)] }
        if bar.quota?.includesOffline == true { parts.append(t("trend.includesOffline")) }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func kpiRow(_ content: Content) -> some View {
        let today = content.bars.last?.usage ?? UsageTotals()
        HStack(spacing: 6) {
            if let trend = content.trend, let day = trend.days.last {
                if let currency = content.currency {
                    balanceTiles(trend, today: day, currency: currency)
                } else {
                    KPITile(title: t("trend.today"), value: Self.points(day.amount), number: day.amount,
                            subtitle: day.includesOffline ? t("trend.includesOffline") : content.hasUsage ? MetricFormat.tokens(today.tokens) : " ",
                            tint: day.includesOffline ? Theme.amber : Theme.textSecondary)
                    if content.hasUsage { perPointTile(content) }
                    forecastTile(trend.forecast)
                }
            } else {
                usageTile(t("trend.today"), today)
                usageTile(t("trend.dailyAverage"), content.total.divided(by: Double(range.dayCount)))
                usageTile(t("trend.total"), content.total)
            }
        }
    }

    /// 能和之前比较时可以点开，否则只是一格数字。
    @ViewBuilder
    private func perPointTile(_ content: Content) -> some View {
        let estimate = content.window.flatMap { data.perPoint[$0.id] }, comparison = content.window.flatMap { data.pointEstimates[$0.id]?.comparison }
        let tile = KPITile(title: t("trend.perPoint"), value: estimate.map { MetricFormat.tokens($0.tokens) } ?? "—", number: Double(estimate?.tokens ?? 0),
                           subtitle: estimate.map(MetricFormat.cost) ?? t("trend.perPointPending", ["points": Int(QuotaTrendData.minimumGain)]), tint: Theme.cyan,
                           comparison: comparison, isExpanded: comparison != nil && showsComparison)
        if comparison == nil {
            tile
        } else {
            Button { showsComparison.toggle() } label: { tile.contentShape(Rectangle()) }.buttonStyle(.plain)
        }
    }

    private func usageTile(_ title: String, _ totals: UsageTotals) -> KPITile {
        KPITile(title: title, value: MetricFormat.tokens(totals.tokens), number: Double(totals.tokens), subtitle: MetricFormat.cost(totals), tint: Theme.emerald)
    }

    private func forecastTile(_ forecast: QuotaTrend.Forecast) -> KPITile {
        let (value, number, subtitle, tint): (String, Double, String, Color) = switch forecast {
        case .collecting: ("—", 0, t("trend.forecast.collecting"), Theme.textMuted)
        case .stale: ("—", 0, t("history.waiting"), Theme.textMuted)
        case .idle: ("—", 0, t("trend.forecast.idle"), Theme.textMuted)
        case .full: (QuotaFormat.percent(100), 100, t("trend.forecast.full"), Theme.coral)
        case let .runsOut(date):
            (QuotaFormat.shortReset(date, now: now) ?? "—", date.timeIntervalSince(now), t("trend.forecast.runsOut"), Theme.amber)
        case let .atReset(percent): (QuotaFormat.percent(percent), percent, t("trend.forecast.atReset"), Theme.emerald)
        }
        return KPITile(title: t("trend.forecast.title"), value: value, number: number, subtitle: subtitle, tint: tint)
    }

    @ViewBuilder
    private func balanceTiles(_ trend: QuotaTrend, today day: QuotaTrend.Day, currency: String) -> some View {
        let average = trend.dailySpend
        KPITile(title: t("trend.spentToday"), value: Self.money(day.amount, currency), number: day.amount,
                subtitle: day.topUp > 0 ? t("trend.toppedUp", ["amount": Self.money(day.topUp, currency)]) : day.includesOffline ? t("trend.includesOffline") : " ",
                tint: day.topUp > 0 ? Theme.emerald : Theme.amber)
        KPITile(title: t("trend.dailyAverage"), value: Self.money(average, currency), number: average, subtitle: t("trend.lastSevenDays"), tint: Theme.textSecondary)
        let left = average > 0 ? trend.latest / average : nil
        KPITile(title: t("trend.daysLeft"), value: left.map { $0 > 999 ? "999+" : "\(Int($0))" } ?? "—", number: left ?? 0,
                subtitle: left == nil ? t("trend.noSpend") : t("trend.daysLeftDetail"), tint: Theme.cyan)
    }

    @ViewBuilder
    private func notes(_ content: Content, metric: Metric) -> some View {
        let shown = content.bars.compactMap(\.quota)
        let hasOffline = (metric == .quota || metric == .spend) && shown.contains { $0.includesOffline }
        let hasReset = content.trend?.resets.contains { $0 >= content.bars[0].date } == true
        let hasEstimate = content.window.map { data.perPoint[$0.id] != nil } == true
        VStack(alignment: .leading, spacing: 3) {
            if hasOffline || hasReset {
                HStack(spacing: 12) {
                    if hasReset {
                        HStack(spacing: 4) {
                            Rectangle().fill(Theme.ink(0.45)).frame(width: 1, height: 9)
                            Text(t("trend.reset"))
                        }
                    }
                    if hasOffline {
                        HStack(spacing: 4) {
                            Circle().fill(Theme.amber).frame(width: 4.5, height: 4.5)
                            Text(t("trend.includesOffline"))
                        }
                    }
                }
            }
            if metric == .cost, content.total.priceCoverage == .partial {
                Text(t("trend.costPartial", ["tokens": MetricFormat.tokens(content.total.unpricedTokens)])).fixedSize(horizontal: false, vertical: true)
            }
            if hasEstimate { Text(Self.estimateNote(content.window.flatMap { data.pointEstimates[$0.id] }, isShared: !data.shares.isEmpty).text).fixedSize(horizontal: false, vertical: true) }
        }
        .font(.system(size: 9))
        .foregroundStyle(Theme.textMuted)
    }

    /// `estimate` 为 nil 时是按当前周期累计算的（Claude 以外的厂商）。
    static func estimateNote(_ estimate: PointEstimate?, isShared: Bool) -> LocalizedMessage {
        guard let estimate else { return LocalizedMessage(isShared ? "trend.estimateNoteShared" : "trend.estimateNote") }
        return LocalizedMessage(isShared ? "trend.estimateNoteRecentShared" : "trend.estimateNoteRecent", ["points": estimate.usedPoints])
    }

    private var linkHint: some View {
        Button { SettingsWindow.show(.quota, editingQuota: entry.id) } label: {
            Label(t("trend.linkHint"), systemImage: "link").font(.system(size: 9.5, weight: .medium)).foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
        }
        .buttonStyle(.plain)
    }

    private func problem(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill").font(.system(size: 10)).foregroundStyle(Theme.amber)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: 图

    private func domain(_ bars: [Bar]) -> ClosedRange<Date> {
        bars[0].date...state.calendar.date(byAdding: .day, value: 1, to: bars.last!.date)!
    }

    private func levelChart(_ trend: QuotaTrend, content: Content, hovered: Bar?) -> some View {
        let domain = domain(content.bars)
        let points = trend.points.filter { $0.at >= domain.lowerBound }
        // 起点在图外的那一段：补上左边界处的值，曲线才从边上开始。
        let entering = trend.points.last { $0.at < domain.lowerBound }.flatMap { before in
            points.first.flatMap { first in
                first.segment == before.segment ? QuotaTrend.Point(at: domain.lowerBound, value: before.value, segment: before.segment) : nil
            }
        }
        let shown = (entering.map { [$0] } ?? []) + points
        let highest = shown.map(\.value).max() ?? 0
        // 只有一个点的段画不出线，单独画点。
        let lonely = Dictionary(grouping: shown, by: \.segment).values.filter { $0.count == 1 }.map { $0[0] }
        return Chart {
            if let hovered { highlight(hovered) }
            ForEach(shown) { point in
                AreaMark(x: .value(t("usage.chart.time"), point.at), y: .value(idleCaption(content), point.value), series: .value("", point.segment))
                    .foregroundStyle(LinearGradient(colors: [accent.opacity(0.28), accent.opacity(0.03)], startPoint: .top, endPoint: .bottom))
                LineMark(x: .value(t("usage.chart.time"), point.at), y: .value(idleCaption(content), point.value), series: .value("", point.segment))
                    .foregroundStyle(accent)
                    .lineStyle(StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
            }
            ForEach(lonely) { point in
                PointMark(x: .value(t("usage.chart.time"), point.at), y: .value(idleCaption(content), point.value)).symbolSize(12).foregroundStyle(accent)
            }
            ForEach(trend.resets.filter { $0 >= domain.lowerBound }, id: \.self) { reset in
                RuleMark(x: .value(t("trend.reset"), reset)).foregroundStyle(Theme.ink(0.45)).lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 2]))
            }
        }
        .chartXScale(domain: domain)
        .chartYScale(domain: 0...(content.currency == nil ? max(100, highest) : max(highest * 1.1, 0.01)))
        .chartXSelection(value: $hoveredTime)
        .chartXAxis {
            AxisMarks(values: content.bars.map(\.date)) { _ in AxisGridLine().foregroundStyle(Theme.ink(range == .sevenDays ? 0.05 : 0)) }
        }
        .chartYAxis {
            yAxis { value in content.currency.map { Self.axisMoney(value, $0) } ?? "\(Int(value))%" }
        }
        .frame(height: 84)
    }

    private func dailyChart(_ content: Content, metric: Metric, hovered: Bar?) -> some View {
        let color: Color = switch metric {
        case .quota, .spend: accent
        case .tokens: Theme.cyan
        case .cost: Theme.emerald
        }
        func value(_ bar: Bar) -> Double {
            switch metric {
            case .quota, .spend: bar.quota?.amount ?? 0
            case .tokens: Double(bar.usage.tokens)
            case .cost: bar.usage.cost
            }
        }
        let highest = content.bars.map(value).max() ?? 0
        return Chart {
            if let hovered { highlight(hovered) }
            ForEach(content.bars) { bar in
                BarMark(x: .value(t("usage.chart.date"), bar.middle), y: .value(t("trend.metric.\(metric.rawValue)"), value(bar)),
                        width: .fixed(range == .sevenDays ? 22 : 6))
                    .foregroundStyle(color.opacity(hovered == nil || hovered?.date == bar.date ? 0.85 : 0.4))
                    .cornerRadius(range == .sevenDays ? 4 : 2)
                if metric == .quota || metric == .spend, bar.quota?.includesOffline == true {
                    PointMark(x: .value(t("usage.chart.date"), bar.middle), y: .value(t("trend.metric.\(metric.rawValue)"), value(bar)))
                        .symbolSize(16).offset(y: -5).foregroundStyle(Theme.amber)
                }
            }
        }
        .chartXScale(domain: domain(content.bars))
        // 全是 0 时也要有刻度；上面留一点放标记。
        .chartYScale(domain: 0...(highest > 0 ? highest * 1.12 : 1))
        .chartXSelection(value: $hoveredTime)
        .chartXAxis {
            // 30 天每 5 天标一次；今天贴着右边，标签会被裁掉，从昨天往回数。
            AxisMarks(values: content.bars.reversed().enumerated().filter { $0.offset % (range == .sevenDays ? 1 : 5) == (range == .sevenDays ? 0 : 1) }.map(\.element.middle)) { value in
                if let date = value.as(Date.self) {
                    AxisValueLabel(anchor: .top, collisionResolution: .disabled) { axisLabel(dayText(date)) }
                }
            }
        }
        .chartYAxis {
            yAxis { value in
                switch metric {
                case .quota: highest > 3 ? "\(Int(value))%" : String(format: "%g%%", value)
                case .spend: Self.axisMoney(value, content.currency ?? "")
                case .tokens: MetricFormat.axisTokens(value)
                case .cost: MetricFormat.axisUSD(value)
                }
            }
        }
        .frame(height: 84)
        .dataAnimation(value: metric)
    }

    /// 悬停的那天在两张图上一起加底色。
    private func highlight(_ bar: Bar) -> some ChartContent {
        RectangleMark(xStart: .value("", bar.date), xEnd: .value("", state.calendar.date(byAdding: .day, value: 1, to: bar.date)!))
            .foregroundStyle(Theme.ink(0.07))
    }

    /// 刻度文字等宽，两张图的绘图区才能左右对齐。
    private func yAxis(_ text: @escaping (Double) -> String) -> some AxisContent {
        AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { value in
            AxisGridLine(stroke: StrokeStyle(lineWidth: 0.6, dash: [3, 3])).foregroundStyle(Theme.ink(0.07))
            if let number = value.as(Double.self) {
                AxisValueLabel { axisLabel(text(number)).lineLimit(1).minimumScaleFactor(0.7).frame(width: Self.axisWidth, alignment: .trailing) }
            }
        }
    }

    private func axisLabel(_ text: String) -> some View {
        Text(text).font(.system(size: 9, weight: .medium, design: .monospaced)).foregroundStyle(Theme.textMuted)
    }

    // MARK: 格式

    private func dayText(_ date: Date) -> String { DateText.localized(date, .dateTime.month(.twoDigits).day(.twoDigits), state.calendar) }

    /// 每天常常只有零点几，保留一位小数。
    private static func points(_ value: Double) -> String { value > 0 && value < 10 ? String(format: "%.1f%%", value) : QuotaFormat.percent(value) }

    private static func money(_ value: Double, _ currency: String) -> String { MoneyFormat.amount(Decimal(value), currency: currency) }

    /// 刻度位置窄，只写数字和符号。
    private static func axisMoney(_ value: Double, _ currency: String) -> String {
        let symbol = ["CNY": "¥", "USD": "$"][currency] ?? ""
        return symbol + (value >= 1000 ? String(format: "%gK", value / 1000) : String(format: "%g", value))
    }
}
