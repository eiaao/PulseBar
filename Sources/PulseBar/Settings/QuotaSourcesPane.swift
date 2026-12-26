import AppKit
import SwiftUI

struct QuotaSourcesPane: View {
    @Bindable var store: QuotaStore
    let usage: UsageSourceConfig
    /// 从“去处理”进来时，直接打开这个来源的编辑框。
    @Binding var editing: UUID?
    @State var query = ""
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
        SettingsPage(title: t("settings.pane.quota"), subtitle: t("quotaSources.subtitle"), pinned: AnyView(searchField)) {
        } content: {
            let added = store.entries.filter { $0.descriptor.matches(query, extra: [$0.title]) }
            let catalog = ProviderRegistry.all.map(\.descriptor).filter { $0.matches(query) }
            if store.entries.isEmpty, !isSearching {
                emptyHint
            } else if !added.isEmpty {
                SettingsGroup(title: t("quotaSources.added")) {
                    ForEach(added) { addedRow($0) }
                }
            }
            if !catalog.isEmpty { catalogSection(catalog) }
            if added.isEmpty, catalog.isEmpty {
                Text(t("quotaSources.noMatch", ["query": trimmedQuery]))
                    .font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                    .frame(maxWidth: .infinity).padding(.vertical, 40)
            }
        }
        .sheet(item: $sheet) { target in
            switch target {
            case .add(let d): QuotaSourceEditor(store: store, usage: usage, descriptor: d, existing: nil)
            case .edit(let s, let d): QuotaSourceEditor(store: store, usage: usage, descriptor: d, existing: s)
            }
        }
        .confirmationDialog(t("quotaSources.removeTitle"), isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
                            presenting: pendingRemoval) { entry in
            Button(t("quotaSources.removeAction", ["source": entry.title]), role: .destructive) { store.remove(entry.id) }
        } message: { entry in
            Text(isAPIKey(entry.descriptor) ? t("quotaSources.removeKeyDetail") : t("quotaSources.removeLocalDetail"))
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

    // MARK: 搜索

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var isSearching: Bool { !trimmedQuery.isEmpty }

    /// 同时过滤已添加的来源和可添加的厂商；Esc 清空。
    private var searchField: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass").font(.system(size: 11.5)).foregroundStyle(Theme.textMuted)
            TextField(t("quotaSources.search"), text: $query)
                .textFieldStyle(.plain).font(.system(size: 12.5))
                .onExitCommand { query = "" }
            if !query.isEmpty {
                Button { query = "" } label: { Image(systemName: "xmark.circle.fill").font(.system(size: 12)) }
                    .buttonStyle(.plain).foregroundStyle(Theme.textMuted)
                    .help(t("quotaSources.clearSearch")).accessibilityLabel(t("quotaSources.clearSearch"))
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.well(0.4)))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 0.75))
    }

    // MARK: 已添加

    private var emptyHint: some View {
        Text(t("quotaSources.empty"))
            .font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .instrumentCard(padding: 14, cornerRadius: 12)
    }

    private func addedRow(_ entry: QuotaStore.Entry) -> some View {
        HStack(spacing: 10) {
            ProviderLogoBadge(providerID: entry.descriptor.brandID, size: 28)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(entry.title).font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.textPrimary)
                    if let region = entry.regionName {
                        Text(region.text).font(.system(size: 9.5)).foregroundStyle(Theme.textMuted)
                    }
                    if let root = entry.source.root {
                        Text(QuotaPaths.abbreviate(root)).font(.system(size: 10, design: .monospaced)).foregroundStyle(Theme.textMuted)
                            .lineLimit(1).truncationMode(.middle)
                    }
                }
                statusLine(entry)
            }
            Spacer(minLength: 0)
            intervalMenu(entry)
            if entry.state.isFetching {
                ProgressView().controlSize(.small).frame(width: 24, height: 24)
            } else {
                RowIconButton(symbol: "arrow.clockwise", help: t("common.refresh")) { Task { await store.refresh(entry.id, force: true) } }
            }
            RowIconButton(symbol: "pencil", help: t("common.edit")) { sheet = .edit(entry.source, entry.descriptor) }
            RowIconButton(symbol: "trash", help: t("common.remove")) { pendingRemoval = entry }
        }
    }

    @ViewBuilder
    private func statusLine(_ entry: QuotaStore.Entry) -> some View {
        if let error = entry.state.error {
            Label(error.text, systemImage: "exclamationmark.circle.fill")
                .font(.system(size: 11)).foregroundStyle(Theme.amber).fixedSize(horizontal: false, vertical: true)
        } else if let snapshot = entry.state.snapshot {
            let parts = [snapshot.tightestWindow.map { t("quotaSources.status", ["window": $0.label, "percent": QuotaFormat.percent($0.remainingPercent)]) },
                         snapshot.balances.first.map { t("quotaSources.balance", ["label": $0.label, "value": $0.value]) },
                         QuotaFormat.ago(snapshot.fetchedAt)].compactMap { $0 }
            Text(parts.joined(separator: " · ")).font(.system(size: 10.5)).foregroundStyle(Theme.textSecondary).lineLimit(3)
        } else {
            Text(t("quota.waitingFirstRefresh")).font(.system(size: 10.5)).foregroundStyle(Theme.textMuted)
        }
    }

    private func intervalMenu(_ entry: QuotaStore.Entry) -> some View {
        Picker(t("settings.refresh.interval"), selection: Binding(
            get: { entry.source.refreshMinutes },
            set: { store.setRefreshMinutes($0, for: entry.id) }
        )) {
            Text(t("quotaSources.followGeneral")).tag(Int?.none)
            Divider()
            ForEach(Array(QuotaSource.refreshMinutesRange), id: \.self) { Text(t("common.everyMinutes", ["count": $0])).tag(Int?.some($0)) }
        }
        .labelsHidden().pickerStyle(.menu).controlSize(.small).fixedSize()
        .help(t("quotaSources.intervalHint", ["count": store.defaultRefreshMinutes]))
    }

    // MARK: 可添加

    private func catalogSection(_ descriptors: [ProviderDescriptor]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(t("quotaSources.catalog")).font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.textSecondary)
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                ForEach(descriptors, id: \.id) { d in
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
                    Text(d.name).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Theme.textPrimary).lineLimit(1).minimumScaleFactor(0.8)
                    Text(isAPIKey(d) ? t("quotaSources.needsKey") : t("quotaSources.readsLocalLogin")).font(.system(size: 9.5)).foregroundStyle(Theme.textMuted)
                }
                Spacer()
                if count > 0 {
                    Text(t("quotaSources.addedCount", ["count": count])).font(.system(size: 9.5, weight: .semibold)).foregroundStyle(Theme.emerald)
                }
            }
            Text(d.summary.text).font(.system(size: 10.5)).foregroundStyle(Theme.textSecondary)
                .lineLimit(2...3).fixedSize(horizontal: false, vertical: true)
            HStack {
                if !d.regions.isEmpty {
                    Text(d.regions.map(\.name.text).joined(separator: "\n")).font(.system(size: 9)).foregroundStyle(Theme.textMuted)
                        .lineLimit(d.regions.count).minimumScaleFactor(0.7)
                }
                Spacer()
                Button(count > 0 ? t("quotaSources.addAnother") : t("common.add")) { sheet = .add(d) }
                    .controlSize(.small).fixedSize()
            }
        }
        .instrumentCard(padding: 12, cornerRadius: 12)
    }

}

// MARK: - 添加 / 编辑弹框

/// 两种接入方式共用一个弹框：
/// - 读取本机凭证：先列出会读什么，用户点“允许并添加”才第一次读取。
/// - 填 key：用户自己填，点“验证并添加”试拉一次。
/// 验证失败可以重试、仍然添加或取消。编辑时直接保存，由刷新显示结果。
struct QuotaSourceEditor: View {
    let store: QuotaStore
    let usage: UsageSourceConfig
    let descriptor: ProviderDescriptor
    let existing: QuotaSource?
    @Environment(\.dismiss) private var dismiss

    @State private var nickname = ""
    @State private var regionID: String?
    @State private var options: [String: Bool] = [:]
    @State private var toolPath = ""
    /// 登录所在目录；空表示这家不能选目录。
    @State private var root = ""
    @State private var key = ""
    @State private var useCustomInterval = false
    @State private var customRefreshMinutes = 2
    @State private var usageSourceIDs: Set<String> = []
    /// 用户自己勾选过关联后，换目录不再改动它。
    @State private var pickedUsage = false
    @State private var phase = Phase.editing

    enum Phase: Equatable {
        case editing, testing
        case failed(LocalizedMessage)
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
                    Text(existing == nil ? t("quotaSources.editor.addTitle", ["provider": descriptor.name]) : t("quotaSources.editor.editTitle", ["provider": descriptor.name]))
                        .font(.system(size: 15, weight: .bold))
                    Text(descriptor.summary.text).font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if descriptor.defaultRoot != nil { rootField }
                    switch descriptor.access {
                    case .localCredential(let disclosures): consentList(disclosures(root))
                    case .apiKey(let label, let placeholder, let helpURL): keyFields(label.text, placeholder, helpURL)
                    }
                    ForEach(descriptor.options) { option in
                        Toggle(isOn: Binding(get: { options[option.id] ?? option.defaultValue }, set: { options[option.id] = $0 })) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(option.title.text).font(.system(size: 12, weight: .medium))
                                Text(option.detail.text).font(.system(size: 10.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .toggleStyle(.switch).controlSize(.small)
                    }
                    if !descriptor.toolCandidates.isEmpty {
                        field(t("quotaSources.editor.cliPath")) {
                            TextField(descriptor.toolCandidates.first ?? "", text: $toolPath).textFieldStyle(.roundedBorder)
                            Text(t("quotaSources.editor.cliPathHint", ["paths": (descriptor.toolCandidates + ["PATH"]).joined(separator: t("common.listSeparator"))]))
                                .font(.system(size: 10)).foregroundStyle(.secondary)
                        }
                    }
                    if UsageLink.isSupported(descriptor.id) { usageLinkField }
                    refreshIntervalField
                    field(t("quotaSources.editor.name")) {
                        TextField(descriptor.name, text: $nickname).textFieldStyle(.roundedBorder)
                        Text(t("quotaSources.editor.nameHint")).font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                }
                .padding(.trailing, 4)
            }

            if case .failed(let message) = phase {
                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.amber)
                    Text(t("quotaSources.editor.testFailed", ["reason": message])).font(.system(size: 11)).fixedSize(horizontal: false, vertical: true)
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

    // MARK: 登录所在目录

    /// 列出已知的目录：默认的、用量来源里同类的、正在用的。只列位置，不读内容。
    private var rootField: some View {
        let kind = UsageSource.Kind(rawValue: descriptor.id)
        var roots = [descriptor.defaultRoot!] + usage.all().filter { $0.kind == kind }.map(\.root) + [root]
        var seen = Set<String>()
        roots.removeAll { !seen.insert($0).inserted }
        return field(t("quotaSources.editor.root")) {
            Picker("", selection: Binding(get: { root }, set: pick)) {
                ForEach(roots, id: \.self) { Text(QuotaPaths.abbreviate($0)).font(.system(size: 11.5, design: .monospaced)).tag($0) }
            }
            .labelsHidden().pickerStyle(.radioGroup)
            Button(t("quotaSources.editor.otherRoot"), action: chooseRoot).controlSize(.small)
        }
    }

    private func pick(_ new: String) {
        root = new
        if case .failed = phase { phase = .editing }
        if !pickedUsage { usageSourceIDs = defaultUsage() }
    }

    private func chooseRoot() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.showsHiddenFiles = true // 这类目录通常以点开头
        panel.directoryURL = .homeDirectory
        panel.prompt = t("usageSources.editor.choosePrompt")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        pick(url.standardizedFileURL.path)
    }

    /// 按“已经添加在最后”算一遍，得到不和别的订阅重复的默认值。
    private func defaultUsage() -> Set<String> {
        var source = makeSource()
        source.usageSourceIDs = nil
        return Set(UsageLink.resolve(store.sources.filter { $0.id != source.id } + [source], usage: usage.all())[source.id] ?? [])
    }

    // MARK: 读取本机凭证：逐条说明

    private func consentList(_ disclosures: [AccessDisclosure]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(existing == nil ? t("quotaSources.editor.willDo") : t("quotaSources.editor.does"))
                .font(.system(size: 12, weight: .semibold))
            ForEach(disclosures) { d in
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: symbol(d.kind))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(color(d.kind))
                        .frame(width: 26, height: 26)
                        .background(RoundedRectangle(cornerRadius: 7).fill(color(d.kind).opacity(0.15)))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(d.title.text).font(.system(size: 11.5, weight: .medium)).textSelection(.enabled)
                        Text(d.detail.text).font(.system(size: 10.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            if let consented = existing?.consentedAt {
                Text(t("quotaSources.editor.consentedAt", [
                    "date": consented.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: I18n.shared.locale)),
                ])).font(.system(size: 10)).foregroundStyle(.secondary)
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
            field(t("quotaSources.editor.region")) {
                Picker("", selection: Binding(get: { regionID ?? descriptor.regions[0].id }, set: { regionID = $0 })) {
                    ForEach(descriptor.regions) { r in Text(r.name.text).tag(r.id) }
                }
                .labelsHidden().pickerStyle(.radioGroup)
                Text(t("quotaSources.editor.regionHint")).font(.system(size: 10)).foregroundStyle(.secondary)
            }
        }
        field(label) {
            SecureField(existing == nil ? placeholder : t("quotaSources.editor.keyUnchanged"), text: $key).textFieldStyle(.roundedBorder)
            HStack(spacing: 4) {
                Text(t("quotaSources.editor.keyStorage", ["host": currentHost])).font(.system(size: 10)).foregroundStyle(.secondary)
                if let helpURL { Link(t("quotaSources.editor.getKey"), destination: helpURL).font(.system(size: 10)) }
            }
        }
    }

    private var currentHost: String {
        // MiMo 的套餐 key 发到所选站点，按量付费的 key 发到 api.xiaomimimo.com：写两者共同的域名。
        if descriptor.id == "mimo" { return "xiaomimimo.com" }
        return descriptor.region(regionID)?.host ?? descriptor.apiHost ?? t("quotaSources.editor.providerHost")
    }

    private var refreshIntervalField: some View {
        field(t("settings.refresh.interval")) {
            Toggle(isOn: $useCustomInterval) {
                Text(useCustomInterval
                     ? t("quotaSources.editor.customInterval", ["count": customRefreshMinutes])
                     : t("quotaSources.editor.defaultInterval", ["count": store.defaultRefreshMinutes]))
                    .font(.system(size: 11.5))
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            if useCustomInterval {
                HStack(spacing: 10) {
                    Text(t("duration.compact.minutes", ["minutes": QuotaSource.refreshMinutesRange.lowerBound])).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                    Slider(
                        value: Binding(
                            get: { Double(customRefreshMinutes) },
                            set: { customRefreshMinutes = QuotaSource.clampMinutes(Int($0.rounded())) }
                        ),
                        in: Double(QuotaSource.refreshMinutesRange.lowerBound)...Double(QuotaSource.refreshMinutesRange.upperBound),
                        step: 1
                    )
                    Text(t("duration.compact.minutes", ["minutes": QuotaSource.refreshMinutesRange.upperBound])).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                    Stepper("", value: $customRefreshMinutes, in: QuotaSource.refreshMinutesRange)
                        .labelsHidden()
                        .controlSize(.small)
                }
            }
        }
    }

    // MARK: 关联的用量来源

    private var usageLinkField: some View {
        field(t("quotaSources.editor.usage")) {
            ForEach(usage.all()) { source in
                let owner = owner(of: source.id)
                Toggle(isOn: Binding(
                    get: { usageSourceIDs.contains(source.id) },
                    set: {
                        pickedUsage = true
                        if $0 { usageSourceIDs.insert(source.id) } else { usageSourceIDs.remove(source.id) }
                    }
                )) {
                    HStack(spacing: 6) {
                        ProviderLogoBadge(providerID: source.brandID, size: 16)
                        Text(source.name).font(.system(size: 11.5))
                        if let owner {
                            Text(t("quotaSources.editor.usageTaken", ["source": owner])).font(.system(size: 10)).foregroundStyle(.secondary)
                        } else if usage.disabled.contains(source.id) {
                            Text(t("quotaSources.editor.usageDisabled")).font(.system(size: 10)).foregroundStyle(.secondary)
                        }
                    }
                }
                .toggleStyle(.checkbox)
                .disabled(owner != nil)
            }
            Text(t("quotaSources.editor.usageHint", ["provider": descriptor.name]))
                .font(.system(size: 10)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    /// 同一厂商下已经关联了这个用量来源的另一个订阅。
    private func owner(of usageSourceID: String) -> String? {
        let links = store.usageLinks(usage)
        return store.entries.first {
            $0.id != existing?.id && $0.source.providerID == descriptor.id && links[$0.id]?.contains(usageSourceID) == true
        }?.title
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
            Button(t("common.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
            Spacer()
            if phase == .testing { ProgressView().controlSize(.small) }
            if case .failed = phase {
                Button(isAPIKey ? t("quotaSources.editor.saveAnyway") : t("quotaSources.editor.addAnyway")) { commit(makeSource(), secret: secret, snapshot: nil) }
            }
            Button(primaryTitle) { primary() }
                .keyboardShortcut(.defaultAction)
                .disabled(phase == .testing || (isAPIKey && existing == nil && trimmedKey.isEmpty))
        }
    }

    private var primaryTitle: String {
        if existing != nil { return t("common.save") }
        if case .failed = phase { return t("quotaSources.editor.retry") }
        return isAPIKey ? t("quotaSources.editor.verifyAndAdd") : t("quotaSources.editor.allowAndAdd")
    }

    private var trimmedKey: String { key.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// 编辑时留空表示不换 key。
    private var secret: String? { isAPIKey && !trimmedKey.isEmpty ? trimmedKey : nil }

    private func load() {
        regionID = existing?.regionID ?? descriptor.regions.first?.id
        options = existing?.options ?? [:]
        nickname = existing?.nickname ?? ""
        toolPath = existing?.toolPath ?? ""
        root = existing?.root ?? descriptor.defaultRoot ?? ""
        let minutes = existing == nil ? descriptor.suggestedRefreshMinutes : existing?.refreshMinutes
        useCustomInterval = minutes != nil
        customRefreshMinutes = QuotaSource.clampMinutes(minutes ?? store.defaultRefreshMinutes)
        if let existing {
            usageSourceIDs = Set(store.usageLinks(usage)[existing.id] ?? [])
        } else {
            usageSourceIDs = defaultUsage()
        }
    }

    private func makeSource() -> QuotaSource {
        let name = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        let path = toolPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let customRoot = root == descriptor.defaultRoot ?? "" ? nil : root
        return QuotaSource(
            id: existing?.id ?? UUID(),
            providerID: descriptor.id,
            nickname: name.isEmpty ? nil : name,
            regionID: descriptor.regions.isEmpty ? nil : regionID,
            options: options,
            toolPath: path.isEmpty ? nil : path,
            root: customRoot,
            refreshMinutes: useCustomInterval ? QuotaSource.clampMinutes(customRefreshMinutes) : nil,
            usageSourceIDs: UsageLink.isSupported(descriptor.id) ? usageSourceIDs.sorted() : nil,
            addedAt: existing?.addedAt ?? Date(),
            // 换了目录就是同意读另一个地方，重新记时间。
            consentedAt: isAPIKey ? nil : (existing?.root == customRoot ? existing?.consentedAt : nil) ?? Date()
        )
    }

    private func primary() {
        if existing != nil {
            commit(makeSource(), secret: secret, snapshot: nil)
            return
        }
        phase = .testing
        // 等结果时表单还能改：存的必须是验证过的这一组。
        let source = makeSource(), secret = secret
        Task {
            do {
                let snapshot = try await store.test(source, secret: secret)
                commit(source, secret: secret, snapshot: snapshot)
            } catch {
                phase = .failed(LocalizedMessage(error))
            }
        }
    }

    private func commit(_ source: QuotaSource, secret: String?, snapshot: ProviderSnapshot?) {
        do {
            if existing != nil {
                try store.update(source, secret: secret)
            } else {
                try store.add(source, secret: secret, snapshot: snapshot)
            }
            dismiss()
        } catch {
            phase = .failed(LocalizedMessage("quotaSources.editor.saveFailed", ["reason": LocalizedMessage(error)]))
        }
    }
}
