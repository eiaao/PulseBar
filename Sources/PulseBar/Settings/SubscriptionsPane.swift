import SwiftUI

/// 设置 → 订阅：已经添加的，一行一个。
struct SubscriptionsPane: View {
    let store: QuotaStore
    let usage: UsageSourceConfig
    /// 重名的有编号，和别处写的一样。
    let names: [UUID: String]
    /// 从“去处理”进来时，直接打开这个来源的编辑框。
    @Binding var editing: UUID?
    let add: () -> Void
    @State private var sheet: QuotaStore.Entry?
    @State private var pendingRemoval: QuotaStore.Entry?

    var body: some View {
        let entries = store.displayEntries
        SettingsPage(title: t("settings.pane.subscriptions"), subtitle: t("quotaSources.page.subtitle")) {
            if !entries.isEmpty { addButton }
        } content: {
            if entries.isEmpty {
                empty
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    ReorderableRows(items: entries, move: { store.move($0, by: $1) }, row: row)
                    if entries.count > 1 {
                        Text(t("quotaSources.page.hint")).font(.system(size: 11)).foregroundStyle(Theme.textMuted).padding(.horizontal, 2)
                    }
                }
            }
        }
        .sheet(item: $sheet) { QuotaSourceEditor(store: store, usage: usage, descriptor: $0.descriptor, existing: $0.source) }
        .confirmationDialog(t("quotaSources.page.removeTitle"), isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
                            presenting: pendingRemoval) { entry in
            Button(t("quotaSources.removeAction", ["source": names[entry.id] ?? entry.title]), role: .destructive) { store.remove(entry.id) }
        } message: { entry in
            Text(t(entry.descriptor.readsLocalLogin ? "quotaSources.removeLocalDetail" : "quotaSources.removeKeyDetail"))
        }
        .onChange(of: editing, initial: true) {
            guard let id = editing else { return }
            editing = nil
            sheet = store.entries.first { $0.id == id }
        }
    }

    private var addButton: some View {
        Button(action: add) { Label(t("quotaSources.add"), systemImage: "plus") }.buttonStyle(.borderedProminent)
    }

    private var empty: some View {
        VStack(spacing: 12) {
            Image(systemName: SettingsPane.subscriptions.symbol).font(.system(size: 28)).foregroundStyle(Theme.cyan)
            Text(t("quotaSources.page.empty")).font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.textPrimary)
            Text(t("quota.empty.detail")).font(.system(size: 11.5)).foregroundStyle(Theme.textSecondary).multilineTextAlignment(.center).lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
            addButton.controlSize(.large).padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
        .instrumentCard(padding: 14, cornerRadius: 12)
    }

    // MARK: 一行

    private func row(_ entry: QuotaStore.Entry, _ drag: AnyGesture<DragGesture.Value>) -> some View {
        HStack(spacing: 10) {
            ProviderLogoBadge(providerID: entry.descriptor.brandID, size: 28)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(names[entry.id] ?? entry.title).font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.textPrimary).layoutPriority(1)
                    let tags = [entry.state.snapshot?.plan, entry.regionName?.text, entry.source.root.map(QuotaPaths.abbreviate)].compactMap(\.self)
                    if !tags.isEmpty {
                        let text = tags.joined(separator: " · ")
                        Text(text).font(.system(size: 10.5)).foregroundStyle(Theme.textMuted).truncationMode(.middle).help(text)
                    }
                }
                .lineLimit(1)
                Text(detail(entry)).font(.system(size: 11)).foregroundStyle(entry.state.error == nil ? Theme.textSecondary : Theme.amber)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if entry.state.isFetching { ProgressView().controlSize(.small) }
            value(entry)
            RowMenu { actions(entry) }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
        .gesture(drag)
        .contextMenu { actions(entry) }
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: t("settings.items.moveUp")) { store.move(entry.id, by: -1) }
        .accessibilityAction(named: t("settings.items.moveDown")) { store.move(entry.id, by: 1) }
    }

    /// 出错时直接写原因；读到了就写右边的数字是哪一项、什么时候读的。
    private func detail(_ entry: QuotaStore.Entry) -> String {
        if let error = entry.state.error { return error.text }
        guard let snapshot = entry.state.snapshot else { return t("quota.waitingFirstRefresh") }
        let item = (entry.tightestReading(at: Date())?.window).map { t("quota.windowRemaining", ["window": $0.label]) } ?? snapshot.balances.first?.label.text
        return [item, QuotaFormat.ago(snapshot.fetchedAt)].compactMap(\.self).joined(separator: " · ")
    }

    @ViewBuilder
    private func value(_ entry: QuotaStore.Entry) -> some View {
        if entry.state.error != nil {
            // 系统按钮会把琥珀色压暗、文字改成白的，看不清，所以自己画。
            Button { sheet = entry } label: {
                Text(t("quota.handleError")).font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.onAccent)
                    .padding(.horizontal, 9).padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Theme.amber))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain).fixedSize()
        } else if let window = entry.tightestReading(at: Date())?.window {
            let now = Date(), status = window.status(at: now)
            Capsule().fill(Theme.ink(0.09)).frame(width: 74, height: 5)
                .overlay(alignment: .leading) { status.map { Capsule().fill($0.color).frame(width: 74 * window.remainingPercent / 100) } }
                .accessibilityHidden(true)
            Text(window.percentText(at: now)).font(.system(size: 12.5, weight: .semibold)).monospacedDigit().foregroundStyle(Theme.textPrimary)
                .frame(width: 38, alignment: .trailing)
        } else if let balance = entry.state.snapshot?.balances.first {
            Text(balance.value.text).font(.system(size: 12.5, weight: .semibold)).monospacedDigit().foregroundStyle(Theme.textPrimary).fixedSize()
        }
    }

    /// “•••”和右键里都是这几项。
    @ViewBuilder
    private func actions(_ entry: QuotaStore.Entry) -> some View {
        Button(t("common.refresh")) { Task { await store.refresh(entry.id, force: true) } }.disabled(entry.state.isFetching)
        Button(t("common.edit")) { sheet = entry }
        Picker(t("settings.refresh.interval"), selection: Binding(
            get: { entry.source.refreshMinutes },
            set: { store.setRefreshMinutes($0, for: entry.id) }
        )) {
            Text(t("quotaSources.followGeneral")).tag(Int?.none)
            Divider()
            ForEach(Array(QuotaSource.refreshMinutesRange), id: \.self) { Text(t("common.everyMinutes", ["count": $0])).tag(Int?.some($0)) }
        }
        .pickerStyle(.menu)
        Divider()
        Button(t("common.remove"), role: .destructive) { pendingRemoval = entry }
    }
}
