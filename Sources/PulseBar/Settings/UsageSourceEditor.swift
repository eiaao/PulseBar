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
    @State private var error: LocalizedMessage?

    init(state: AppState, existing: UsageSource?) {
        self.state = state
        self.existing = existing
        _path = State(initialValue: existing?.displayRoot ?? "")
        _name = State(initialValue: existing?.name ?? "")
        _brandID = State(initialValue: existing?.brandID ?? "claude")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(existing == nil ? t("usageSources.editor.addTitle") : t("usageSources.editor.editTitle")).font(.system(size: 15, weight: .bold))
            field(t("usageSources.editor.directory")) {
                if existing == nil {
                    HStack {
                        TextField(t("usageSources.editor.directoryExample"), text: $path).textFieldStyle(.roundedBorder)
                        Button(t("usageSources.editor.choose"), action: choose)
                    }
                    hint(t("usageSources.editor.directoryHint"))
                } else {
                    Text(path).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                    hint(t("usageSources.editor.directoryFixed"))
                }
            }
            field(t("usageSources.editor.name")) {
                TextField(defaultName, text: $name).textFieldStyle(.roundedBorder)
            }
            field(t("usageSources.editor.icon")) {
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
                Label(error.text, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11.5)).foregroundStyle(Theme.amber)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button(t("common.cancel"), action: { dismiss() }).keyboardShortcut(.cancelAction)
                Button(existing == nil ? t("common.add") : t("common.save"), action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(path.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 440)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var defaultName: String {
        path.isEmpty ? t("usageSources.editor.defaultName") : (path as NSString).lastPathComponent
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.showsHiddenFiles = true // 这类目录通常以点开头
        panel.directoryURL = .homeDirectory
        panel.prompt = t("usageSources.editor.choosePrompt")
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
            self.error = LocalizedMessage(error)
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
