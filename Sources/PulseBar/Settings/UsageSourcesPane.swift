import SwiftUI

struct UsageSourcesPane: View {
    @Bindable var state: AppState
    @State private var sheet: EditorTarget?
    @State private var pendingRemoval: UsageSource?

    private enum EditorTarget: Identifiable {
        case add
        case edit(UsageSource)
        var id: String {
            switch self {
            case .add: "add"
            case let .edit(source): source.id
            }
        }
        var source: UsageSource? {
            if case let .edit(source) = self { return source }
            return nil
        }
    }

    var body: some View {
        SettingsPage(title: t("settings.pane.usage"), subtitle: t("usageSources.subtitle")) {
            rescanButton
            Button { sheet = .add } label: { Label(t("usageSources.add"), systemImage: "plus") }
        } content: {
            if let error = state.lastError {
                Label(error.text, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11.5)).foregroundStyle(Theme.amber)
                    .fixedSize(horizontal: false, vertical: true)
            }
            SettingsGroup(title: t("usageSources.builtIn")) {
                ForEach(UsageSource.builtIn()) { row($0) }
            }
            if state.usageSources.custom.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(t("usageSources.customHintTitle")).font(.system(size: 12.5, weight: .medium)).foregroundStyle(Theme.textPrimary)
                    Text(t("usageSources.customHintDetail"))
                        .font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .instrumentCard(padding: 12, cornerRadius: 12)
            } else {
                SettingsGroup(title: t("usageSources.custom")) {
                    ForEach(state.usageSources.custom) { row($0) }
                }
            }
        }
        .sheet(item: $sheet) { UsageSourceEditor(state: state, existing: $0.source) }
        .confirmationDialog(
            t("usageSources.removeTitle", ["source": pendingRemoval?.name ?? ""]),
            isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
            presenting: pendingRemoval
        ) { source in
            Button(t("common.remove"), role: .destructive) { attempt { try state.removeUsageSource(source.id) } }
        } message: { source in
            Text(t("usageSources.removeDetail", ["path": source.displayRoot]))
        }
    }

    private var rescanButton: some View {
        Button {
            Task { await state.refreshUsage(rereadAll: true) }
        } label: {
            Text(rescanTitle).monospacedDigit()
        }
        .disabled(state.usageScan != nil)
        .help(t("usageSources.rescanHint"))
    }

    private var rescanTitle: String {
        guard let scan = state.usageScan else { return t("usageSources.rescan") }
        return scan.total > 0 ? t("usageSources.scanningProgress", ["done": scan.done, "total": scan.total]) : t("usageSources.scanning")
    }

    private func row(_ source: UsageSource) -> some View {
        let enabled = !state.usageSources.disabled.contains(source.id)
        return HStack(spacing: 10) {
            HStack(spacing: 10) {
                ProviderLogoBadge(providerID: source.brandID, size: 28)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(source.name).font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.textPrimary).layoutPriority(1)
                        Text(source.displayRoot).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(Theme.textMuted)
                            .truncationMode(.middle)
                    }
                    .lineLimit(1)
                    let problem = state.usageProblem(source)
                    if state.usageStatus[source.id] != nil || problem == nil {
                        Text(statusText(source, enabled: enabled)).font(.system(size: 11)).monospacedDigit().foregroundStyle(Theme.textSecondary)
                    }
                    if let problem {
                        Label(problem.text, systemImage: "exclamationmark.circle.fill")
                            .font(.system(size: 11)).foregroundStyle(Theme.amber)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .opacity(enabled ? 1 : 0.5)
            Spacer(minLength: 0)
            if !source.isBuiltIn {
                RowIconButton(symbol: "pencil", help: t("usageSources.editHint")) { sheet = .edit(source) }
                RowIconButton(symbol: "trash", help: t("common.remove")) { pendingRemoval = source }
            }
            Toggle(source.name, isOn: Binding(
                get: { enabled },
                set: { on in attempt { try state.setUsageSource(source.id, enabled: on) } }
            ))
            .labelsHidden().toggleStyle(.switch).controlSize(.small)
        }
    }

    private func statusText(_ source: UsageSource, enabled: Bool) -> String {
        var parts = enabled ? [] : [t("usageSources.off")]
        if let status = state.usageStatus[source.id] {
            parts.append(t("usageSources.logs", ["count": status.logs]))
            if let latest = status.latestEvent {
                parts.append(t("usageSources.latest", [
                    "date": latest.formatted(.dateTime.month(.twoDigits).day(.twoDigits).hour().minute().locale(I18n.shared.locale)),
                ]))
            }
        } else if enabled {
            parts.append(state.usageScan != nil ? t("usageSources.reading") : t("usageSources.noLogs"))
        }
        return parts.joined(separator: " · ")
    }

    private func attempt(_ change: () throws -> Void) {
        do { try change() } catch { state.lastError = LocalizedMessage("usageSources.saveFailed", ["reason": LocalizedMessage(error)]) }
    }
}

extension AppState {
    /// 已打开的来源有什么要处理的；没有问题为 nil。
    func usageProblem(_ source: UsageSource) -> LocalizedMessage? {
        guard !usageSources.disabled.contains(source.id) else { return nil }
        if let reason = usageUnreadable[source.id] { return reason }
        if !source.isBuiltIn, !FileManager.default.fileExists(atPath: source.root + "/projects") {
            return LocalizedMessage("usageSources.directoryMissing")
        }
        guard let status = usageStatus[source.id] else { return nil }
        if let reason = status.lastError { return LocalizedMessage("usageSources.failures", ["count": status.failures, "reason": reason]) }
        if status.badLines > 0 { return LocalizedMessage("usageSources.badLines", ["count": status.badLines]) }
        return nil
    }
}
