import AppKit
import SwiftUI
import Testing
@testable import PulseBar

@Suite struct ProviderCatalogTests {
    /// 每家归在用户会去找的那一类；新增来源时在这里补上。
    @Test func everyProviderIsInItsCategory() {
        let groups = Dictionary(grouping: ProviderRegistry.all.map(\.descriptor), by: \.category).mapValues { $0.map(\.id) }
        #expect(groups == [
            .codingTool: ["claude", "codex", "antigravity", "grokbot", "grokcli", "copilot", "factory", "opencodego", "commandcode", "qoder", "muse"],
            .chinaPlan: ["kimi", "glm", "minimax", "mimo", "ark", "stepfun", "bailian", "qwencloud"],
            .modelAPI: ["openaiapi", "claudeapi", "moonshot", "deepseek", "openrouter", "ollama", "mistral", "xai", "sakana"],
        ])
    }

    /// 读本机登录的来源都要能判断装没装，否则永远不会出现在“在这台电脑上找到”里。
    @Test func everyLocalLoginCanBeFound() {
        for descriptor in ProviderRegistry.all.map(\.descriptor) where descriptor.readsLocalLogin {
            #expect(descriptor.defaultRoot != nil || !descriptor.toolCandidates.isEmpty || !descriptor.installPaths.isEmpty, "\(descriptor.id)")
        }
    }

    /// 只看在不在：读不了的目录、不能读的程序也算装了，程序不会被运行。
    @Test func findingAnInstallReadsAndRunsNothing() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "pb-found-\(UUID().uuidString)")
        let folder = home.appending(path: "tool-data"), tool = home.appending(path: "pb-found-tool"), marker = home.appending(path: "ran")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "#!/bin/sh\ntouch '\(marker.path)'\n".write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: folder.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o111], ofItemAtPath: tool.path)
        defer { try? FileManager.default.removeItem(at: home) }

        func isInstalled(root: String? = nil, tools: [String] = [], paths: [String] = []) -> Bool {
            ProviderDescriptor(id: "stub", name: "Stub", brandID: "claude", kind: .subscription, category: .codingTool, summary: .verbatim(""),
                               access: .localCredential(disclosures: { _ in [] }), regions: [], options: [], toolCandidates: tools, defaultRoot: root, installPaths: paths).isInstalled
        }
        #expect(isInstalled(root: folder.path))
        #expect(isInstalled(paths: [folder.path]))
        #expect(isInstalled(tools: [tool.path]))
        #expect(!isInstalled(root: home.path + "/missing", tools: [home.path + "/pb-missing-tool"], paths: [home.path + "/missing"]))
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }
}

/// 拖动排序只改显示：默认关联、提醒、同步给别的电脑的内容都不变。
@MainActor @Suite struct QuotaOrderTests {
    private let defaults = UserDefaults(suiteName: "pb-test-\(UUID().uuidString)")!
    private let home = FileManager.default.temporaryDirectory.appending(path: "pb-order-\(UUID().uuidString)")
    private let now = Date()

    private func makeStore() -> QuotaStore { QuotaStore(defaults: defaults, directory: home) }

    private func add(_ provider: String, used: Double, to store: QuotaStore) throws -> UUID {
        var snapshot = ProviderSnapshot(fetchedAt: now)
        snapshot.windows = [QuotaWindow(id: "weekly", label: LocalizedMessage("window.weekly"), usedPercent: used, resetsAt: now.addingTimeInterval(86400), duration: 7 * 86400)]
        let source = QuotaSource(id: UUID(), providerID: provider, options: [:], addedAt: now)
        try store.add(source, secret: nil, snapshot: snapshot)
        return source.id
    }

    @Test func onlyChangesTheDisplay() throws {
        let store = makeStore(), usage = UsageSourceConfig()
        // 两个 Claude 都没选过关联：本机日志归先添加的那个。
        let first = try add("claude", used: 10, to: store), second = try add("claude", used: 90, to: store), codex = try add("codex", used: 50, to: store)
        let state = AppState(defaults: defaults, quotaStore: store, usageSources: usage, usageDatabaseURL: home.appending(path: "usage.sqlite"))
        func synced() throws -> Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            return try encoder.encode(SyncState(me: "me", scannedAt: nil, sources: store.sources, states: store.states, links: store.usageLinks(usage), usage: usage, asOf: [:]))
        }
        let links = store.usageLinks(usage), sent = try synced()
        #expect(links[first] == ["claude"] && links[second] == [])

        #expect(store.move(codex, by: -1))
        #expect(store.move(codex, by: -1))
        #expect(!store.move(codex, by: -1))
        #expect(store.move(first, by: 1))

        #expect(store.displayEntries.map(\.id) == [codex, second, first])
        #expect(state.subscriptionEntries.map(\.id) == [codex, second, first]) // 弹窗里的卡片
        #expect(state.menuBarEligibleEntries.map(\.id) == [second, codex, first]) // 状态栏仍是剩余最少的在前
        #expect(store.sources.map(\.id) == [first, second, codex])
        #expect(state.alerts.entries().map(\.id) == [first, second, codex])
        #expect(store.usageLinks(usage) == links)
        #expect(try synced() == sent)
    }

    /// 真的订阅页：按住一行往下拖，越过几行就换几位。一次移动越过好几行也不能漏。
    @Test(.serialized, arguments: [[5, 110], [20, 40, 60, 80, 110]]) func draggingARowMovesIt(distances: [Double]) async throws {
        let store = makeStore()
        let ids = try ["claude", "codex", "kimi", "glm"].map { try add($0, used: 10, to: store) }
        let page = NSHostingView(rootView: SubscriptionsPane(store: store, usage: UsageSourceConfig(), names: [:], editing: .constant(nil), add: {}).frame(width: 552, height: 600))
        // 窗口放在屏幕外面，不动真的鼠标；没排上去的窗口收不到拖动。
        let window = NSWindow(contentRect: NSRect(x: -4000, y: 0, width: 552, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = page
        window.orderFrontRegardless()
        defer { window.close() }
        page.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        // 从按下到松开不能用 await：别的测试会插进来，而这边按着鼠标时，那边窗口里的按钮点了没反应。
        func mouse(_ type: NSEvent.EventType, _ y: Double) throws {
            window.sendEvent(try #require(NSEvent.mouseEvent(with: type, location: NSPoint(x: 330, y: 600 - y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                             windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        }
        // 第一行的中间在 110 左右，每行高 52。
        try mouse(.leftMouseDown, 110)
        for distance in distances { try mouse(.leftMouseDragged, 110 + distance) }
        try mouse(.leftMouseUp, 220)
        #expect(store.displayEntries.map(\.id) == [ids[1], ids[2], ids[0], ids[3]])
    }

    /// 没拖动过：弹窗和以前一样，剩余最少的在前；订阅页按添加顺序，不跟着额度跳。拖动过以后都按用户的，新添加的在最后。
    @Test func popoverFollowsTheUserOnlyAfterDragging() throws {
        let store = makeStore()
        let state = AppState(defaults: defaults, quotaStore: store, usageSources: UsageSourceConfig(), usageDatabaseURL: home.appending(path: "usage.sqlite"))
        let plenty = try add("claude", used: 10, to: store), low = try add("codex", used: 90, to: store)
        #expect(state.panelEntries.map(\.id) == [low, plenty])
        #expect(state.statusFile.sources.map(\.id) == [plenty, low]) // 写给脚本的始终按添加顺序
        #expect(store.displayEntries.map(\.id) == [plenty, low])

        store.move(low, by: -1)
        #expect(state.statusFile.sources.map(\.id) == [plenty, low])
        store.move(low, by: 1) // 拖回原处也算拖动过
        #expect(state.panelEntries.map(\.id) == [plenty, low])
        let lowest = try add("antigravity", used: 99, to: store)
        #expect(state.panelEntries.map(\.id) == [plenty, low, lowest])
        #expect(store.displayEntries.map(\.id) == [plenty, low, lowest])
    }

    @Test func isRememberedAndNewOnesGoLast() throws {
        let store = makeStore()
        let first = try add("claude", used: 10, to: store), second = try add("codex", used: 10, to: store)
        store.move(second, by: -1)
        let reopened = makeStore()
        #expect(reopened.displayEntries.map(\.id) == [second, first])
        let third = try add("antigravity", used: 10, to: reopened)
        #expect(reopened.displayEntries.map(\.id) == [second, first, third])
        reopened.remove(second)
        #expect(makeStore().displayEntries.map(\.id) == [first, third])
    }
}

/// 测试真实的添加表单。假 qodercli 收到放行信号后才返回结果。
@MainActor @Suite struct AddSubscriptionTests {
    /// 验证期间表单不能改；取消以后结果才回来，也不再添加。
    @Test(arguments: [false, true]) func cancellingDiscardsTheResult(cancels: Bool) async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "pb-add-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let tool = home.appending(path: "qodercli")
        try """
        #!/bin/sh
        cd '\(home.path)'
        read line; echo '{"response":{"request_id":"1"}}'
        read line; touch asked
        while [ ! -e go ]; do sleep 0.05; done
        echo '{"response":{"request_id":"2","response":{"usage":{"userQuota":{"total":100,"remaining":60}}}}}'
        touch answered
        """.write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        func wait(for file: String) async throws {
            for _ in 0..<400 where !FileManager.default.fileExists(atPath: home.appending(path: file).path) { try await Task.sleep(for: .milliseconds(50)) }
            try #require(FileManager.default.fileExists(atPath: home.appending(path: file).path))
        }

        let store = QuotaStore(defaults: UserDefaults(suiteName: "pb-test-\(UUID().uuidString)")!, directory: home)
        var added = 0
        let descriptor = ProviderRegistry.provider("qoder")!.descriptor
        let form = NSHostingView(rootView: QuotaSourceEditor(store: store, usage: UsageSourceConfig(), descriptor: descriptor, existing: nil, onAdded: { added += 1 }, initiallyShowsAdvanced: true))
        // 直接向窗口投递按键，输入框和快捷键都能在窗口隐藏时工作。
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 640), styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = form
        defer { window.close() }
        form.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        #expect(!window.isVisible && !window.isKeyWindow)
        func fields(_ view: NSView) -> [NSTextField] { ([view as? NSTextField].compactMap { $0 } + view.subviews.flatMap(fields)).filter { $0.placeholderString != nil } }
        func press(_ key: String, _ code: UInt16) throws {
            window.sendEvent(try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                           context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code)))
        }
        let path = try #require(fields(form).first { $0.placeholderString == descriptor.toolCandidates[0] })
        window.makeFirstResponder(path)
        try #require(path.currentEditor() as? NSTextView).insertText(tool.path, replacementRange: NSRange(location: 0, length: 0))
        window.makeFirstResponder(nil)
        try await Task.sleep(for: .milliseconds(100))

        try press("\r", 36)
        try await wait(for: "asked")
        #expect(fields(form).count == 2 && fields(form).allSatisfy { !$0.isEnabled })
        if cancels { try press("\u{1b}", 53) }
        try Data().write(to: home.appending(path: "go"))
        try await wait(for: "answered")
        for _ in 0..<(cancels ? 20 : 200) where store.sources.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        #expect(store.sources.count == (cancels ? 0 : 1))
        #expect(added == (cancels ? 0 : 1))
    }
}

/// 别处点进配置窗口，都要落到现在管这件事的那一页。
@MainActor @Suite struct SettingsNavigationTests {
    @Test func destinationsOpenTheRightPage() {
        let router = SettingsRouter(), id = UUID()
        func open(_ destination: SettingsDestination) -> [String] {
            router.open(destination)
            return [router.pane.rawValue, router.isAddingSubscription ? "add" : "", router.editingQuota == id ? "edit" : ""]
        }
        #expect(open(.addSubscription) == ["subscriptions", "add", ""])
        #expect(open(.lastPane) == ["subscriptions", "add", ""])
        #expect(open(.editSubscription(id)) == ["subscriptions", "", "edit"]) // 开着添加页时点“去处理”
        #expect(open(.pane(.localUsage)) == ["localUsage", "", ""])
        #expect(open(.addSubscription) == ["subscriptions", "add", ""])
        router.pane = .subscriptions // 在左侧点“订阅”回到列表
        #expect(!router.isAddingSubscription)
    }

    @Test func problemsAreCountedOnTheirNewPage() throws {
        let defaults = UserDefaults(suiteName: "pb-test-\(UUID().uuidString)")!
        defaults.set("999.0.0", forKey: "pb.updateLatest")
        let state = AppState.isolated(defaults)
        #expect(SettingsPane.allCases.filter { state.settingsProblems($0) > 0 } == [.about])
        #expect(Set(SettingsPane.data + SettingsPane.preferences) == Set(SettingsPane.allCases))
    }
}
