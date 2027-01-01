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
            #expect(Self.placeholders(table[key] ?? "") == Self.placeholders(template), "\(language) \(key)")
        }
    }

    @Test(arguments: Catalog.languages) func templatesAreNotEmptyAndWellFormed(language: String) throws {
        for (key, template) in try #require(Self.tables[language]) {
            #expect(!template.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "\(language) \(key)")
            let literal = Catalog.pieces(template).map { if case let .text(text) = $0 { text } else { "" } }.joined()
            #expect(!literal.contains(#/[{}]/#), "\(language) \(key) 有写坏的占位符")
        }
    }

    @Test func shipsElevenLanguages() {
        #expect(Catalog.languages == ["zh-CN", "zh-TW", "en-US", "ja-JP", "ko-KR", "es-ES", "fr-FR", "de-DE", "pt-BR", "ru-RU", "it-IT"])
        #expect(Set(Self.tables.keys) == Set(Catalog.languages + [Catalog.pseudo]))
    }

    /// 繁中和日文用各自的老编码筛查，明显的简体字编不进去；两边都有的字查不出来。
    @Test(arguments: Catalog.languages.filter { $0 != Catalog.source }) func translationsUseTheirOwnScript(language: String) throws {
        let encodings: [String: CFStringEncodings] = ["zh-TW": .big5, "ja-JP": .dosJapanese]
        let encoding = encodings[language].map { String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding($0.rawValue))) }
        for (key, template) in try #require(Self.tables[language]) {
            let wrong = template.filter { Self.hasHan(String($0)) && !(encoding.map(String($0).canBeConverted) ?? false) }
            #expect(wrong.isEmpty, "\(language) \(key): \(wrong)")
        }
    }

    /// `LocalizedMessage.short` 和单数形式都靠后缀取词条。
    @Test func derivedKeysArePaired() {
        for key in Self.source.keys where key.hasPrefix("window.") && !key.hasSuffix(".short") { #expect(Self.source[key + ".short"] != nil, "\(key)") }
        for key in Self.source.keys where key.hasSuffix(".one") { #expect(Self.source[String(key.dropLast(4))]?.contains("{count}") == true, "\(key)") }
    }

    // MARK: - 选语种

    @Test(arguments: [
        (["zh-Hans-US", "en-US"], "zh-CN"), (["zh"], "zh-CN"), (["zh_CN"], "zh-CN"), (["zh-SG"], "zh-CN"), (["zh-Hans-HK"], "zh-CN"),
        (["zh-Hant"], "zh-TW"), (["zh-Hant-TW"], "zh-TW"), (["zh-TW"], "zh-TW"), (["zh-HK"], "zh-TW"), (["zh-Hant-HK"], "zh-TW"), (["zh-MO"], "zh-TW"),
        (["zh-GB"], "zh-CN"), (["zh-AU"], "zh-CN"), (["zh-ID"], "zh-CN"), (["zh-MY"], "zh-CN"), (["zh-US"], "zh-CN"), // 没写文字，只有港澳台算繁体
        (["zh-Hant-GB"], "zh-TW"), (["zh-hant-cn"], "zh-TW"), (["zh_TW"], "zh-TW"), (["zh-Hans-TW"], "zh-CN"), (["zh-Hans-MO"], "zh-CN"),
        (["en-GB"], "en-US"), (["en"], "en-US"), (["EN-us"], "en-US"),
        (["ja"], "ja-JP"), (["ja-JP"], "ja-JP"), (["ko"], "ko-KR"), (["ko-KR"], "ko-KR"),
        (["es"], "es-ES"), (["es-419"], "es-ES"), (["es-MX"], "es-ES"), (["fr-CA"], "fr-FR"), (["fr-CH"], "fr-FR"),
        (["de-AT"], "de-DE"), (["de-CH"], "de-DE"), (["pt"], "pt-BR"), (["pt-PT"], "pt-BR"), (["pt-BR"], "pt-BR"),
        (["ru-UA"], "ru-RU"), (["it-CH"], "it-IT"),
        (["sv-SE", "zh-Hans-CN"], "zh-CN"), // 第一种不支持就看下一种
        (["sv-SE", "ar-SA"], "en-US"), ([], "en-US"),
    ]) func systemLanguage(preferred: [String], expected: String) {
        #expect(I18n.resolve("auto", preferred: preferred) == expected)
    }

    @Test func explicitChoiceIgnoresSystem() {
        #expect(I18n.resolve("zh-CN", preferred: ["en-US"]) == "zh-CN")
        #expect(I18n.resolve("en-US", preferred: ["zh-Hans"]) == "en-US")
        #expect(I18n.resolve("sv-SE", preferred: ["zh-Hans"]) == "en-US")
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

        defaults.set("sv-SE", forKey: I18n.languageKey)
        let older = I18n(defaults: defaults, preferredLanguages: { ["zh-Hans-CN"] })
        #expect(older.current == "en-US")
        #expect(older.language == "sv-SE")
        #expect(defaults.string(forKey: I18n.languageKey) == "sv-SE")
    }

    /// 运行中改了系统语言：跟随系统时立即换，指定了语种时只更新“当前”是什么。
    @MainActor @Test(arguments: [NSLocale.currentLocaleDidChangeNotification, NSApplication.didBecomeActiveNotification])
    func systemLanguageChangeIsFollowed(notification: Notification.Name) throws {
        let suite = "pb-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let center = NotificationCenter()
        var system = ["zh-Hans-CN"]
        let i18n = I18n(defaults: defaults, notifications: center, preferredLanguages: { system })
        var changes = 0
        i18n.onChange = { changes += 1 }

        center.post(name: notification, object: nil)
        #expect(changes == 0)
        system = ["en-GB"]
        center.post(name: notification, object: nil)
        #expect(i18n.current == "en-US")
        #expect(changes == 1)
        #expect(defaults.string(forKey: I18n.languageKey) == nil)

        i18n.language = "en-US"
        system = ["zh-Hans-CN"]
        center.post(name: notification, object: nil)
        #expect(i18n.current == "en-US")
        #expect(i18n.systemLanguage == "zh-CN")

        i18n.language = I18n.automatic
        i18n.preview("qps-ploc") // 截图时不能被系统通知换掉
        center.post(name: notification, object: nil)
        #expect(i18n.current == "qps-ploc")
        i18n.preview(nil)
        #expect(i18n.current == "zh-CN")
    }

    @MainActor @Test(arguments: ["qps-ploc", "QPS-Ploc"]) func savedPseudoIsIgnored(saved: String) throws {
        let suite = "pb-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(saved, forKey: I18n.languageKey)
        let i18n = I18n(defaults: defaults, preferredLanguages: { ["zh-Hans-CN"] })
        #expect(i18n.language == I18n.automatic) // 下拉框按它显示，不会冒出伪语言
        #expect(i18n.current == "zh-CN")
    }

    @MainActor @Test func pseudoIsNotOffered() {
        #expect(Catalog.languages.map(I18n.selfName) == [
            "简体中文", "繁體中文", "English", "日本語", "한국어", "Español", "Français", "Deutsch", "Português (Brasil)", "Русский", "Italiano",
        ])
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
        #expect(logs(1, "de-DE") == "1 Protokoll")
        #expect(logs(2, "de-DE") == "2 Protokolle")
        #expect([1, 3, 5, 21].map { logs($0, "ru-RU") } == ["Журналы: 1", "Журналы: 3", "Журналы: 5", "Журналы: 21"]) // 俄语换成不随数量变化的说法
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
        ("3 小时", "3-hour", "3h"), ("额度", "Quota", "Quota"), ("额度（unit 8）", "Quota (unit 8)", "Unit 8"),
        ("Gemini 5 小时", "Gemini 5-hour", "Gemini 5h"), ("Claude 池 5 小时", "Claude pool 5-hour", "Claude 5h"),
        ("Claude 池每周", "Claude pool weekly", "Claude wk"), ("general 每周", "general weekly", "general wk"),
        ("Spark 3 小时", "Spark 3-hour", "Spark 3h"), ("Spark 每日", "Spark daily", "Spark day"), ("Spark 额度", "Spark quota", "Spark"),
        ("额外 5 小时", "Extra 5-hour", "Extra 5h"), ("额外 12 小时", "Extra 12-hour", "Extra 12h"), ("模型 每周", "Model weekly", "Model wk"),
        ("Opus 周", "Opus weekly", "Opus wk"), ("Grok Bot 每周", "Grok Bot weekly", "Grok wk"), ("MCP", "MCP", "MCP"),
    ]) func legacyWindowNamesAreRecognized(old: String, english: String, short: String) throws {
        let message = LocalizedMessage(encoded: old).restoringWindowName(duration: nil)
        #expect(message.text(in: "zh-CN") == old)
        #expect(message.text(in: "en-US") == english)
        #expect(message.short.text(in: "en-US") == short)
        let json = #"{"id":"w","label":"\#(old)","usedPercent":1}"#
        #expect(try JSONDecoder().decode(QuotaWindow.self, from: Data(json.utf8)).label == message)
    }

    /// 旧版 MiniMax 把 3 小时的窗口存成了“5 小时”。缓存和历史库读进来都要按真实时长改，窗口 id 和模型名不动。
    @Test(arguments: [
        "MiniMax-M3 5 小时",
        LocalizedMessage("window.scoped.fiveHour", ["name": "MiniMax-M3"]).encoded,
        LocalizedMessage("window.scoped.fiveHour", ["name": LocalizedMessage.verbatim("MiniMax-M3")]).encoded,
    ]) func mislabeledShortWindowIsCorrected(stored: String) throws {
        // 缓存：旧版存的是字符串，新版存的是对象。
        let label = stored.hasPrefix("{") ? stored : "\"\(stored)\""
        let json = #"{"fetchedAt":0,"windows":[{"id":"MiniMax-M3-5h","label":\#(label),"usedPercent":20,"duration":10800},{"id":"MiniMax-M3-weekly","label":"MiniMax-M3 每周","usedPercent":60,"duration":604800}],"resetCredits":[],"balances":[],"notes":[]}"#
        let snapshot = try JSONDecoder().decode(ProviderSnapshot.self, from: Data(json.utf8))
        #expect(snapshot.windows.map(\.id) == ["MiniMax-M3-5h", "MiniMax-M3-weekly"])
        let layout = snapshot.windowLayout(at: .distantPast)
        guard case .list = layout.mode else {
            Issue.record("Expected list, got \(layout.mode)")
            return
        }
        #expect(layout.headings.map { $0.short.text(in: "en-US") } == ["M3 3h", "M3 wk"])
        #expect(layout.headings.map { $0.text(in: "en-US") } == ["MiniMax-M3 3-hour", "MiniMax-M3 weekly"])
        #expect(layout.headings.map { $0.text(in: "zh-CN") } == ["MiniMax-M3 3 小时", "MiniMax-M3 每周"])

        // 历史库：直接写入旧标签，再从查询入口读。
        let folder = FileManager.default.temporaryDirectory.appending(path: "pb-label-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let database = folder.appending(path: "history.sqlite")
        let source = UUID(), now = Date(timeIntervalSince1970: 1_800_000_000)
        let store = QuotaHistoryStore(databaseURL: database)
        store.recordImmediately(sourceID: source, providerID: "minimax", windows: snapshot.windows, now: now)
        let raw = try SQLiteConnection(uri: database.absoluteString, readOnly: false)
        try raw.run("UPDATE quota_cycles SET window_label = ? WHERE window_id = 'MiniMax-M3-5h'", [.text(stored)])
        let record = try #require(store.records(sourceID: source, windowID: "MiniMax-M3-5h").first)
        #expect(record.windowLabel.text(in: "en-US") == "MiniMax-M3 3-hour")
        let short = store.loadOverview(for: source, currentWindows: snapshot.windows, now: now).short
        #expect(short.map(\.windowID) == ["MiniMax-M3-5h"])
        #expect(short.map { $0.windowLabel.text(in: "zh-CN") } == ["MiniMax-M3 3 小时"])
    }

    @Test func correctFiveHourLabelIsKept() {
        let label = LocalizedMessage("window.scoped.fiveHour", ["name": "MiniMax-M3"])
        #expect(label.restoringWindowName(duration: 5 * 3600) == label)
        #expect(label.restoringWindowName(duration: 17900) == label) // 差几分钟
        #expect(label.restoringWindowName(duration: nil) == label)
        #expect(LocalizedMessage(encoded: "5 小时").restoringWindowName(duration: 10800).text(in: "en-US") == "3-hour")
    }

    /// 厂商给的池名照原文保留；不是窗口名称的文字，就算长得像也不动。
    @Test func legacyOriginalTextIsKept() throws {
        #expect(LocalizedMessage(encoded: "我的池 3 小时").restoringWindowName(duration: nil).text(in: "en-US") == "我的池 3-hour")
        for text in ["MiniMax 返回错误：超出 5 小时", "3 小时", "自定义说明"] {
            #expect(LocalizedMessage(encoded: text) == .verbatim(text))
        }
        #expect(LocalizedMessage(encoded: "刷新 5 小时与每周额度").text(in: "en-US") == "Refills 5-hour and weekly")
        #expect(LocalizedMessage.verbatim("自定义窗口").restoringWindowName(duration: nil) == .verbatim("自定义窗口"))
    }

    @Test func legacyHotKeyNames() throws {
        func title(_ code: Int, _ name: String) throws -> String {
            let json = #"{"keyCode":\#(code),"modifiers":256,"keyName":"\#(name)"}"#
            return try JSONDecoder().decode(HotKey.self, from: Data(json.utf8)).title.text(in: "en-US")
        }
        #expect(try title(110, "键 110") == "⌘Key 110")
        #expect(try title(110, "") == "⌘Key 110")
        #expect(try title(49, "空格") == "⌘Space")
        #expect(try title(35, "P") == "⌘P")
    }

    /// 旧缓存还原出来的窗口照样能配成 5 小时加每周。
    @Test func legacySnapshotKeepsLayout() throws {
        let json = #"{"fetchedAt":0,"windows":[{"id":"gemini-5h","label":"Gemini 5 小时","usedPercent":1,"duration":18000},{"id":"gemini-weekly","label":"Gemini 每周","usedPercent":2,"duration":604800},{"id":"3p-5h","label":"Claude 池 5 小时","usedPercent":3,"duration":18000},{"id":"3p-weekly","label":"Claude 池每周","usedPercent":4,"duration":604800}],"resetCredits":[],"balances":[],"notes":["旧备注"]}"#
        let snapshot = try JSONDecoder().decode(ProviderSnapshot.self, from: Data(json.utf8))
        guard case let .multiPool(pools, _) = snapshot.windowLayout(at: .distantPast).mode else {
            Issue.record("Expected multiPool, got \(snapshot.windowLayout(at: .distantPast).mode)")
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

    /// 不是 5 小时的短窗口，不能放进写着“5 小时”的列。
    @Test func onlyFiveHourWindowsUseFiveHourColumn() throws {
        func layout(_ hours: Double) -> QuotaWindowLayout {
            let windows = [hours, 168].map { hours in
                QuotaWindow(id: "limit-\(Int(hours))", label: WindowNaming.label(forDuration: hours * 3600), usedPercent: 10, resetsAt: nil, duration: hours * 3600)
            }
            return QuotaWindowLayout.build(from: windows, at: .distantPast)
        }
        func headings(_ layout: QuotaWindowLayout, _ language: String) -> [[String]] {
            [layout.headings.map { $0.short.text(in: language) }, layout.headings.map { $0.text(in: language) }] // 磁贴、详情
        }
        for hours in [1.0, 3, 4, 6, 12] {
            let layout = layout(hours)
            guard case let .list(primary, extras) = layout.mode else {
                Issue.record("\(hours) 小时被配成了 \(layout.mode)")
                continue
            }
            #expect(primary.map(\.duration) == [hours * 3600, 168 * 3600])
            #expect(extras.isEmpty)
            #expect(headings(layout, "en-US") == [["\(Int(hours))h", "Wk"], ["\(Int(hours))-hour", "Weekly"]])
            #expect(headings(layout, "zh-CN") == [["\(Int(hours))h", "周"], ["\(Int(hours)) 小时", "每周"]])
        }
        for hours in [4.98, 5] { // 接口给的起止时间可能差几分钟
            let layout = layout(hours)
            guard case .paired = layout.mode else {
                Issue.record("\(hours) 小时没有配对")
                continue
            }
            #expect(headings(layout, "en-US") == [["5h", "Wk"], ["5-hour", "Weekly"]])
        }
    }

    /// MiniMax 的窗口 id 固定带 5h，名称要按接口给的真实长度。
    @Test func miniMaxUsesRealIntervalLength() throws {
        let json = #"{"base_resp":{"status_code":0},"model_remains":[{"model_name":"MiniMax-M3","current_interval_remaining_percent":80,"start_time":1800000000000,"end_time":1800010800000,"current_weekly_remaining_percent":40}]}"#
        let snapshot = try MiniMaxProvider().parse(Data(json.utf8), now: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(snapshot.windows.map { $0.label.text(in: "en-US") } == ["MiniMax-M3 3-hour", "MiniMax-M3 weekly"])
        #expect(snapshot.windowLayout(at: .distantPast).headings.map { $0.short.text(in: "en-US") } == ["M3 3h", "M3 wk"])
        guard case .list = snapshot.windowLayout(at: .distantPast).mode else {
            Issue.record("Expected list, got \(snapshot.windowLayout(at: .distantPast).mode)")
            return
        }
    }

    @Test func differencesUsePercentagePoints() {
        for key in ["quota.pace.over", "history.week.aboveAverage", "history.week.belowAverage", "history.month.aboveAverage", "history.month.belowAverage"] {
            let message = LocalizedMessage(key, ["points": 13])
            #expect(message.text(in: "zh-CN").contains("13 个百分点"), "\(key)")
            #expect(message.text(in: "en-US").contains("13 pp"), "\(key)")
        }
    }

    @Test(arguments: ProviderRegistry.all.map(\.descriptor.id)) func descriptorsAreTranslated(id: String) throws {
        let descriptor = try #require(ProviderRegistry.provider(id)).descriptor
        var messages = [descriptor.summary] + [descriptor.keyNote].compactMap { $0 } + descriptor.regions.map(\.name) + descriptor.options.flatMap { [$0.title, $0.detail] }
        switch descriptor.access {
        case let .apiKey(label, _, _): messages.append(label)
        case let .localCredential(disclosures): messages += disclosures(descriptor.defaultRoot ?? "").flatMap { [$0.title, $0.detail] }
        }
        for message in messages {
            #expect(Self.source[message.key] != nil, "\(message.key)")
            for language in [Catalog.fallback, Catalog.pseudo] { #expect(!Self.hasHan(message.text(in: language)), "\(language) \(message.key)") }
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
        defer { I18n.shared.preview(nil) }
        I18n.shared.preview("zh-CN")
        let (live, capture) = render(make(), size: size)
        let chinese = try capture()
        I18n.shared.preview("en-US")
        var switched = try capture()
        let (fresh, captureFresh) = render(make(), size: size)
        var english = try captureFresh()
        // 电脑很忙时，异步读到的内容可能在画面“稳定”之后才出来：两边都再等等，最后要一样。
        for _ in 0..<10 where switched != english { (switched, english) = try (capture(), captureFresh()) }
        withExtendedLifetime((live, fresh)) {
            #expect(chinese != switched, "切换后画面没变")
            #expect(switched == english, "切换后还有没刷新的文字")
        }
    }

    private func makeState() throws -> AppState {
        AppState.isolated(try #require(UserDefaults(suiteName: "pb-test-\(UUID().uuidString)")))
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

    @Test func trendCard() throws {
        let provider = try #require(ProviderRegistry.provider("claude"))
        let state = try makeState(), now = Date(), reset = now.addingTimeInterval(3 * 86400)
        var snapshot = ProviderSnapshot(fetchedAt: now)
        snapshot.windows = [QuotaWindow(id: "weekly", label: LocalizedMessage("window.weekly"), usedPercent: 30, resetsAt: reset, duration: 7 * 86400)]
        let entry = QuotaStore.Entry(source: QuotaSource(id: UUID(), providerID: "claude", options: [:], addedAt: now), provider: provider,
                                     state: QuotaStore.SourceState(snapshot: snapshot), effectiveRefreshMinutes: 2)
        // 用水平线：斜线的抗锯齿每次会差 1/255，逐像素比对过不了。
        let sample = QuotaSample(seriesID: "weekly", unit: "percent", firstAt: now.addingTimeInterval(-30 * 3600), lastAt: now, value: 30,
                                 resetsAt: reset, duration: 7 * 86400)
        var data = QuotaTrendData(samples: ["weekly": [sample]], now: now, calendar: .current, usageAsOf: nil)
        data.error = LocalizedMessage("error.quota.clockBehind")
        try check(NSSize(width: 408, height: 460)) { QuotaTrendCard(state: state, entry: entry, data: data, now: now) }
    }

    /// 磁贴底部放不下时先截余额名称，金额和币种要完整，磁贴也不能被撑宽。合卡的左边还多一个小图标。
    @Test(arguments: Catalog.languages) func tileKeepsWholeAmount(language: String) throws {
        defer { I18n.shared.preview(nil) }
        I18n.shared.preview(language)
        let provider = try #require(ProviderRegistry.provider("claude")), now = Date()
        let source = QuotaSource(id: UUID(), providerID: "claude", options: [:], addedAt: now)
        let devices = ["Mac", "PC"].map { MergedQuota.Device(id: $0, title: $0, os: "macos", isLocal: $0 == "Mac", isRecent: true) }
        let shared = MergedQuota(members: [], devices: devices, resultDevice: nil, readingDevice: devices[0], localProblem: nil, expired: [], links: [], key: "")
        func render(_ amount: String, _ merged: MergedQuota?) throws -> CGImage {
            var snapshot = ProviderSnapshot(plan: "MAX", fetchedAt: now)
            snapshot.windows = [QuotaWindow(id: "weekly", label: LocalizedMessage("window.weekly"), usedPercent: 61, resetsAt: nil, duration: 7 * 86400)]
            snapshot.balances = [Balance(label: LocalizedMessage("provider.claude.extraUsage"), value: .verbatim(amount), detail: nil)]
            snapshot.resetCredits = ["Limit Reset", "Fable Reset"].map { ResetCredit(label: .verbatim($0), count: 1, expiresAt: nil, refills: nil) }
            let entry = QuotaStore.Entry(source: source, provider: provider, state: QuotaStore.SourceState(snapshot: snapshot), effectiveRefreshMinutes: 2, merged: merged)
            let renderer = ImageRenderer(content: QuotaTile(entry: entry, now: now).usesInterfaceTypesetting())
            renderer.proposedSize = ProposedViewSize(width: 186, height: nil) // 弹窗里一格的宽度
            renderer.scale = 2
            return try #require(renderer.cgImage)
        }
        for merged in [nil, shared] {
            for amount in ["$12.40", "123.45 EUR", "1,234.56 EUR", "123,456.78 JPY"] {
                let image = try render(amount, merged)
                #expect(image.width == 372, "\(language) \(amount) 把磁贴撑宽了")
                // 末位换一个字，画面不变就说明末位被截掉了。
                let last = try #require(amount.last)
                let changed = try render(amount.dropLast() + (last.isNumber ? "8" : "X"), merged)
                #expect(image.dataProvider?.data != changed.dataProvider?.data, "\(language) \(amount) 没有显示完整")
            }
        }
    }

    /// 状态栏里名称写在数值下面，不能比数值还宽，否则会把状态栏撑开。
    @Test(arguments: Catalog.languages) func statusStripStaysCompact(language: String) {
        let name = LocalizedMessage("statusBar.today").text(in: language)
        func width(_ name: String) -> CGFloat { StatusStrip.draw([.metric(value: "939.6M", name: name)], onDark: true).size.width }
        #expect(width(name) == width(""), "\(language) \(name)")
    }

    @Test func statusStripFollowsLanguage() throws {
        defer { I18n.shared.preview(nil) }
        let state = try makeState()
        state.statusBarItems = [StatusBarItem(kind: .tokens)]
        I18n.shared.preview("zh-CN")
        #expect(state.statusStrip == [.metric(value: "—", name: "今日")])
        I18n.shared.preview("en-US")
        #expect(state.statusStrip == [.metric(value: "—", name: "Today")])
    }
}
