import SwiftUI

struct UsageSourcesPane: View {
    @Bindable var state: AppState
    @State private var sheet: EditorTarget?
    @State private var pendingRemoval: UsageSource?
    @State private var showsEmptyTools = false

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
        SettingsPage(title: t("settings.pane.localUsage"), subtitle: t("usageSources.subtitle")) {
            rescanButton
            Button { sheet = .add } label: { Label(t("usageSources.addFolder"), systemImage: "plus") }
        } content: {
            if let error = state.lastError {
                Label(error.text, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11.5)).foregroundStyle(Theme.amber)
                    .fixedSize(horizontal: false, vertical: true)
            }
            let empty = state.emptyUsageTools
            let found = UsageSource.builtIn().filter { !empty.contains($0) }
            if !found.isEmpty {
                SettingsGroup(title: t("usageSources.withRecords")) {
                    ForEach(found) { row($0) }
                }
            }
            if !state.usageSources.custom.isEmpty {
                SettingsGroup(title: t("usageSources.custom")) {
                    ForEach(state.usageSources.custom) { row($0) }
                }
            }
            if !empty.isEmpty {
                SettingsGroup {
                    emptyToolsHeader(empty)
                    if showsEmptyTools { ForEach(empty) { row($0) } }
                }
            }
            if state.usageSources.custom.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(t("usageSources.customHintTitle")).font(.system(size: 12.5, weight: .medium)).foregroundStyle(Theme.textPrimary)
                    Text(t("usageSources.customHintDetail"))
                        .font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .instrumentCard(padding: 12, cornerRadius: 12)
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

    private func emptyToolsHeader(_ tools: [UsageSource]) -> some View {
        Button { withAnimation(.snappy(duration: 0.2)) { showsEmptyTools.toggle() } } label: {
            SettingsRow(title: t("usageSources.empty.title", ["count": tools.count]),
                        detail: t("usageSources.empty.detail", ["tools": tools.map(\.name).joined(separator: t("common.listSeparator"))])) {
                Image(systemName: "chevron.down").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.textSecondary)
                    .rotationEffect(.degrees(showsEmptyTools ? 180 : 0)).frame(width: 24, height: 24)
            }
            .multilineTextAlignment(.leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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
                        if !source.isBuiltIn {
                            Text(source.displayRoot).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(Theme.textMuted)
                                .truncationMode(.middle)
                        }
                    }
                    .lineLimit(1)
                    .help(source.displayRoot)
                    let problem = state.usageProblem(source)
                    if state.usageStatus[source.id] != nil || problem == nil {
                        Text(statusText(source, enabled: enabled)).font(.system(size: 11)).monospacedDigit().foregroundStyle(Theme.textSecondary)
                    }
                    if let problem {
                        Label(problem.text, systemImage: "exclamationmark.circle.fill")
                            .font(.system(size: 11)).foregroundStyle(Theme.amber)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if enabled, let bad = state.usageStatus[source.id]?.badLines, bad > 0 {
                        Text(t("usageSources.badLines", ["count": bad]))
                            .font(.system(size: 11)).foregroundStyle(Theme.textMuted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .opacity(enabled ? 1 : 0.5)
            Spacer(minLength: 0)
            if !source.isBuiltIn {
                RowMenu {
                    Button(t("usageSources.editHint")) { sheet = .edit(source) }
                    Divider()
                    Button(t("common.remove"), role: .destructive) { pendingRemoval = source }
                }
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
                    "date": DateText.localized(latest, .dateTime.month(.twoDigits).day(.twoDigits).hour().minute(), state.calendar),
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
    /// 没找到日志的内置工具，折叠成一行。有问题的、第一轮还没读完的不算。
    var emptyUsageTools: [UsageSource] {
        UsageSource.builtIn().filter { source in
            usageStatus[source.id] == nil && usageProblem(source) == nil && (hasReadUsage || usageSources.disabled.contains(source.id))
        }
    }

    /// 已打开的来源有什么要处理的；没有问题为 nil。
    func usageProblem(_ source: UsageSource) -> LocalizedMessage? {
        guard !usageSources.disabled.contains(source.id) else { return nil }
        if let reason = usageUnreadable[source.id] { return reason }
        if !source.isBuiltIn, !FileManager.default.fileExists(atPath: source.root + "/projects") {
            return LocalizedMessage("usageSources.directoryMissing")
        }
        guard let status = usageStatus[source.id] else { return nil }
        if let reason = status.lastError { return LocalizedMessage("usageSources.failures", ["count": status.failures, "reason": reason]) }
        return nil
    }
}
