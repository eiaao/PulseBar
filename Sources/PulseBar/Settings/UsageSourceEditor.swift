import AppKit
import SwiftUI

extension UsageSource {
    var displayRoot: String { (root as NSString).abbreviatingWithTildeInPath }
}

struct UsageSourceEditor: View {
    let state: AppState
    let existing: UsageSource?
    @Environment(\.dismiss) private var dismiss

    @State private var path: String
    @State private var name: String
    @State private var brandID: String
    @State private var error: String?

    init(state: AppState, existing: UsageSource?) {
        self.state = state
        self.existing = existing
        _path = State(initialValue: existing?.displayRoot ?? "")
        _name = State(initialValue: existing?.name ?? "")
        _brandID = State(initialValue: existing?.brandID ?? "claude")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(existing == nil ? "添加用量来源" : "编辑用量来源").font(.system(size: 15, weight: .bold))
            field("目录") {
                if existing == nil {
                    HStack {
                        TextField("例如 ~/.glm-claude", text: $path).textFieldStyle(.roundedBorder)
                        Button("选择…", action: choose)
                    }
                    hint("Claude Code 的数据目录，里面要有 projects 文件夹。只读 projects 里的日志，不读设置和密钥。")
                } else {
                    Text(path).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                    hint("目录不能改。要换目录请另外添加一个来源。")
                }
            }
            field("名称") {
                TextField(defaultName, text: $name).textFieldStyle(.roundedBorder)
            }
            field("图标") {
                HStack(spacing: 8) {
                    ForEach(ProviderBrands.ids, id: \.self) { id in
                        Button { brandID = id } label: {
                            ProviderLogoBadge(providerID: id, size: 30)
                                .padding(3)
                                .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    .strokeBorder(brandID == id ? Theme.cyan : .clear, lineWidth: 1.5))
                        }
                        .buttonStyle(.plain)
                        .help(id)
                    }
                }
            }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11.5)).foregroundStyle(Theme.amber)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("取消", action: { dismiss() }).keyboardShortcut(.cancelAction)
                Button(existing == nil ? "添加" : "保存", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(path.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 440)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var defaultName: String {
        path.isEmpty ? "默认用目录名" : (path as NSString).lastPathComponent
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.showsHiddenFiles = true // 这类目录通常以点开头
        panel.directoryURL = .homeDirectory
        panel.prompt = "选择"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        path = (url.path as NSString).abbreviatingWithTildeInPath
        error = nil
    }

    private func save() {
        do {
            if let existing {
                try state.updateUsageSource(existing.id, name: name, brandID: brandID)
            } else {
                try state.addUsageSource(path: path, name: name, brandID: brandID)
            }
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func field(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 12, weight: .semibold))
            content()
        }
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(.system(size: 10.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}
