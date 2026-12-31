import Charts
import SwiftUI
import UniformTypeIdentifiers

struct UsageTabView: View {
    @Bindable var state: AppState
    @State private var hoveredDay: UsageDay?
    @State private var collapsed: Set<String> = []
    @State private var showsAllProjects = false
    private static let projectRows = 6

    /// 看全部电脑，还是其中一台。
    private var devicePicker: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                chip(t("usage.allDevices"), symbol: "square.stack.3d.up", scope: .all)
                chip(state.sync.deviceName, symbol: DeviceIcon.symbol("macos"), scope: .device(state.sync.me))
                ForEach(state.sync.devices) { chip($0.title, symbol: DeviceIcon.symbol($0.os), scope: .device($0.id)) }
            }
        }
    }

    private func chip(_ title: String, symbol: String, scope: UsageMerge.Scope) -> some View {
        let selected = state.usageScope == scope
        return Button { state.usageScope = scope } label: {
            Label(title, systemImage: symbol).font(.system(size: 10, weight: selected ? .semibold : .regular)).lineLimit(1)
                .foregroundStyle(selected ? Theme.textPrimary : Theme.textSecondary)
                .padding(.horizontal, 9).padding(.vertical, 4)
                .background(Capsule().fill(selected ? Theme.cyan.opacity(0.18) : Theme.ink(0.05)))
        }
        .buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }

    var body: some View {
        let count = state.selectedRange.dayCount
        let days = state.usage.daily(last: count)
        let totals = state.usage.totals(last: count)
        let activeDays = days.filter { $0.totals.tokens > 0 }.count
        let models = state.usage.models(last: count)
        let heatmap = state.usage.weeks(calendar: state.calendar)

        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 10) {
                // 顶部：标题和时间范围
                HStack {
                    Text(t("usage.title"))
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .tracking(1.0)
                        .foregroundStyle(Theme.textMuted)

                    if let scan = state.usageScan, scan.total > 20 {
                        Text(t("usage.scanning", ["done": scan.done, "total": scan.total]))
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(Theme.amber)
                    }

                    Spacer()

                    GeekSegmentedBar(
                        items: UsageRange.allCases,
                        selection: $state.selectedRange,
                        title: \.title
                    )
                    .frame(width: 168)

                    Button { Task { await export() } } label: {
                        Image(systemName: "square.and.arrow.up").font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.textSecondary)
                            .frame(width: 26, height: 26)
                            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Theme.ink(0.05)))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(totals.tokens == 0)
                    .hoverTip(t("usage.export.title"), isLabel: true)
                }

                if state.sync.isOn, !state.sync.devices.isEmpty { devicePicker }

                let projects = state.usage.projects(last: count)
                if let selected = state.usageProject { filterBar(projects.first { $0.project == selected } ?? UsageProjectRow(project: selected, name: selected.path.map { ($0 as NSString).lastPathComponent }, totals: UsageTotals())) }

                // 关键数字
                HStack(spacing: 8) {
                    // 左：折算费用
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(Theme.emerald)
                                .frame(width: 5.5, height: 5.5)
                            Text(t("usage.estimatedValue"))
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                .tracking(0.8)
                                .foregroundStyle(Theme.textSecondary)
                        }

                        RollingText(MetricFormat.cost(totals), value: totals.cost)
                            .font(.system(size: 25, weight: .heavy, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)

                        let avg = totals.cost / Double(count)
                        HStack(spacing: 6) {
                            RollingText(state.selectedRange == .today ? t("usage.todayEstimate") : t("usage.dailyAverage", ["amount": MetricFormat.usd(avg)]), value: avg)
                                .foregroundStyle(Theme.emerald)
                            if state.selectedRange != .today {
                                Text(t("usage.activeDays", ["active": activeDays, "total": count]))
                                    .foregroundStyle(Theme.textMuted)
                            }
                        }
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)

                        Text(totals.unpricedTokens > 0
                            ? t("usage.priceNoteUnpriced", ["tokens": MetricFormat.tokens(totals.unpricedTokens)])
                            : t("usage.priceNote"))
                            .font(.system(size: 9))
                            .foregroundStyle(Theme.textMuted)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .instrumentCard(accentGlow: Theme.emerald, padding: 11, cornerRadius: 12)

                    // 右：token 数
                    VStack(spacing: 8) {
                        MiniMetricTile(
                            label: t("usage.totalTokens"),
                            tokens: totals.tokens,
                            sub: t("usage.totalTokensDetail"),
                            accent: Theme.cyan
                        )
                        MiniMetricTile(
                            label: t("usage.netTokens"),
                            tokens: totals.input + totals.output,
                            sub: t("usage.netTokensDetail"),
                            accent: Theme.amber
                        )
                    }
                    .frame(width: 154)
                }

                // 趋势图
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        HStack(spacing: 5) {
                            Image(systemName: state.selectedRange == .today ? "cpu" : "chart.bar.fill")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(Theme.cyan)
                            Text(t("usage.chart.title.\(state.selectedRange.rawValue)"))
                                .font(.system(size: 11.5, weight: .bold))
                                .foregroundStyle(Theme.textPrimary)
                        }
                        Spacer()
                        if let peak = days.map(\.totals.cost).max(), peak > 0, state.selectedRange != .today {
                            RollingText(t("usage.chart.peak", ["amount": MetricFormat.usd(peak)]), value: peak)
                                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(Theme.textMuted)
                        }
                    }

                    if state.selectedRange == .today {
                        todayModelChart(models: models)
                    } else {
                        dailyTrendChart(days: days)
                    }
                }
                .instrumentCard(padding: 12, cornerRadius: 12)

                if let rates = state.usage.rates { UsageRateCard(rates: rates) }

                // Token 构成
                HStack(spacing: 6) {
                    MiniMetricTile(label: t("usage.input"), tokens: totals.input, sub: "", accent: Theme.cyan)
                    MiniMetricTile(label: t("usage.output"), tokens: totals.output, sub: "", accent: Theme.emerald)
                    MiniMetricTile(label: t("usage.cacheRead"), tokens: totals.cacheRead, sub: "", accent: Theme.indigo)
                    MiniMetricTile(label: t("usage.cacheWrite"), tokens: totals.cacheWrite, sub: "", accent: Theme.amber)
                }
                if totals.tokens > 0 { UsageEfficiency(totals: totals) }

                // 一列一周的活跃热力图
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        HStack(spacing: 5) {
                            Image(systemName: "square.grid.3x3.fill")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(Theme.emerald)
                            Text(t("usage.heatmap.title", ["count": UsageSummary.weekCount]))
                                .font(.system(size: 11.5, weight: .bold))
                                .foregroundStyle(Theme.textPrimary)
                        }

                        Spacer()

                        if let hoveredDay {
                            Text("\(DateText.localized(hoveredDay.date, .dateTime.month(.twoDigits).day(.twoDigits), state.calendar)) · \(MetricFormat.cost(hoveredDay.totals)) · \(MetricFormat.tokens(hoveredDay.totals.tokens))")
                                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                .foregroundStyle(Theme.emerald)
                        } else {
                            HStack(spacing: 3) {
                                Text(t("usage.heatmap.less"))
                                ForEach(0..<5, id: \.self) { lv in
                                    RoundedRectangle(cornerRadius: 2)
                                        .fill(heatmapCellColor(level: lv))
                                        .frame(width: 7, height: 7)
                                }
                                Text(t("usage.heatmap.more"))
                            }
                            .font(.system(size: 8, weight: .bold, design: .monospaced))
                            .foregroundStyle(Theme.textMuted)
                        }
                    }

                    ActivityHeatmapGrid(weeks: heatmap, hoveredDay: $hoveredDay)
                }
                .instrumentCard(padding: 12, cornerRadius: 12)

                // 先分来源再分模型
                if !models.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(t("usage.breakdown.title"))
                                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                .tracking(0.8)
                                .foregroundStyle(Theme.textMuted)
                            Spacer()
                            Text(t("usage.breakdown.columns"))
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                .foregroundStyle(Theme.textMuted)
                        }

                        let maxCost = max(models.first?.totals.cost ?? 1, 0.0001)
                        ForEach(state.usage.groups(last: count)) { group in
                            VStack(spacing: 4) {
                                sourceHeader(group)
                                if !collapsed.contains(group.id) {
                                    ForEach(group.models) { row in
                                        ModelRankRow(row: row, maxCost: maxCost, showsSource: false)
                                            .padding(.leading, 26)
                                    }
                                }
                            }
                        }
                    }
                    .instrumentCard(padding: 12, cornerRadius: 12)
                }

                if !projects.isEmpty { projectCard(projects) }

                Button { SettingsWindow.show(.pane(.localUsage)) } label: {
                    Label(t("usage.manageLocal"), systemImage: "slider.horizontal.3")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Theme.textMuted)
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity)
                .padding(.top, 2)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
        }
        .environment(\.calendar, state.calendar)
    }

    /// 先算好再问存到哪里：保存窗口一出来，弹窗就会关掉。
    private func export() async {
        do {
            let file = try await state.usageCSV()
            let panel = NSSavePanel()
            panel.nameFieldStringValue = file.name
            panel.allowedContentTypes = [.commaSeparatedText]
            NSApp.activate()
            guard panel.runModal() == .OK, let url = panel.url else { return }
            try file.data.write(to: url, options: .atomic)
        } catch {
            let alert = NSAlert()
            alert.messageText = t("usage.export.failed")
            alert.informativeText = LocalizedMessage(error).text
            NSApp.activate()
            alert.runModal()
        }
    }

    /// 正只看一个项目：上面的数字都是它的，在最上面写明，点一下回到全部。
    private func filterBar(_ row: UsageProjectRow) -> some View {
        Button { state.usageProject = nil } label: {
            HStack(spacing: 6) {
                Image(systemName: "line.3.horizontal.decrease.circle.fill").font(.system(size: 11)).foregroundStyle(Theme.cyan)
                Text(t("usage.projects.only", ["project": row.title])).font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.textPrimary)
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                Text(t("usage.projects.clear")).font(.system(size: 10, weight: .medium)).foregroundStyle(Theme.cyan).fixedSize()
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.cyan.opacity(0.12)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverTip(row.tip)
    }

    /// 点一行只看这个项目，再点一次回到全部。
    private func projectCard(_ rows: [UsageProjectRow]) -> some View {
        let most = Double(max(rows[0].totals.tokens, 1))
        // 选中的那行即使排在后面也要看得见。
        let shown = showsAllProjects ? rows : rows.enumerated().filter { $0.offset < Self.projectRows || $0.element.project == state.usageProject }.map(\.element)
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(t("usage.projects.title"))
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .tracking(0.8)
                    .foregroundStyle(Theme.textMuted)
                Spacer()
                Text(t("usage.breakdown.columns"))
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(Theme.textMuted)
            }
            .padding(.bottom, 4)
            ForEach(shown) { row in
                let isSelected = state.usageProject == row.project
                Button { state.usageProject = isSelected ? nil : row.project } label: {
                    RankRow(title: row.title, totals: row.totals, ratio: Double(row.totals.tokens) / most, accent: Theme.cyan, isDimmed: state.usageProject != nil && !isSelected) {
                        Image(systemName: row.project.symbol).font(.system(size: 10)).foregroundStyle(isSelected ? Theme.cyan : Theme.textMuted).frame(width: 16)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .hoverTip(row.tip)
            }
            // 别的电脑的用量在总计里，但不知道是哪个项目。
            if rows.contains(where: { $0.project == .remote }) {
                Text(t("usage.project.remoteHint")).font(.system(size: 9)).foregroundStyle(Theme.textMuted).fixedSize(horizontal: false, vertical: true).padding(.top, 4)
            }
            if rows.count > Self.projectRows {
                Button { showsAllProjects.toggle() } label: {
                    Text(showsAllProjects ? t("usage.projects.showLess") : t("usage.projects.showAll", ["count": rows.count]))
                        .font(.system(size: 10, weight: .medium)).foregroundStyle(Theme.textSecondary)
                        .frame(maxWidth: .infinity).padding(.top, 4).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .instrumentCard(padding: 12, cornerRadius: 12)
    }

    private func sourceHeader(_ group: UsageSourceGroup) -> some View {
        Button {
            if collapsed.remove(group.id) == nil { collapsed.insert(group.id) }
        } label: {
            HStack(spacing: 8) {
                ProviderLogoBadge(providerID: group.source.brandID, size: 18)
                Text(group.source.name)
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(Theme.textMuted)
                    .rotationEffect(.degrees(collapsed.contains(group.id) ? 0 : 90))
                Spacer()
                UsageAmounts(totals: group.totals)
            }
            .padding(.trailing, 8)
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func dailyTrendChart(days: [UsageDay]) -> some View {
        let hasAny = days.contains { $0.totals.tokens > 0 }
        if !hasAny {
            Text(t("usage.chart.empty"))
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(Theme.textMuted)
                .frame(maxWidth: .infinity, minHeight: 96)
        } else {
            Chart(days) { day in
                BarMark(
                    x: .value(t("usage.chart.date"), day.date, unit: .day, calendar: state.calendar),
                    y: .value(t("usage.chart.cost"), day.totals.cost),
                    width: state.selectedRange == .sevenDays ? .fixed(22) : .fixed(7)
                )
                .foregroundStyle(
                    LinearGradient(
                        colors: [Theme.cyan, Theme.indigo],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .cornerRadius(state.selectedRange == .sevenDays ? 4 : 2)
            }
            .chartXAxis {
                // 刻度自己定，放在当天正中：自动的按系统时区的零点取，和柱子对不上。30 天每 5 天标一次，从昨天往回数，今天贴着右边会被裁掉。
                let isWeek = state.selectedRange == .sevenDays
                AxisMarks(values: days.reversed().enumerated().filter { isWeek || $0.offset % 5 == 1 }.map { $0.element.date.addingTimeInterval(12 * 3600) }) { value in
                    if let date = value.as(Date.self) {
                        AxisValueLabel(anchor: .top, collisionResolution: .disabled) {
                            Text(DateText.localized(date, .dateTime.month(.twoDigits).day(.twoDigits), state.calendar))
                                .font(.system(size: 9, weight: .medium, design: .monospaced))
                                .foregroundStyle(Theme.textMuted)
                        }
                    }
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { value in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.6, dash: [3, 3]))
                        .foregroundStyle(Theme.ink(0.07))
                    if let d = value.as(Double.self) {
                        AxisValueLabel {
                            Text(MetricFormat.axisUSD(d))
                                .font(.system(size: 9, weight: .medium, design: .monospaced))
                                .foregroundStyle(Theme.textMuted)
                        }
                    }
                }
            }
            .frame(height: 92)
            .dataAnimation(value: days)
        }
    }

    @ViewBuilder
    private func todayModelChart(models: [UsageModelRow]) -> some View {
        if models.isEmpty {
            Text(t("usage.chart.emptyToday"))
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(Theme.textMuted)
                .frame(maxWidth: .infinity, minHeight: 68)
        } else {
            let top = Array(models.prefix(4))
            let maxCost = max(top.map(\.totals.cost).max() ?? 1, 0.0001)
            VStack(spacing: 7) {
                ForEach(top) { item in
                    ModelRankRow(row: item, maxCost: maxCost, showsSource: true)
                }
            }
        }
    }
}

struct MiniMetricTile: View {
    let label: String
    let text: String
    let value: Double
    let sub: String
    let accent: Color

    init(label: String, tokens: Int, sub: String, accent: Color) {
        self.init(label: label, text: MetricFormat.tokens(tokens), value: Double(tokens), sub: sub, accent: accent)
    }

    init(label: String, text: String, value: Double, sub: String, accent: Color) {
        (self.label, self.text, self.value, self.sub, self.accent) = (label, text, value, sub, accent)
    }

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                    .tracking(0.6)
                    .foregroundStyle(Theme.textMuted)
                    .lineLimit(1)
                    .minimumScaleFactor(0.65)
                    .frame(height: 10.5) // 标签缩小时，和旁边几格仍然一样高
                RollingText(text, value: value)
                    .font(.system(size: 14.5, weight: .heavy, design: .monospaced))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .foregroundStyle(Theme.textPrimary)
            }
            Spacer()
            Text(sub)
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(accent.opacity(0.9))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7.5)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Theme.cardFill)
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Theme.cardBorderGradient, lineWidth: 1)
                )
        )
    }
}

private struct UsageAmounts: View {
    let totals: UsageTotals

    var body: some View {
        HStack(spacing: 8) {
            RollingText(MetricFormat.tokens(totals.tokens), value: totals.tokens)
                .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(Theme.textSecondary)

            RollingText(MetricFormat.cost(totals), value: totals.cost)
                .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(Theme.textPrimary)
                .frame(minWidth: 52, alignment: .trailing)
        }
        .lineLimit(1)
        .fixedSize()
    }
}

private struct ModelRankRow: View {
    let row: UsageModelRow
    let maxCost: Double
    /// 不在来源分组里时，显示图标，并给自定义来源的模型带上来源名称。
    let showsSource: Bool

    var body: some View {
        RankRow(
            title: showsSource && !row.source.isBuiltIn ? "\(row.title) · \(row.source.name)" : row.title,
            totals: row.totals, ratio: row.totals.cost / maxCost, accent: ProviderBrands.brand(for: row.source.brandID).accent
        ) {
            if showsSource { ProviderLogoBadge(providerID: row.source.brandID, size: 18) }
        }
        .hoverTip(UsageEfficiency.tip(row.totals))
    }
}

/// 名字、token 和费用，底色的长短表示占多少。
struct RankRow<Icon: View>: View {
    let title: String
    let totals: UsageTotals
    let ratio: Double
    let accent: Color
    var isDimmed = false
    @ViewBuilder let icon: Icon

    var body: some View {
        let ratio = min(1.0, max(0.02, ratio))
        HStack(spacing: 8) {
            icon

            Text(title)
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer()

            UsageAmounts(totals: totals)
        }
        .opacity(isDimmed ? 0.45 : 1)
        .padding(.horizontal, 8)
        .padding(.vertical, 5.5)
        .background(
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Theme.ink(0.025))
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(accent.opacity(isDimmed ? 0.05 : 0.13))
                        .frame(width: geo.size.width * CGFloat(ratio))
                        .dataAnimation(value: ratio)
                }
            }
        )
    }
}

private extension UsageProject {
    var symbol: String {
        switch self {
        case .path: "folder"
        case .unknown: "questionmark.folder"
        case .remote: "laptopcomputer"
        }
    }
}

private func heatmapCellColor(level: Int) -> Color {
    switch level {
    case 0: return Theme.ink(0.055)
    case 1: return Theme.emerald.opacity(0.26)
    case 2: return Theme.emerald.opacity(0.48)
    case 3: return Theme.emerald.opacity(0.72)
    default: return Theme.emerald.opacity(0.96)
    }
}

private struct ActivityHeatmapGrid: View {
    let weeks: [[UsageDay?]]
    @Binding var hoveredDay: UsageDay?
    @Environment(\.calendar) private var calendar

    private static let cell: CGFloat = 16
    private static let gap: CGFloat = 3

    var body: some View {
        let maxTokens = max(weeks.joined().compactMap { $0?.totals.tokens }.max() ?? 0, 1)
        HStack(alignment: .bottom, spacing: 5) {
            VStack(spacing: Self.gap) {
                ForEach(0..<7, id: \.self) { row in
                    // 隔行标，免得太密。
                    label(row % 2 == 0 ? weekdayName(row) : "").frame(width: 11, height: Self.cell)
                }
            }
            HStack(alignment: .bottom, spacing: Self.gap) {
                ForEach(Array(weeks.enumerated()), id: \.offset) { index, week in
                    VStack(spacing: Self.gap) {
                        label(monthName(index)).fixedSize().frame(width: Self.cell, height: 11, alignment: .leading)
                        ForEach(0..<7, id: \.self) { row in
                            if let day = week[row] {
                                square(day, level: intensityLevel(Double(day.totals.tokens) / Double(maxTokens)))
                            } else {
                                Color.clear.frame(width: Self.cell, height: Self.cell)
                            }
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func label(_ text: String) -> some View {
        Text(text).font(.system(size: 8.5, weight: .medium)).foregroundStyle(Theme.textMuted)
    }

    private func weekdayName(_ row: Int) -> String {
        weeks.first?[row].map { DateText.localized($0.date, .dateTime.weekday(.narrow), calendar) } ?? ""
    }

    /// 换月的那一列标月份；第一列剩不到两周就换月时不标，免得和下一个挤在一起。
    private func monthName(_ index: Int) -> String {
        func month(_ index: Int) -> Int? {
            weeks.indices.contains(index) ? weeks[index][0].map { calendar.component(.month, from: $0.date) } : nil
        }
        guard let first = weeks[index][0], index == 0 ? month(1) == month(0) : month(index - 1) != month(index) else { return "" }
        return DateText.localized(first.date, .dateTime.month(.abbreviated), calendar)
    }

    private func square(_ day: UsageDay, level: Int) -> some View {
        let isHovered = hoveredDay?.id == day.id
        return RoundedRectangle(cornerRadius: 3.5, style: .continuous)
            .fill(heatmapCellColor(level: level))
            .dataAnimation(value: level)
            .overlay(
                RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                    .strokeBorder(isHovered ? Theme.ink() : Theme.ink(level > 0 ? 0.14 : 0.04), lineWidth: isHovered ? 1.2 : 0.6)
            )
            .frame(width: Self.cell, height: Self.cell)
            .onHover { inside in
                if inside {
                    hoveredDay = day
                } else if hoveredDay?.id == day.id {
                    hoveredDay = nil
                }
            }
    }

    private func intensityLevel(_ ratio: Double) -> Int {
        if ratio <= 0 { return 0 }
        if ratio < 0.25 { return 1 }
        if ratio < 0.50 { return 2 }
        if ratio < 0.75 { return 3 }
        return 4
    }
}
