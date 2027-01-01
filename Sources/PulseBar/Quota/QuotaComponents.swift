import SwiftUI

// MARK: - 状态：颜色 + 图标 + 文字，三者一起出现，不只靠颜色

enum QuotaStatus {
    case good, warn, serious, critical

    init(remaining: Double) {
        switch remaining {
        case 50...: self = .good
        case 25..<50: self = .warn
        case 10..<25: self = .serious
        default: self = .critical
        }
    }

    var color: Color {
        switch self {
        case .good: Theme.emerald
        case .warn: Theme.amber
        case .serious: Theme.orange
        case .critical: Theme.coral
        }
    }

    @MainActor var label: String {
        switch self {
        case .good: t("quota.status.good")
        case .warn: t("quota.status.warn")
        case .serious: t("quota.status.serious")
        case .critical: t("quota.status.critical")
        }
    }

    var symbol: String {
        switch self {
        case .good: "checkmark.circle.fill"
        case .warn: "circle.fill"
        case .serious: "exclamationmark.triangle.fill"
        case .critical: "xmark.octagon.fill"
        }
    }
}

struct StatusChip: View {
    let status: QuotaStatus

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: status.symbol).font(.system(size: 7.5, weight: .bold))
            Text(status.label).font(.system(size: 9, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.8)
        }
        .foregroundStyle(status.color)
    }
}

extension LocalizedMessage {
    /// 磁贴里用的短名称：每个 `window.*` 词条都配了一条 `.short`。
    var short: LocalizedMessage {
        guard key.hasPrefix("window.") else { return self }
        var params = params
        switch params["name"] {
        case let .text(name)?: params["name"] = .text(QuotaWindowLayout.shortPoolName(name))
        case let .message(name)? where name.isVerbatim: params["name"] = .text(QuotaWindowLayout.shortPoolName(name.text(in: Catalog.source)))
        default: break
        }
        return LocalizedMessage(key: key + ".short", params: params)
    }
}

@MainActor
enum QuotaFormat {
    /// “2小时14分” / “3天6小时” / “12分钟”；没有时间或已经过了为 nil。
    static func until(_ date: Date?, now: Date = Date()) -> String? { countdown(date, now: now, style: .long) }

    /// `compact` 是 `2h14m` 这样的短写法，窄的地方用。
    enum Style: String { case long, compact }

    private static func countdown(_ date: Date?, now: Date, style: Style) -> String? {
        guard let seconds = date?.timeIntervalSince(now), seconds > 0 else { return nil }
        let minutes = Int(seconds / 60)
        let d = minutes / 1440, h = minutes % 1440 / 60, m = minutes % 60
        if d > 0 { return t("duration.\(style.rawValue).daysHours", ["days": d, "hours": h]) }
        if h > 0 { return t("duration.\(style.rawValue).hoursMinutes", ["hours": h, "minutes": m]) }
        return t("duration.\(style.rawValue).minutes", ["minutes": max(1, m)])
    }

    /// 不重置、只会到期的额度写到期时间。
    static func resetText(_ window: QuotaWindow, now: Date = Date(), style: Style = .long) -> String {
        if window.isExpired(at: now) { return t("quota.credit.expired") }
        if window.resetsAt != nil {
            return countdown(window.resetsAt, now: now, style: style).map { t("quota.reset.in", ["duration": $0]) } ?? t("quota.reset.due")
        }
        guard window.expiresAt != nil else { return t(window.expiryUnknown == true ? "quota.credit.expiryUnknown" : "quota.reset.unknown") }
        return countdown(window.expiresAt, now: now, style: style).map { t("quota.credit.expiresIn", ["duration": $0]) } ?? t("quota.credit.expired")
    }

    /// 磁贴双行并排用的短倒计时：`"2h14m"` / `"3d6h"` / `"12m"` / `"即将"`。
    static func shortReset(_ date: Date?, now: Date = Date()) -> String? {
        guard date != nil else { return nil }
        return countdown(date, now: now, style: .compact) ?? t("duration.compact.soon")
    }

    static func ago(_ date: Date?, now: Date = Date()) -> String {
        guard let date else { return t("quota.updated.never") }
        let s = Int(now.timeIntervalSince(date))
        if s < 60 { return t("quota.updated.now") }
        if s < 3600 { return t("quota.updated.minutes", ["minutes": s / 60]) }
        if s < 86400 { return t("quota.updated.hours", ["hours": s / 3600]) }
        return t("quota.updated.days", ["days": s / 86400])
    }

    /// 离线卡片右上角用的短写法：`"3 小时前"`。
    static func shortAgo(_ date: Date, now: Date) -> String {
        let minutes = max(1, Int(now.timeIntervalSince(date) / 60))
        if minutes < 60 { return t("quota.ago.minutes", ["minutes": minutes]) }
        if minutes < 1440 { return t("quota.ago.hours", ["hours": minutes / 60]) }
        return t("quota.ago.days", ["days": minutes / 1440])
    }

    static func percent(_ value: Double) -> String { "\(Int(value.rounded()))%" }
}

// MARK: - 同心环：一个窗口一个环，中间放 logo

struct ConcentricRings: View {
    let windows: [QuotaWindow]
    let brandID: String
    let size: CGFloat
    var showPace = false
    var now = Date()
    @State private var appeared = false

    /// 窗口太多（MiniMax 每个模型两个）时只画最紧的 3 个。
    private var shown: [QuotaWindow] {
        guard windows.count > 3 else { return windows }
        let keep = Set(windows.sorted { $0.tightness(at: now) < $1.tightness(at: now) }.prefix(3).map(\.id))
        return windows.filter { keep.contains($0.id) }
    }

    var body: some View {
        let line = size * 0.085
        let gap = size * 0.035
        ZStack {
            ForEach(Array(shown.enumerated()), id: \.element.id) { index, window in
                let inset = CGFloat(index) * (line + gap) + line / 2
                Circle().inset(by: inset).stroke(Theme.ink(0.07), lineWidth: line)
                if let status = window.status(at: now) {
                    Circle().inset(by: inset)
                        .trim(from: 0, to: appeared ? max(0.004, window.remainingPercent / 100) : 0)
                        .stroke(status.color, style: StrokeStyle(lineWidth: line, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .shadow(color: status.color.opacity(0.45), radius: showPace ? 4 : 2)
                        .animation(.easeOut(duration: 1.1).delay(0.1 * Double(index)), value: appeared)
                        .dataAnimation(value: window.remainingPercent)
                }
                if showPace, let pace = window.pace(now: now) {
                    // 刻度：按时间进度应该剩多少。
                    Capsule().fill(Theme.ink())
                        .frame(width: 2, height: line + 4)
                        .offset(y: -(size / 2 - inset))
                        .rotationEffect(.degrees((100 - pace.expectedUsedPercent) / 100 * 360))
                        .opacity(appeared ? 1 : 0)
                        .animation(.easeOut(duration: 0.4).delay(1.0), value: appeared)
                }
            }
            let inner = size - 2 * (CGFloat(shown.count) * (line + gap))
            ProviderLogoBadge(providerID: brandID, size: max(12, min(inner * 0.62, size * 0.34)))
        }
        .frame(width: size, height: size)
        .onAppear { appeared = true }
    }
}

// MARK: - 详情页里的一个额度：名称、重置时间、剩余百分比，下面是进度条，竖线 = 按时间应剩多少

struct WindowBar: View {
    let window: QuotaWindow
    /// 上次的值不标告急，也不推算多久用完。
    let isCurrent: Bool
    let now: Date
    @State private var appeared = false

    private var status: QuotaStatus? { window.status(at: now) }
    private var tint: Color { status?.color ?? Theme.textMuted }

    var body: some View {
        let pace = isCurrent ? window.pace(now: now) : nil
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                // 放不下时先缩短重置时间，再把它换到下一行；百分比总是完整的。
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 5) { name; reset(.long) }.lineLimit(1)
                    HStack(alignment: .firstTextBaseline, spacing: 5) { name; reset(.compact) }.lineLimit(1)
                    VStack(alignment: .leading, spacing: 1) { name; reset(.long) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                RollingText(window.percentText(at: now), value: window.remainingPercent)
                    .font(.system(size: 15, weight: .bold, design: .rounded)).monospacedDigit()
                    .foregroundStyle(status == .good || !isCurrent ? Theme.textPrimary : tint)
                    .fixedSize()
                    // 状态在界面上只用颜色表示，旁白要念出来。
                    .accessibilityLabel(window.isOver(at: now) ? window.overText(at: now) : [QuotaFormat.percent(window.remainingPercent) + " " + t("quota.remaining"), isCurrent ? status?.label : nil].compactMap(\.self).joined(separator: t("common.listSeparator")))
            }
            bar(pace)
            if let pace, pace.deltaPercent > 0 {
                let exhaust = exhaustText, over = pace.deltaPercent > 8 ? pace.deltaPercent : nil
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        exhaust.lineLimit(1)
                        over.map(overBadge)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        exhaust.fixedSize(horizontal: false, vertical: true)
                        over.map(overBadge)
                    }
                }
            }
        }
        .accessibilityElement(children: .combine)
        .onAppear { appeared = true }
    }

    private var name: some View {
        Text(window.label.text).font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.textPrimary)
    }

    private func reset(_ style: QuotaFormat.Style) -> some View {
        Text(QuotaFormat.resetText(window, now: now, style: style)).font(.system(size: 10)).foregroundStyle(Theme.textMuted)
    }

    private func bar(_ pace: PaceInfo?) -> some View {
        GeometryReader { geo in
            let w = geo.size.width
            // 刻度线比进度条高，要用 overlay：放进 ZStack 会把进度条一起撑高。
            Capsule().fill(Theme.ink(0.07))
                .overlay(alignment: .leading) {
                    if status != nil {
                        Capsule()
                            .fill(LinearGradient(colors: [tint.opacity(0.75), tint], startPoint: .leading, endPoint: .trailing))
                            .frame(width: appeared ? max(window.remainingPercent > 0 ? 5 : 0, w * window.remainingPercent / 100) : 0)
                            .shadow(color: tint.opacity(0.4), radius: 3)
                            .animation(.easeOut(duration: 1.0), value: appeared)
                            .dataAnimation(value: window.remainingPercent)
                    }
                }
                .overlay(alignment: .leading) {
                    if let pace {
                        let x = w * (100 - pace.expectedUsedPercent) / 100
                        RoundedRectangle(cornerRadius: 1).fill(Theme.ink())
                            .frame(width: 2, height: 11)
                            .shadow(color: Theme.shadow(0.6), radius: 1.5)
                            // 要在 offset 之前：气泡跟着画出来的位置走。
                            .hoverTip(t("quota.pace.expected", ["percent": Int((100 - pace.expectedUsedPercent).rounded())]) + "\n" + t("quota.paceLegend"))
                            .offset(x: max(0, min(w - 2, x - 1)))
                    }
                }
        }
        .frame(height: 5)
    }

    /// 按当前速度会在重置之前用完时，写多久后用完；已经用完就没有。
    private var exhaustText: Text? {
        guard let reset = window.resetsAt, let duration = window.duration else { return nil }
        let rate = window.usedPercent / max(1, duration - reset.timeIntervalSince(now))
        let end = now.addingTimeInterval(window.remainingPercent / rate)
        guard end < reset, let left = QuotaFormat.until(end, now: now) else { return nil }
        return Text(t("quota.pace.exhaustIn", ["duration": left])).font(.system(size: 10)).foregroundStyle(status == .good ? Theme.textMuted : tint)
    }

    private func overBadge(_ points: Double) -> some View {
        HStack(spacing: 2) {
            Image(systemName: "hare.fill").font(.system(size: 8)).accessibilityHidden(true)
            RollingText(t("quota.pace.over", ["points": Int(points.rounded())]), value: points).font(.system(size: 9.5, weight: .semibold))
        }
        .lineLimit(1).fixedSize()
        .foregroundStyle(Theme.amber)
        .padding(.horizontal, 5).padding(.vertical, 1)
        .background(Theme.amber.opacity(0.13), in: Capsule())
    }
}

// MARK: - 重置卡：流动的光彩，鼠标悬停时倾斜并变亮

struct ResetCreditCard: View {
    let credit: ResetCredit
    let brandID: String
    let hue: Double
    let now: Date
    @State private var hover: CGPoint?

    var body: some View {
        let soon = credit.expiresAt.map { $0.timeIntervalSince(now) < 7 * 86400 } ?? false
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(LinearGradient(colors: [Color(hue: hue, saturation: 0.55, brightness: 0.34),
                                              Color(hue: hue + 0.1, saturation: 0.45, brightness: 0.14)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
                .shadow(color: .black.opacity(0.45), radius: hover == nil ? 6 : 12, y: 6)
            ResetGlow(cornerRadius: 12, highlighted: hover != nil,
                      border: [.clear, .clear, .systemCyan, .white, .systemPink, .clear, .clear], delay: hue * 10)
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    ProviderLogoBadge(providerID: brandID, size: 16)
                    Spacer()
                    Text(t("quota.resetBadge")).font(.system(size: 8.5, weight: .bold)).tracking(1.4).foregroundStyle(.white.opacity(0.55))
                }
                Spacer(minLength: 4)
                Text(credit.label.text).font(.system(size: 12.5, weight: .bold)).foregroundStyle(.white)
                if let refills = credit.refills {
                    Text(refills.text).font(.system(size: 9.5)).foregroundStyle(.white.opacity(0.65)).lineLimit(1)
                }
                HStack(alignment: .lastTextBaseline) {
                    if let expires = credit.expiresAt {
                        Label(
                            QuotaFormat.until(expires, now: now).map { t("quota.credit.expiresIn", ["duration": $0]) } ?? t("quota.credit.expired"),
                            systemImage: soon ? "exclamationmark.triangle.fill" : "clock"
                        )
                            .font(.system(size: 9.5, weight: soon ? .semibold : .regular))
                            .foregroundStyle(soon ? Theme.amber : .white.opacity(0.6))
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    } else {
                        Text(t("quota.credit.expiryUnknown")).font(.system(size: 9.5)).foregroundStyle(.white.opacity(0.5))
                    }
                    Spacer()
                    RollingText("×\(credit.count)", value: credit.count).font(.system(size: 26, weight: .heavy, design: .rounded)).foregroundStyle(.white)
                        .shadow(color: Color(hue: hue, saturation: 0.9, brightness: 1).opacity(0.7), radius: 8)
                }
            }
            .padding(10)
        }
        .frame(width: 168, height: 104)
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(Color(hue: hue, saturation: 0.6, brightness: 0.9).opacity(0.35), lineWidth: 0.75))
        .rotation3DEffect(.degrees(Double(((hover?.x ?? 0.5) - 0.5) * 18)), axis: (x: 0, y: 1, z: 0))
        .rotation3DEffect(.degrees(Double((0.5 - (hover?.y ?? 0.5)) * 18)), axis: (x: 1, y: 0, z: 0))
        .environment(\.colorScheme, .dark) // 卡片本身是深色的，两种外观下都一样
        .animation(.spring(response: 0.35, dampingFraction: 0.7), value: hover)
        .onContinuousHover { phase in
            switch phase {
            case .active(let p): hover = CGPoint(x: p.x / 168, y: p.y / 104)
            case .ended: hover = nil
            }
        }
    }
}

// MARK: - 总览磁贴：左侧同心环，右侧 5 小时和每周对照

struct QuotaTile: View {
    let entry: QuotaStore.Entry
    let now: Date
    /// 最下面写不写来自哪台电脑，见 `Entry.needsOrigin`。
    var showsOrigin = false

    var body: some View {
        let snapshot = entry.state.snapshot
        let tight = entry.tightestReading(at: now)?.window
        // 旧额度、过了重置时间的窗口都不告警，和状态栏一致。
        let status = entry.status(at: now), isCurrent = entry.isCurrent(at: now)
        let alert = status.flatMap { $0 == .serious || $0 == .critical ? $0.color : nil }
        VStack(alignment: .leading, spacing: 8) {
            header(snapshot: snapshot, status: status, over: tight.flatMap { $0.isOver(at: now) ? $0.overText(at: now) : nil })
            Group { content(snapshot: snapshot, tight: tight) }.staleDimmed(snapshot != nil && !isCurrent)
            Spacer(minLength: 0)
            footer(snapshot)
        }
        .padding(11)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .instrumentCard(accentGlow: alert, padding: 0, cornerRadius: 12)
        .overlay {
            if let alert { RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(alert.opacity(0.45), lineWidth: 1) }
        }
    }

    @ViewBuilder
    private func content(snapshot: ProviderSnapshot?, tight: QuotaWindow?) -> some View {
        if let snapshot, !snapshot.windows.isEmpty {
            let layout = snapshot.windowLayout(at: now)
            HStack(alignment: .center, spacing: 8) {
                ConcentricRings(windows: layout.ringWindows, brandID: entry.descriptor.brandID, size: 48, now: now)
                metricsColumn(layout: layout)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let footnote = resetFootnote(layout: layout, tight: tight) {
                Text(footnote)
                    .font(.system(size: 9.5))
                    .foregroundStyle(Theme.textMuted)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
        } else if let merged = entry.merged, !merged.expired.isEmpty {
            HStack(spacing: 7) {
                ProviderLogoBadge(providerID: entry.descriptor.brandID, size: 28)
                Text(t("quota.expired", ["device": merged.resultDevice?.title ?? ""])).font(.system(size: 10)).foregroundStyle(Theme.textSecondary).lineLimit(4).minimumScaleFactor(0.9)
            }
        } else if let error = entry.state.error {
            HStack(spacing: 7) {
                ProviderLogoBadge(providerID: entry.descriptor.brandID, size: 28)
                Text(error.text).font(.system(size: 10)).foregroundStyle(Theme.textSecondary).lineLimit(4).minimumScaleFactor(0.9)
            }
        } else {
            HStack(spacing: 7) {
                ProviderLogoBadge(providerID: entry.descriptor.brandID, size: 28)
                Text(t("quota.waitingFirstRefresh")).font(.system(size: 10)).foregroundStyle(Theme.textMuted)
            }
        }
    }

    private func header(snapshot: ProviderSnapshot?, status: QuotaStatus?, over: String?) -> some View {
        HStack(spacing: 5) {
            Text(entry.cardName)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(1)
            if let plan = snapshot?.plan {
                Text(plan)
                    .font(.system(size: 8, weight: .bold, design: .monospaced))
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Theme.ink(0.15), lineWidth: 0.75))
            }
            Spacer(minLength: 0)
            if entry.state.isFetching {
                ProgressView().controlSize(.mini)
            } else {
                if let problem = entry.readingProblem { Image(systemName: "exclamationmark.circle.fill").font(.system(size: 10)).foregroundStyle(Theme.amber).hoverTip(problem.text) }
                if let staleAt = entry.staleAt {
                    StaleAge(at: staleAt, now: now)
                } else if let snapshot, !entry.isCurrent(at: now) {
                    Text(QuotaFormat.shortAgo(snapshot.fetchedAt, now: now)).font(.system(size: 9, weight: .medium)).foregroundStyle(Theme.textSecondary).lineLimit(1).fixedSize()
                        .hoverTip(QuotaFormat.ago(snapshot.fetchedAt, now: now))
                } else if entry.readingProblem == nil, let status {
                    StatusChip(status: status)
                } else if entry.readingProblem == nil, let over {
                    Text(over).font(.system(size: 9, weight: .medium)).foregroundStyle(Theme.textSecondary).lineLimit(1).fixedSize()
                }
            }
        }
    }

    @ViewBuilder
    private func metricsColumn(layout: QuotaWindowLayout) -> some View {
        switch layout.mode {
        case let .paired(fiveHour, weekly, poolName, extras):
            VStack(alignment: .leading, spacing: 4) {
                if let poolName {
                    Text(poolName.text)
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(Theme.textMuted)
                        .lineLimit(1)
                }
                pairedMetricRow(tag: layout.headings[0].short.text, window: fiveHour)
                pairedMetricRow(tag: layout.headings[1].short.text, window: weekly)
                if let extra = extras.first {
                    extraMetricRow(extra, moreCount: extras.count - 1)
                }
            }

        case let .multiPool(pools, extras):
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 3) {
                    Spacer(minLength: 0)
                    ForEach(layout.headings, id: \.self) { Text($0.short.text).frame(width: 30, alignment: .trailing) }
                }
                .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                .foregroundStyle(Theme.textMuted)

                ForEach(pools.prefix(3)) { pool in
                    HStack(spacing: 3) {
                        Text(pool.displayPoolName.text)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        Spacer(minLength: 2)
                        poolPercentCell(pool.fiveHour)
                        poolPercentCell(pool.weekly)
                    }
                }

                let hiddenPools = max(0, pools.count - 3)
                if hiddenPools == 0, pools.count <= 2, let extra = extras.first {
                    extraMetricRow(extra, moreCount: extras.count - 1)
                } else if hiddenPools + extras.count > 0 {
                    Text(t("quota.moreItems", ["count": hiddenPools + extras.count]))
                        .font(.system(size: 9))
                        .foregroundStyle(Theme.textMuted)
                }
            }

        case let .list(primary, extras):
            if primary.count == 1, extras.isEmpty, let only = primary.first {
                VStack(alignment: .leading, spacing: 2) {
                    RollingText(only.percentText(at: now), value: only.remainingPercent)
                        .font(.system(size: 21, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(Theme.textPrimary)
                    Text(only.label.text)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                    Text(QuotaFormat.resetText(only, now: now))
                        .font(.system(size: 9))
                        .foregroundStyle(Theme.textMuted)
                        .lineLimit(1)
                }
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(primary) { w in
                        HStack(spacing: 4) {
                            Circle().fill(w.status(at: now)?.color ?? Theme.textMuted).frame(width: 5.5, height: 5.5)
                            Text(w.label.short.text)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(Theme.textSecondary)
                                .lineLimit(1)
                            Spacer(minLength: 2)
                            RollingText(w.percentText(at: now), value: w.remainingPercent)
                                .font(.system(size: 12, weight: .bold, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(Theme.textPrimary)
                                .layoutPriority(1)
                        }
                    }
                    if let extra = extras.first {
                        extraMetricRow(extra, moreCount: extras.count - 1)
                    }
                }
            }
        }
    }

    private func pairedMetricRow(tag: String, window: QuotaWindow) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(window.status(at: now)?.color ?? Theme.textMuted)
                .frame(width: 5.5, height: 5.5)
            Text(tag)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(1)
                .fixedSize()
                .frame(minWidth: 17, alignment: .leading)
            RollingText(window.percentText(at: now), value: window.remainingPercent)
                .font(.system(size: 13, weight: .bold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(Theme.textPrimary)
                .layoutPriority(1)
            Spacer(minLength: 2)
            if let short = window.isOver(at: now) ? window.overText(at: now) : QuotaFormat.shortReset(window.resetsAt, now: now) {
                Text(short)
                    .font(.system(size: 9, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(Theme.textMuted)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
        }
    }

    private func poolPercentCell(_ window: QuotaWindow?) -> some View {
        Group {
            if let window {
                let st = window.status(at: now)
                RollingText(window.percentText(at: now), value: window.remainingPercent)
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(st == .good ? Theme.textPrimary : st?.color ?? Theme.textMuted)
            } else {
                Text("—")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Theme.textMuted)
            }
        }
        .frame(width: 30, alignment: .trailing)
    }

    private func extraMetricRow(_ window: QuotaWindow, moreCount: Int) -> some View {
        let st = window.status(at: now)
        return HStack(spacing: 3.5) {
            Circle()
                .fill((st?.color ?? Theme.textMuted).opacity(0.85))
                .frame(width: 4.5, height: 4.5)
            Text(window.label.short.text)
                .font(.system(size: 9.5))
                .foregroundStyle(Theme.textMuted)
                .lineLimit(1)
            Spacer(minLength: 2)
            RollingText(window.percentText(at: now), value: window.remainingPercent)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(st == .good ? Theme.textSecondary : st?.color ?? Theme.textMuted)
            if moreCount > 0 {
                Text("+\(moreCount)")
                    .font(.system(size: 8.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(Theme.textMuted)
            }
        }
    }

    /// 单池 5h+周 与单窗口模式已经在行内展示了各自的重置时间；只有多池矩阵与多行列表才在下方补一行最紧重置时间。
    private func resetFootnote(layout: QuotaWindowLayout, tight: QuotaWindow?) -> String? {
        guard let tight else { return nil }
        switch layout.mode {
        case .paired:
            return nil
        case .multiPool:
            return t("quota.windowReset", ["window": tight.label.short, "reset": QuotaFormat.resetText(tight, now: now)])
        case .list(let primary, let extras):
            if primary.count == 1 && extras.isEmpty { return nil }
            return t("quota.windowReset", ["window": tight.label.short, "reset": QuotaFormat.resetText(tight, now: now)])
        }
    }

    private var resetCount: Int { entry.state.snapshot?.resetCredits.reduce(0) { $0 + $1.count } ?? 0 }

    /// 最下面一行：左边是电脑名（几台合成的写台数）或余额，右边是重置卡。重置卡在每张卡上位置和长度都一样，左边的让着它。
    @ViewBuilder
    private func footer(_ snapshot: ProviderSnapshot?) -> some View {
        let balance = snapshot?.balances.first, origin = showsOrigin ? entry.merged : nil
        // 左边写了电脑名，余额就往上放一行：挤在一起时长金额会被截断。
        if origin != nil, let balance { balanceLabel(balance).staleDimmed(entry.staleAt != nil) }
        if resetCount > 0 || balance != nil || origin != nil {
            HStack(spacing: 6) {
                if let origin {
                    OriginLabel(merged: origin)
                } else if let balance {
                    balanceLabel(balance).layoutPriority(1)
                }
                Spacer(minLength: 0)
                if resetCount > 0 { resetPill.staleDimmed(entry.staleAt != nil) }
            }
            // 和重置卡一样高：旁边的磁贴有没有重置卡，电脑名都在同一条线上。
            .frame(minHeight: origin == nil ? nil : 16)
        }
    }

    /// 放不下时先截名称；数值先占位置，还不够就缩小，不能截断，也不能把磁贴撑宽。
    private func balanceLabel(_ balance: Balance) -> some View {
        HStack(spacing: 3) {
            Text(balance.label.text)
            RollingText(balance: balance.value.text).layoutPriority(1)
        }
        .minimumScaleFactor(0.65)
        .font(.system(size: 9.5))
        .foregroundStyle(Theme.textMuted)
        .lineLimit(1)
    }

    private var resetPill: some View {
        HStack(spacing: 3) {
            Image(systemName: "ticket.fill").font(.system(size: 8.5))
            // 数字等宽：×1 和 ×2 一样长。
            RollingText(t("quota.resetCreditsCount", ["count": resetCount]), value: resetCount).font(.system(size: 9.5, weight: .bold)).monospacedDigit()
        }
        .foregroundStyle(Theme.textPrimary)
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, 6).padding(.vertical, 2)
        .background(GeometryReader { proxy in
            ResetGlow(cornerRadius: proxy.size.height / 2,
                      border: [.systemPink, .systemYellow, .systemMint, .systemCyan, .systemPurple, .systemPink],
                      delay: Double(entry.descriptor.brandID.utf8.reduce(0) { $0 + Int($1) }))
        })
    }
}

// MARK: - 详情页卡片共用的小组件

struct KPITile: View {
    let title: String
    let value: String
    let number: Double
    let subtitle: String
    let tint: Color
    /// 只有“1% ≈ Token”能比较时才有；有它就能展开。
    var comparison: PointEstimate.Comparison?
    var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2.5) {
            HStack(spacing: 2) {
                Text(title)
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(Theme.textMuted)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                if comparison != nil {
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 7.5, weight: .bold))
                        .foregroundStyle(Theme.textSecondary)
                        .rotationEffect(.degrees(isExpanded ? 180 : 0))
                        .accessibilityHidden(true)
                }
            }
            HStack(spacing: 5) {
                RollingText(value, value: number)
                    .font(.system(size: 15, weight: .heavy, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                if let comparison { PointChangeBadge(comparison: comparison).fixedSize() }
            }
            .frame(height: 19) // 数字为了让出标记而缩小时，和旁边两格仍然一样高
            Text(subtitle)
                .font(.system(size: 8.5, weight: .medium))
                .foregroundStyle(tint)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8)
        .padding(.vertical, 6.5)
        .background(
            RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                .fill(Theme.well(0.26))
                .overlay(
                    RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                        .strokeBorder(isExpanded ? Theme.ink(0.3) : Theme.hairline, lineWidth: 0.75)
                )
        )
    }
}

/// 有多个额度池时选看哪一个。
struct WindowMenu: View {
    let windows: [(id: String, label: String)]
    let selected: String
    let select: (String) -> Void

    var body: some View {
        Menu {
            ForEach(windows, id: \.id) { window in
                Button {
                    select(window.id)
                } label: {
                    if window.id == selected {
                        Label(window.label, systemImage: "checkmark")
                    } else {
                        Text(window.label)
                    }
                }
            }
        } label: {
            HStack(spacing: 3) {
                Text(windows.first { $0.id == selected }?.label ?? "")
                    .font(.system(size: 9.5, weight: .semibold))
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 7.5, weight: .bold))
            }
            .foregroundStyle(Theme.textSecondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(
                Capsule()
                    .fill(Theme.ink(0.05))
                    .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.75))
            )
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
    }
}

// MARK: - 详情页：周期消耗记录与周均卡片

struct QuotaCycleHistoryCard: View {
    let summaries: [QuotaWindowHistorySummary]
    let short: [ShortWindowHistory]
    /// 5 小时窗口每一轮的用量，键是轮的 ID；没有本机日志的窗口不在里面，照旧画百分比。
    let roundUsage: [Int64: UsageTotals]
    let brandID: String
    let now: Date

    private enum Period: String, Identifiable {
        case short, week, month
        var id: String { rawValue }
    }

    /// nil 表示用户没选过：有周、月记录就先看它。
    @State private var pickedPeriod: Period?
    @State private var selectedWindowID: String?
    @State private var hoveredCycleID: Int64?
    @Environment(\.calendar) private var calendar

    private var activeSummary: QuotaWindowHistorySummary? {
        summaries.first(where: { $0.windowID == selectedWindowID }) ?? summaries.first
    }

    private var activeShort: ShortWindowHistory? {
        short.first(where: { $0.windowID == selectedWindowID }) ?? short.first
    }

    private var periods: [Period] {
        (short.isEmpty ? [] : [.short]) + (summaries.isEmpty ? [] : [summaries.allSatisfy(\.isMonthly) ? .month : .week])
    }

    private var period: Period {
        pickedPeriod.flatMap { periods.contains($0) ? $0 : nil } ?? periods.last ?? .week
    }

    private var accent: Color {
        ProviderBrands.brand(for: brandID).accent
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            titleRow
            if period == .short, let history = activeShort {
                captionRow(
                    cycles: history.rounds, idle: t("history.short.caption", ["count": history.rounds.count]), selected: history.windowID,
                    windows: short.map { ($0.windowID, $0.windowLabel.text) }, describe: roundText
                )
                shortKPIRow(history)
                shortBarStrip(history)
            } else if let summary = activeSummary {
                let unit = Self.unit(of: summary)
                captionRow(
                    cycles: summary.cycles,
                    idle: summary.completedCount > 0 ? t("history.\(unit).archived", ["count": summary.completedCount]) : t("history.\(unit).collecting"),
                    selected: summary.windowID, windows: summaries.map { ($0.windowID, $0.windowLabel.text) }, describe: { hoverSummaryText($0, unit: unit) }
                )
                kpiRow(summary)
                cycleBarStrip(summary)
            }
        }
        .instrumentCard(padding: 12, cornerRadius: 12)
    }

    /// 词条按周、月各有一套整句：`history.week.*` 和 `history.month.*`。
    private static func unit(of summary: QuotaWindowHistorySummary) -> String { summary.isMonthly ? "month" : "week" }

    /// 短窗口不一定是 5 小时，按正在看的那个窗口的真实长度写。
    private func title(of period: Period) -> String {
        switch period {
        case .short: WindowNaming.label(forDuration: activeShort?.rounds.last?.duration).text
        case .week: t("window.weekly")
        case .month: t("window.monthly")
        }
    }

    // MARK: 顶栏

    private var titleRow: some View {
        HStack(spacing: 6) {
            Image(systemName: "chart.bar.xaxis")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(accent)
            Text(t("history.title"))
                .font(.system(size: 11.5, weight: .bold))
                .foregroundStyle(Theme.textPrimary)
            Spacer(minLength: 4)
            if periods.count > 1 {
                GeekSegmentedBar(
                    items: periods,
                    selection: Binding(get: { period }, set: { pickedPeriod = $0; hoveredCycleID = nil }),
                    title: title(of:)
                )
                .frame(width: 136)
            }
        }
    }

    /// 左边：悬停的那一期，没悬停时是概况；右边：有多个额度池时的选择菜单。
    private func captionRow(
        cycles: [QuotaCycleRecord], idle: String, selected: String, windows: [(id: String, label: String)], describe: (QuotaCycleRecord) -> String
    ) -> some View {
        let hovered = cycles.first { $0.id == hoveredCycleID }
        return HStack(spacing: 6) {
            Text(hovered.map(describe) ?? idle)
                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(hovered == nil ? Theme.textMuted : Theme.cyan)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Spacer(minLength: 4)
            if windows.count > 1 {
                WindowMenu(windows: windows, selected: selected) {
                    selectedWindowID = $0
                    hoveredCycleID = nil
                }
            }
        }
        .frame(height: 18)
    }

    // MARK: 5 小时

    private func shortKPIRow(_ history: ShortWindowHistory) -> some View {
        HStack(spacing: 6) {
            KPITile(
                title: t("history.short.used"), value: t("history.short.usedValue", ["count": history.recentCount]), number: Double(history.recentCount),
                subtitle: t("history.short.usedDetail"), tint: Theme.textSecondary
            )
            averageTile(history)
            KPITile(
                title: t("history.short.maxedOut"), value: t("history.short.maxedOutValue", ["count": history.maxedOutCount]), number: Double(history.maxedOutCount),
                subtitle: t("history.short.maxedOutDetail"), tint: history.maxedOutCount > 0 ? Theme.amber : Theme.textSecondary
            )
        }
    }

    private func averageTile(_ history: ShortWindowHistory) -> some View {
        let finished = history.recent.filter(\.isClosed).compactMap { roundUsage[$0.id]?.tokens }
        let tokens = finished.isEmpty ? nil : finished.reduce(0, +) / finished.count
        return KPITile(
            title: t("history.short.average"),
            value: tokens.map(MetricFormat.tokens) ?? history.averageUsedPercent.map(QuotaFormat.percent) ?? "—",
            number: tokens.map(Double.init) ?? history.averageUsedPercent ?? 0,
            subtitle: history.averageUsedPercent == nil ? t("history.short.averagePending") : t("history.short.averageDetail"), tint: Theme.cyan
        )
    }

    private func shortBarStrip(_ history: ShortWindowHistory) -> some View {
        let height: CGFloat = 68
        // 有本机日志时画每轮 token：5 小时额度每轮都清零，百分比加不起来。
        let usesTokens = history.rounds.contains { roundUsage[$0.id] != nil }
        func value(_ round: QuotaCycleRecord) -> Double { usesTokens ? Double(roundUsage[round.id]?.tokens ?? 0) : round.totalUsedPercent }
        let top = history.rounds.map(value).max() ?? 0
        // 用过重置卡的一轮可能超过 100%。
        let scaleMax = (usesTokens ? max(1, top) : max(100, top)) * (usesTokens || top > 100 ? 1.08 : 1)
        let labels = dayLabels(history.rounds)
        return ZStack(alignment: .bottom) {
            referenceLine(percent: usesTokens ? top : 100, scaleMax: scaleMax, areaHeight: height,
                          label: usesTokens ? MetricFormat.tokens(Int(top)) : "100%", color: Theme.ink(usesTokens ? 0.4 : 0.18))
            HStack(alignment: .bottom, spacing: 3) {
                ForEach(0..<max(0, QuotaHistoryStore.shortChartLimit - history.rounds.count), id: \.self) { _ in
                    placeholderSlot(height: height)
                }
                ForEach(history.rounds) { round in
                    cycleSlot(cycle: round, value: value(round), label: labels[round.id] ?? "", scaleMax: scaleMax, areaHeight: height)
                }
            }
        }
        .frame(height: height + 16)
        .padding(.top, 2)
    }

    /// 每天的第一轮标日期；离上一个标签不到三根柱子就不标，免得叠在一起。
    private func dayLabels(_ rounds: [QuotaCycleRecord]) -> [Int64: String] {
        var labels: [Int64: String] = [:]
        var previousDay = "", lastLabeled = -3
        for (index, round) in rounds.enumerated() {
            let day = shortDateLabel(for: round)
            if day != previousDay, index - lastLabeled >= 3 {
                labels[round.id] = day
                lastLabeled = index
            }
            previousDay = day
        }
        return labels
    }

    private func roundText(_ round: QuotaCycleRecord) -> String {
        let kind = (round.isClosed ? "closed" : "open") + (round.resetCardUses > 0 ? "WithResets" : "")
        let summary = t("history.short.round.\(kind)", [
            "range": "\(shortDateLabel(for: round)) \(DateText.time(round.startAt, calendar))–\(DateText.time(round.endAt, calendar))",
            "percent": QuotaFormat.percent(round.totalUsedPercent), "resets": round.resetCardUses,
        ])
        guard let usage = roundUsage[round.id] else { return summary }
        return "\(summary) · \(MetricFormat.tokens(usage.tokens)) · \(MetricFormat.cost(usage))"
    }

    // MARK: 三项核心指标

    private func kpiRow(_ summary: QuotaWindowHistorySummary) -> some View {
        let unit = Self.unit(of: summary)
        return HStack(spacing: 6) {
            // 1. 周均 / 期均消耗
            if let avg = summary.averageUsedPercent {
                KPITile(
                    title: t("history.\(unit).average"),
                    value: QuotaFormat.percent(avg),
                    number: avg,
                    subtitle: t("history.\(unit).averageDetail", ["count": summary.completedCount]),
                    tint: Theme.cyan
                )
            } else if let projected = summary.projectedCurrentPercent {
                KPITile(
                    title: t("history.\(unit).average"),
                    value: "~\(QuotaFormat.percent(projected))",
                    number: projected,
                    subtitle: t("history.\(unit).projected"),
                    tint: Theme.amber
                )
            } else {
                KPITile(
                    title: t("history.\(unit).average"),
                    value: "—",
                    number: 0,
                    subtitle: t("history.averagePending"),
                    tint: Theme.textMuted
                )
            }

            // 2. 历史最高
            let peakVal = summary.peakCycle?.totalUsedPercent ?? 0
            let peakSub: String = {
                guard let peak = summary.peakCycle else { return t("history.noRecord") }
                if peak.resetCardUses > 0 { return t("history.includesResets", ["count": peak.resetCardUses]) }
                return peak.isClosed ? shortDateLabel(for: peak) : t("history.\(unit).peakIsCurrent")
            }()
            KPITile(
                title: t("history.\(unit).peak"),
                value: QuotaFormat.percent(peakVal),
                number: peakVal,
                subtitle: peakSub,
                tint: peakVal >= 100 ? Theme.amber : Theme.textSecondary
            )

            // 3. 本周累计
            let curVal = summary.currentCycle?.totalUsedPercent ?? 0
            let curSub: String = {
                guard let cur = summary.currentCycle else { return t("history.waiting") }
                if cur.resetCardUses > 0 { return t("history.includesResets", ["count": cur.resetCardUses]) }
                if let avg = summary.averageUsedPercent {
                    let delta = Int((cur.totalUsedPercent - avg).rounded())
                    if delta > 5 { return t("history.\(unit).aboveAverage", ["points": delta]) }
                    if delta < -5 { return t("history.\(unit).belowAverage", ["points": -delta]) }
                    return t("history.\(unit).nearAverage")
                }
                return t("history.inProgress")
            }()
            KPITile(
                title: t("history.\(unit).current"),
                value: QuotaFormat.percent(curVal),
                number: curVal,
                subtitle: curSub,
                tint: Theme.emerald
            )
        }
    }

    // MARK: 近 8 期柱状轨迹图

    private func cycleBarStrip(_ summary: QuotaWindowHistorySummary) -> some View {
        let slotCount = 8
        let cycles = Array(summary.cycles.suffix(slotCount))
        let leadingPlaceholders = max(0, slotCount - cycles.count)
        let maxRecorded = cycles.map(\.totalUsedPercent).max() ?? 100
        let scaleMax = max(100.0, maxRecorded * 1.08)
        let barAreaHeight: CGFloat = 68

        return VStack(spacing: 4) {
            ZStack(alignment: .bottom) {
                // 100% 满额参考虚线
                referenceLine(
                    percent: 100,
                    scaleMax: scaleMax,
                    areaHeight: barAreaHeight,
                    label: "100%",
                    color: Theme.ink(0.18)
                )

                // 周均参考虚线（已生成完整周均且与 100% 拉开间距时显示）
                if let avg = summary.averageUsedPercent, avg > 5, abs(avg - 100) > 10 {
                    referenceLine(
                        percent: avg,
                        scaleMax: scaleMax,
                        areaHeight: barAreaHeight,
                        label: t("history.referenceAverage"),
                        color: Theme.cyan.opacity(0.45)
                    )
                }

                HStack(alignment: .bottom, spacing: 6) {
                    ForEach(0..<leadingPlaceholders, id: \.self) { _ in
                        placeholderSlot(height: barAreaHeight)
                    }
                    ForEach(cycles) { cycle in
                        cycleSlot(
                            cycle: cycle,
                            value: cycle.totalUsedPercent,
                            label: cycle.isClosed ? shortDateLabel(for: cycle) : t("history.\(Self.unit(of: summary)).axisCurrent"),
                            scaleMax: scaleMax,
                            areaHeight: barAreaHeight
                        )
                    }
                }
            }
            .frame(height: barAreaHeight + 16)
        }
        .padding(.top, 2)
    }

    private func referenceLine(
        percent: Double,
        scaleMax: Double,
        areaHeight: CGFloat,
        label: String,
        color: Color
    ) -> some View {
        let yOffset = CGFloat(min(max(percent / scaleMax, 0), 1)) * areaHeight + 14
        return HStack(spacing: 4) {
            Text(label)
                .font(.system(size: 7.5, weight: .bold, design: .monospaced))
                .foregroundStyle(color)
            GeometryReader { geo in
                Path { path in
                    path.move(to: CGPoint(x: 0, y: geo.size.height / 2))
                    path.addLine(to: CGPoint(x: geo.size.width, y: geo.size.height / 2))
                }
                .stroke(color, style: StrokeStyle(lineWidth: 0.75, dash: [3, 3]))
            }
            .frame(height: 1)
        }
        .offset(y: -yOffset)
        .allowsHitTesting(false)
    }

    private func placeholderSlot(height: CGFloat) -> some View {
        VStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(Theme.ink(0.025))
                .overlay(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .strokeBorder(Theme.ink(0.04), lineWidth: 0.6)
                )
                .frame(height: height)
            Text("·")
                .font(.system(size: 8.5, weight: .medium, design: .monospaced))
                .foregroundStyle(Theme.textMuted.opacity(0.5))
                .frame(height: 10)
        }
        .frame(maxWidth: .infinity)
    }

    private func cycleSlot(
        cycle: QuotaCycleRecord,
        value: Double,
        label: String,
        scaleMax: Double,
        areaHeight: CGFloat
    ) -> some View {
        let ratio = min(max(value / max(scaleMax, 1), 0), 1)
        let filledHeight = value > 0 ? max(4, areaHeight * CGFloat(ratio)) : 2
        let isHovered = hoveredCycleID == cycle.id
        let barColor = barColorFor(cycle)

        return VStack(spacing: 4) {
            ZStack(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(Theme.ink(0.045))
                    .frame(height: areaHeight)

                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(
                        cycle.isClosed
                            ? LinearGradient(
                                colors: [barColor, barColor.opacity(0.62)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                            : LinearGradient(
                                colors: [accent.opacity(0.55), accent.opacity(0.22)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                    )
                    .frame(height: filledHeight)
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(
                                isHovered
                                    ? Theme.ink()
                                    : (cycle.isClosed ? barColor.opacity(0.35) : accent.opacity(0.85)),
                                style: StrokeStyle(
                                    lineWidth: isHovered ? 1.2 : 0.9,
                                    dash: cycle.isClosed ? [] : [3, 2]
                                )
                            )
                    )
                    .dataAnimation(value: filledHeight)

                if cycle.resetCardUses > 0 {
                    Circle()
                        .fill(Theme.amber)
                        .frame(width: 4.5, height: 4.5)
                        .offset(y: -(filledHeight + 3))
                }
            }
            .frame(height: areaHeight)

            // 标签比柱子宽，浮在下面，不参与排版，否则会把这根柱子撑宽。
            Color.clear.frame(height: 10).overlay {
                Text(label)
                    .font(.system(size: 8.5, weight: cycle.isClosed ? .medium : .bold, design: .monospaced))
                    .foregroundStyle(cycle.isClosed ? Theme.textMuted : Theme.textPrimary)
                    .fixedSize()
            }
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .onHover { inside in
            if inside {
                hoveredCycleID = cycle.id
            } else if hoveredCycleID == cycle.id {
                hoveredCycleID = nil
            }
        }
    }

    private func barColorFor(_ cycle: QuotaCycleRecord) -> Color {
        if cycle.totalUsedPercent > 100 { return Theme.amber }
        if cycle.totalUsedPercent >= 90 { return Theme.coral }
        return accent
    }

    // MARK: 日期格式化

    private func hoverSummaryText(_ cycle: QuotaCycleRecord, unit: String) -> String {
        let summary = t(cycle.resetCardUses > 0 ? "history.cycle.usedWithResets" : "history.cycle.used", [
            "range": rangeLabel(for: cycle, unit: unit), "percent": QuotaFormat.percent(cycle.totalUsedPercent), "resets": cycle.resetCardUses,
        ])
        return cycle.isIncompleteTail ? t("history.cycle.partial", ["summary": summary]) : summary
    }

    private func shortDateLabel(for cycle: QuotaCycleRecord) -> String {
        let anchor = cycle.cycleStartAt ?? cycle.firstSeenAt
        return DateText.day(anchor, calendar)
    }

    private func rangeLabel(for cycle: QuotaCycleRecord, unit: String) -> String {
        if !cycle.isClosed {
            if let start = cycle.cycleStartAt {
                return t("history.\(unit).rangeSince", ["date": DateText.day(start, calendar)])
            }
            return t("history.\(unit).rangeOpen")
        }
        let start = cycle.cycleStartAt ?? cycle.firstSeenAt
        let end = cycle.cycleResetAt ?? cycle.lastSeenAt
        return "\(DateText.day(start, calendar))–\(DateText.day(end, calendar))"
    }
}
