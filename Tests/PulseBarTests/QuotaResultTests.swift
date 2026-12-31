import Foundation
import Testing
@testable import PulseBar

@MainActor final class QuotaResultTests {
    private let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private let now = Date(timeIntervalSince1970: Double(time(nil)))
    private let fixtures = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../Fixtures/quota-cli")

    /// 走独立进程，只有合成导出文件可读。测试包和两个可执行文件在同一产品目录。
    private func run(_ format: String?, exit: Int32) throws -> String {
        let process = Process(), pipe = Pipe()
        process.executableURL = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appending(path: "PulseBarCLI")
        process.arguments = ["quota"] + [format].compactMap { $0 }
        process.environment = ["PULSEBAR_SUPPORT_DIR": directory.path, "HOME": directory.path,
                               "CFFIXED_USER_HOME": directory.path, "CODEX_HOME": directory.path]
        process.standardOutput = pipe
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        #expect(process.terminationStatus == exit)
        #expect(!output.contains("private"))
        return output
    }

    private func entry(_ id: UUID, _ provider: String, _ snapshot: ProviderSnapshot, _ error: SyncState.Failure? = nil) throws -> QuotaStore.Entry {
        let source = QuotaSource(id: id, providerID: provider, nickname: "private", options: [:], addedAt: now)
        return QuotaStore.Entry(source: source, provider: try #require(ProviderRegistry.provider(provider)),
                                state: .init(snapshot: snapshot, error: error.map { _ in .verbatim("private") }, failure: error, lastAttempt: now),
                                effectiveRefreshMinutes: 2)
    }

    private func export(_ entries: [QuotaStore.Entry]) throws -> StatusFile.Source {
        let file = StatusFile(entries: entries, usage: .empty, usageReadAt: nil, calendar: .current, now: now, includeBalances: true)
        try file.write(to: directory.appending(path: "status.json"))
        #expect(file.sources.count == 1)
        return try #require(file.sources.first)
    }

    @Test func resultMemberOwnsReadingAndFailure() throws {
        struct Case: Decodable {
            let a, b: String
            let errorA, errorB: SyncState.Failure?
            let status: String
            let exit: Int32
        }
        let path = fixtures.appending(path: "merge.json")
        let cases = try JSONDecoder().decode([Case].self, from: Data(contentsOf: path))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        // 同机时 A 按成员编号排第一，B 成功的时间更晚。
        let ids = [UUID(), UUID()].sorted { SyncID.source(device: "local", local: $0.uuidString) < SyncID.source(device: "local", local: $1.uuidString) }
        func reading(_ remaining: Double, age: Double) -> ProviderSnapshot {
            let window = QuotaWindow(id: "primary", label: .init("window.fiveHour"), usedPercent: 100 - remaining,
                                     resetsAt: now.addingTimeInterval(6000), duration: 18000)
            return ProviderSnapshot(windows: [window], fetchedAt: now.addingTimeInterval(-age), accountKey: "private")
        }
        for test in cases {
            let a = try entry(ids[0], "codex", reading(30, age: 150), test.errorA)
            let b = try entry(ids[1], "codex", reading(3, age: 75), test.errorB)
            var locals: [QuotaStore.Entry] = [], devices: [SyncDevice] = []
            for (device, member) in [(test.a, a), (test.b, b)] {
                if device == "local" {
                    locals.append(member)
                } else {
                    let state = SyncState(me: device, scannedAt: nil, sources: [member.source], states: [member.id: member.state],
                                          links: [:], usage: .init(), asOf: [:])
                    devices.append(SyncDevice(id: device, name: "private", os: "windows", app: "1", syncedAt: now, clockOffset: 0, state: state))
                }
            }
            let merger = QuotaMerger(me: "local", localName: "private", devices: devices, links: [:], overrides: [:], now: now)
            let cards = merger.entries(locals, usageLinks: [:])
            let card = try #require(cards.first)
            let selected = SyncMember(device: test.b, ref: SyncID.source(device: test.b, local: b.id.uuidString))
            #expect(card.merged?.result == selected)
            let history = try #require(card.historyWindows.first)
            let reading = try #require(card.reading(of: history, at: now))
            #expect(reading.readAt == now.addingTimeInterval(-75))
            #expect(reading.remaining == 3)
            #expect(reading.state == (test.errorB == nil ? .current : .lastKnown))
            #expect(card.readingFailure == test.errorB)
            let source = try export(cards)
            #expect(source.readAt == Int(now.timeIntervalSince1970) - 75)
            #expect(source.windows.first?.remaining == 3)
            #expect(source.error == test.errorB, "\(test)")
            let result = try run("--json", exit: test.exit)
            let report = try #require(JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any])
            let row = try #require((report["subscriptions"] as? [[String: Any]])?.first)
            let window = try #require((row["windows"] as? [[String: Any]])?.first)
            #expect(report["status"] as? String == test.status, "\(test)")
            #expect(row["status"] as? String == test.status)
            #expect(row["error"] as? String == test.errorB?.rawValue)
            #expect(window["status"] as? String == (test.errorB == nil ? "ok" : "error"))
            if test.errorB == nil { #expect(window["remainingPercent"] as? Int == 3) }
            else { #expect(window["remainingPercent"] is NSNull) }
        }
    }

    @Test func remoteOfflineOrReset() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for offline in [true, false] {
            // 设备时钟不同步时，离线来源可能带有看似很新的时间戳。
            let window = QuotaWindow(id: "primary", label: .init("window.fiveHour"), usedPercent: 97,
                                     resetsAt: now.addingTimeInterval(offline ? 6000 : 0), duration: 18000)
            let member = try entry(UUID(), "codex", ProviderSnapshot(windows: [window], fetchedAt: now.addingTimeInterval(-75)))
            let state = SyncState(me: "r", scannedAt: nil, sources: [member.source], states: [member.id: member.state],
                                  links: [:], usage: .init(), asOf: [:])
            let device = SyncDevice(id: "r", name: "private", os: "windows", app: "1", syncedAt: now.addingTimeInterval(offline ? -2000 : 0),
                                    clockOffset: 0, state: state)
            let merger = QuotaMerger(me: "local", localName: "private", devices: [device], links: [:], overrides: [:], now: now)
            let cards = merger.entries([], usageLinks: [:])
            let card = try #require(cards.first)
            let history = try #require(card.historyWindows.first)
            let reading = try #require(card.reading(of: history, at: now))
            #expect(reading.state == (offline ? .lastKnown : .awaiting))
            #expect(reading.remaining == (offline ? 3 : nil))
            let source = try export(cards)
            #expect(source.windows.count == 1)
            let line = try run("--text", exit: 1)
            #expect(line.contains("5h=stale") && !line.contains("3%"))
        }
    }

    /// 界面和命令对期限的判断一样：本机、远端，到期前后，以及旧版没传到期时间。
    @Test func expiryAgreesWithTheApp() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let expiries: [TimeInterval?] = [3600, 0, -35, nil]
        for (provider, id) in [("stepfun", "subscription"), ("qoder", "plan")] {
            for (index, isRemote) in expiries.indices.flatMap({ [($0, false), ($0, true)] }) where expiries[index] != nil || isRemote {
                let window = QuotaWindow(id: id, label: .init("window.plan"), usedPercent: 75, resetsAt: nil, duration: nil, expiresAt: expiries[index].map(now.addingTimeInterval))
                let member = try entry(UUID(), provider, ProviderSnapshot(windows: [window], fetchedAt: now.addingTimeInterval(-75)))
                let state = SyncState(me: "r", scannedAt: nil, sources: [member.source], states: [member.id: member.state], links: [:], usage: .init(), asOf: [:])
                let device = SyncDevice(id: "r", name: "private", os: "windows", app: "1", syncedAt: now, clockOffset: 0, state: state)
                let merger = QuotaMerger(me: "local", localName: "private", devices: isRemote ? [device] : [], links: [:], overrides: [:], now: now)
                let card = try #require(merger.entries(isRemote ? [] : [member], usageLinks: [:]).first), reading = try #require(card.tightestReading(at: now))
                _ = try export([card])
                let expected = switch expiries[index] {
                case nil: "unknown"
                case let time?: time > 0 ? "ok" : "stale"
                }
                let result = try run("--json", exit: expected == "ok" && !isRemote ? 0 : 1)
                let report = try #require(JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any])
                let row = try #require((report["subscriptions"] as? [[String: Any]])?.first), shown = try #require((row["windows"] as? [[String: Any]])?.first)
                #expect(shown["status"] as? String == expected, "\(provider) \(isRemote) \(index)")
                #expect((shown["remainingPercent"] as? Int) == (expected == "ok" ? 25 : nil))
                #expect((reading.state == .current) == (expected == "ok"), "\(provider) \(isRemote) \(index)")
            }
        }
    }

    @Test func decimalAmountsAfterCacheReload() throws {
        struct Case: Decodable {
            // 保留服务响应原文。中途经 JSONSerialization 会把小数改写成 Double。
            let provider, response: String
            let subscription: String?
            let expected: [String]
            let amountText: String?
            let exit: Int32
        }
        struct Report: Decodable {
            struct Row: Decodable {
                struct Balance: Decodable { let value: Decimal }
                let balances: [Balance]
            }
            let subscriptions: [Row]
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cases = try String(contentsOf: fixtures.appending(path: "amounts.json"), encoding: .utf8)
            .replacingOccurrences(of: "2027-02-01T08:00:00Z", with: (now + 17 * 86400).ISO8601Format())
        let rows = try JSONDecoder().decode([Case].self, from: Data(cases.utf8))
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        encoder.dateEncodingStrategy = .iso8601
        decoder.dateDecodingStrategy = .iso8601
        for row in rows {
            let provider = row.provider, expected = row.expected, data = Data(row.response.utf8)
            let snapshot: ProviderSnapshot
            switch provider {
            case "codex":
                let usage = try QuotaJSON.decode(CodexProvider.UsageResponse.self, from: data, what: .verbatim("Codex"))
                snapshot = try CodexProvider().reading(from: usage, now: now)
            case "ollama": snapshot = try OllamaCloudProvider().parse(data, now: now)
            case "openrouter": snapshot = try OpenRouterProvider().parseCredits(data, now: now)
            case "mimo": snapshot = try MiMoProvider().parseBalance(data, now: now)
            case "deepseek": snapshot = try DeepSeekProvider().parse(data, now: now)
            case "commandcode":
                let plan = Data(try #require(row.subscription).utf8)
                snapshot = try CommandCodeProvider().parse(credits: data, subscription: plan, now: now)
            default: Issue.record("Missing parser for \(provider)"); continue
            }
            let cached = try decoder.decode(ProviderSnapshot.self, from: encoder.encode(snapshot))
            let member = try entry(UUID(), provider, cached)
            let merger = QuotaMerger(me: "local", localName: "private", devices: [], links: [:], overrides: [:], now: now)
            let cards = merger.entries([member], usageLinks: [:])
            let restricted = StatusFile(entries: cards, usage: .empty, usageReadAt: nil, calendar: .current, now: now, includeBalances: false)
            #expect(restricted.sources.first?.balances == nil && restricted.sources.first?.partial == true)
            _ = try export(cards)
            let json = try run("--json", exit: row.exit)
            let report = try decoder.decode(Report.self, from: Data(json.utf8))
            let amounts = try #require(report.subscriptions.first?.balances.map(\.value))
            #expect(amounts.map(\.description) == expected, "\(provider)")
            if expected.last == "0.07" {
                #expect(try #require(amounts.last) >= Decimal(7) / 100, "\(provider)")
            }
            let human = try run(nil, exit: row.exit)
            let text = try run("--text", exit: row.exit)
            if let amountText = row.amountText { #expect(text.contains(" \(amountText) age="), "\(text)") }
            if provider == "codex" { #expect(human.contains("Codex #1  \(expected[0]) credits"), "\(human)") }
            for value in expected {
                #expect(human.contains(" \(value) "), "\(provider) \(human)")
                #expect(text.contains("=\(value) "), "\(provider) \(text)")
            }
        }
    }

    @Test func oldCacheDoesNotInventPrecision() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        // 老版缓存已经丢失来源的十进制原文，不能擅自把它改成 0.07。
        let old = Data(#"[{"currency":"USD","kind":"topped_up","value":0.06999999999999999}]"#.utf8)
        let snapshot = ProviderSnapshot(fetchedAt: now, balanceAmounts: try JSONDecoder().decode([BalanceAmount].self, from: old))
        _ = try export([entry(UUID(), "openrouter", snapshot)])
        #expect(try run("--json", exit: 0).contains(#""value":0.06999999999999999"#))
    }

    @Test func balanceCompletenessAndPrecision() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        // 子进程使用系统时钟，将样例的月套餐周期整体平移到今天。
        let input = try String(contentsOf: fixtures.appending(path: "ollama.json"), encoding: .utf8)
            .replacingOccurrences(of: "2027-01-01T08:00:00Z", with: (now - 14 * 86400).ISO8601Format())
            .replacingOccurrences(of: "2027-02-01T08:00:00Z", with: (now + 17 * 86400).ISO8601Format())
        var ollama = try OllamaCloudProvider().parse(Data(input.utf8), now: now)
        let current = try export([entry(UUID(), "ollama", ollama)])
        #expect(!current.partial)
        #expect(try run("--text", exit: 0).contains("included=12.5 USD"))
        ollama.quotaBalances = nil // 旧缓存只有另购余额和已取整的套餐显示信息。
        let old = try export([entry(UUID(), "ollama", ollama)])
        #expect(old.partial && old.balances?.count == 1)
        let line = try run("--text", exit: 1)
        #expect(line.contains("partial") && line.contains("topped_up=3.25 USD") && !line.contains("included="))

        let data = Data(#"{"balance_infos":[{"currency":"CNY","total_balance":"86.21"},{"currency":"USD","total_balance":"0.125"}]}"#.utf8)
        let snapshot = try DeepSeekProvider().parse(data, now: now)
        let source = try export([entry(UUID(), "deepseek", snapshot)])
        #expect(source.balances?.map(\.value) == [86.21, 0.125])
        for format in [nil, "--text", "--json"] {
            let output = try run(format, exit: 0)
            if format == "--json" {
                #expect(output.contains(#""value":86.21}"#) && output.contains(#""value":0.125}"#))
            } else {
                #expect(output.contains("86.21 CNY") && output.contains("0.125 USD"))
            }
        }
    }
}
