import SwiftUI

/// 从订阅页进来：按类列出能添加的厂商，点一家打开添加窗口。
struct AddSubscriptionPane: View {
    let store: QuotaStore
    let usage: UsageSourceConfig
    let back: () -> Void
    @State private var query = ""
    @FocusState private var isSearchFocused: Bool
    @State private var adding: ProviderDescriptor?
    @State private var isAdded = false
    /// 打开这一页时，这台电脑上装了哪些读本机登录的工具。
    @State private var installed: [ProviderDescriptor] = []

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        let all = ProviderRegistry.all.map(\.descriptor), matches = all.filter { $0.matches(query) }
        SettingsPage(title: t("quotaSources.add"), subtitle: t("quotaSources.add.subtitle"), back: (t("quotaSources.add.back"), back),
                     pinned: AnyView(searchField(count: all.count))) {
        } content: {
            let found = installed.filter { count($0) == 0 }
            if trimmedQuery.isEmpty, !found.isEmpty {
                section(t("quotaSources.found"), note: t("quotaSources.found.note"), found) { _ in t("quotaSources.found.installed") }
            }
            ForEach(ProviderDescriptor.Category.allCases, id: \.self) { category in
                let items = matches.filter { $0.category == category }
                if !items.isEmpty {
                    section(t("quotaSources.category.\(category.rawValue)"), note: t("quotaSources.category.count", ["count": items.count]), items) {
                        t($0.readsLocalLogin ? "quotaSources.readsLocalLogin" : "quotaSources.needsKey")
                    }
                }
            }
            if matches.isEmpty {
                Text(t("quotaSources.noMatch", ["query": trimmedQuery]))
                    .font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                    .frame(maxWidth: .infinity).padding(.vertical, 40)
            }
        }
        .onAppear { installed = all.filter { $0.readsLocalLogin && $0.isInstalled } }
        // 刚出现时输入框还没进窗口，要等这一轮布局完才能拿到焦点。
        .task { isSearchFocused = true }
        // Esc 先清空，已经空了就返回；焦点不在输入框里也一样。
        .onExitCommand { if query.isEmpty { back() } else { query = "" } }
        // 等窗口收起再回到列表，否则它会跟着这一页一起突然消失。
        .sheet(item: $adding, onDismiss: { if isAdded { back() } }) { descriptor in
            QuotaSourceEditor(store: store, usage: usage, descriptor: descriptor, existing: nil) { isAdded = true }
        }
    }

    private func count(_ descriptor: ProviderDescriptor) -> Int { store.sources.count { $0.providerID == descriptor.id } }

    private func section(_ title: String, note: String, _ items: [ProviderDescriptor], detail: @escaping (ProviderDescriptor) -> String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsHeading(title: title, note: note)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 190), spacing: 8)], spacing: 8) {
                ForEach(items, id: \.id) { item in
                    ProviderTile(descriptor: item, detail: detail(item), count: count(item)) { adding = item }
                }
            }
        }
    }

    private func searchField(count: Int) -> some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass").font(.system(size: 11.5)).foregroundStyle(Theme.textMuted)
            TextField(t("quotaSources.add.search", ["count": count]), text: $query)
                .textFieldStyle(.plain).font(.system(size: 12.5))
                .focused($isSearchFocused)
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
}

extension ProviderDescriptor: Identifiable {}

/// 一家厂商，整块可点。能读到什么、有哪些站点写在悬停提示里。
private struct ProviderTile: View {
    let descriptor: ProviderDescriptor
    let detail: String
    /// 已经添加了几个。
    let count: Int
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                ProviderLogoBadge(providerID: descriptor.brandID, size: 24)
                VStack(alignment: .leading, spacing: 1) {
                    Text(descriptor.name).font(.system(size: 12.5, weight: .medium)).foregroundStyle(Theme.textPrimary).lineLimit(1).minimumScaleFactor(0.85)
                    // 已经添加的写在这里，右边的加号留着：还能再加一个账号。
                    Text(count > 0 ? t("quotaSources.addedCount", ["count": count]) : detail)
                        .font(.system(size: 10.5, weight: count > 0 ? .medium : .regular)).foregroundStyle(count > 0 ? Theme.emerald : Theme.textSecondary)
                        .lineLimit(1).minimumScaleFactor(0.85)
                }
                Spacer(minLength: 0)
                Image(systemName: "plus").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.cyan)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Theme.ink(isHovered ? 0.05 : 0)))
            .instrumentCard(padding: 0, cornerRadius: 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(tip)
        .accessibilityElement(children: .combine)
    }

    private var tip: String {
        ([descriptor.summary.text] + descriptor.regions.map(\.name.text) + (count > 0 ? [t("quotaSources.addAnother")] : [])).joined(separator: "\n")
    }
}
