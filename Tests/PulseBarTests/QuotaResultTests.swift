import Foundation
import Testing
@testable import PulseBar

@MainActor final class QuotaResultTests {
    private let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private let now = Date(timeIntervalSince1970: Double(time(nil)))
    private let fixtures = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../Fixtures/quota-cli")

    private struct Report: Decodable {
        struct Row: Decodable {
            struct Balance: Decodable { let value: Decimal }
            let balances: [Balance]
        }
        let subscriptions: [Row]
    }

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

    private func export(_ entries: [QuotaStore.Entry], aliases: [String: String] = [:]) throws -> StatusFile.Source {
        let file = StatusFile(me: "local", aliases: aliases, entries: entries, usage: .empty, usageReadAt: nil, calendar: .current, now: now, includeBalances: true)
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
            #expect(source.machine == .init(id: SyncID.machine(device: test.b, os: test.b == "local" ? "macos" : "windows"), local: test.b == "local"))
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

    /// 一次都没读到时没有获选读数，机器跟着卡上写的那个错误走，不能默认算本机的。
    @Test func errorWithoutAReadingNamesItsMachine() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let local = try entry(UUID(), "codex", ProviderSnapshot(fetchedAt: now))
        let silent = QuotaStore.Entry(source: local.source, provider: local.provider, state: .init(), effectiveRefreshMinutes: 2)
        let failed = SyncState.Source(ref: "r", provider: "codex", site: "", account: nil, title: nil, links: [], error: .auth, snapshot: nil)
        let device = SyncDevice(id: "r", name: "private", os: "windows", app: "1", syncedAt: now, clockOffset: 0,
                                state: SyncState(scannedAt: nil, sources: [failed], usage: []))
        let members = [SyncMember(device: "local", ref: SyncID.source(device: "local", local: local.id.uuidString)), SyncMember(device: "r", ref: "r")]
        let merger = QuotaMerger(me: "local", localName: "private", devices: [device], links: [:],
                                 overrides: Dictionary(uniqueKeysWithValues: members.map { ($0, "card") }), now: now)
        let source = try export(merger.entries([silent], usageLinks: [:]))
        #expect(source.error == .auth && source.machine == .init(id: "windows-fea1e8", local: false))
        #expect(try run("--text", exit: 1).hasSuffix("error=auth age=unknown machine=windows-fea1e8\n"))
    }

    @Test func newerRemoteWithoutAmounts() throws {
        struct Case: Decodable {
            let provider, local, remote, text: String
            let values: [String]
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        encoder.dateEncodingStrategy = .iso8601
        let cases = try decoder.decode([Case].self, from: Data(contentsOf: fixtures.appending(path: "merged-amounts.json")))
        var locals: [QuotaStore.Entry] = [], remotes: [QuotaStore.Entry] = []
        for test in cases {
            func sample(_ raw: String, age: Double) throws -> QuotaStore.Entry {
                let data = Data(raw.utf8), time = now.addingTimeInterval(-age)
                var snapshot: ProviderSnapshot
                if test.provider == "codex" {
                    let usage = try decoder.decode(CodexProvider.UsageResponse.self, from: data)
                    snapshot = try CodexProvider().reading(from: usage, now: time)
                } else {
                    snapshot = try DeepSeekProvider().parse(data, now: time)
                }
                snapshot.accountKey = SyncID.account(provider: test.provider, site: "", account: "private")
                return try entry(UUID(), test.provider, snapshot)
            }
            locals.append(try sample(test.local, age: 180))
            remotes.append(try sample(test.remote, age: 30))
        }
        let suite = "pb-merged-\(UUID())", defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "pb.statusFile")
        defaults.set(true, forKey: "pb.statusBalances")
        defaults.set(true, forKey: "pb.sync.enabled")
        defaults.set("LocalMac", forKey: "pb.sync.name")
        try encoder.encode(locals.map(\.source)).write(to: directory.appending(path: "quota-sources.json"))
        try encoder.encode(Dictionary(uniqueKeysWithValues: locals.map { ($0.id, $0.state) })).write(to: directory.appending(path: "quota-cache.json"))
        let store = QuotaStore(defaults: defaults, directory: directory, readSecret: { _ in fatalError("unexpected secret read") })
        let usage = directory.appending(path: "usage.sqlite")
        let center = SyncCenter(me: "local", defaults: defaults, usageURL: usage, devicesURL: directory.appending(path: "devices.sqlite"),
                                history: store.historyStore, discovers: false)
        let app = AppState(defaults: defaults, quotaStore: store, usageSources: .init(), usageDatabaseURL: usage, sync: center)
        let state = SyncState(me: "r", scannedAt: nil, sources: remotes.map(\.source),
                              states: Dictionary(uniqueKeysWithValues: remotes.map { ($0.id, $0.state) }), links: [:], usage: .init(), asOf: [:])
        let received = try decoder.decode(SyncState.self, from: encoder.encode(state))
        try received.check()
        let device = SyncDevice(id: "r", name: "RemoteMac", os: "macos", app: "1", syncedAt: now, clockOffset: 0, state: received)
        for devices in [[], [device]] {
            center.show((devices, [:]), hasNews: false) // 不启动网络或后台任务
            let file = app.statusFile
            try file.write(to: app.statusFileURL)
            let human = try run(nil, exit: 0), text = try run("--text", exit: 0), json = try run("--json", exit: 0)
            let report = try decoder.decode(Report.self, from: Data(json.utf8))
            #expect(text.split(separator: "\n").count == 2 && text.contains("codex-1 left week=75%") && text.contains("deepseek-1 total="))
            #expect(file.sources.allSatisfy { $0.readAt == Int(now.timeIntervalSince1970) - 180 })
            #expect(file.sources.allSatisfy { $0.machine == .init(id: "mac-2fcb0b", local: true, alias: "LocalMac") }) // 远端较新，但整条改用了本机的读数
            #expect(report.subscriptions.map { $0.balances.map(\.value.description) } == cases.map(\.values))
            for test in cases {
                #expect(human.contains(test.provider == "codex" ? "12,345.22 credits" : "63.42 CNY"))
                #expect(text.contains(test.text))
            }
        }
        #expect(app.entries.allSatisfy { $0.merged?.result?.device == "r" })
        defaults.removeObject(forKey: "pb.statusBalances")
        try app.statusFile.write(to: app.statusFileURL)
        let restricted = try run("--text", exit: 1)
        #expect(restricted.contains("partial=amount_scope left week=53% age=") && restricted.contains("unknown=amount_scope age="))
        #expect(restricted.split(separator: "\n").allSatisfy { $0.hasSuffix("machine=mac-fea1e8 machine_alias=RemoteMac") })
        let merger = QuotaMerger(me: "local", localName: "private", devices: [device], links: [:], overrides: [:], now: now)
        try StatusFile(me: "local", entries: merger.entries([], usageLinks: [:]), usage: .empty, usageReadAt: nil, calendar: .current, now: now,
                       includeBalances: true).write(to: app.statusFileURL)
        let line = try run("--text", exit: 1)
        #expect(line.contains("partial=remote_amounts left week=53% age=") && line.contains("unknown=remote_amounts age="))
        #expect(try run("--json", exit: 1).contains(#""unknownReason":"remote_amounts""#))
    }

    @Test func creditsCannotReplaceOrBorrowAWindow() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let localID = UUID()
        var local = ProviderSnapshot(fetchedAt: now - 180, accountKey: "A", quotaBalances: [.init(kind: .total, unit: "credits", value: 0)])
        let window = QuotaWindow(id: "secondary", label: .init("window.weekly"), usedPercent: 47, resetsAt: nil, duration: 604800)
        let remote = ProviderSnapshot(windows: [window], fetchedAt: now - 30)
        func send(_ localFailure: SyncState.Failure? = nil, remoteFailure: SyncState.Failure? = nil, aliases: [String: String] = [:]) throws -> StatusFile.Source {
            let source = SyncState.Source(ref: "r", provider: "codex", site: "", account: "A", title: nil, links: [],
                                          error: remoteFailure, snapshot: .init(remote))
            let device = SyncDevice(id: "r", name: "private", os: "macos", app: "1", syncedAt: now, clockOffset: 0,
                                    state: SyncState(scannedAt: nil, sources: [source], usage: []))
            let member = SyncMember(device: "local", ref: SyncID.source(device: "local", local: localID.uuidString))
            let merger = QuotaMerger(me: "local", localName: "private", devices: [device], links: [:],
                                     overrides: [member: "codex A"], now: now)
            return try export(merger.entries([entry(localID, "codex", local, localFailure)], usageLinks: [:]), aliases: aliases)
        }
        let source = try send()
        #expect(source.balances == nil && source.localCredits?.readAt == Int(now.timeIntervalSince1970) - 180)
        #expect(source.readAt == Int(now.timeIntervalSince1970) - 30)
        #expect(source.machine == .init(id: "mac-fea1e8", local: false) && source.localCredits?.machine == .init(id: "mac-2fcb0b", local: true))
        let line = try run("--text", exit: 0)
        #expect(line.contains("week=53% credits=0 credits_age=") && line.contains("credits_machine=local age="))
        #expect(line.hasSuffix("machine=mac-fea1e8\n"))
        let json = try run("--json", exit: 0)
        #expect(json.contains(#""readAt":"\#((now - 180).ISO8601Format())""#) && json.contains(#""readAt":"\#((now - 30).ISO8601Format())""#))
        #expect(try run(nil, exit: 0).contains("0 credits"))
        _ = try send(aliases: ["local": "mf", "r": "Mac mini"]) // 各带各的别名
        let named = try run("--text", exit: 0)
        #expect(named.contains("credits_machine=local credits_machine_alias=mf age=") && named.hasSuffix("machine=mac-fea1e8 machine_alias=\"Mac mini\"\n"))
        #expect(try run(nil, exit: 0).contains("on Mac mini (mac-fea1e8)"))
        #expect(try send(remoteFailure: .auth).error == .auth)
        #expect(try run("--text", exit: 1).contains("error=auth"))
        _ = try send(.network)
        #expect(try run("--text", exit: 1).contains("partial=remote_amounts left week=53% age="))
        local.fetchedAt = now - 1300
        _ = try send()
        #expect(try run("--text", exit: 1).contains("partial=remote_amounts left week=53% age="))
        local.fetchedAt = now - 180
        local.accountKey = "B" // 手动归到同一张卡，也不能借另一个账号的积分。
        _ = try send()
        #expect(try run("--text", exit: 1).contains("partial=remote_amounts left week=53% age="))
    }

    @Test func windowPoolsAndCompletenessAfterMerge() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        func check(_ provider: String, _ snapshot: ProviderSnapshot, remote: Bool, partial: String? = nil) throws -> String {
            let member = try entry(UUID(), provider, snapshot)
            let state = SyncState(me: "r", scannedAt: nil, sources: [member.source], states: [member.id: member.state],
                                  links: [:], usage: .init(), asOf: [:])
            let device = SyncDevice(id: "r", name: "private", os: "windows", app: "1", syncedAt: now, clockOffset: 0, state: state)
            let merger = QuotaMerger(me: "local", localName: "private", devices: remote ? [device] : [], links: [:], overrides: [:], now: now)
            let source = try export(merger.entries(remote ? [] : [member], usageLinks: [:]))
            #expect(source.windows.map(\.id) == snapshot.windows.map(\.id))
            #expect(source.partial == (partial != nil), "\(provider) remote=\(remote)")
            #expect(source.balances == nil)
            let text = try run("--text", exit: partial == nil ? 0 : 1)
            if let partial { #expect(text.contains("partial=\(partial) ")) }
            return text
        }

        let start = Int(now.timeIntervalSince1970) * 1000
        let mini = try MiniMaxProvider().parse(Data(#"""
        {"model_remains":[
            {"model_name":"private-A","current_interval_remaining_percent":80,"current_weekly_remaining_percent":70,
             "weekly_end_time":\#(start + 604800000)},
            {"model_name":"private-B","start_time":\#(start),"end_time":\#(start + 86400000),"weekly_end_time":\#(start + 604800000),
             "current_interval_remaining_percent":60,"current_weekly_remaining_percent":50}
        ]}
        """#.utf8), now: now)
        let agy = try AntigravityProvider().parse(
            #"{"groups":[{"buckets":[{"id":"gemini-5h","remainingFraction":0.8},{"id":"gemini-weekly","remainingFraction":0.7},{"id":"3p-5h","remainingFraction":0.6},{"id":"3p-weekly","remainingFraction":0.5}]}]}"#, now: now)
        func claude(_ extra: String) throws -> ProviderSnapshot {
            let json = #"{"five_hour":{"utilization":20},"seven_day":{"utilization":30},\#(extra)}"#
            let usage = try JSONDecoder().decode(ClaudeProvider.UsageResponse.self, from: Data(json.utf8))
            return try ClaudeProvider().buildSnapshot(usage: usage, plan: nil, withResets: true, queriedResets: true, previous: nil, now: now)
        }
        let spent = try claude(#""cedar_ember":{"eligible":true},"spend":{"enabled":true,"used":{"amount_minor":12345}}"#)
        let missing = try claude(#""cedar_ember":null"#)
        for remote in [false, true] {
            let minimax = try check("minimax", mini, remote: remote)
            #expect(minimax.contains("pool1-5h=80% pool1-week=70% reset="))
            #expect(minimax.contains("pool2-day=60% reset=") && minimax.contains("pool2-week=50% reset="))
            let antigravity = try check("antigravity", agy, remote: remote)
            #expect(antigravity.contains("gemini-5h=80% gemini-week=70% claude-pool-5h=60% claude-pool-week=50%"))
            #expect(try check("claude", spent, remote: remote).contains("claude-1 left 5h=80% week=70%"))
            _ = try check("claude", missing, remote: remote, partial: "reset_credits")
            #expect(try run(nil, exit: 1).contains("Reset credits unavailable"))
        }
        _ = try check("claude", claude(#""cedar_ember":{"eligible":false,"ineligible_reason":"private"}"#), remote: false)
        _ = try check("claude", claude(#""cedar_ember":{}"#), remote: false, partial: "reset_credits")

        let data = Data(#"{"rate_limit":{"primary_window":{"used_percent":10}},"credits":{"has_credits":true,"balance":"42.123456789123"}}"#.utf8)
        let usage = try JSONDecoder().decode(CodexProvider.UsageResponse.self, from: data)
        let codex = try CodexProvider().reading(from: usage, now: now)
        let remote = try check("codex", codex, remote: true, partial: "remote_amounts")
        #expect(!remote.contains("42.12"))
        let restricted = StatusFile(me: "local", entries: [try entry(UUID(), "codex", codex)], usage: .empty, usageReadAt: nil,
                                    calendar: .current, now: now, includeBalances: false)
        try restricted.write(to: directory.appending(path: "status.json"))
        let line = try run("--text", exit: 1)
        #expect(line.contains("partial=amount_scope") && !line.contains("42.12"))
        let unlimited = Data(#"{"rate_limit":{"primary_window":{"used_percent":10}},"credits":{"unlimited":true}}"#.utf8)
        let plan = try JSONDecoder().decode(CodexProvider.UsageResponse.self, from: unlimited)
        for remote in [false, true] {
            _ = try check("codex", CodexProvider().reading(from: plan, now: now), remote: remote)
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
            let amountText, humanCredits: String?
            let exit: Int32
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
            let restricted = StatusFile(me: "local", entries: cards, usage: .empty, usageReadAt: nil, calendar: .current, now: now, includeBalances: false)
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
            if provider == "codex" { #expect(human.contains("Codex #1  \(row.humanCredits ?? expected[0]) credits"), "\(human)") }
            if row.humanCredits != nil { continue } // 两种积分文本分别与样例比，只有 JSON 保留全部小数。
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
