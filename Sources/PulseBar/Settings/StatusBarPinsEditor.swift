import SwiftUI

/// 固定额度：指定某个账号的某个窗口一直显示，不跟着剩余多少换。没有固定的时候，和以前一样自动挑最紧的。
struct StatusBarPinsEditor: View {
    @Bindable var state: AppState

    var body: some View {
        // 读数会随时间变旧。
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let slots = state.pinnedSlots(at: context.date)
            SettingsGroup(title: t("settings.pins.group")) {
                SettingsRow(title: t("settings.pins.title"), detail: detail(slots.count)) { addMenu }
                ForEach(slots, id: \.pin!.id) { row($0, now: context.date) }
            }
        }
    }

    private func detail(_ count: Int) -> String {
        if count > state.menuBarCount { return t(state.menuBarRotates ? "settings.pins.overflowRotating" : "settings.pins.overflow", ["count": count, "shown": state.menuBarCount]) }
        return t("settings.pins.detail")
    }

    /// 先选来源再选窗口，已经固定的打勾，再点一次取消。
    private var addMenu: some View {
        Menu(t("settings.pins.add")) {
            ForEach(state.panelEntries.filter { !$0.historyWindows.isEmpty }) { entry in
                Menu {
                    ForEach(entry.historyWindows) { window in
                        let pins = state.pins(of: window, in: entry)
                        Toggle(window.label.text, isOn: Binding(get: { !pins.isEmpty }, set: { _ in
                            if pins.isEmpty { state.pin(window, of: entry) } else { state.unpin(pins) }
                        }))
                    }
                } label: {
                    Text(name(entry))
                }
            }
        }
        .fixedSize()
        .disabled(state.panelEntries.allSatisfy(\.historyWindows.isEmpty))
    }

    /// 重名的再加上站点或套餐，方便认。
    private func name(_ entry: QuotaStore.Entry) -> String {
        entry.distinctName == nil ? entry.name : [entry.name, entry.regionName?.text ?? entry.state.snapshot?.plan].compactMap(\.self).joined(separator: " · ")
    }

    private func row(_ slot: AppState.QuotaSlot, now: Date) -> some View {
        let pin = slot.pin!
        return HStack(spacing: 10) {
            ProviderLogoBadge(providerID: ProviderRegistry.provider(pin.provider)?.descriptor.brandID ?? pin.provider, size: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(t("quota.tightestWindow", ["source": slot.entry.map(name) ?? pin.title, "window": pin.label])).font(.system(size: 13)).foregroundStyle(Theme.textPrimary)
                    .lineLimit(1).truncationMode(.middle)
                if slot.reading?.state != .current {
                    Text(slot.reason ?? slot.summary(at: now)).font(.system(size: 11)).foregroundStyle(slot.problem == nil ? Theme.textSecondary : Theme.amber)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            Text(slot.reading?.remaining.map(QuotaFormat.percent) ?? "—").font(.system(size: 12, weight: .medium)).monospacedDigit()
                .foregroundStyle(Theme.textSecondary).staleDimmed(slot.reading?.state != .current)
            RowMenu {
                Button(t("settings.items.moveUp")) { state.movePin(pin.id, by: -1) }
                Button(t("settings.items.moveDown")) { state.movePin(pin.id, by: 1) }
                Divider()
                Button(t("settings.pins.remove")) { remove(pin) }
            }
            RowIconButton(symbol: "pin.slash", help: t("settings.pins.remove")) { remove(pin) }
        }
    }

    private func remove(_ pin: QuotaPin) { state.unpin([pin]) }
}
