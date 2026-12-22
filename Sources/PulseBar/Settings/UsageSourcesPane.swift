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
        SettingsPage(title: "用量来源", subtitle: "只读本机日志，不上传。关掉的来源不再读取和显示，已有数据保留。") {
            rescanButton
            Button { sheet = .add } label: { Label("添加来源", systemImage: "plus") }
        } content: {
            if let error = state.lastError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11.5)).foregroundStyle(Theme.amber)
                    .fixedSize(horizontal: false, vertical: true)
            }
            SettingsGroup(title: "内置") {
                ForEach(UsageSource.builtIn()) { row($0) }
            }
            if state.usageSources.custom.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("还有别的 Claude Code 目录？").font(.system(size: 12.5, weight: .medium)).foregroundStyle(Theme.textPrimary)
                    Text("用 CLAUDE_CONFIG_DIR 另设的目录可以添加进来，单独统计，不会混进 Claude Code。")
                        .font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .instrumentCard(padding: 12, cornerRadius: 12)
            } else {
                SettingsGroup(title: "我添加的") {
                    ForEach(state.usageSources.custom) { row($0) }
                }
            }
        }
        .sheet(item: $sheet) { UsageSourceEditor(state: state, existing: $0.source) }
        .confirmationDialog(
            "移除“\(pendingRemoval?.name ?? "")”？",
            isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
            presenting: pendingRemoval
        ) { source in
            Button("移除", role: .destructive) { attempt { try state.removeUsageSource(source.id) } }
        } message: { source in
            Text("它已统计的用量会一起删除。\(source.displayRoot) 里的日志不会动。")
        }
    }

    private var rescanButton: some View {
        Button {
            Task { await state.refreshUsage(rereadAll: true) }
        } label: {
            Text(state.usageScan.map { $0.total > 0 ? "读取中 \($0.done)/\($0.total)" : "读取中…" } ?? "重新扫描").monospacedDigit()
        }
        .disabled(state.usageScan != nil)
        .help("把现存日志全部重读一遍；已清理日志的用量会保留")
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
                        Label(problem, systemImage: "exclamationmark.circle.fill")
                            .font(.system(size: 11)).foregroundStyle(Theme.amber)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .opacity(enabled ? 1 : 0.5)
            Spacer(minLength: 0)
            if !source.isBuiltIn {
                RowIconButton(symbol: "pencil", help: "编辑名称和图标") { sheet = .edit(source) }
                RowIconButton(symbol: "trash", help: "移除") { pendingRemoval = source }
            }
            Toggle(source.name, isOn: Binding(
                get: { enabled },
                set: { on in attempt { try state.setUsageSource(source.id, enabled: on) } }
            ))
            .labelsHidden().toggleStyle(.switch).controlSize(.small)
        }
    }

    private func statusText(_ source: UsageSource, enabled: Bool) -> String {
        var parts = enabled ? [] : ["已关闭"]
        if let status = state.usageStatus[source.id] {
            parts.append("\(status.logs) 份日志")
            if let latest = status.latestEvent {
                parts.append("最新用量 " + latest.formatted(.dateTime.month(.twoDigits).day(.twoDigits).hour().minute()))
            }
        } else if enabled {
            parts.append(state.usageScan != nil ? "正在读取…" : "没有找到日志")
        }
        return parts.joined(separator: " · ")
    }

    private func attempt(_ change: () throws -> Void) {
        do { try change() } catch { state.lastError = "保存来源配置失败：\(error.localizedDescription)" }
    }
}

extension AppState {
    /// 已打开的来源有什么要处理的；没有问题为 nil。
    func usageProblem(_ source: UsageSource) -> String? {
        guard !usageSources.disabled.contains(source.id) else { return nil }
        if let reason = usageUnreadable[source.id] { return reason }
        if !source.isBuiltIn, !FileManager.default.fileExists(atPath: source.root + "/projects") {
            return "目录不存在"
        }
        guard let status = usageStatus[source.id] else { return nil }
        if status.failures > 0 { return "\(status.failures) 份日志读取失败：\(status.lastError ?? "")" }
        if status.badLines > 0 { return "\(status.badLines) 行无法识别，没有计入统计" }
        return nil
    }
}
