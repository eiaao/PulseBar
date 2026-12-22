import AppKit
import SwiftUI

@main
struct PulseBarApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        Settings {
            EmptyView()
        }
        .commands {
            // 系统自带的“设置”会打开上面那个空窗口，换成我们自己的。
            CommandGroup(replacing: .appSettings) {
                Button("配置…") { SettingsWindow.show() }.keyboardShortcut(",")
                Button("关闭窗口") { NSApp.keyWindow?.performClose(nil) }.keyboardShortcut("w")
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let state = AppState()
    private var menuBarController: MenuBarController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let args = CommandLine.arguments
        if let idx = args.firstIndex(of: "--snapshot"), idx + 1 < args.count {
            let outDir = URL(fileURLWithPath: args[idx + 1], isDirectory: true)
            Task { @MainActor in
                await Snapshotter.captureAll(state: state, outputDirectory: outDir)
                NSApp.terminate(nil)
            }
            return
        }

        NSApp.setActivationPolicy(.accessory)
        menuBarController = MenuBarController(state: state)
        state.start()
    }
}

@MainActor
enum Snapshotter {
    /// `--light`：渲染浅色，默认深色。
    private static let isDark = !CommandLine.arguments.contains("--light")

    static func captureAll(state: AppState, outputDirectory: URL) async {
        try? FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        // 只更新本地用量：截图不能替用户读凭证、发请求。
        await state.refreshUsage()

        // 1. 额度页
        state.selectedTab = .quotas
        save(PopoverRootView(state: state), to: outputDirectory.appendingPathComponent("quotas.png"))

        // 1b. 额度详情页（第一个来源）+ 添加额度来源
        if let first = state.quotaStore.subscriptionEntries.first {
            save(PopoverRootView(state: state, quotaSelection: first.id), to: outputDirectory.appendingPathComponent("quota_detail.png"))
        }
        if let claude = ProviderRegistry.provider("claude"), let kimi = ProviderRegistry.provider("kimi") {
            save(QuotaSourceEditor(store: state.quotaStore, descriptor: claude.descriptor, existing: nil),
                 to: outputDirectory.appendingPathComponent("quota_add_claude.png"), size: NSSize(width: 480, height: 540))
            save(QuotaSourceEditor(store: state.quotaStore, descriptor: kimi.descriptor, existing: nil),
                 to: outputDirectory.appendingPathComponent("quota_add_kimi.png"), size: NSSize(width: 480, height: 540))
        }

        // 1c. 重置卡：详情页的卡片和列表磁贴里的标签（光彩由系统合成，截图里是静止的）
        if let claude = ProviderRegistry.provider("claude") {
            let now = Date()
            let credits = [
                ResetCredit(label: "每周额度重置", count: 2, expiresAt: now.addingTimeInterval(20 * 86400), refills: "5 小时、每周额度"),
                ResetCredit(label: "5 小时额度重置", count: 1, expiresAt: now.addingTimeInterval(86400), refills: nil),
            ]
            var snapshot = ProviderSnapshot(plan: "MAX", fetchedAt: now)
            snapshot.windows = [
                QuotaWindow(id: "5h", label: "5 小时", usedPercent: 38, resetsAt: now.addingTimeInterval(7200), duration: 5 * 3600),
                QuotaWindow(id: "week", label: "每周", usedPercent: 61, resetsAt: now.addingTimeInterval(3 * 86400), duration: 7 * 86400),
            ]
            snapshot.resetCredits = credits
            let source = QuotaSource(id: UUID(), providerID: "claude", options: [:], addedAt: now)
            let entry = QuotaStore.Entry(source: source, provider: claude, state: QuotaStore.SourceState(snapshot: snapshot), effectiveRefreshMinutes: 2)
            let sample = VStack(spacing: 16) {
                HStack(spacing: 10) {
                    ForEach(Array(credits.enumerated()), id: \.offset) { i, credit in
                        ResetCreditCard(credit: credit, brandID: "claude", hue: [0.58, 0.78][i], now: now)
                    }
                }
                QuotaTile(entry: entry, now: now).frame(width: 190, height: 130)
            }
            save(sample.padding(20).background(Theme.canvasTop), to: outputDirectory.appendingPathComponent("reset_cards.png"),
                 size: NSSize(width: 386, height: 290))
        }

        // 2. 用量：来源编辑框、今天、7 天
        save(UsageSourceEditor(state: state, existing: nil), to: outputDirectory.appendingPathComponent("usage_source_add.png"),
             size: NSSize(width: 440, height: 350))
        state.selectedTab = .usage
        state.selectedRange = .today
        save(PopoverRootView(state: state), to: outputDirectory.appendingPathComponent("usage_today.png"))
        state.selectedRange = .sevenDays
        save(PopoverRootView(state: state), to: outputDirectory.appendingPathComponent("usage_7d.png"))
        // 弹窗高度固定，下半部分单独截全。
        save(UsageTabView(state: state).background(Theme.canvasTop), to: outputDirectory.appendingPathComponent("usage_7d_full.png"),
             size: NSSize(width: 408, height: 1300))

        // 3. 用量页：30 天
        state.selectedRange = .thirtyDays
        save(PopoverRootView(state: state), to: outputDirectory.appendingPathComponent("usage_30d.png"))

        // 4. 配置窗口的三页
        for (pane, name) in [(SettingsPane.general, "general"), (.quota, "quota"), (.usage, "usage")] {
            let router = SettingsRouter()
            router.pane = pane
            save(SettingsView(state: state, router: router), to: outputDirectory.appendingPathComponent("settings_\(name).png"),
                 size: NSSize(width: 740, height: pane == .quota ? 1100 : 600)) // 额度来源较长，截全
        }

        // 5. 状态栏图像
        let strip = StatusStrip.draw([
            .quota(providerID: "codex", remaining: 59), .quota(providerID: "antigravity", remaining: 46), .quota(providerID: "claude", remaining: 12),
            .metric(value: "939.6M", name: "今日"), .metric(value: "724.8K", name: "TPM"), .metric(value: "2.9", name: "RPM"),
        ], onDark: isDark)
        let barPreview = HStack(spacing: 14) {
            Text("macOS Menu Bar")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            Spacer()
            Image(nsImage: strip)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .frame(width: 408)
        .background(Color(white: isDark ? 0.13 : 0.93))
        save(barPreview, to: outputDirectory.appendingPathComponent("menubar.png"), size: NSSize(width: 408, height: 36))
    }

    private static func save<V: View>(_ view: V, to url: URL, size: NSSize = NSSize(width: 408, height: 560)) {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        window.backgroundColor = .clear
        let hosting = NSHostingView(rootView: view.environment(\.colorScheme, isDark ? .dark : .light))
        hosting.frame = NSRect(origin: .zero, size: size)
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(1.6))

        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { return }
        try? png.write(to: url)
    }
}
