import AppKit
import SwiftUI

struct QuotaSourcesPane: View {
    @Bindable var store: QuotaStore
    /// 从“去处理”进来时，直接打开这个来源的编辑框。
    @Binding var editing: UUID?
    @State private var sheet: EditorTarget?
    @State private var pendingRemoval: QuotaStore.Entry?

    enum EditorTarget: Identifiable {
        case add(ProviderDescriptor)
        case edit(QuotaSource, ProviderDescriptor)
        var id: String {
            switch self {
            case .add(let d): "add-\(d.id)"
            case .edit(let s, _): "edit-\(s.id)"
            }
        }
    }

    var body: some View {
        SettingsPage(title: "额度来源", subtitle: "只读取和请求这里添加的来源。读本机凭证前会先征得你同意，凭证不会被改写。") {
        } content: {
            addedSection
            catalogSection
        }
        .sheet(item: $sheet) { target in
            switch target {
            case .add(let d): QuotaSourceEditor(store: store, descriptor: d, existing: nil)
            case .edit(let s, let d): QuotaSourceEditor(store: store, descriptor: d, existing: s)
            }
        }
        .confirmationDialog("移除这个额度来源？", isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
                            presenting: pendingRemoval) { entry in
            Button("移除 \(entry.title)", role: .destructive) { store.remove(entry.id) }
        } message: { entry in
            Text(isAPIKey(entry.descriptor) ? "保存在钥匙串里的 key 会一并删除。" : "PulseBar 不再读取这个来源的本机凭证。")
        }
        .onChange(of: editing, initial: true) {
            guard let id = editing else { return }
            editing = nil
            if let entry = store.entries.first(where: { $0.id == id }) { sheet = .edit(entry.source, entry.descriptor) }
        }
    }

    private func isAPIKey(_ d: ProviderDescriptor) -> Bool {
        if case .apiKey = d.access { return true }
        return false
    }

    // MARK: 已添加

    @ViewBuilder
    private var addedSection: some View {
        if store.entries.isEmpty {
            Text("还没有添加。从下面选一个厂商开始。")
                .font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .instrumentCard(padding: 14, cornerRadius: 12)
        } else {
            SettingsGroup(title: "已添加") {
                ForEach(store.entries) { addedRow($0) }
            }
        }
    }

    private func addedRow(_ entry: QuotaStore.Entry) -> some View {
        HStack(spacing: 10) {
            ProviderLogoBadge(providerID: entry.descriptor.brandID, size: 28)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(entry.title).font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.textPrimary)
                    if let region = entry.regionName {
                        Text(region).font(.system(size: 9.5)).foregroundStyle(Theme.textMuted)
                    }
                }
                statusLine(entry)
            }
            Spacer(minLength: 0)
            intervalMenu(entry)
            if entry.state.isFetching {
                ProgressView().controlSize(.small).frame(width: 24, height: 24)
            } else {
                RowIconButton(symbol: "arrow.clockwise", help: "刷新") { Task { await store.refresh(entry.id, force: true) } }
            }
            RowIconButton(symbol: "pencil", help: "编辑") { sheet = .edit(entry.source, entry.descriptor) }
            RowIconButton(symbol: "trash", help: "移除") { pendingRemoval = entry }
        }
    }

    @ViewBuilder
    private func statusLine(_ entry: QuotaStore.Entry) -> some View {
        if let error = entry.state.error {
            Label(error, systemImage: "exclamationmark.circle.fill")
                .font(.system(size: 11)).foregroundStyle(Theme.amber).fixedSize(horizontal: false, vertical: true)
        } else if let snapshot = entry.state.snapshot {
            let parts = [snapshot.tightestWindow.map { "\($0.label) 剩 \(QuotaFormat.percent($0.remainingPercent))" },
                         snapshot.balances.first.map { "\($0.label) \($0.value)" },
                         QuotaFormat.ago(snapshot.fetchedAt)].compactMap { $0 }
            Text(parts.joined(separator: " · ")).font(.system(size: 10.5)).foregroundStyle(Theme.textSecondary).lineLimit(1)
        } else {
            Text("等待第一次刷新").font(.system(size: 10.5)).foregroundStyle(Theme.textMuted)
        }
    }

    private func intervalMenu(_ entry: QuotaStore.Entry) -> some View {
        Picker("自动刷新间隔", selection: Binding(
            get: { entry.source.refreshMinutes },
            set: { store.setRefreshMinutes($0, for: entry.id) }
        )) {
            Text("跟随通用").tag(Int?.none)
            Divider()
            ForEach(Array(QuotaSource.refreshMinutesRange), id: \.self) { Text("每 \($0) 分钟").tag(Int?.some($0)) }
        }
        .labelsHidden().pickerStyle(.menu).controlSize(.small).fixedSize()
        .help("这个来源的自动刷新间隔；通用里现在是 \(store.defaultRefreshMinutes) 分钟")
    }

    // MARK: 可添加

    private var catalogSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("可添加的厂商", trailing: nil)
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                ForEach(ProviderRegistry.all.map(\.descriptor), id: \.id) { d in
                    catalogCard(d)
                }
            }
        }
    }

    private func catalogCard(_ d: ProviderDescriptor) -> some View {
        let count = store.sources.filter { $0.providerID == d.id }.count
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                ProviderLogoBadge(providerID: d.brandID, size: 26)
                VStack(alignment: .leading, spacing: 1) {
                    Text(d.name).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Theme.textPrimary)
                    Text(isAPIKey(d) ? "填写 API key" : "读取本机登录").font(.system(size: 9.5)).foregroundStyle(Theme.textMuted)
                }
                Spacer()
                if count > 0 {
                    Text("已添加 \(count)").font(.system(size: 9.5, weight: .semibold)).foregroundStyle(Theme.emerald)
                }
            }
            Text(d.summary).font(.system(size: 10.5)).foregroundStyle(Theme.textSecondary)
                .lineLimit(2, reservesSpace: true)
            HStack {
                if !d.regions.isEmpty {
                    Text(d.regions.map(\.name).joined(separator: "\n")).font(.system(size: 9)).foregroundStyle(Theme.textMuted).fixedSize()
                }
                Spacer()
                Button(count > 0 ? "再添加一个" : "添加") { sheet = .add(d) }
                    .controlSize(.small)
            }
        }
        .instrumentCard(padding: 12, cornerRadius: 12)
    }

    private func sectionTitle(_ title: String, trailing: String?) -> some View {
        HStack {
            Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.textSecondary)
            Spacer()
            if let trailing { Text(trailing).font(.system(size: 10.5)).foregroundStyle(Theme.textMuted) }
        }
    }
}

// MARK: - 添加 / 编辑弹框

/// 两种接入方式共用一个弹框：
/// - 读取本机凭证：先列出会读什么，用户点“允许并添加”才第一次读取。
/// - 填 key：用户自己填，点“验证并添加”试拉一次。
/// 验证失败可以重试、仍然添加或取消。编辑时直接保存，由刷新显示结果。
struct QuotaSourceEditor: View {
    let store: QuotaStore
    let descriptor: ProviderDescriptor
    let existing: QuotaSource?
    @Environment(\.dismiss) private var dismiss

    @State private var nickname = ""
    @State private var regionID: String?
    @State private var options: [String: Bool] = [:]
    @State private var toolPath = ""
    @State private var key = ""
    @State private var useCustomInterval = false
    @State private var customRefreshMinutes = 2
    @State private var phase = Phase.editing

    enum Phase: Equatable {
        case editing, testing
        case failed(String)
    }

    private var isAPIKey: Bool {
        if case .apiKey = descriptor.access { return true }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                ProviderLogoBadge(providerID: descriptor.brandID, size: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text(existing == nil ? "添加 \(descriptor.name)" : "编辑 \(descriptor.name)")
                        .font(.system(size: 15, weight: .bold))
                    Text(descriptor.summary).font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    switch descriptor.access {
                    case .localCredential(let disclosures): consentList(disclosures)
                    case .apiKey(let label, let placeholder, let helpURL): keyFields(label, placeholder, helpURL)
                    }
                    ForEach(descriptor.options) { option in
                        Toggle(isOn: Binding(get: { options[option.id] ?? option.defaultValue }, set: { options[option.id] = $0 })) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(option.title).font(.system(size: 12, weight: .medium))
                                Text(option.detail).font(.system(size: 10.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .toggleStyle(.switch).controlSize(.small)
                    }
                    if !descriptor.toolCandidates.isEmpty {
                        field("CLI 路径（可选）") {
                            TextField(descriptor.toolCandidates.first ?? "", text: $toolPath).textFieldStyle(.roundedBorder)
                            Text("留空时依次查找：\(descriptor.toolCandidates.joined(separator: "、"))")
                                .font(.system(size: 10)).foregroundStyle(.secondary)
                        }
                    }
                    refreshIntervalField
                    field("名称（可选）") {
                        TextField(descriptor.name, text: $nickname).textFieldStyle(.roundedBorder)
                        Text("同一厂商添加多个账号时用来区分。").font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                }
                .padding(.trailing, 4)
            }

            if case .failed(let message) = phase {
                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.amber)
                    Text("验证失败：\(message)").font(.system(size: 11)).fixedSize(horizontal: false, vertical: true)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(Theme.amber.opacity(0.12)))
            }

            buttons
        }
        .padding(20)
        .frame(width: 480, height: 540)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear(perform: load)
    }

    // MARK: 读取本机凭证：逐条说明

    private func consentList(_ disclosures: [AccessDisclosure]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(existing == nil ? "添加后 PulseBar 会做这些事（只读）：" : "这个来源会做这些事（只读）：")
                .font(.system(size: 12, weight: .semibold))
            ForEach(disclosures) { d in
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: symbol(d.kind))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(color(d.kind))
                        .frame(width: 26, height: 26)
                        .background(RoundedRectangle(cornerRadius: 7).fill(color(d.kind).opacity(0.15)))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(d.title).font(.system(size: 11.5, weight: .medium)).textSelection(.enabled)
                        Text(d.detail).font(.system(size: 10.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            if let consented = existing?.consentedAt {
                Text("你在 \(consented.formatted(date: .abbreviated, time: .shortened)) 同意过。").font(.system(size: 10)).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.ink(0.04))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.ink(0.08))))
    }

    private func symbol(_ kind: AccessDisclosure.Kind) -> String {
        switch kind {
        case .file: "doc.text"
        case .keychain: "key.fill"
        case .database: "cylinder.split.1x2"
        case .command: "terminal"
        case .network: "network"
        }
    }

    private func color(_ kind: AccessDisclosure.Kind) -> Color {
        switch kind {
        case .keychain: Theme.orange
        case .network: Theme.cyan
        default: Theme.emerald
        }
    }

    // MARK: 填 key

    @ViewBuilder
    private func keyFields(_ label: String, _ placeholder: String, _ helpURL: URL?) -> some View {
        if !descriptor.regions.isEmpty {
            field("站点") {
                Picker("", selection: Binding(get: { regionID ?? descriptor.regions[0].id }, set: { regionID = $0 })) {
                    ForEach(descriptor.regions) { r in Text(r.name).tag(r.id) }
                }
                .labelsHidden().pickerStyle(.radioGroup)
                Text("key 只对它所属的站点有效，选错会提示 key 无效。").font(.system(size: 10)).foregroundStyle(.secondary)
            }
        }
        field(label) {
            SecureField(existing == nil ? placeholder : "留空表示不修改", text: $key).textFieldStyle(.roundedBorder)
            HStack(spacing: 4) {
                Text("保存在 macOS 钥匙串里，只发给 \(currentHost)。").font(.system(size: 10)).foregroundStyle(.secondary)
                if let helpURL { Link("去哪里获取", destination: helpURL).font(.system(size: 10)) }
            }
        }
    }

    private var currentHost: String {
        descriptor.region(regionID)?.host ?? descriptor.regions.first?.host ?? "厂商接口"
    }

    private var refreshIntervalField: some View {
        field("自动刷新间隔") {
            Toggle(isOn: $useCustomInterval) {
                Text(useCustomInterval
                     ? "自定义：每 \(customRefreshMinutes) 分钟"
                     : "跟随通用设置（当前每 \(store.defaultRefreshMinutes) 分钟）")
                    .font(.system(size: 11.5))
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            if useCustomInterval {
                HStack(spacing: 10) {
                    Text("1m").font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                    Slider(
                        value: Binding(
                            get: { Double(customRefreshMinutes) },
                            set: { customRefreshMinutes = QuotaSource.clampMinutes(Int($0.rounded())) }
                        ),
                        in: Double(QuotaSource.refreshMinutesRange.lowerBound)...Double(QuotaSource.refreshMinutesRange.upperBound),
                        step: 1
                    )
                    Text("15m").font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                    Stepper("", value: $customRefreshMinutes, in: QuotaSource.refreshMinutesRange)
                        .labelsHidden()
                        .controlSize(.small)
                }
            }
        }
    }

    private func field<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.system(size: 12, weight: .medium))
            content()
        }
    }

    // MARK: 按钮

    @ViewBuilder
    private var buttons: some View {
        HStack {
            Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
            Spacer()
            if phase == .testing { ProgressView().controlSize(.small) }
            if case .failed = phase {
                Button(isAPIKey ? "仍然保存" : "仍然添加") { commit(snapshot: nil) }
            }
            Button(primaryTitle) { primary() }
                .keyboardShortcut(.defaultAction)
                .disabled(phase == .testing || (isAPIKey && existing == nil && trimmedKey.isEmpty))
        }
    }

    private var primaryTitle: String {
        if existing != nil { return "保存" }
        if case .failed = phase { return "重试" }
        return isAPIKey ? "验证并添加" : "允许并添加"
    }

    private var trimmedKey: String { key.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func load() {
        regionID = existing?.regionID ?? descriptor.regions.first?.id
        options = existing?.options ?? [:]
        nickname = existing?.nickname ?? ""
        toolPath = existing?.toolPath ?? ""
        useCustomInterval = existing?.refreshMinutes != nil
        customRefreshMinutes = QuotaSource.clampMinutes(existing?.refreshMinutes ?? store.defaultRefreshMinutes)
    }

    private func makeSource() -> QuotaSource {
        let name = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        let path = toolPath.trimmingCharacters(in: .whitespacesAndNewlines)
        return QuotaSource(
            id: existing?.id ?? UUID(),
            providerID: descriptor.id,
            nickname: name.isEmpty ? nil : name,
            regionID: descriptor.regions.isEmpty ? nil : regionID,
            options: options,
            toolPath: path.isEmpty ? nil : path,
            refreshMinutes: useCustomInterval ? QuotaSource.clampMinutes(customRefreshMinutes) : nil,
            addedAt: existing?.addedAt ?? Date(),
            consentedAt: isAPIKey ? nil : (existing?.consentedAt ?? Date())
        )
    }

    private func primary() {
        if existing != nil {
            commit(snapshot: nil)
            return
        }
        phase = .testing
        let source = makeSource()
        let secret = isAPIKey ? trimmedKey : nil
        Task {
            do {
                let snapshot = try await store.test(source, secret: secret)
                commit(snapshot: snapshot, source: source)
            } catch {
                phase = .failed(error.localizedDescription)
            }
        }
    }

    private func commit(snapshot: ProviderSnapshot?, source: QuotaSource? = nil) {
        let source = source ?? makeSource()
        let secret = isAPIKey && !trimmedKey.isEmpty ? trimmedKey : nil
        do {
            if existing != nil {
                try store.update(source, secret: secret)
            } else {
                try store.add(source, secret: secret, snapshot: snapshot)
            }
            dismiss()
        } catch {
            phase = .failed("保存失败：\(error.localizedDescription)")
        }
    }
}
