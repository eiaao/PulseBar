import SwiftUI

/// 详情页“用量”：这个订阅的模型在关联的工具里一共用了多少，按范围合计。每天的在下面的“每日变化”里。
struct LinkedUsageCard: View {
    @Bindable var state: AppState
    let entry: QuotaStore.Entry
    let data: QuotaTrendData
    let now: Date
    @State private var showsAllModels = false
    private static let modelRows = 6

    /// 订阅可以关联用量来源，但还没有关联。余额类的本来就不一定有本机用量，不提示。
    private var canLink: Bool {
        entry.kind == .subscription && entry.merged?.isRemote != true && UsageLink.isSupported(entry.source.providerID) && state.linkedUsageSources(entry).isEmpty
    }

    var body: some View {
        if let linked = data.linked, let since = linked.since {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    title
                    Spacer(minLength: 4)
                    GeekSegmentedBar(items: LinkedUsage.Range.allCases, selection: $state.detailRange, title: \.title).frame(width: 224)
                }
                // 刚过零点或刚换时区时，手上还是按旧零点合计的，等重新算好再显示。
                if data.context == DayContext(now: now, calendar: state.calendar) {
                    amounts(linked.periods[state.detailRange]!, since: since)
                } else {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity, minHeight: 84)
                }
            }
            .instrumentCard(padding: 12, cornerRadius: 12)
        } else if canLink || !data.waitingFor.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                title
                // 一条都没有，但还有电脑的没收到：不写 0，只说明原因。
                if canLink { linkHint } else { waitingNote.modifier(Footnote()) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .instrumentCard(padding: 12, cornerRadius: 12)
        }
    }

    private var title: some View {
        HStack(spacing: 6) {
            Image(systemName: "sum").font(.system(size: 10, weight: .semibold)).foregroundStyle(accent)
            Text(t("popover.tab.usage")).font(.system(size: 11.5, weight: .bold)).foregroundStyle(Theme.textPrimary).lineLimit(1)
        }
    }

    private var accent: Color { ProviderBrands.brand(for: entry.descriptor.brandID).accent }

    @ViewBuilder
    private func amounts(_ period: LinkedUsage.Period, since: Date) -> some View {
        let totals = period.totals
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top, spacing: 12) {
                headline(t("usage.totalTokens"), MetricFormat.tokens(totals.tokens), value: Double(totals.tokens), tint: Theme.cyan)
                headline(t("usage.estimatedValue"), MetricFormat.cost(totals), value: totals.cost, tint: Theme.emerald)
            }
            Text(totals.unpricedTokens > 0 ? t("usage.priceNoteUnpriced", ["tokens": MetricFormat.tokens(totals.unpricedTokens)]) : t("usage.priceNote"))
                .modifier(Footnote())
        }
        HStack(spacing: 6) {
            MiniMetricTile(label: t("usage.input"), tokens: totals.input, sub: "", accent: Theme.cyan)
            MiniMetricTile(label: t("usage.output"), tokens: totals.output, sub: "", accent: Theme.emerald)
            MiniMetricTile(label: t("usage.cacheRead"), tokens: totals.cacheRead, sub: "", accent: Theme.indigo)
            MiniMetricTile(label: t("usage.cacheWrite"), tokens: totals.cacheWrite, sub: "", accent: Theme.amber)
        }
        if totals.tokens > 0 { UsageEfficiency(totals: totals) }
        if !period.models.isEmpty { models(period.models) }
        VStack(alignment: .leading, spacing: 3) {
            if !period.sources.isEmpty { Text(t("usage.linked.from", ["sources": period.sources.joined(separator: t("common.listSeparator"))])) }
            if period.assigned > 0 { Text(t("usage.linked.assigned", ["tokens": MetricFormat.tokens(period.assigned)])) }
            if period.otherChannels > 0 { Text(t("usage.linked.otherChannels", ["tokens": MetricFormat.tokens(period.otherChannels)])) }
            if period.unknownChannel > 0 { Text(t("usage.linked.unknownChannel", ["tokens": MetricFormat.tokens(period.unknownChannel)])) }
            if state.detailRange == .all { Text(t("usage.linked.since", ["date": DateText.localized(since, .dateTime.year().month(.abbreviated).day(), state.calendar)])) }
            if !data.waitingFor.isEmpty { waitingNote }
        }
        .modifier(Footnote())
    }

    private var waitingNote: some View {
        Text(t("quota.waitingFor", ["devices": data.waitingFor.joined(separator: t("common.listSeparator"))])).foregroundStyle(Theme.amber)
    }

    private func headline(_ title: String, _ text: String, value: Double, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Circle().fill(tint).frame(width: 5.5, height: 5.5)
                Text(title).font(.system(size: 9, weight: .bold, design: .monospaced)).tracking(0.8).foregroundStyle(Theme.textSecondary)
                    .lineLimit(1).minimumScaleFactor(0.7)
            }
            RollingText(text, value: value).font(.system(size: 22, weight: .heavy, design: .monospaced)).monospacedDigit().foregroundStyle(Theme.textPrimary)
                .lineLimit(1).minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func models(_ models: [LinkedUsage.Model]) -> some View {
        let maxCost = max(models[0].totals.cost, 0.0001)
        return VStack(spacing: 4) {
            ForEach(showsAllModels ? models : Array(models.prefix(Self.modelRows))) { model in
                RankRow(title: model.title, totals: model.totals, ratio: model.totals.cost / maxCost, accent: accent) { EmptyView() }
                    .hoverTip(UsageEfficiency.tip(model.totals))
            }
            if models.count > Self.modelRows {
                Button { showsAllModels.toggle() } label: {
                    Text(showsAllModels ? t("usage.projects.showLess") : t("usage.projects.showAll", ["count": models.count]))
                        .font(.system(size: 10, weight: .medium)).foregroundStyle(Theme.textSecondary)
                        .frame(maxWidth: .infinity).padding(.top, 4).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var linkHint: some View {
        Button { SettingsWindow.show(.editSubscription(entry.id)) } label: {
            Label(t("trend.linkHint"), systemImage: "link").font(.system(size: 9.5, weight: .medium)).foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
        }
        .buttonStyle(.plain)
    }

    private struct Footnote: ViewModifier {
        func body(content: Content) -> some View {
            content.font(.system(size: 9)).foregroundStyle(Theme.textMuted).fixedSize(horizontal: false, vertical: true)
        }
    }
}
