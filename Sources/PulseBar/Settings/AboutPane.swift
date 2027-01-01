import AppKit
import SwiftUI

/// 设置 → 关于与更新。
struct AboutPane: View {
    @Bindable var state: AppState
    @State private var copied: Bool?

    private let repository = URL(string: "https://github.com/eiaao/PulseBar")!

    var body: some View {
        let updates = state.updates
        let website = I18n.shared.current.hasPrefix("zh") ? "https://pulsebar.top/zh/" : "https://pulsebar.top/"
        SettingsPage(title: t("settings.pane.about")) {
        } content: {
            SettingsGroup {
                HStack(spacing: 12) {
                    AppMark(size: 36)
                    SettingsRow(title: "PulseBar \(updates.current.text)", detail: updateDetail) {
                        HStack(spacing: 8) {
                            if updates.phase == .checking { ProgressView().controlSize(.small) }
                            if let version = updates.available {
                                Button(t("settings.update.notes")) { NSWorkspace.shared.open(AppUpdater.releasePage(version)) }.controlSize(.small).fixedSize()
                                UpdateButton(updates: updates)
                            } else {
                                link(t("settings.about.currentNotes"), AppUpdater.releasePage(updates.current))
                                Button(t("settings.update.check")) { updates.check() }.controlSize(.small).fixedSize().disabled(updates.phase != .idle)
                            }
                        }
                    }
                }
                if let failure = updates.checkFailure {
                    SettingsProblem(text: t("settings.update.failed", ["reason": failure])) {}
                }
                if let failure = updates.installFailure {
                    SettingsProblem(text: t("popover.updateFailed", ["reason": failure])) {}
                }
                SettingsRow(title: t("settings.update.automatic"), detail: t("settings.update.automaticDetail")) {
                    Toggle(t("settings.update.automatic"), isOn: Bindable(updates).isAutomatic).labelsHidden().toggleStyle(.switch).controlSize(.small)
                }
            }
            SettingsGroup(title: t("settings.about.project")) {
                links {
                    link(t("settings.about.website"), URL(string: website)!, icon: "globe")
                    link("X · @aming_ai", URL(string: "https://x.com/aming_ai")!)
                    link(t("settings.about.source"), repository, icon: "chevron.left.forwardslash.chevron.right")
                }
                SettingsRow(title: t("settings.about.like")) {
                    Link(destination: repository) {
                        HStack(spacing: 6) {
                            Image(systemName: "star.fill")
                            Text(t("settings.about.star"))
                            Image(systemName: "arrow.up.right").font(.system(size: 10, weight: .bold))
                        }
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color(red: 0.19, green: 0.13, blue: 0.03))
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color(red: 1, green: 230 / 255, blue: 163 / 255)))
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                }
            }
            SettingsGroup(title: t("settings.about.help")) {
                links {
                    link(t("settings.about.guide"), URL(string: website + "tools/#providers")!, icon: "book")
                    link(t("settings.about.faq"), URL(string: website + "faq/")!, icon: "questionmark.circle")
                    link(t("settings.about.privacy"), URL(string: website + "privacy/")!, icon: "lock.shield")
                }
                SettingsRow(title: t("settings.about.feedback"), detail: feedbackDetail) {
                    HStack(spacing: 10) {
                        Button(t("settings.about.copy")) { copyVersion() }.controlSize(.small).fixedSize()
                        link(t("settings.about.issues"), repository.appending(path: "issues"))
                    }
                }
                .task(id: copied) {
                    guard copied != nil else { return }
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                    copied = nil
                }
            }
            SettingsGroup(title: t("settings.statusFile.group")) {
                SettingsRow(title: t("settings.statusFile.title"), detail: statusDetail) {
                    HStack(spacing: 8) {
                        if state.writesStatusFile || state.statusFileError != nil {
                            Button(t("settings.statusFile.reveal")) { NSWorkspace.shared.activateFileViewerSelecting([state.statusFileURL]) }.controlSize(.small).fixedSize()
                        }
                        Toggle(t("settings.statusFile.title"), isOn: $state.writesStatusFile).labelsHidden().toggleStyle(.switch).controlSize(.small)
                    }
                }
                if let problem = state.statusFileError {
                    SettingsProblem(text: problem.text) {}
                }
                CLISettingsRow()
            }
        }
    }

    private var statusDetail: String {
        let balances = state.writesStatusFile && !state.includesStatusBalances
            ? t("settings.statusFile.legacy") : t("settings.statusFile.quota")
        return t("settings.statusFile.detail") + "\n" + balances
    }

    /// 长译文在窄窗口换行，保留完整链接名。
    private func links(@ViewBuilder content: () -> some View) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                Group(subviews: content()) { items in
                    ForEach(items) { item in
                        if item.id != items.first?.id { Spacer(minLength: 0) }
                        item
                    }
                }
            }
            VStack(alignment: .leading, spacing: 10) { content() }
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func link(_ text: String, _ url: URL, icon: String? = nil) -> some View {
        Link(destination: url) {
            HStack(spacing: 5) {
                if let icon { Image(systemName: icon) }
                Text(text)
                Image(systemName: "arrow.up.right").font(.system(size: 10, weight: .semibold))
            }
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(Theme.cyan)
        }
        .buttonStyle(.plain)
        .fixedSize()
    }

    private var feedbackDetail: String {
        guard let copied else { return t("settings.about.feedbackDetail") }
        return copied ? t("settings.about.copied") : t("settings.about.copyFailed")
    }

    private func copyVersion() {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif
        let text = "PulseBar \(state.updates.current.text) · macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion) · \(arch)"
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        copied = pasteboard.setString(text, forType: .string)
    }

    /// 只有查成的那次才说得出是不是最新，时间一起写上。
    private var updateDetail: String {
        if let progress = state.updates.progressText { return progress }
        guard let checkedAt = state.updates.checkedAt else { return t("settings.update.never") }
        let time = "\(DateText.day(checkedAt, state.calendar)) \(DateText.time(checkedAt, state.calendar))"
        return if let version = state.updates.available {
            t("settings.update.available", ["version": version.text, "time": time])
        } else {
            t("settings.update.upToDate", ["time": time])
        }
    }
}

private struct CLISettingsRow: View {
    @Environment(\.controlActiveState) private var controlActiveState
    private let command = CLIRegistration()
    @State private var state = CLIRegistration().state
    @State private var failed = false

    var body: some View {
        SettingsRow(title: "pulsebar quota", detail: t("settings.cli.detail")) {
            Button(state == .installed ? t("settings.cli.remove") : t("settings.cli.install")) {
                do {
                    if state == .installed { try command.remove() }
                    else { try command.install() }
                    failed = false
                } catch {
                    failed = true
                }
                state = command.state
            }
            .controlSize(.small).fixedSize()
            .disabled(state == .conflict || state == .unavailable)
        }
        .task(id: controlActiveState) { state = command.state }
        if state == .conflict {
            SettingsProblem(text: t("settings.cli.conflict")) {}
        } else if failed || state == .unavailable {
            SettingsProblem(text: t("settings.cli.failed")) {}
        }
    }
}
