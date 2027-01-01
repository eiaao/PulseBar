import AppKit
import SwiftUI

/// 两种接入方式共用一个弹框：
/// - 读取本机凭证：先列出会读什么，用户点“允许并添加”才第一次读取。
/// - 填 key：用户自己填，点“验证并添加”试拉一次。
/// 验证失败可以重试、仍然添加或取消。编辑时直接保存，由刷新显示结果。
struct QuotaSourceEditor: View {
    let store: QuotaStore
    let usage: UsageSourceConfig
    let descriptor: ProviderDescriptor
    let existing: QuotaSource?
    /// 新来源存好以后调用。
    var onAdded: () -> Void = {}
    var initiallyShowsAdvanced = false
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
    /// 用户自己勾选过关联（包括以前）：换目录不再改动它，保存的就是界面上勾的。没勾选过就不存，以后新加的用量来源也按默认关联。
    @State private var pickedUsage = false
    @State private var showsDetails = false
    @State private var showsAdvanced = false
    @State private var phase = Phase.editing
    @State private var verification: Task<Void, Never>?

    enum Phase: Equatable {
        case editing, testing
        case failed(LocalizedMessage)
    }

    private var isAPIKey: Bool { !descriptor.readsLocalLogin }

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
                    field(t("quotaSources.editor.name")) {
                        TextField(descriptor.name, text: $nickname).textFieldStyle(.roundedBorder)
                        Text(t("quotaSources.editor.nameHint")).font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                    advancedSection
                }
                .padding(.trailing, 4)
                .disabled(phase == .testing)
            }
            // 跟着内容变高，到顶以后才滚动。
            .frame(maxHeight: 470)
            .fixedSize(horizontal: false, vertical: true)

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
        .frame(width: 480)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear(perform: load)
        .onDisappear { verification?.cancel() }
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

    // MARK: 读取本机凭证：人话摘要 + 折叠读取明细

    private func consentList(_ disclosures: [AccessDisclosure]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(existing == nil ? t("quotaSources.editor.willDo") : t("quotaSources.editor.does"))
                .font(.system(size: 12, weight: .semibold))
            Text(t("quotaSources.editor.consentSummary"))
                .font(.system(size: 11.5)).foregroundStyle(.secondary).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            if !disclosures.isEmpty {
                Button { withAnimation(.snappy(duration: 0.2)) { showsDetails.toggle() } } label: {
                    HStack(spacing: 4) {
                        Text(t("quotaSources.editor.readDetails")).font(.system(size: 11, weight: .medium))
                        Image(systemName: "chevron.right").font(.system(size: 9.5, weight: .semibold))
                            .rotationEffect(.degrees(showsDetails ? 90 : 0))
                    }
                    .foregroundStyle(Theme.cyan)
                }
                .buttonStyle(.plain)
                if showsDetails {
                    VStack(alignment: .leading, spacing: 10) {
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
                    }
                    .padding(.top, 2)
                }
            }
            if let consented = existing?.consentedAt {
                Text(t("quotaSources.editor.consentedAt", [
                    "date": consented.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: I18n.shared.locale)),
                ])).font(.system(size: 10)).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.ink(0.04))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.ink(0.08))))
    }

    private var advancedSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button { withAnimation(.snappy(duration: 0.2)) { showsAdvanced.toggle() } } label: {
                HStack(spacing: 5) {
                    Text(t("quotaSources.editor.advanced")).font(.system(size: 12, weight: .medium))
                    Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                        .rotationEffect(.degrees(showsAdvanced ? 90 : 0))
                    Spacer(minLength: 0)
                }
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if showsAdvanced {
                VStack(alignment: .leading, spacing: 14) {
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
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10).fill(Theme.ink(0.03))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.ink(0.07))))
            }
        }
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
            if let note = descriptor.keyNote { Text(note.text).font(.system(size: 10)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
        }
    }

    private var currentHost: String { descriptor.apiHost ?? descriptor.region(regionID)!.host }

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
            ForEach(UsageLink.linkable(descriptor.id, usage.all())) { source in
                let owner = owner(of: source)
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
                            Text(t("quotaSources.editor.usageTaken", ["source": owner.title])).font(.system(size: 10)).foregroundStyle(.secondary)
                        } else if usage.disabled.contains(source.id) {
                            Text(t("quotaSources.editor.usageDisabled")).font(.system(size: 10)).foregroundStyle(.secondary)
                        }
                    }
                }
                .toggleStyle(.checkbox)
                .disabled(owner?.source.usageSourceIDs != nil) // 默认关联的可以改选过来，选过的要先在那边取消
            }
            Text(t("quotaSources.editor.usageHint", ["provider": descriptor.name]))
                .font(.system(size: 10)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    /// 同一系列里已经关联了这个用量来源的另一个订阅。
    private func owner(of usageSource: UsageSource) -> QuotaStore.Entry? {
        let links = store.usageLinks(usage)
        return store.entries.first {
            $0.id != existing?.id && links[$0.id]?.contains(usageSource.id) == true && UsageLink.family($0.source.providerID) == UsageLink.family(descriptor.id)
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
            Button(t("common.cancel")) {
                verification?.cancel() // 收起窗口有动画，不能等到消失才取消。
                dismiss()
            }
            .keyboardShortcut(.cancelAction)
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
        if initiallyShowsAdvanced { showsAdvanced = true }
        if let existing {
            usageSourceIDs = Set(store.usageLinks(usage)[existing.id] ?? [])
            pickedUsage = existing.usageSourceIDs != nil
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
            usageSourceIDs: pickedUsage ? usageSourceIDs.sorted() : nil,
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
        let source = makeSource(), secret = secret
        verification = Task {
            do {
                let snapshot = try await store.test(source, secret: secret)
                if Task.isCancelled { return }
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
                onAdded()
            }
            dismiss()
        } catch {
            phase = .failed(LocalizedMessage("quotaSources.editor.saveFailed", ["reason": LocalizedMessage(error)]))
        }
    }
}
