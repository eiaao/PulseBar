import AppKit
import Foundation
import SwiftUI
import Testing
@testable import PulseBar

@Suite struct I18nTests {
    private static let tables = Catalog.bundled.tables
    private static let source = tables[Catalog.source]!
    private static let others = Catalog.languages.filter { $0 != Catalog.source } + [Catalog.pseudo]

    private static func placeholders(_ template: String) -> [String] {
        Catalog.pieces(template).compactMap { if case let .placeholder(name) = $0 { name } else { nil } }.sorted()
    }

    private static func hasHan(_ text: String) -> Bool { text.contains(#/[\u{3400}-\u{9FFF}\u{3000}-\u{303F}\u{FF00}-\u{FFEF}]/#) }

    // MARK: - 词条对齐

    @Test(arguments: others) func keysMatchSource(language: String) throws {
        let keys = Set(try #require(Self.tables[language]).keys)
        #expect(keys.subtracting(Self.source.keys).sorted() == [])
        #expect(Set(Self.source.keys).subtracting(keys).sorted() == [])
    }

    /// 同一占位符用几次也要一致，免得译文漏掉一个。
    @Test(arguments: others) func placeholdersMatchSource(language: String) throws {
        let table = try #require(Self.tables[language])
        for (key, template) in Self.source {
            #expect(Set(Self.placeholders(table[key] ?? "")) == Set(Self.placeholders(template)), "\(language) \(key)")
        }
    }

    @Test(arguments: Catalog.languages) func templatesAreNotEmptyAndWellFormed(language: String) throws {
        for (key, template) in try #require(Self.tables[language]) {
            #expect(!template.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "\(language) \(key)")
            let literal = Catalog.pieces(template).map { if case let .text(text) = $0 { text } else { "" } }.joined()
            #expect(!literal.contains(#/[{}]/#), "\(language) \(key) 有写坏的占位符")
        }
    }

    @Test func englishHasNoChineseLeft() {
        for (key, template) in Self.tables["en-US"]! { #expect(!Self.hasHan(template), "\(key)") }
    }

    /// `LocalizedMessage.short` 和单数形式都靠后缀取词条。
    @Test func derivedKeysArePaired() {
        for key in Self.source.keys where key.hasPrefix("window.") && !key.hasSuffix(".short") { #expect(Self.source[key + ".short"] != nil, "\(key)") }
        for key in Self.source.keys where key.hasSuffix(".one") { #expect(Self.source[String(key.dropLast(4))]?.contains("{count}") == true, "\(key)") }
    }

    // MARK: - 选语种

    @Test(arguments: [
        (["zh-Hans-US", "en-US"], "zh-CN"), (["zh-Hant-TW"], "zh-CN"), (["zh"], "zh-CN"), (["zh_CN"], "zh-CN"),
        (["en-GB"], "en-US"), (["en"], "en-US"), (["EN-us"], "en-US"),
        (["fr-FR", "zh-Hans-CN"], "zh-CN"), // 第一种不支持就看下一种
        (["fr-FR", "ja-JP"], "en-US"), ([], "en-US"),
    ]) func systemLanguage(preferred: [String], expected: String) {
        #expect(I18n.resolve("auto", preferred: preferred) == expected)
    }

    @Test func explicitChoiceIgnoresSystem() {
        #expect(I18n.resolve("zh-CN", preferred: ["en-US"]) == "zh-CN")
        #expect(I18n.resolve("en-US", preferred: ["zh-Hans"]) == "en-US")
        #expect(I18n.resolve("qps-ploc", preferred: ["zh-Hans"]) == "qps-ploc")
        #expect(I18n.resolve("ja-JP", preferred: ["zh-Hans"]) == "en-US")
    }

    /// 以后加了 zh-TW，繁体用户要落到它，而不是排在前面的 zh-CN。
    @Test func scriptIsPreferredOverLanguage() {
        let languages = ["zh-CN", "en-US", "zh-TW"]
        #expect(I18n.match("zh-Hant-HK", in: languages) == "zh-TW")
        #expect(I18n.match("zh-Hans-SG", in: languages) == "zh-CN")
    }

    @MainActor @Test func choiceIsPersistedAndUnknownOneIsKept() throws {
        let suite = "pb-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let i18n = I18n(defaults: defaults, preferredLanguages: { ["zh-Hans-CN"] })
        #expect(i18n.language == "auto")
        #expect(i18n.current == "zh-CN")

        var changes = 0
        i18n.onChange = { changes += 1 }
        i18n.language = "zh-CN" // 实际语种没变，不用重画
        #expect(changes == 0)
        i18n.language = "en-US"
        #expect(changes == 1)
        #expect(i18n.current == "en-US")
        #expect(i18n.systemLanguage == "zh-CN")
        #expect(I18n(defaults: defaults).language == "en-US")

        i18n.preview("qps-ploc")
        #expect(i18n.current == "qps-ploc")
        #expect(defaults.string(forKey: I18n.languageKey) == "en-US")

        defaults.set("ja-JP", forKey: I18n.languageKey)
        let older = I18n(defaults: defaults, preferredLanguages: { ["zh-Hans-CN"] })
        #expect(older.current == "en-US")
        #expect(older.language == "ja-JP")
        #expect(defaults.string(forKey: I18n.languageKey) == "ja-JP")
    }

    @MainActor @Test func pseudoIsNotOffered() {
        #expect(Catalog.languages.map(I18n.selfName) == ["简体中文", "English"])
        #expect(!Catalog.languages.contains(Catalog.pseudo))
    }

    // MARK: - 回退

    @Test func missingKeyFallsBackToSourceThenKey() {
        let catalog = Catalog(tables: ["zh-CN": ["a": "甲", "b": "乙"], "en-US": ["a": "A"]])
        #expect(LocalizedMessage("a").text(in: "en-US", catalog: catalog) == "A")
        #expect(LocalizedMessage("b").text(in: "en-US", catalog: catalog) == "乙")
        #expect(LocalizedMessage("b").text(in: "qps-ploc", catalog: catalog) == "乙")
        #expect(LocalizedMessage("c").text(in: "en-US", catalog: catalog) == "c")
    }

    // MARK: - 伪语言

    @Test func pseudoKeepsPlaceholdersAndGrows() {
        #expect(Catalog.pseudolocalize("Save") == "[Šåṽé]")
        #expect(Catalog.pseudolocalize("{text}") == "{text}")
        #expect(Catalog.pseudolocalize("Reads {path} now\nok").contains("{path}"))
        #expect(Catalog.pseudolocalize("Reads {path} now\nok").contains("\n"))

        for (key, template) in Self.tables["en-US"]! {
            let pseudo = Self.tables["qps-ploc"]![key]!
            func literal(_ text: String) -> String { Catalog.pieces(text).map { if case let .text(text) = $0 { text } else { "" } }.joined() }
            let (before, after) = (literal(template), literal(pseudo))
            #expect(!after.contains(#/[A-Za-z]/#), "\(key)")
            if before.count >= 10, before.contains(where: \.isLetter) {
                #expect((1.3...1.4).contains(Double(after.count) / Double(before.count)), "\(key): \(before.count) → \(after.count)")
            }
        }
    }

    // MARK: - LocalizedMessage

    @Test func parametersAreFilledOnceAndNestedMessagesFollowLanguage() {
        let nested = LocalizedMessage("error.responseChanged", ["what": LocalizedMessage("error.payload", [
            "what": LocalizedMessage("provider.payload.usage", ["provider": "Claude"]), "problem": LocalizedMessage("error.decode.notJSON"),
        ])])
        #expect(nested.text(in: "zh-CN") == "返回格式变了：Claude 用量（不是合法 JSON）")
        #expect(nested.text(in: "en-US") == "Unexpected response format: Claude usage (not valid JSON)")
        // 参数里碰巧有花括号，不能再被当成占位符。
        #expect(LocalizedMessage("error.vendorReply", ["provider": "{reason}", "reason": "x"]).text(in: "en-US") == "{reason} returned an error: x")
        #expect(LocalizedMessage.verbatim("原文 {x}").text(in: "en-US") == "原文 {x}")
    }

    @Test func singularIsUsedForOne() {
        func logs(_ count: Int, _ language: String) -> String { LocalizedMessage("usageSources.logs", ["count": count]).text(in: language) }
        #expect(logs(1, "en-US") == "1 log")
        #expect(logs(0, "en-US") == "0 logs")
        #expect(logs(21, "en-US") == "21 logs")
        #expect(logs(1, "zh-CN") == "1 份日志")
    }

    @Test func codableRoundTripIsStable() throws {
        let message = LocalizedMessage("provider.credit.unreadable", ["reason": LocalizedMessage("error.http", ["host": "a/b", "status": 500])])
        #expect(try JSONDecoder().decode(LocalizedMessage.self, from: JSONEncoder().encode(message)) == message)
        #expect(LocalizedMessage(encoded: message.encoded) == message)
        #expect(message.encoded == LocalizedMessage(encoded: message.encoded).encoded)
    }

    /// 0.1.0 的缓存和历史库里是中文原文，升级后英文界面也要认得。
    @Test(arguments: [
        ("5 小时", "5-hour", "5h"), ("每周", "Weekly", "Wk"), ("本月总额", "Monthly total", "Month"), ("套餐额度", "Plan quota", "Plan"),
        ("Gemini 5 小时", "Gemini 5-hour", "Gemini 5h"), ("Claude 池 5 小时", "Claude pool 5-hour", "Claude 5h"),
        ("Claude 池每周", "Claude pool weekly", "Claude wk"), ("general 每周", "general weekly", "general wk"),
        ("Opus 周", "Opus weekly", "Opus wk"), ("Grok Bot 每周", "Grok Bot weekly", "Grok wk"), ("MCP", "MCP", "MCP"),
        ("刷新 5 小时与每周额度", "Refills 5-hour and weekly", "Refills 5-hour and weekly"),
    ]) func legacyLabelsAreRecognized(old: String, english: String, short: String) throws {
        let message = LocalizedMessage(encoded: old)
        #expect(message.text(in: "zh-CN") == old)
        #expect(message.text(in: "en-US") == english)
        #expect(message.short.text(in: "en-US") == short)
        #expect(try JSONDecoder().decode([LocalizedMessage].self, from: JSONEncoder().encode([old])) == [message])
    }

    /// 旧缓存还原出来的窗口照样能配成 5 小时加每周。
    @Test func legacySnapshotKeepsLayout() throws {
        let json = #"{"fetchedAt":0,"windows":[{"id":"gemini-5h","label":"Gemini 5 小时","usedPercent":1,"duration":18000},{"id":"gemini-weekly","label":"Gemini 每周","usedPercent":2,"duration":604800},{"id":"3p-5h","label":"Claude 池 5 小时","usedPercent":3,"duration":18000},{"id":"3p-weekly","label":"Claude 池每周","usedPercent":4,"duration":604800}],"resetCredits":[],"balances":[],"notes":["旧备注"]}"#
        let snapshot = try JSONDecoder().decode(ProviderSnapshot.self, from: Data(json.utf8))
        guard case let .multiPool(pools, _) = snapshot.windowLayout.mode else {
            Issue.record("Expected multiPool, got \(snapshot.windowLayout.mode)")
            return
        }
        #expect(pools.map { $0.displayPoolName.text(in: "en-US") } == ["Gemini", "Claude"])
        #expect(snapshot.notes == [.verbatim("旧备注")])
    }

    // MARK: - 各家的文字

    @Test func windowNaming() {
        func names(_ hours: Double?, _ name: LocalizedMessage? = nil) -> [String] {
            let label = WindowNaming.label(forDuration: hours.map { $0 * 3600 }, name: name)
            return [label.text(in: "zh-CN"), label.text(in: "en-US"), label.short.text(in: "en-US")]
        }
        #expect(names(nil) == ["额度", "Quota", "Quota"])
        #expect(names(5) == ["5 小时", "5-hour", "5h"])
        #expect(names(3) == ["3 小时", "3-hour", "3h"])
        #expect(names(24) == ["每日", "Daily", "Day"])
        #expect(names(168) == ["每周", "Weekly", "Wk"])
        #expect(names(720) == ["每月", "Monthly", "Month"])
        #expect(names(3, .verbatim("Spark")) == ["Spark 3 小时", "Spark 3-hour", "Spark 3h"])
    }

    @Test(arguments: ProviderRegistry.all.map(\.descriptor.id)) func descriptorsAreTranslated(id: String) throws {
        let descriptor = try #require(ProviderRegistry.provider(id)).descriptor
        var messages = [descriptor.summary] + descriptor.regions.map(\.name) + descriptor.options.flatMap { [$0.title, $0.detail] }
        switch descriptor.access {
        case let .apiKey(label, _, _): messages.append(label)
        case let .localCredential(disclosures): messages += disclosures.flatMap { [$0.title, $0.detail] }
        }
        for message in messages {
            #expect(Self.source[message.key] != nil, "\(message.key)")
            for language in Self.others { #expect(!Self.hasHan(message.text(in: language)), "\(language) \(message.key)") }
        }
    }

    @Test func errorsAreStructured() {
        let errors: [any Error] = [
            ProviderError.rateLimited(retryAt: .now), ProviderError.http(status: 500, host: "h"), UsageError.posix(.readDirectory("/x"), ENOENT),
            UsageError.walWithoutShm, UsageSourceError.duplicate("n"), HotKeyError.usedBySystem(.standard), HotKeyError.needsModifier,
        ]
        for error in errors {
            let message = LocalizedMessage(error)
            #expect(Self.source[message.key] != nil)
            #expect(!Self.hasHan(message.text(in: "en-US")), "\(message.key)")
            #expect(!message.text(in: "en-US").contains(#/[{}]/#), "\(message.key)")
        }
        #expect(LocalizedMessage(CocoaError(.fileNoSuchFile)).isVerbatim)
    }
}

/// 界面开着时切换语言：画面要和一开始就用新语言打开的一样。
@MainActor
@Suite(.serialized) struct LanguageSwitchTests {
    private func render(_ view: some View, size: NSSize) -> (NSHostingView<AnyView>, () throws -> Data) {
        let hosting = NSHostingView(rootView: AnyView(view.transaction { $0.disablesAnimations = true }))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        return (hosting, {
            // 等到连续三次画面一样，说明进场动画走完了。
            var frames: [Data] = []
            for _ in 0..<50 {
                RunLoop.main.run(until: Date().addingTimeInterval(0.1))
                hosting.layoutSubtreeIfNeeded()
                let rep = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
                hosting.cacheDisplay(in: hosting.bounds, to: rep)
                frames.append(try #require(rep.representation(using: .png, properties: [:])))
                if frames.count >= 3, Set(frames.suffix(3)).count == 1 { return frames.last! }
            }
            Issue.record("画面一直没有稳定下来")
            return frames.last!
        })
    }

    private func check(_ size: NSSize, _ make: () -> some View) throws {
        defer { I18n.shared.preview(I18n.resolve(I18n.shared.language, preferred: Locale.preferredLanguages)) }
        I18n.shared.preview("zh-CN")
        let (live, capture) = render(make(), size: size)
        let chinese = try capture()
        I18n.shared.preview("en-US")
        let switched = try capture()
        let (fresh, captureFresh) = render(make(), size: size)
        let english = try captureFresh()
        withExtendedLifetime((live, fresh)) {
            #expect(chinese != switched, "切换后画面没变")
            #expect(switched == english, "切换后还有没刷新的文字")
        }
    }

    private func makeState() throws -> AppState {
        AppState(defaults: try #require(UserDefaults(suiteName: "pb-test-\(UUID().uuidString)")))
    }

    @Test(arguments: SettingsPane.allCases) func settingsWindow(pane: SettingsPane) throws {
        let state = try makeState()
        let router = SettingsRouter()
        router.pane = pane
        state.lastError = LocalizedMessage("usage.updateFailed", ["reason": LocalizedMessage("error.usage.walWithoutShm")])
        try check(NSSize(width: 740, height: 900)) { SettingsView(state: state, router: router) }
    }

    @Test(arguments: AppTab.allCases) func popover(tab: AppTab) throws {
        let state = try makeState()
        state.selectedTab = tab
        state.lastError = LocalizedMessage("usage.updateFailed", ["reason": LocalizedMessage("error.usage.walWithoutShm")])
        try check(NSSize(width: 408, height: 560)) { PopoverRootView(state: state) }
    }

    @Test func quotaTile() throws {
        let provider = try #require(ProviderRegistry.provider("claude"))
        let now = Date()
        var snapshot = ProviderSnapshot(fetchedAt: now)
        snapshot.windows = [
            QuotaWindow(id: "5h", label: LocalizedMessage("window.fiveHour"), usedPercent: 38, resetsAt: nil, duration: 5 * 3600),
            QuotaWindow(id: "weekly", label: LocalizedMessage("window.weekly"), usedPercent: 61, resetsAt: nil, duration: 7 * 86400),
        ]
        let source = QuotaSource(id: UUID(), providerID: "claude", options: [:], addedAt: now)
        let states = [
            QuotaStore.SourceState(snapshot: snapshot),
            QuotaStore.SourceState(error: LocalizedMessage("provider.claude.tokenExpired")),
        ]
        try check(NSSize(width: 400, height: 140)) {
            HStack {
                ForEach(states.indices, id: \.self) { index in
                    QuotaTile(entry: QuotaStore.Entry(source: source, provider: provider, state: states[index], effectiveRefreshMinutes: 2), now: now)
                }
            }
        }
    }

    @Test func statusStripFollowsLanguage() throws {
        defer { I18n.shared.preview(I18n.resolve(I18n.shared.language, preferred: Locale.preferredLanguages)) }
        let state = try makeState()
        state.statusBarItems = [StatusBarItem(kind: .tokens)]
        I18n.shared.preview("zh-CN")
        #expect(state.statusStrip == [.metric(value: "—", name: "今日")])
        I18n.shared.preview("en-US")
        #expect(state.statusStrip == [.metric(value: "—", name: "Today")])
    }
}
