import AppKit
import SwiftUI

@main
enum Main {
    @MainActor
    static func main() {
        // 要赶在任何地方读设置之前。截图、换了标识的测试包不迁移，不读写正式的设置。
        if Bundle.main.bundleIdentifier == LegacyPreferences.appID, !CommandLine.arguments.contains("--snapshot") { LegacyPreferences.migrate() }
        PulseBarApp.main()
    }
}

struct PulseBarApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        Settings {
            EmptyView()
        }
        .commands {
            // 系统自带的“设置”会打开上面那个空窗口，换成我们自己的。
            CommandGroup(replacing: .appSettings) {
                Button(t("menu.settings")) { SettingsWindow.show() }.keyboardShortcut(",")
                Button(t("menu.closeWindow")) { NSApp.keyWindow?.performClose(nil) }.keyboardShortcut("w")
            }
        }
    }

    /// 切换语言后调用：应用不在前台时 SwiftUI 不更新菜单，只能直接改。
    @MainActor
    static func updateMenuTitles() {
        for item in NSApp.mainMenu?.items.first?.submenu?.items ?? [] {
            switch item.keyEquivalent {
            case ",": item.title = t("menu.settings")
            case "w": item.title = t("menu.closeWindow")
            default: continue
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
            if let flag = args.firstIndex(of: "--lang") {
                let language = flag + 1 < args.count ? args[flag + 1] : ""
                let allowed = Catalog.languages + [Catalog.pseudo]
                guard allowed.contains(language) else {
                    FileHandle.standardError.write(Data("--lang must be one of: \(allowed.joined(separator: ", "))\n".utf8))
                    exit(64)
                }
                I18n.shared.preview(language)
            }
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

        // 截图时异步任务跑不起来，详情页要的数据先读好。
        for entry in state.entries { await state.loadTrend(for: entry) }

        // 1. 额度页
        state.selectedTab = .quotas
        save(PopoverRootView(state: state), to: outputDirectory.appendingPathComponent("quotas.png"))

        // 1b. 第一个来源的详情页；弹窗高度固定，每个来源另外单独截全 + 添加额度来源
        if let first = state.subscriptionEntries.first {
            save(PopoverRootView(state: state, quotaSelection: first.id), to: outputDirectory.appendingPathComponent("quota_detail.png"))
        }
        for entry in state.entries {
            save(QuotasTabView(state: state, selectedID: entry.id).background(Theme.canvasTop),
                 to: outputDirectory.appendingPathComponent("quota_detail_\(entry.source.providerID)_full.png"), size: NSSize(width: 408, height: 1700))
            if let trend = state.trends[entry.id] {
                let now = Date()
                if trend.linked?.since != nil {
                    for range in LinkedUsage.Range.allCases {
                        state.detailRange = range
                        save(LinkedUsageCard(state: state, entry: entry, data: trend, now: now).padding(14).frame(width: 408, height: 440, alignment: .top).background(Theme.canvasTop),
                             to: outputDirectory.appendingPathComponent("quota_usage_\(entry.source.providerID)_\(range.rawValue).png"), size: NSSize(width: 408, height: 440))
                    }
                    state.detailRange = .sevenDays
                }
                save(QuotaTrendCard(state: state, entry: entry, data: trend, now: now, range: .thirtyDays, hoveredTime: now.addingTimeInterval(-10 * 86400))
                        .padding(14).background(Theme.canvasTop),
                     to: outputDirectory.appendingPathComponent("quota_trend_\(entry.source.providerID)_30d.png"), size: NSSize(width: 408, height: 440))
                save(QuotaTrendCard(state: state, entry: entry, data: trend, now: now, showsCost: true).padding(14).background(Theme.canvasTop),
                     to: outputDirectory.appendingPathComponent("quota_trend_\(entry.source.providerID)_cost.png"), size: NSSize(width: 408, height: 440))
                if trend.pointEstimates.values.contains(where: { $0.comparison != nil }) {
                    save(QuotaTrendCard(state: state, entry: entry, data: trend, now: now, showsComparison: true).padding(14).fixedSize(horizontal: false, vertical: true).frame(width: 408, height: 660, alignment: .top).background(Theme.canvasTop),
                         to: outputDirectory.appendingPathComponent("quota_trend_\(entry.source.providerID)_change.png"), size: NSSize(width: 408, height: 660))
                }
            }
        }
        save(QuotasTabView(state: state).background(Theme.canvasTop), to: outputDirectory.appendingPathComponent("quotas_full.png"),
             size: NSSize(width: 408, height: 760))
        if let claude = ProviderRegistry.provider("claude"), let kimi = ProviderRegistry.provider("kimi") {
            save(QuotaSourceEditor(store: state.quotaStore, usage: state.usageSources, descriptor: claude.descriptor, existing: nil),
                 to: outputDirectory.appendingPathComponent("quota_add_claude.png"), size: NSSize(width: 480, height: 600))
            save(QuotaSourceEditor(store: state.quotaStore, usage: state.usageSources, descriptor: kimi.descriptor, existing: nil),
                 to: outputDirectory.appendingPathComponent("quota_add_kimi.png"), size: NSSize(width: 480, height: 600))
        }

        // 1c. 重置卡：详情页的卡片和列表磁贴里的标签（光彩由系统合成，截图里是静止的）
        if let claude = ProviderRegistry.provider("claude") {
            let now = Date()
            let credits = [
                ResetCredit(label: LocalizedMessage("provider.credit.weeklyReset"), count: 2, expiresAt: now.addingTimeInterval(20 * 86400),
                            refills: LocalizedMessage("provider.credit.refillsBoth")),
                ResetCredit(label: LocalizedMessage("provider.credit.fiveHourReset"), count: 1, expiresAt: now.addingTimeInterval(86400), refills: nil),
            ]
            var snapshot = ProviderSnapshot(plan: "MAX", fetchedAt: now)
            snapshot.windows = [
                QuotaWindow(id: "5h", label: LocalizedMessage("window.fiveHour"), usedPercent: 38, resetsAt: now.addingTimeInterval(7200), duration: 5 * 3600),
                QuotaWindow(id: "week", label: LocalizedMessage("window.weekly"), usedPercent: 61, resetsAt: now.addingTimeInterval(3 * 86400), duration: 7 * 86400),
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
        state.usagePeriod = .recent(.today)
        save(PopoverRootView(state: state), to: outputDirectory.appendingPathComponent("usage_today.png"))
        state.usagePeriod = .recent(.sevenDays)
        save(PopoverRootView(state: state), to: outputDirectory.appendingPathComponent("usage_7d.png"))
        // 弹窗高度固定，下半部分单独截全。
        save(UsageTabView(state: state).background(Theme.canvasTop), to: outputDirectory.appendingPathComponent("usage_7d_full.png"),
             size: NSSize(width: 408, height: 1560))

        // 3. 用量页：30 天
        state.usagePeriod = .recent(.thirtyDays)
        save(PopoverRootView(state: state), to: outputDirectory.appendingPathComponent("usage_30d.png"))
        // 只看用量最多的那个项目
        if let project = state.usage.projects(last: 30).first?.project {
            state.usageProject = project
            await state.refreshUsage()
            save(PopoverRootView(state: state), to: outputDirectory.appendingPathComponent("usage_project.png"))
            save(UsageTabView(state: state).background(Theme.canvasTop), to: outputDirectory.appendingPathComponent("usage_project_full.png"),
                 size: NSSize(width: 408, height: 1560))
            state.usageProject = nil
            await state.refreshUsage()
        }

        // 4. 配置窗口：各页和添加页，默认大小和最小窗口各一张；添加页和关于页再截一张全的
        for (destination, name) in SettingsPane.allCases.map({ (SettingsDestination.pane($0), $0.rawValue) }) + [(.addSubscription, "add")] {
            let router = SettingsRouter()
            router.open(destination)
            for (suffix, size) in [("", NSSize(width: 740, height: 600)), ("_min", NSSize(width: 680, height: 460))] + (["add", "about"].contains(name) ? [("_full", NSSize(width: 740, height: 1240))] : []) {
                save(SettingsView(state: state, router: router), to: outputDirectory.appendingPathComponent("settings_\(name)\(suffix).png"), size: size)
            }
        }

        // 5. 状态栏图像
        let strip = StatusStrip.draw([
            .quota(providerID: "codex", remaining: 59), .quota(providerID: "antigravity", remaining: 46), .quota(providerID: "claude", remaining: 12),
            .metric(value: "939.6M", name: t("statusBar.today")), .metric(value: "724.8K", name: "TPM"), .metric(value: "2.9", name: "RPM"),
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
        let hosting = NSHostingView(rootView: view.usesInterfaceTypesetting().environment(\.colorScheme, isDark ? .dark : .light))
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
