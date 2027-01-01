import SwiftUI

extension UsagePeriod {
    @MainActor var title: String {
        switch self {
        case let .recent(range): range.title
        case .thisMonth: t("usage.range.thisMonth")
        case .lastMonth: t("usage.range.lastMonth")
        case .custom: t("usage.range.custom")
        }
    }

    @MainActor func chartTitle(days: Int) -> String {
        if case let .recent(range) = self { return t("usage.chart.title.\(range.rawValue)") }
        return days == 1 ? t("usage.chart.title.models") : t("usage.chart.title.\(UsageBar.unit(days: days).rawValue)")
    }
}

/// 三个快捷范围以外的：本月、上月、自选日期。
struct UsagePeriodMenu: View {
    let state: AppState

    var body: some View {
        let isActive = !UsagePeriod.shortcuts.contains(state.usagePeriod)
        Menu {
            item(.thisMonth, isOn: state.usagePeriod == .thisMonth)
            item(.lastMonth, isOn: state.usagePeriod == .lastMonth)
            // 从正在看的那段开始改。
            let bounds = state.usagePeriod.bounds(now: Date(), calendar: state.calendar)
            item(.custom(bounds.first, bounds.last), isOn: isCustom)
        } label: {
            Image(systemName: "calendar").font(.system(size: 11, weight: .medium)).foregroundStyle(isActive ? Theme.textPrimary : Theme.textSecondary)
                .frame(width: 26, height: 26)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(isActive ? Theme.cyan.opacity(0.18) : Theme.ink(0.05)))
                .contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .hoverTip(t("usage.range.more"), isLabel: true)
    }

    private var isCustom: Bool { if case .custom = state.usagePeriod { true } else { false } }

    private func item(_ period: UsagePeriod, isOn: Bool) -> some View {
        Toggle(period.title, isOn: Binding(get: { isOn }, set: { _ in state.usagePeriod = period }))
    }
}

/// 正在看本月、上月或自选日期：写明从哪天到哪天、按哪个时区；自选的可以改首尾两天。
struct UsagePeriodBar: View {
    let state: AppState

    var body: some View {
        let calendar = state.calendar, now = Date(), bounds = state.usagePeriod.bounds(now: now, calendar: calendar)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "calendar").font(.system(size: 10.5, weight: .semibold)).foregroundStyle(Theme.cyan)
                Text(state.usagePeriod.title).font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.textPrimary).lineLimit(1)
                if case .custom = state.usagePeriod {} else {
                    Text("\(text(bounds.first)) – \(text(bounds.last))").font(.system(size: 10, design: .monospaced)).foregroundStyle(Theme.textSecondary).lineLimit(1).minimumScaleFactor(0.8)
                }
                Spacer(minLength: 4)
                Text(calendar.timeZone.identifier).font(.system(size: 9.5)).foregroundStyle(Theme.textMuted).lineLimit(1).truncationMode(.middle)
                    .hoverTip(t("settings.timeZone.title"))
            }
            if case .custom = state.usagePeriod {
                HStack(spacing: 8) {
                    picker(t("usage.range.from"), bounds.first, now: now) { .custom($0, max($0, bounds.last)) }
                    picker(t("usage.range.through"), bounds.last, now: now) { .custom(min($0, bounds.first), $0) }
                }
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.cyan.opacity(0.12)))
    }

    private func text(_ day: CalendarDay) -> String { DateText.localized(day.noon(state.calendar), .dateTime.year().month(.twoDigits).day(.twoDigits), state.calendar) }

    /// 一端越过另一端时，另一端跟着走。不用弹出日历的样式：弹窗点到外面就会关。
    private func picker(_ title: String, _ day: CalendarDay, now: Date, _ period: @escaping (CalendarDay) -> UsagePeriod) -> some View {
        let calendar = state.calendar
        return HStack(spacing: 5) {
            Text(title).font(.system(size: 10)).foregroundStyle(Theme.textSecondary).lineLimit(1).minimumScaleFactor(0.7)
            DatePicker(title, selection: Binding(get: { day.noon(calendar) }, set: { state.usagePeriod = period(CalendarDay($0, calendar)) }),
                       in: UsagePeriod.earliest.noon(calendar)...CalendarDay(now, calendar).noon(calendar), displayedComponents: .date)
                .datePickerStyle(.stepperField).labelsHidden().controlSize(.small).fixedSize()
                .environment(\.calendar, CalendarDay.gregorian(calendar)).environment(\.timeZone, calendar.timeZone).environment(\.locale, I18n.shared.locale)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
