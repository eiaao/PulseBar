import SwiftUI

/// 额度页：一屏总览（磁贴），点磁贴进详情。数据只来自用户在“配置 → 订阅”里添加的来源。
struct QuotasTabView: View {
    @Bindable var state: AppState
    @State private var selectedID: UUID?

    init(state: AppState, selectedID: UUID? = nil) {
        self.state = state
        _selectedID = State(initialValue: selectedID)
    }

    private var store: QuotaStore { state.quotaStore }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            ZStack {
                if state.entries.isEmpty {
                    emptyState
                } else if let id = selectedID, let entry = state.entries.first(where: { $0.id == id }) {
                    QuotaDetailView(state: state, entry: entry, now: context.date,
                                    siblings: navigationOrder.map(\.id),
                                    select: { next in withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { selectedID = next } })
                        .transition(.asymmetric(insertion: .scale(scale: 0.92).combined(with: .opacity),
                                                removal: .opacity))
                } else {
                    overview(now: context.date)
                        .transition(.opacity)
                }
            }
        }
        .environment(\.calendar, state.calendar)
    }

    /// 详情页左右切换的顺序 = 总览上的顺序。
    private var navigationOrder: [QuotaStore.Entry] { state.subscriptionEntries + state.moneyEntries }

    // MARK: 总览

    private func overview(now: Date) -> some View {
        let entries = state.entries, subs = state.subscriptionEntries
        let columnCount = 2
        let rows = stride(from: 0, to: subs.count, by: columnCount).map { Array(subs[$0..<min($0 + columnCount, subs.count)]) }
        return ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 9) {
                summaryStrip(subs, now: now)
                // 固定 2 列 Grid（而不是 LazyVGrid）：保证同一行的磁贴等高，且 7+ 个来源时也不折叠隐藏 5h/周双数值。
                Grid(horizontalSpacing: 8, verticalSpacing: 8) {
                    ForEach(rows, id: \.first!.id) { row in
                        GridRow {
                            ForEach(row) { entry in
                                Button { open(entry.id) } label: { QuotaTile(entry: entry, now: now, showsOrigin: entry.needsOrigin(among: entries)) }
                                    .buttonStyle(TilePressStyle())
                            }
                            ForEach(row.count..<columnCount, id: \.self) { _ in Color.clear.gridCellUnsizedAxes(.vertical) }
                        }
                    }
                }
                ForEach(state.moneyEntries) { entry in
                    Button { open(entry.id) } label: { BalanceRow(entry: entry, now: now, showsOrigin: entry.needsOrigin(among: entries)) }
                        .buttonStyle(TilePressStyle())
                }
                Button { SettingsWindow.show(.pane(.subscriptions)) } label: {
                    Label(t("quota.manageSubscriptions"), systemImage: "slider.horizontal.3")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Theme.textMuted)
                }
                .buttonStyle(.plain)
                .padding(.top, 2)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
        }
    }

    private func open(_ id: UUID) {
        withAnimation(.spring(response: 0.38, dampingFraction: 0.84)) { selectedID = id }
    }

    /// 顶部一行：最先见底的那个窗口，以及出错的来源数。
    private func summaryStrip(_ subs: [QuotaStore.Entry], now: Date) -> some View {
        let first = subs.filter { $0.tightestRemaining != nil }.min { $0.tightestRemaining! < $1.tightestRemaining! }
        let errors = state.entries.filter { $0.state.error != nil }.count
        return HStack(spacing: 7) {
            if let first, let window = first.state.snapshot?.tightestWindow {
                let status = QuotaStatus(remaining: window.remainingPercent)
                Image(systemName: status.symbol).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(status.color)
                Text(t("quota.tightest")).font(.system(size: 10.5)).foregroundStyle(Theme.textSecondary).fixedSize()
                Text(t("quota.tightestWindow", ["source": first.title, "window": window.label.short])).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(Theme.textPrimary).lineLimit(1).minimumScaleFactor(0.8)
                RollingText(QuotaFormat.percent(window.remainingPercent), value: window.remainingPercent).font(.system(size: 10.5, weight: .bold, design: .monospaced)).foregroundStyle(Theme.textPrimary)
            } else {
                Image(systemName: "hourglass").font(.system(size: 10.5)).foregroundStyle(Theme.textMuted)
                Text(store.isAnyFetching ? t("quota.fetching") : t("quota.noData")).font(.system(size: 10.5)).foregroundStyle(Theme.textSecondary)
            }
            Spacer(minLength: 4)
            if errors > 0 {
                Button { SettingsWindow.show(.pane(.subscriptions)) } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "exclamationmark.circle.fill")
                        Text(t("common.needsAttention", ["count": errors]))
                    }
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.amber)
                    .fixedSize()
                }
                .buttonStyle(.plain)
            }
            // 一共同步了几台电脑。
            if !state.sync.devices.isEmpty {
                let count = state.sync.devices.count + 1
                HStack(spacing: 3) {
                    Image(systemName: DeviceIcon.several).font(.system(size: 9))
                    Text("\(count)").font(.system(size: 10, weight: .medium)).monospacedDigit()
                }
                .foregroundStyle(Theme.textMuted)
                .fixedSize()
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(t("quota.devices", ["count": count]))
                .hoverTip(([state.sync.deviceName] + state.sync.devices.map(\.title)).joined(separator: " · "))
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Theme.ink(0.03))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 0.75)))
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            ZStack {
                ForEach(0..<3) { i in
                    Circle().strokeBorder(Theme.cyan.opacity(0.18 - Double(i) * 0.05), lineWidth: 1)
                        .frame(width: 56 + CGFloat(i) * 22, height: 56 + CGFloat(i) * 22)
                }
                Image(systemName: "gauge.with.dots.needle.33percent").font(.system(size: 22, weight: .medium)).foregroundStyle(Theme.cyan)
            }
            .frame(height: 110)
            Text(t("quotaSources.page.empty")).font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.textPrimary)
            Text(t("quota.empty.detail"))
                .font(.system(size: 11)).foregroundStyle(Theme.textSecondary).multilineTextAlignment(.center).lineSpacing(3)
            Button { SettingsWindow.show(.addSubscription) } label: {
                Label(t("quotaSources.add"), systemImage: "plus.circle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .padding(.horizontal, 14).padding(.vertical, 7)
                    .background(Capsule().fill(Theme.cyan.opacity(0.18)))
                    .overlay(Capsule().strokeBorder(Theme.cyan.opacity(0.5), lineWidth: 0.75))
                    .foregroundStyle(Theme.textPrimary)
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(20)
    }
}

private struct TilePressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.spring(response: 0.2, dampingFraction: 0.7), value: configuration.isPressed)
            .contentShape(Rectangle())
    }
}

/// 余额类来源（DeepSeek、Kimi 开放平台、OpenRouter，MiMo 的按量付费）和花费类来源（OpenAI API、Claude API）：一行，不画环。
struct BalanceRow: View {
    let entry: QuotaStore.Entry
    let now: Date
    let showsOrigin: Bool

    private var subtitle: String {
        let error = entry.state.error?.text
        // 花费不能让人看成余额；查询失败时金额是上次的，也要写明是哪个月。
        if entry.kind == .spending {
            return [entry.state.snapshot?.balances.first?.label.text, error ?? t("provider.spending.utcMonth")].compactMap(\.self).joined(separator: " · ")
        }
        return error ?? entry.state.snapshot?.balances.first?.detail?.text ?? t("quota.payAsYouGoBalance")
    }

    var body: some View {
        HStack(spacing: 9) {
            ProviderLogoBadge(providerID: entry.descriptor.brandID, size: 24)
            VStack(alignment: .leading, spacing: 1) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(entry.title).font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.textPrimary).lineLimit(1)
                    if showsOrigin, let merged = entry.merged { OriginLabel(merged: merged).layoutPriority(1) } // 昵称太长时截昵称
                }
                Text(subtitle)
                    .font(.system(size: 9.5)).foregroundStyle(entry.state.error == nil ? Theme.textMuted : Theme.amber).lineLimit(1)
            }
            Spacer()
            if entry.state.isFetching { ProgressView().controlSize(.mini) }
            if let balance = entry.state.snapshot?.balances.first {
                VStack(alignment: .trailing, spacing: 0) {
                    RollingText(balance: balance.value.text).font(.system(size: 16, weight: .bold, design: .rounded)).foregroundStyle(Theme.textPrimary)
                        .staleDimmed(entry.staleAt != nil)
                    if let staleAt = entry.staleAt { StaleAge(at: staleAt, now: now) }
                }
                .fixedSize()
            }
        }
        .instrumentCard(padding: 10, cornerRadius: 12)
    }
}

// MARK: - 详情

private struct QuotaDetailView: View {
    let state: AppState
    let entry: QuotaStore.Entry
    let now: Date
    let siblings: [UUID]
    let select: (UUID?) -> Void

    private var store: QuotaStore { state.quotaStore }
    private var trend: QuotaTrendData? { state.trends[entry.id] }

    /// 这些变了就重算每日变化。
    private struct TrendKey: Hashable {
        let id: UUID
        let quota, usage: Int
        let sources: Set<SyncMember>
        let members: [SyncMember]
        let context: DayContext
    }

    private var trendKey: TrendKey {
        TrendKey(id: entry.id, quota: store.historyRevision, usage: state.usageRevision, sources: state.linkedUsageSources(entry), members: entry.merged?.members ?? [],
                 context: DayContext(now: now, calendar: state.calendar))
    }

    private var index: Int? { siblings.firstIndex(of: entry.id) }

    var body: some View {
        let snapshot = entry.state.snapshot
        let history = state.historyOverview(for: entry, now: now)
        VStack(spacing: 0) {
            header
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 12) {
                    if let error = entry.state.error { errorCard(error) }
                    if let merged = entry.merged {
                        if let problem = merged.localProblem {
                            note(t("quota.localProblem", ["reason": problem, "device": merged.resultDevice?.title ?? ""]), symbol: "exclamationmark.triangle.fill", tint: Theme.amber)
                        }
                        if !merged.expired.isEmpty { note(t("quota.expired", ["device": merged.resultDevice?.title ?? ""]), symbol: "clock.arrow.circlepath", tint: Theme.textSecondary) }
                    }
                    if let snapshot {
                        if !snapshot.windows.isEmpty { hero(snapshot) }
                        if !snapshot.windows.isEmpty {
                            VStack(spacing: 12) {
                                ForEach(snapshot.windows) { WindowBar(window: $0, now: now) }
                            }
                            .staleDimmed(entry.staleAt != nil)
                            .instrumentCard(padding: 12, cornerRadius: 12)
                        }
                        if entry.kind == .subscription { trendCard }
                        if !history.summaries.isEmpty || !history.short.isEmpty {
                            QuotaCycleHistoryCard(
                                summaries: history.summaries,
                                short: history.short,
                                roundUsage: trend?.rounds ?? [:],
                                brandID: entry.descriptor.brandID,
                                now: now
                            )
                        }
                        if let trend, trend.shares.count > 1 || !trend.waitingFor.isEmpty { deviceShares(trend) }
                        if !snapshot.resetCredits.isEmpty { resetCards(snapshot.resetCredits) }
                        if !snapshot.balances.isEmpty { balances(snapshot.balances) }
                        if entry.kind == .balance, snapshot.balanceAmounts != nil || trend?.money.isEmpty == false { trendCard } // key 限额没有余额可记
                        ForEach(snapshot.notes, id: \.self) { note in
                            Label(note.text, systemImage: "info.circle").font(.system(size: 10)).foregroundStyle(Theme.textMuted)
                        }
                    } else if !history.summaries.isEmpty || !history.short.isEmpty {
                        QuotaCycleHistoryCard(
                            summaries: history.summaries,
                            short: history.short,
                            roundUsage: trend?.rounds ?? [:],
                            brandID: entry.descriptor.brandID,
                            now: now
                        )
                    } else if entry.state.error == nil {
                        Text(t("quota.waitingFirstRefreshDetail")).font(.system(size: 11)).foregroundStyle(Theme.textMuted)
                            .frame(maxWidth: .infinity).padding(.top, 40)
                    }
                    footer
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 12)
            }
        }
        .background(KeyNavigation(onLeft: { step(-1) }, onRight: { step(1) }, onEscape: { select(nil) }))
        .task(id: trendKey) { await state.loadTrend(for: entry) }
    }

    @ViewBuilder
    private var trendCard: some View {
        if let trend, !QuotaTrendCard.isEmpty(entry, trend) {
            // 换来源时重置选择：窗口、币种各家不同。
            QuotaTrendCard(state: state, entry: entry, data: trend, now: now).id(entry.id)
        }
    }

    private func step(_ delta: Int) {
        guard let index, !siblings.isEmpty else { return }
        select(siblings[(index + delta + siblings.count) % siblings.count])
    }

    private var header: some View {
        HStack(spacing: 8) {
            Button { select(nil) } label: {
                Image(systemName: "chevron.left").font(.system(size: 11, weight: .bold))
                    .frame(width: 24, height: 24).background(Circle().fill(Theme.ink(0.06)))
            }
            .buttonStyle(.plain).foregroundStyle(Theme.textSecondary).hoverTip(t("quota.back"), isLabel: true)
            ProviderLogoBadge(providerID: entry.descriptor.brandID, size: 20)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 5) {
                    Text(entry.title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.textPrimary)
                    if let plan = entry.state.snapshot?.plan {
                        Text(plan).font(.system(size: 8.5, weight: .bold, design: .monospaced)).foregroundStyle(Theme.textSecondary)
                            .padding(.horizontal, 4).padding(.vertical, 1)
                            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Theme.ink(0.15), lineWidth: 0.75))
                    }
                }
                if let region = entry.regionName {
                    Text(region.text).font(.system(size: 9.5)).foregroundStyle(Theme.textMuted)
                }
                if let merged = entry.merged, entry.needsOrigin(among: state.entries) { origin(merged) }
                if let account = entry.state.snapshot?.account {
                    Text(account).font(.system(size: 9.5)).foregroundStyle(Theme.textMuted)
                        .lineLimit(1).truncationMode(.middle).hoverTip(account, isLabel: true)
                }
            }
            Spacer()
            if entry.merged != nil { groupMenu }
            if siblings.count > 1, let index {
                Text("\(index + 1)/\(siblings.count)").font(.system(size: 9.5, design: .monospaced)).foregroundStyle(Theme.textMuted)
                HStack(spacing: 2) {
                    navButton("chevron.left.2", -1)
                    navButton("chevron.right.2", 1)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }

    /// 几台的名字放得下就全写出来，放不下写台数。
    private func origin(_ merged: MergedQuota) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if merged.devices.count > 1, !merged.isStale {
                ViewThatFits(in: .horizontal) {
                    Text(merged.deviceNames).font(.system(size: 9.5)).foregroundStyle(Theme.textMuted).lineLimit(1)
                    OriginLabel(merged: merged)
                }
            } else {
                OriginLabel(merged: merged, only: merged.resultDevice)
            }
            if let staleAt = entry.staleAt { StaleAge(at: staleAt, now: now) }
        }
    }

    private func navButton(_ symbol: String, _ delta: Int) -> some View {
        Button { step(delta) } label: {
            Image(systemName: symbol).font(.system(size: 9, weight: .bold)).frame(width: 20, height: 20)
                .background(RoundedRectangle(cornerRadius: 5).fill(Theme.ink(0.05)))
        }
        .buttonStyle(.plain).foregroundStyle(Theme.textSecondary)
        .hoverTip(delta < 0 ? t("quota.previous") : t("quota.next"), isLabel: true)
    }

    private func hero(_ snapshot: ProviderSnapshot) -> some View {
        let tight = snapshot.tightestWindow
        let layout = snapshot.windowLayout
        return HStack(spacing: 14) {
            ConcentricRings(windows: layout.ringWindows, brandID: entry.descriptor.brandID, size: 112, showPace: true, now: now)
                .id(entry.id)
            VStack(alignment: .leading, spacing: 6) {
                if let tight {
                    HStack(spacing: 6) {
                        StatusChip(status: QuotaStatus(remaining: tight.remainingPercent))
                        if case let .paired(_, _, poolName?, _) = layout.mode {
                            Text(poolName.text)
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(Theme.textMuted)
                        }
                    }
                }
                heroBody(layout: layout, tight: tight)
                HStack(spacing: 4) {
                    Capsule().fill(Theme.ink()).frame(width: 2, height: 9)
                    Text(t("quota.paceLegend")).font(.system(size: 9)).foregroundStyle(Theme.textMuted)
                }
                .padding(.top, 1)
            }
            .fixedSize(horizontal: false, vertical: true) // 否则高度不够时会缩小文字，而不是把卡片撑高
            Spacer(minLength: 0)
        }
        .staleDimmed(entry.staleAt != nil)
        .instrumentCard(padding: 14, cornerRadius: 14)
    }

    @ViewBuilder
    private func heroBody(layout: QuotaWindowLayout, tight: QuotaWindow?) -> some View {
        switch layout.mode {
        case let .paired(fiveHour, weekly, _, _):
            dualHeroColumns(leftTitle: layout.headings[0].text, left: fiveHour, rightTitle: layout.headings[1].text, right: weekly)

        case let .multiPool(pools, _):
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Spacer(minLength: 0)
                    ForEach(layout.headings, id: \.self) { Text($0.text).lineLimit(1).minimumScaleFactor(0.7).frame(width: 48, alignment: .trailing) }
                }
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundStyle(Theme.textMuted)

                ForEach(pools.prefix(3)) { pool in
                    HStack(spacing: 6) {
                        Text(pool.displayPoolName.text)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        heroPoolCell(pool.fiveHour)
                        heroPoolCell(pool.weekly)
                    }
                }

                if let tight {
                    Text(t("quota.tightestReset", ["window": tight.label.short, "reset": QuotaFormat.resetText(tight, now: now)]))
                        .font(.system(size: 9.5))
                        .foregroundStyle(Theme.textMuted)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
            }

        case let .list(primary, _):
            if primary.count == 2 {
                dualHeroColumns(
                    leftTitle: layout.headings[0].short.text,
                    left: primary[0],
                    rightTitle: layout.headings[1].short.text,
                    right: primary[1]
                )
            } else if let tight {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 2) {
                        RollingText("\(Int(tight.remainingPercent.rounded()))", value: tight.remainingPercent)
                            .font(.system(size: 36, weight: .bold, design: .rounded))
                        Text("%").font(.system(size: 15, weight: .semibold, design: .rounded)).foregroundStyle(Theme.textSecondary)
                    }
                    .foregroundStyle(Theme.textPrimary)
                    Text(t("quota.windowRemaining", ["window": tight.label])).font(.system(size: 10)).foregroundStyle(Theme.textSecondary)
                    Text(QuotaFormat.resetText(tight, now: now)).font(.system(size: 10)).foregroundStyle(Theme.textMuted)
                }
            }
        }
    }

    private func dualHeroColumns(leftTitle: String, left: QuotaWindow, rightTitle: String, right: QuotaWindow) -> some View {
        HStack(alignment: .top, spacing: 11) {
            heroMetricColumn(title: leftTitle, window: left)
                .frame(maxWidth: .infinity, alignment: .leading)
            Rectangle()
                .fill(Theme.hairline)
                .frame(width: 1, height: 54)
                .padding(.top, 2)
            heroMetricColumn(title: rightTitle, window: right)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func heroMetricColumn(title: String, window: QuotaWindow) -> some View {
        let st = QuotaStatus(remaining: window.remainingPercent)
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Circle().fill(st.color).frame(width: 5.5, height: 5.5)
                Text(title)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
            }
            HStack(alignment: .firstTextBaseline, spacing: 1.5) {
                RollingText("\(Int(window.remainingPercent.rounded()))", value: window.remainingPercent)
                    .font(.system(size: 27, weight: .bold, design: .rounded))
                    .monospacedDigit()
                Text("%")
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(Theme.textSecondary)
            }
            .foregroundStyle(Theme.textPrimary)
            Text(QuotaFormat.resetText(window, now: now))
                .font(.system(size: 9.5))
                .foregroundStyle(Theme.textMuted)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
    }

    private func heroPoolCell(_ window: QuotaWindow?) -> some View {
        Group {
            if let window {
                let st = QuotaStatus(remaining: window.remainingPercent)
                HStack(spacing: 3) {
                    Circle().fill(st.color).frame(width: 4.5, height: 4.5)
                    RollingText(QuotaFormat.percent(window.remainingPercent), value: window.remainingPercent)
                        .font(.system(size: 13.5, weight: .bold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(Theme.textPrimary)
                }
            } else {
                Text("—")
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(Theme.textMuted)
            }
        }
        .frame(width: 48, alignment: .trailing)
    }

    private func resetCards(_ credits: [ResetCredit]) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(t("quota.resetCredits")).font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.textSecondary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(Array(credits.enumerated()), id: \.offset) { i, credit in
                        ResetCreditCard(credit: credit, brandID: entry.descriptor.brandID, hue: [0.58, 0.78, 0.08, 0.45][i % 4], now: now)
                    }
                }
                .padding(.vertical, 8).padding(.horizontal, 2)
            }
        }
    }

    private func balances(_ items: [Balance]) -> some View {
        VStack(spacing: 8) {
            ForEach(items, id: \.label) { b in
                HStack {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(b.label.text).font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                        if let detail = b.detail { Text(detail.text).font(.system(size: 9.5)).foregroundStyle(Theme.textMuted) }
                    }
                    Spacer()
                    RollingText(balance: b.value.text).font(.system(size: 14, weight: .bold, design: .rounded)).foregroundStyle(Theme.textPrimary)
                }
            }
        }
        .staleDimmed(entry.staleAt != nil)
        .instrumentCard(padding: 12, cornerRadius: 12)
    }

    private func errorCard(_ error: LocalizedMessage) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.amber).font(.system(size: 12))
            VStack(alignment: .leading, spacing: 6) {
                Text(error.text).font(.system(size: 11)).foregroundStyle(Theme.textPrimary).fixedSize(horizontal: false, vertical: true)
                if let wait = QuotaFormat.until(entry.state.retryAt, now: now) {
                    Text(t("quota.retryIn", ["duration": wait])).font(.system(size: 10)).foregroundStyle(Theme.textMuted)
                }
                if entry.merged?.isRemote != true {
                    Button(t("quota.handleError")) { SettingsWindow.show(.editSubscription(entry.id)) }
                        .controlSize(.small)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(11)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.amber.opacity(0.08))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Theme.amber.opacity(0.35), lineWidth: 0.75)))
    }

    private var footer: some View {
        let wait = QuotaFormat.until(entry.state.retryAt, now: now)
        let locked = wait != nil
        return HStack {
            let updated = QuotaFormat.ago(entry.state.snapshot?.fetchedAt, now: now)
            // 只在别的机器上、又还没读到过额度的卡片，也不归本机刷新。
            let device = entry.merged.flatMap { $0.resultDevice ?? ($0.isRemote ? $0.devices[0] : nil) }
            Text(device.map { t("quota.footerDevice", ["updated": updated, "device": $0.title]) }
                ?? t("quota.footer", ["updated": updated, "count": entry.effectiveRefreshMinutes]))
                .font(.system(size: 9.5)).foregroundStyle(Theme.textMuted)
            Spacer()
            if entry.merged?.isRemote != true { refreshButton(wait: wait, locked: locked) }
        }
        .padding(.top, 2)
    }

    private func refreshButton(wait: String?, locked: Bool) -> some View {
            Button {
                Task { await store.refresh(entry.id, force: true) }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.clockwise").rotationEffect(.degrees(entry.state.isFetching ? 360 : 0))
                        .animation(entry.state.isFetching ? .linear(duration: 0.9).repeatForever(autoreverses: false) : .default, value: entry.state.isFetching)
                    Text(wait.map { t("quota.refreshIn", ["duration": $0]) } ?? t("common.refresh"))
                }
                .font(.system(size: 10, weight: .medium))
            }
            .buttonStyle(.plain)
            .foregroundStyle(locked ? Theme.textMuted : Theme.textSecondary)
            .disabled(locked || entry.state.isFetching)
            .hoverTip(locked ? t("quota.refreshLocked") : t("quota.refreshNow"))
    }

    private func note(_ text: String, symbol: String, tint: Color) -> some View {
        Label(text, systemImage: symbol).font(.system(size: 10.5)).foregroundStyle(tint).fixedSize(horizontal: false, vertical: true)
    }

    /// 自动归卡认不出或认错时，手动合并、拆开。
    private var groupMenu: some View {
        let others = state.entries.filter { $0.id != entry.id && $0.source.providerID == entry.source.providerID }
        return Menu {
            ForEach(others) { other in
                Button(t("quota.mergeWith", ["source": [other.title, other.merged?.devices.map(\.title).joined(separator: t("common.listSeparator"))].compactMap { $0 }.joined(separator: " · ")])) {
                    state.group(entry, with: other)
                }
            }
            if (entry.merged?.members.count ?? 0) > 1 { Button(t("quota.split")) { state.group(entry, with: nil) } }
            if entry.merged?.members.contains(where: { state.quotaGroups[$0] != nil }) == true { Button(t("quota.autoGroup")) { state.resetGroup(entry) } }
        } label: {
            Image(systemName: "ellipsis").font(.system(size: 9, weight: .bold)).frame(width: 20, height: 20)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width: 22).foregroundStyle(Theme.textSecondary)
        .hoverTip(t("quota.group"), isLabel: true)
    }

    /// 近 30 天这个订阅的 token，各台电脑各占多少。
    private func deviceShares(_ trend: QuotaTrendData) -> some View {
        let total = max(1, trend.shares.values.reduce(0, +)), brand = ProviderBrands.brand(for: entry.descriptor.brandID).accent
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(t("quota.shares")).font(.system(size: 11.5, weight: .bold)).foregroundStyle(Theme.textPrimary)
                Spacer()
                Text(t("quota.sharesDetail")).font(.system(size: 9.5)).foregroundStyle(Theme.textMuted)
            }
            ForEach((entry.merged?.devices ?? []).filter { trend.shares[$0.id] != nil }.sorted { trend.shares[$0.id]! > trend.shares[$1.id]! }) { device in
                let tokens = trend.shares[device.id]!, share = Double(tokens) / Double(total)
                VStack(spacing: 3) {
                    HStack(spacing: 5) {
                        Image(systemName: DeviceIcon.symbol(device.os)).font(.system(size: 9.5)).foregroundStyle(Theme.textMuted)
                        Text(device.title).font(.system(size: 10.5)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                        Spacer()
                        Text("\(MetricFormat.tokens(tokens)) · \(QuotaFormat.percent(share * 100))").font(.system(size: 10.5, weight: .semibold)).monospacedDigit().foregroundStyle(Theme.textPrimary)
                    }
                    GeometryReader { space in
                        Capsule().fill(Theme.ink(0.08)).overlay(alignment: .leading) { Capsule().fill(brand).frame(width: max(3, space.size.width * share)) }
                    }
                    .frame(height: 4)
                }
            }
            if !trend.waitingFor.isEmpty {
                Text(t("quota.waitingFor", ["devices": trend.waitingFor.joined(separator: t("common.listSeparator"))])).font(.system(size: 9.5)).foregroundStyle(Theme.amber)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .instrumentCard(padding: 12, cornerRadius: 12)
    }
}

/// 详情页的 ←/→/Esc。弹出面板里没有菜单栏快捷键，只能接 NSEvent 本地监听。
private struct KeyNavigation: NSViewRepresentable {
    let onLeft: () -> Void
    let onRight: () -> Void
    let onEscape: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let coordinator = context.coordinator
        coordinator.handlers = (onLeft, onRight, onEscape)
        coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // 文本框正在输入时不拦截。
            if event.window?.firstResponder is NSTextView { return event }
            switch event.keyCode {
            case 123: coordinator.handlers?.0(); return nil
            case 124: coordinator.handlers?.1(); return nil
            case 53: coordinator.handlers?.2(); return nil
            default: return event
            }
        }
        return NSView()
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.handlers = (onLeft, onRight, onEscape)
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        if let monitor = coordinator.monitor { NSEvent.removeMonitor(monitor) }
    }

    final class Coordinator {
        var monitor: Any?
        var handlers: (() -> Void, () -> Void, () -> Void)?
    }
}
