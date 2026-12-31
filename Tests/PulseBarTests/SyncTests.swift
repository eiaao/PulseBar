import AppKit
import CryptoKit
import Foundation
import Network
import SwiftUI
import Testing
@testable import PulseBar

/// 每次都一样的随机数（SplitMix64）。
struct SeededRandom: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// 协议样本：`Tests/Fixtures/sync/` 由 reference.mjs 生成，Windows 版用同一份。
func syncFixture<T: Decodable>(_ name: String, as type: T.Type = T.self) throws -> T {
    let url = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appending(path: "Fixtures/sync/\(name).json")
    return try JSONDecoder().decode(T.self, from: Data(contentsOf: url))
}

func hexData(_ text: String) -> Data {
    Data(stride(from: 0, to: text.count, by: 2).map { UInt8(text.dropFirst($0).prefix(2), radix: 16)! })
}

struct SyncTests {
    // MARK: - 标识和加密

    @Test func identitiesMatchTheSamples() throws {
        struct Samples: Decodable {
            struct Device: Decodable { let hardware, user, id: String }
            struct Account: Decodable { let provider, site, account, key: String }
            struct Source: Decodable { let device, local, ref: String }
            struct Request: Decodable {
                struct Log: Decodable { let session: String?, sequence: Int?, time: Int64?, input, output, cacheRead, cacheWrite: Int? }
                let source, id: String, log: Log
            }
            let device: [Device], account: [Account], source: [Source], request: [Request]
        }
        let samples: Samples = try syncFixture("identity")
        for s in samples.device { #expect(SyncID.device(hardware: s.hardware, user: s.user) == s.id) }
        for s in samples.account { #expect(SyncID.account(provider: s.provider, site: s.site, account: s.account) == s.key) }
        for s in samples.source { #expect(SyncID.source(device: s.device, local: s.local) == s.ref) }
        for s in samples.request {
            #expect(SyncID.source(device: samples.device[0].id, local: s.source) == s.source)
            let id = switch s.source {
            case "copilot": CopilotLogReader.requestID(session: s.log.session!, sequence: s.log.sequence!)
            case "kimi": KimiLogReader.requestID(time: s.log.time!, input: s.log.input!, output: s.log.output!, cacheRead: s.log.cacheRead!, cacheWrite: s.log.cacheWrite!)
            default: OpenCodeLogReader.requestID(time: s.log.time!, input: s.log.input!, output: s.log.output!, cacheRead: s.log.cacheRead!, cacheWrite: s.log.cacheWrite!)
            }
            #expect(id == s.id)
        }
    }

    struct ChannelSamples: Decodable {
        struct Frame: Decodable { let from: String, counter: Int, bytes: String }
        let code: String, accepted: [String], groupKey, groupTag, clientRandom, serverRandom: String
        let frames: [Frame]
    }

    @Test func channelMatchesTheSamples() throws {
        let samples: ChannelSamples = try syncFixture("channel")
        let code = try #require(SyncCode(samples.code)), group = SyncGroup(code)
        for text in samples.accepted { #expect(SyncCode(text) == code) }
        #expect(group.key.hex == samples.groupKey)
        #expect(group.tag == samples.groupTag)
        let client = SyncCipher.magic + hexData(samples.clientRandom), server = SyncCipher.magic + hexData(samples.serverRandom)
        var ends = ["client": try SyncCipher(group: group, mine: server, theirs: client, isClient: false),
                    "server": try SyncCipher(group: group, mine: client, theirs: server, isClient: true)]
        for frame in samples.frames {
            let bytes = hexData(frame.bytes)
            let plain = try ends[frame.from]!.open(length: bytes.prefix(4), body: bytes.dropFirst(4))
            let message = try JSONDecoder().decode(SyncMessage.self, from: plain)
            #expect(message.hello?.isValid == true || message.pull == SyncPull(state: nil, usage: .start, history: .start))
        }
    }

    @Test func codesThatAreNotCompleteAreRejected() {
        #expect(SyncCode("VNWW-1S1M-RR1V") == nil)
        #expect(SyncCode("VNWW-1S1M-RR1V-T0XU") == nil) // 没有 U
        let code = SyncCode.generate()
        #expect(SyncCode(code.display) == code)
        #expect(code.display.count == 19)
    }

    private func pair(_ client: SyncCode, _ server: SyncCode) throws -> (client: SyncCipher, server: SyncCipher) {
        let a = SyncCipher.greeting(), b = SyncCipher.greeting()
        return (try SyncCipher(group: SyncGroup(client), mine: a, theirs: b, isClient: true), try SyncCipher(group: SyncGroup(server), mine: b, theirs: a, isClient: false))
    }

    @Test func framesOnlyOpenInOrderWithTheRightKey() throws {
        let code = SyncCode.generate(), plain = Data(#"{"error":"version","v":1}"#.utf8)
        func open(_ cipher: inout SyncCipher, _ frame: Data) throws -> Data { try cipher.open(length: frame.prefix(4), body: frame.dropFirst(4)) }

        var (client, server) = try pair(code, code)
        let first = try client.seal(plain), second = try client.seal(plain)
        #expect(throws: SyncError.undecryptable) { try open(&server, second) } // 跳过一帧
        #expect(try open(&server, first) == plain)
        #expect(throws: SyncError.undecryptable) { try open(&server, first) } // 重放
        #expect(throws: SyncError.undecryptable) { try open(&client, second) } // 送回给自己
        var changed = second
        changed[10] ^= 1
        #expect(throws: SyncError.undecryptable) { try open(&server, changed) }
        #expect(try open(&server, second) == plain)

        var (other, _) = try pair(.generate(), code)
        #expect(throws: SyncError.undecryptable) { try open(&server, other.seal(plain)) }
        #expect(throws: SyncError.malformed) { try SyncCipher.bodyLength(Data([1, 0, 0, 1])) } // 超过 16 MiB
        #expect(throws: SyncError.malformed) { try SyncCipher.bodyLength(Data([0, 0, 0, 15])) }
    }

    /// 很小的一帧解压后超过上限时要停下，不能撑满内存。
    @Test func bombsAreRejected() throws {
        let code = SyncCode.generate(), a = SyncCipher.greeting(), b = SyncCipher.greeting()
        var server = try SyncCipher(group: SyncGroup(code), mine: b, theirs: a, isClient: false)
        let keys = HKDF<SHA256>.deriveKey(inputKeyMaterial: SyncGroup(code).key, salt: a.dropFirst(4) + b.dropFirst(4), info: Data("pulsebar-session-v1".utf8), outputByteCount: 64)
        let packed = try (Data(count: SyncCipher.maxPlain + 1) as NSData).compressed(using: .zlib) as Data
        let length = withUnsafeBytes(of: UInt32(packed.count + 16).bigEndian) { Data($0) }
        let box = try AES.GCM.seal(packed, using: SymmetricKey(data: keys.bytes.prefix(32)), nonce: AES.GCM.Nonce(data: Data(count: 12)), authenticating: length)
        #expect(throws: SyncError.malformed) { try server.open(length: length, body: box.ciphertext + box.tag) }
    }

    // MARK: - 消息

    private let hello = SyncHello(id: String(repeating: "b", count: 32), name: "Mini", os: "macos", app: "0.1.0", now: 1_800_000_000_000)

    @Test func nullsAreWrittenAndMissingFieldsAreRejected() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        #expect(String(decoding: try encoder.encode(SyncMessage(pull: SyncPull(state: nil, usage: .start, history: .start))), as: UTF8.self)
            == #"{"pull":{"history":{"after":0,"store":null},"state":null,"usage":{"after":0,"store":null}}}"#)
        #expect(throws: (any Error).self) { try JSONDecoder().decode(SyncPull.self, from: Data(#"{"usage":{"store":null,"after":0},"history":{"store":null,"after":0}}"#.utf8)) }
        let usage = #"{"ref":"claude","kind":"claude","name":"Claude Code","brand":"claude","enabled":true,"builtIn":true,"wsl":false"#
        #expect(try JSONDecoder().decode(SyncState.Usage.self, from: Data((usage + #","asOf":null}"#).utf8)).asOf == nil)
        #expect(throws: (any Error).self) { try JSONDecoder().decode(SyncState.Usage.self, from: Data((usage + "}").utf8)) }
    }

    @Test(arguments: [
        (#"["claude","1",1800000000000,null,1,2,3,4,5]"#, true), (#"["claude","1",1800000000000,"m",1,2,3,4]"#, false), (#"["claude","1",1800000000000,"m",1,2,3,4,5,6]"#, false),
        (#"["claude","1",1800000000000,"m",-1,2,3,4,5]"#, false), (#"["claude","1",1800000000000,"m",1000000000001,2,3,4,5]"#, false), (#"["claude","1",4102444800001,"m",1,2,3,4,5]"#, false),
        (#"["claude","1","x","m",1,2,3,4,5]"#, false),
    ])
    func usageRowsAreChecked(_ json: String, valid: Bool) {
        #expect(((try? JSONDecoder().decode(SyncUsageRow.self, from: Data(json.utf8))) != nil) == valid)
    }

    @Test(arguments: [
        #"["s","a1","weekly","percent",1800000000000,1800000600000,42.5,1800300000000,604800]"#, #"["s","a1","balance:CNY:total","CNY",1800000000000,1800000600000,9.5,null,null]"#,
        #"["c","a1",12,"weekly",{"key":"window.weekly","params":{}},604800,1800300000000,1799700000000,1800000600000,62,42.5,1,340,false]"#,
    ])
    func historyRowsSurviveARoundTrip(_ json: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        #expect(String(decoding: try encoder.encode(JSONDecoder().decode(SyncHistoryRow.self, from: Data(json.utf8))), as: UTF8.self) == json)
    }

    // MARK: - 合并

    @Test func usageMatchesTheSamples() throws {
        struct Case: Decodable {
            struct Event: Decodable { let source, id: String, ts: Int64, input, output, cacheRead, write5m, write1h: Int }
            struct Device: Decodable { let device: String, disabled: [String]?, builtIn: [String: String], events: [Event] }
            struct Scope: Decodable { let device: String?, links: [String]?, until: Int64? }
            struct Merged: Decodable { let requests, tokens: Int, share: [String: Int] }
            let name: String, devices: [Device], scope: Scope, merged: Merged
        }
        for sample in try syncFixture("usage-merge", as: [Case].self) {
            let scope: UsageMerge.Scope = sample.scope.device.map { .device($0) } ?? sample.scope.links.map { links in
                .members(Set(links.map { let parts = $0.split(separator: " ").map(String.init); return SyncMember(device: parts[0], ref: parts[1]) }))
            } ?? .all
            let items = sample.devices.flatMap { d in d.events.filter { d.disabled?.contains($0.source) != true }.map { e in
                UsageMerge.Item(member: SyncMember(device: d.device, ref: e.source), kind: d.builtIn[e.source], row: SyncUsageRow(source: e.source, event: UsageEvent(
                    id: e.id, ts: e.ts, sessionID: "", input: e.input, output: e.output, cacheRead: e.cacheRead, cacheWrite5m: e.write5m, cacheWrite1h: e.write1h)))
            } }.filter { scope.contains($0.member) }
            for order in [items, items.reversed()] {
                let kept = UsageMerge.deduplicated(order).filter { $0.row.ts < sample.scope.until ?? .max }
                #expect(kept.count == sample.merged.requests, "\(sample.name)")
                #expect(kept.reduce(into: [:]) { $0[$1.member.device, default: 0] += $1.row.tokens } == sample.merged.share, "\(sample.name)")
            }
        }
    }

    @Test func accountsMatchTheSamples() throws {
        struct Case: Decodable {
            struct Source: Decodable { let device, ref, provider: String, account: String?, at, resetsAt: Int64?, title: String?, links: [String] }
            struct Card: Decodable { let members: [[String]], result, resets: [String]?, title: String?, links: [String] }
            let name, local: String, sources: [Source], cards: [Card]
        }
        func member(_ parts: [String]) -> SyncMember { SyncMember(device: parts[0], ref: parts[1]) }
        for sample in try syncFixture("accounts-merge", as: [Case].self) {
            let sources = sample.sources.map {
                AccountMerge.Source(member: SyncMember(device: $0.device, ref: $0.ref), provider: $0.provider, account: $0.account, at: $0.at, resetsAt: $0.resetsAt, title: $0.title, links: $0.links)
            }
            let expected = sample.cards.map { c in
                AccountMerge.Card(members: c.members.map(member), result: c.result.map(member), resets: c.resets.map(member), title: c.title,
                                  links: Set(c.links.map { member($0.split(separator: " ").map(String.init)) }))
            }
            #expect(AccountMerge.cards(sources, local: sample.local) == expected, "\(sample.name)")
            #expect(AccountMerge.cards(sources.reversed(), local: sample.local) == expected, "\(sample.name)")
        }
    }

    @Test func manualGroupsWinOverAccounts() {
        func source(_ ref: String, _ account: String?) -> AccountMerge.Source {
            AccountMerge.Source(member: SyncMember(device: "a", ref: ref), provider: "glm", account: account, at: nil, resetsAt: nil, title: nil, links: [])
        }
        let sources = [source("1", "x"), source("2", "x"), source("3", nil)]
        let split = AccountMerge.cards(sources, local: "a", overrides: [sources[1].member: "alone", sources[2].member: "glm x"])
        #expect(split.map { $0.members.map(\.ref) } == [["1", "3"], ["2"]])
    }

    // MARK: - 历史

    struct Row: Decodable {
        let device, ref, series, unit: String?, first, last: Int64, value: Double?, resetsAt: Int64?, duration: Double?
        let id: Int64?, window: String?, total, peak: Double?, resets, samples: Int?, closed: Bool?, incomplete: Bool?, tokens: [Int64]?

        /// 样本里没有单位，由系列名得出。
        var sample: SyncSample {
            let unit = series!.hasPrefix("balance:") ? String(series!.split(separator: ":")[1]) : QuotaReading.percentUnit
            return SyncSample(source: ref ?? "", series: series!, unit: unit, first: first, last: last, value: value!, resetsAt: resetsAt, duration: duration)
        }
        var cycle: SyncCycle {
            SyncCycle(source: ref!, id: id!, window: window!, label: LocalizedMessage("window.weekly"), duration: duration, resetsAt: resetsAt, first: first, last: last,
                      total: total!, peak: peak!, resets: resets!, samples: samples!, closed: closed!)
        }
    }

    private func sources(samples: [Row], cycles: [Row] = []) -> [HistoryMerge.Source] {
        var result: [SyncMember: HistoryMerge.Source] = [:]
        func member(_ row: Row) -> SyncMember { SyncMember(device: row.device!, ref: row.ref!) }
        for row in samples { result[member(row), default: .init(member: member(row))].samples.append(QuotaSample(row.sample)) }
        for row in cycles { result[member(row), default: .init(member: member(row))].cycles.append(row.cycle) }
        return Array(result.values)
    }

    @Test func historySamplesMatchTheSamples() throws {
        struct Case: Decodable { let name: String, now: Int64?, rows, merged: [Row] }
        for sample in try syncFixture("samples-merge", as: [Case].self) {
            let expected = Dictionary(grouping: sample.merged.map { QuotaSample($0.sample) }, by: \.seriesID)
            #expect(HistoryMerge.samples(sources(samples: sample.rows), now: sample.now.map { Date(milliseconds: Int($0)) } ?? .distantFuture) == expected, "\(sample.name)")
        }
    }

    @Test func historyCyclesMatchTheSamples() throws {
        struct Case: Decodable { let name: String, rows, samples, merged: [Row] }
        for sample in try syncFixture("cycles-merge", as: [Case].self) {
            let all = sources(samples: sample.samples, cycles: sample.rows), curves = HistoryMerge.samples(all)
            for window in Set(sample.rows.map { $0.window! }) {
                let merged = [false, true].flatMap { HistoryMerge.cycles(window, isShort: $0, sources: all, curve: curves[window] ?? []) }
                let expected = sample.merged.filter { $0.window == window }.map { row in
                    func date(_ time: Int64) -> Date { Date(milliseconds: Int(time)) }
                    return HistoryMerge.Cycle(resetsAt: row.resetsAt.map(date), duration: row.duration, first: date(row.first), last: date(row.last), total: row.total!, peak: row.peak!,
                                              resets: row.resets!, closed: row.closed!, incomplete: row.incomplete!, tokens: date(row.tokens![0])..<date(row.tokens![1]))
                }
                #expect(merged == expected, "\(sample.name)")
            }
        }
    }

    // MARK: - 发送和接收

    /// 一台机器的两个库，加上另一台的接收库。
    final class Pair {
        let home = FileManager.default.temporaryDirectory.appending(path: "pb-sync-\(UUID().uuidString)")
        let usage: UsageStore
        let history: QuotaHistoryStore
        let received: DeviceStore
        let sender = String(repeating: "b", count: 32), receiver = String(repeating: "a", count: 32)

        init() throws {
            usage = try UsageStore(url: home.appending(path: "usage.sqlite"))
            history = QuotaHistoryStore(databaseURL: home.appending(path: "history.sqlite"))
            received = try DeviceStore(url: home.appending(path: "devices.sqlite"))
        }
        deinit { try? FileManager.default.removeItem(at: home) }

        func log(_ id: String, _ events: [(id: String, output: Int)], replaces: Bool = true) throws {
            let source = UsageSource.builtIn(home: home)[0]
            let log = UsageLog(source: source, id: id, path: "/\(id)", signature: try FileSignature(path: home.path))
            try usage.commit(LogReadResult(replacesAll: replaces, events: events.map {
                UsageEvent(id: $0.id, ts: 1_800_000_000_000, sessionID: "s", project: "/Users/someone/secret", model: "claude-opus-5-6", input: 1, output: $0.output, cacheRead: 0, cacheWrite5m: 0, cacheWrite1h: 0)
            }, progress: LogProgress(path: "/\(id)", parserVersion: 1)), for: log)
        }

        /// 一页一页拉完，每条回复都过一遍 JSON。
        @discardableResult
        func pull(limit: Int = 2, isCurrent: Bool = true) async throws -> Int {
            var batch = SyncBatch(from: try received.nextPull(from: sender)), pages = 0
            while true {
                let reply = SyncReply(stateHash: "h", state: batch.stateHash == "h" ? nil : SyncState(scannedAt: nil, sources: [], usage: []),
                                      usage: try usage.syncPage(for: receiver, after: batch.usage.cursor, me: sender, limit: limit),
                                      history: try await history.syncPage(for: receiver, after: batch.history.cursor, me: sender, limit: limit))
                let wire = try JSONEncoder().encode(reply)
                #expect(!String(decoding: wire, as: UTF8.self).contains("secret"))
                try batch.add(JSONDecoder().decode(SyncReply.self, from: wire))
                pages += 1
                if !reply.usage.more && !reply.history.more { break }
            }
            try received.apply(batch, from: SyncHello(id: sender, name: "Mini", os: "macos", app: "0.1.0", now: 1_800_000_000_000), clockOffset: 0, address: nil, now: Date(milliseconds: 1_800_000_000_000)) { isCurrent }
            return pages
        }

        func usageRows() throws -> [String: Int] {
            var rows: [String: Int] = [:]
            try received.usageRows { rows[$1.id] = $1.output }
            return rows
        }
    }

    // MARK: - 只登记真的变了的

    /// 一条请求；`nil` 的列按需要给。
    private static func event(_ id: String, ts: Int64 = 1, model: String? = nil, tier: String? = nil, output: Int = 1, reasoning: Int? = nil) -> UsageEvent {
        UsageEvent(id: id, ts: ts, sessionID: "s", project: nil, model: model, serviceTier: tier, input: 1, output: output, reasoning: reasoning, cacheRead: 0, cacheWrite5m: 0, cacheWrite1h: 0)
    }

    private static func commit(_ events: [UsageEvent], replaces: Bool = true, to store: UsageStore) throws {
        let source = UsageSource.builtIn(home: URL(filePath: "/"))[0], log = UsageLog(source: source, id: "l", path: "/l", signature: try FileSignature(path: "/"))
        try store.commit(LogReadResult(replacesAll: replaces, events: events, progress: LogProgress(path: "/l", parserVersion: 1)), for: log)
    }

    private static func lastChange(_ store: UsageStore) throws -> Int {
        var seq = 0
        try store.db.query("SELECT max(seq) FROM sync_changes") { seq = $0.int(0) }
        return seq
    }

    /// 日志只是修改时间变了，原样重读一遍：什么都不登记。
    @Test func rereadingAnUnchangedLogRegistersNothing() throws {
        let pair = try Pair(), store = pair.usage
        // 每个请求两行；有的列一直是空的。
        let events = (0..<2000).map { Self.event("\($0 / 2)", ts: Int64($0), model: $0 % 6 == 0 ? nil : "m", output: $0) }
        try store.setSync(enabled: true)
        try Self.commit(events, to: store)
        let before = try Self.lastChange(store)
        try Self.commit(events, to: store)
        #expect(try Self.lastChange(store) == before)
    }

    /// 重读时一条变了、一条没了：只登记这两条，对方也只收到这两条。
    @Test func rereadingRegistersOnlyWhatChanged() async throws {
        let pair = try Pair()
        try pair.usage.setSync(enabled: true)
        try await pair.history.setSync(enabled: true)
        try pair.log("one", (0..<100).map { ("\($0)", 10) })
        try await pair.pull(limit: 1000)
        let before = try Self.lastChange(pair.usage)
        try pair.log("one", (0..<100).filter { $0 != 7 }.map { ("\($0)", $0 == 50 ? 99 : 10) })
        #expect(try Self.lastChange(pair.usage) == before + 2)
        try await pair.pull(limit: 1000)
        let rows = try pair.usageRows()
        #expect(rows.count == 99 && rows["7"] == nil && rows["50"] == 99)
    }

    /// 空值和空值算一样，空值和有值算不一样。
    @Test func emptyColumnsAreCompared() throws {
        let pair = try Pair(), store = pair.usage
        try store.setSync(enabled: true)
        func changes(_ events: [UsageEvent]) throws -> Int {
            let before = try Self.lastChange(store)
            try Self.commit(events, to: store)
            return try Self.lastChange(store) - before
        }
        #expect(try changes([Self.event("1")]) == 1)
        #expect(try changes([Self.event("1")]) == 0)
        for event in [Self.event("1", model: "m"), Self.event("1", model: "m", tier: "t"), Self.event("1", model: "m", tier: "t", reasoning: 0), Self.event("1", model: "m", tier: "t"), Self.event("1")] {
            #expect(try changes([event]) == 1)
            #expect(try changes([event]) == 0)
            var saved: UsageEvent?
            try store.forEachEvent(since: 0) { saved = $1 }
            #expect(saved == event)
        }
    }

    /// 随机的追加和整份替换：表里的结果和原来先删后插的写法一样。
    @Test func theTableIsTheSameAsBefore() throws {
        var random = SeededRandom(seed: 7)
        let pair = try Pair(), store = pair.usage, old = try UsageStore(url: pair.home.appending(path: "old.sqlite"))
        func dump(_ store: UsageStore) throws -> [String] {
            var rows: [String] = []
            try store.db.query("SELECT event_id, ts, session_id, project, model, service_tier, input, output, reasoning, cache_read, cache_write_5m, cache_write_1h FROM usage_events ORDER BY event_id") { row in
                rows.append((0..<12).map { row.string($0) ?? "NULL" }.joined(separator: "|"))
            }
            return rows
        }
        for round in 0..<200 {
            let events = (0..<Int.random(in: 0...12, using: &random)).map { _ in
                Self.event("\(Int.random(in: 0..<8, using: &random))", ts: .random(in: 0..<5, using: &random), model: [nil, "a", "b"].randomElement(using: &random)!,
                           tier: [nil, "t"].randomElement(using: &random)!, output: .random(in: 0..<3, using: &random), reasoning: [nil, 0, 1].randomElement(using: &random)!)
            }
            let replaces = Bool.random(using: &random)
            try Self.commit(events, replaces: replaces, to: store)
            if replaces { try old.db.run("DELETE FROM usage_events", []) }
            for e in events {
                let text: [SQLiteConnection.Value] = [.text(e.id), .int(e.ts), .text(e.sessionID), .text(e.project), .text(e.model), .text(e.serviceTier)]
                let tokens: [SQLiteConnection.Value] = [.int(Int64(e.input)), .int(Int64(e.output)), .int(e.reasoning.map(Int64.init))]
                let values = text + tokens + [.int(0), .int(0), .int(0)]
                try old.db.run("""
                INSERT INTO usage_events (source, log_id, event_id, ts, session_id, project, model, service_tier, input, output, reasoning, cache_read, cache_write_5m, cache_write_1h) VALUES ('claude','l',?,?,?,?,?,?,?,?,?,?,?,?)
                ON CONFLICT DO UPDATE SET session_id=excluded.session_id, project=excluded.project, model=excluded.model,
                    service_tier=excluded.service_tier, input=excluded.input, output=excluded.output, reasoning=excluded.reasoning,
                    cache_read=excluded.cache_read, cache_write_5m=excluded.cache_write_5m, cache_write_1h=excluded.cache_write_1h
                """, values)
            }
            #expect(try dump(store) == dump(old), "第 \(round) 轮")
        }
    }

    @Test func changesArriveIncrementally() async throws {
        let pair = try Pair()
        try pair.log("one", [("1", 10), ("2", 20), ("3", 30)])
        try pair.usage.setSync(enabled: true)
        try await pair.history.setSync(enabled: true)
        #expect(try await pair.pull() == 2)
        #expect(try pair.usageRows() == ["1": 10, "2": 20, "3": 30])

        #expect(try await pair.pull() == 1)
        // 另一份日志里同一请求 token 更多；原来那份少了一条，又多了一条。
        try pair.log("two", [("1", 15)])
        try pair.log("one", [("1", 10), ("3", 30), ("4", 40)])
        try await pair.pull()
        #expect(try pair.usageRows() == ["1": 15, "3": 30, "4": 40])
        try pair.usage.delete(sourceID: "claude")
        try await pair.pull()
        #expect(try pair.usageRows().isEmpty)
    }

    /// 发出去以后变得不合规的行，对方要删掉。
    @Test func invalidRowsAreWithdrawn() async throws {
        let pair = try Pair()
        try pair.log("one", [("1", 10), ("2", 20)])
        try pair.usage.setSync(enabled: true)
        try await pair.history.setSync(enabled: true)
        try await pair.pull()
        try pair.log("one", [("1", 10), ("2", SyncLimits.maxTokens + 1)])
        try await pair.pull()
        #expect(try pair.usageRows() == ["1": 10])

        // 请求 ID 本身就太长的，发删除对方也不收，会挡住整台机器：直接跳过。
        let long = String(repeating: "x", count: 201)
        try pair.log("one", [("1", 10), (long, 5), ("3", 30)])
        try await pair.pull()
        #expect(try pair.usageRows() == ["1": 10, "3": 30])
        try pair.log("one", [("1", 10), ("3", 31)])
        try await pair.pull()
        #expect(try pair.usageRows() == ["1": 10, "3": 31])
    }

    /// 同一台机器先后开始两次拉取，先开始的后到：不能用旧结果盖掉新的。移除的机器不能再开始。
    @Test func onlyTheLatestPullIsWritten() async throws {
        let pair = try Pair(), hello = SyncHello(id: pair.sender, name: "Mini", os: "macos", app: "1", now: 0)
        let data = try SyncData(me: pair.receiver, usageURL: pair.home.appending(path: "mine.sqlite"), devicesURL: pair.home.appending(path: "devices.sqlite"), history: pair.history)
        let first = try await data.begin(pair.sender), second = try await data.begin(pair.sender)
        await #expect(throws: SyncError.closed) { try await data.apply(SyncBatch(from: first.pull), from: hello, clockOffset: 0, address: nil, ticket: first.ticket) }
        try await data.apply(SyncBatch(from: second.pull), from: hello, clockOffset: -7, address: nil, ticket: second.ticket)
        #expect(try pair.received.devices().map(\.clockOffset) == [-7])
        let third = try await data.begin(pair.sender)
        try await data.remove(pair.sender)
        await #expect(throws: SyncError.closed) { try await data.apply(SyncBatch(from: third.pull), from: hello, clockOffset: 0, address: nil, ticket: third.ticket) }
        await #expect(throws: SyncError.refused("removed")) { _ = try await data.begin(pair.sender) }
        try await data.enable()
        await #expect(throws: SyncError.refused("removed")) {
            _ = try await data.reply(to: pair.sender, third.pull, state: SyncState(scannedAt: nil, sources: [], usage: []))
        }
    }

    /// 合并周期要用全部百分比记录，不能只看最近 70 天；余额照旧。
    @Test func oldSamplesStillCountInCycles() async throws {
        let pair = try Pair(), id = UUID(), now = Date(milliseconds: 1_800_000_000_000), old = now - 100 * 86400
        for (hours, used) in [(0.0, 20.0), (1, 90), (2, 40)] {
            var snapshot = ProviderSnapshot(fetchedAt: old + hours * 3600)
            snapshot.windows = [QuotaWindow(id: "weekly", label: LocalizedMessage("window.weekly"), usedPercent: used, resetsAt: old + 5 * 86400, duration: 604_800)]
            try pair.history.recordImmediately(sourceID: id, providerID: "claude", snapshot: snapshot, now: old + hours * 3600)
        }
        let source = try await pair.history.mergeSource(id, member: SyncMember(device: "a", ref: "1"), now: now)
        let cycle = try #require(HistoryMerge.cycles("weekly", isShort: false, sources: [source], curve: HistoryMerge.samples([source])["weekly"] ?? []).first)
        #expect(source.samples.count == 3)
        #expect(cycle.total == 130 && cycle.resets == 1)
        func sample(_ unit: String) -> QuotaSample { QuotaSample(seriesID: "x", unit: unit, firstAt: old, lastAt: old, value: 1, resetsAt: nil, duration: nil) }
        #expect(sample(QuotaReading.percentUnit).isKept(at: now) && !sample("CNY").isKept(at: now))
    }

    /// 发送方的库从旧备份恢复：游标对不上，要从头发并整个换掉。
    @Test func aRestoredDatabaseIsSentAgain() async throws {
        let pair = try Pair()
        try pair.log("one", [("1", 10)])
        try pair.usage.setSync(enabled: true)
        try await pair.history.setSync(enabled: true)
        try await pair.pull()
        let backup = pair.home.appending(path: "backup.sqlite")
        try pair.usage.db.execute("VACUUM INTO '\(backup.path)'")
        try pair.log("one", [("1", 10), ("lost", 99)])
        try await pair.pull()
        #expect(try pair.usageRows() == ["1": 10, "lost": 99])

        let restored = try UsageStore(url: backup)
        var batch = SyncBatch(from: try pair.received.nextPull(from: pair.sender))
        let page = try restored.syncPage(for: pair.receiver, after: batch.usage.cursor, me: pair.sender)
        batch.usage.add(page)
        #expect(batch.usage.replaces)
        try pair.received.apply(batch, from: SyncHello(id: pair.sender, name: "Mini", os: "macos", app: "0.1.0", now: 0), clockOffset: 0, address: nil, now: Date()) { true }
        #expect(try pair.usageRows() == ["1": 10])
        #expect(try restored.syncPage(for: pair.receiver, after: batch.usage.cursor, me: pair.sender).store == page.store) // 之后继续增量
    }

    @Test func historyArrives() async throws {
        let pair = try Pair(), source = UUID(), ref = SyncID.source(device: pair.sender, local: source.uuidString)
        let start = Date(milliseconds: 1_800_000_000_000), reset = start.addingTimeInterval(3 * 86400)
        func record(_ used: Double, after minutes: Double) throws {
            var snapshot = ProviderSnapshot(fetchedAt: start)
            snapshot.windows = [QuotaWindow(id: "weekly", label: LocalizedMessage("window.weekly"), usedPercent: used, resetsAt: reset, duration: 604_800)]
            try pair.history.recordImmediately(sourceID: source, providerID: "claude", snapshot: snapshot, now: start.addingTimeInterval(minutes * 60))
        }
        try record(10, after: 0)
        try await pair.history.setSync(enabled: true)
        try pair.usage.setSync(enabled: true)
        try await pair.pull()
        try record(10, after: 2)
        try record(30, after: 4)
        try await pair.pull()
        let samples = try pair.received.samples(device: pair.sender, source: ref)
        #expect(samples.map(\.value) == [10, 30])
        #expect(samples.map(\.last) == [start.milliseconds + 120_000, start.milliseconds + 240_000])
        let cycle = try #require(try pair.received.cycles(device: pair.sender, source: ref).first)
        #expect((cycle.total, cycle.samples, cycle.resetsAt) == (30, 3, reset.milliseconds))

        try await pair.history.removeSource(source)
        try await pair.pull()
        #expect(try pair.received.samples(device: pair.sender, source: ref).isEmpty)
        #expect(try pair.received.cycles(device: pair.sender, source: ref).isEmpty)
    }

    /// 拉取期间换了码或移除了它：晚到的回复不能把数据写回来。
    @Test func aCancelledPullWritesNothing() async throws {
        let pair = try Pair()
        try pair.log("one", [("1", 10)])
        try pair.usage.setSync(enabled: true)
        try await pair.history.setSync(enabled: true)
        await #expect(throws: SyncError.closed) { try await pair.pull(isCurrent: false) }
        #expect(try pair.received.devices().isEmpty)

        try await pair.pull()
        #expect(try pair.received.devices().map(\.title) == ["Mini"])
        try pair.received.remove(pair.sender)
        #expect(try pair.received.isRemoved(pair.sender))
        #expect(try pair.usageRows().isEmpty)
        #expect(try pair.received.nextPull(from: pair.sender) == SyncPull(state: nil, usage: .start, history: .start))
    }

    /// 删同步码失败：没有退出，可以再退一次；码删掉以后没做完，重启也不会再连上。
    @MainActor @Test func leavingCanBeRepeated() async throws {
        final class Stuck: SyncCodeStorage, @unchecked Sendable {
            var code: SyncCode?, isStuck = true
            func read() throws -> SyncCode? { code }
            func save(_ code: SyncCode) throws { self.code = code }
            func delete() throws {
                if isStuck { throw SyncError.closed }
                code = nil
            }
        }
        let pair = try Pair(), secrets = Stuck(), defaults = UserDefaults(suiteName: "pb-test-\(UUID().uuidString)")!
        func center() -> SyncCenter {
            SyncCenter(me: pair.receiver, defaults: defaults, secrets: secrets, usageURL: pair.home.appending(path: "usage.sqlite"), devicesURL: pair.home.appending(path: "devices.sqlite"),
                             history: pair.history, discovers: false)
        }
        let first = center()
        try await first.join(.generate())
        await #expect(throws: SyncError.closed) { try await first.leave() }
        #expect(first.isOn)
        let second = center()
        await second.resume()
        try await Task.sleep(for: .milliseconds(200))
        #expect(second.isOn && second.port == nil && second.problem != nil) // 码还在，也不联网，只报告没清理完
        secrets.isStuck = false
        try await second.leave()
        #expect(!second.isOn)

        // 旧库升级时别处正占着库：打开要等，界面不能跟着等。界面卡住的话，这里就轮不到放开，最后会超时报错。
        let writer = try DeviceStore(url: pair.home.appending(path: "devices.sqlite"))
        try writer.db.execute("UPDATE usage_rollup SET version = 'old'; BEGIN IMMEDIATE")
        let waiting = center(), joining = Task { try await waiting.join(.generate()) }
        try await Task.sleep(for: .milliseconds(200))
        #expect(waiting.port == nil)
        try writer.db.execute("ROLLBACK")
        try await joining.value
        #expect(waiting.isOn && waiting.problem == nil)
        // 打开到一半时退出，用的是同一份。
        try await waiting.leave()

        // 启动恢复做到一半时退出：不能又连上。
        try await second.join(.generate())
        let third = center(), resuming = Task { await third.resume() }
        await Task.yield()
        try await third.leave()
        await resuming.value
        try await Task.sleep(for: .milliseconds(200))
        #expect(!third.isOn && third.port == nil)
    }

    /// 重置卡没读到时沿用同一账号上次的。
    @Test func resetsAreKeptForTheSameAccount() {
        let card = ResetCredit(label: LocalizedMessage("window.weekly"), count: 1, expiresAt: nil, refills: nil), at = Date(milliseconds: 5)
        func snapshot(_ account: String, _ cards: [ResetCredit], _ readAt: Date?) -> ProviderSnapshot {
            var result = ProviderSnapshot(fetchedAt: at)
            (result.accountKey, result.resetCredits, result.resetsReadAt) = (account, cards, readAt)
            return result
        }
        var same = snapshot("x", [], nil), other = snapshot("y", [], nil)
        same.keepResets(from: snapshot("x", [card], at))
        other.keepResets(from: snapshot("x", [card], at))
        #expect(same.resetCredits == [card] && same.resetsReadAt == at)
        #expect(other.resetCredits.isEmpty && other.resetsReadAt == nil)
    }

    @Test func leavingRestoresTheDatabases() async throws {
        let pair = try Pair()
        func schema(_ db: SQLiteConnection) throws -> [String] {
            var names: [String] = []
            try db.query("SELECT name FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' ORDER BY name") { names.append($0.string(0)!) }
            return names
        }
        let before = try schema(pair.usage.db)
        try pair.usage.setSync(enabled: true)
        #expect(try schema(pair.usage.db) != before)
        try pair.usage.setSync(enabled: true) // 重复打开没有影响
        try pair.usage.setSync(enabled: false)
        #expect(try schema(pair.usage.db) == before)
        try pair.log("one", [("1", 10)]) // 触发器也要删干净
    }

    // MARK: - 账号

    @Test func accountsAreReadFromEachProvidersOwnFile() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "pb-account-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        #expect(ClaudeProvider.accountPath(ClaudeProvider.defaultRoot) == ClaudeProvider.defaultRoot + ".json")
        #expect(ClaudeProvider.account(root: home.path) == nil)
        try Data(#"{"oauthAccount":{"accountUuid":"AAAA","organizationUuid":"BBBB"}}"#.utf8).write(to: home.appending(path: ".claude.json"))
        #expect(ClaudeProvider.account(root: home.path) == "aaaa/bbbb")

        let payload = Data(#"{"https://api.openai.com/auth":{"chatgpt_user_id":"user-abc"}}"#.utf8).base64EncodedString().replacing("=", with: "")
        #expect(CodexProvider.account(idToken: "x.\(payload).y", accountID: "acct-def") == "user-abc/acct-def")
        #expect(CodexProvider.account(idToken: "x.\(payload).y", accountID: nil) == nil)
        #expect(GrokBotProvider.userID(["sub": "auth0|user_01ABC"]) == "user_01ABC")
    }
}

/// 两个实例通过本机的网络接口真的连一次。不广播，免得打扰局域网。
@MainActor
struct SyncCenterTests {
    final class MemoryCode: SyncCodeStorage, @unchecked Sendable {
        var code: SyncCode?
        func read() throws -> SyncCode? { code }
        func save(_ code: SyncCode) throws { self.code = code }
        func delete() { code = nil }
    }

    /// 一台完整的机器：自己的库、设置和同步。
    final class Machine {
        let home = FileManager.default.temporaryDirectory.appending(path: "pb-center-\(UUID().uuidString)")
        let center: SyncCenter
        let usage: UsageStore
        let suite: String

        @MainActor init(_ letter: String, suite: String = "pb-test-\(UUID().uuidString)") throws {
            self.suite = suite
            usage = try UsageStore(url: home.appending(path: "usage.sqlite"))
            let defaults = UserDefaults(suiteName: suite)!
            center = SyncCenter(me: String(repeating: letter, count: 32), defaults: defaults, secrets: MemoryCode(), usageURL: home.appending(path: "usage.sqlite"),
                                devicesURL: home.appending(path: "devices.sqlite"), history: QuotaHistoryStore(databaseURL: home.appending(path: "history.sqlite")), discovers: false)
            center.deviceName = "Machine \(letter)"
            center.localState = { SyncState(scannedAt: 1, sources: [], usage: []) }
        }
        deinit {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: home)
        }

        func add(_ ids: [String]) throws {
            for id in ids {
                try usage.db.run("INSERT INTO usage_events (source, log_id, event_id, ts, session_id, project, model, service_tier, input, output, reasoning, cache_read, cache_write_5m, cache_write_1h) VALUES ('claude','l',?,1800000000000,'s',NULL,'m',NULL,1,2,NULL,3,4,5)", [.text(id)])
            }
        }
        func received() throws -> Set<String> {
            var ids = Set<String>()
            try DeviceStore(url: home.appending(path: "devices.sqlite")).usageRows { ids.insert($1.id) }
            return ids
        }
    }

    private func wait(_ seconds: Double = 60, until condition: () throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while try !condition() {
            guard Date() < deadline else { throw SyncError.timeout }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func address(of machine: Machine) async throws -> String {
        try await wait { machine.center.port != nil }
        return "127.0.0.1:\(machine.center.port!)"
    }

    @Test func twoMachinesSyncAndCanStop() async throws {
        let a = try Machine("a"), b = try Machine("b"), code = SyncCode.generate(), idB = String(repeating: "b", count: 32)
        try b.add((0..<SyncLimits.usagePage + 10).map { "\($0)" }) // 两页
        try await a.center.join(code)
        try await b.center.join(code)
        let target = try await address(of: b)
        a.center.connect(to: target)
        try await wait { a.center.links[idB] == .online }
        #expect(a.center.devices.map(\.name) == ["Machine b"])
        #expect(a.center.addresses.isEmpty)
        #expect(try a.received().count == SyncLimits.usagePage + 10)

        try b.add(["new"])
        a.center.pullNow()
        try await wait { try a.received().contains("new") }

        // 对方换码：连接立刻断开，已经收到的数据保留。
        try await b.center.join(.generate())
        a.center.pullNow()
        try await wait { if case .failed = a.center.links[idB] { true } else { false } }
        #expect(try a.received().contains("new"))

        try await a.center.remove(idB)
        #expect(try a.received().isEmpty)
        #expect(a.center.removed == [idB: "Machine b"])

        try await a.center.leave()
        #expect(a.center.removed.isEmpty)
        #expect(try DeviceStore(url: a.home.appending(path: "devices.sqlite")).removedDevices().isEmpty)
        #expect(!a.center.isOn && a.center.port == nil)
        try await b.center.leave()
    }

    /// Windows 的防火墙没放行：它连得进来，我们连过去没有回应。
    @Test func aBlockedWindowsPCSaysSo() async throws {
        let a = try Machine("a"), code = SyncCode.generate(), idW = String(repeating: "c", count: 32)
        try await a.center.join(code)
        let port = NWEndpoint.Port(rawValue: UInt16(try await address(of: a).split(separator: ":")[1])!)!
        let silent = try NWListener(using: .tcp) // 接了不回话，和被防火墙挡住一样等到超时
        silent.newConnectionHandler = { $0.start(queue: SyncConnection.queue) }
        silent.start(queue: SyncConnection.queue)
        defer { silent.cancel() }
        try await wait { silent.port.map { $0.rawValue > 0 } == true }

        let windows = SyncConnection(NWConnection(to: .hostPort(host: "127.0.0.1", port: port), using: SyncConnection.parameters()))
        try await windows.open(SyncGroup(code), isClient: true)
        try await windows.send(SyncMessage(hello: SyncHello(id: idW, name: "PC", os: "windows", app: "1", now: Date().milliseconds)))
        _ = try await windows.receive(SyncMessage.self)
        a.center.discovered([idW: .hostPort(host: "127.0.0.1", port: silent.port!)])
        try await wait { a.center.links[idW] == .failed(LocalizedMessage("error.sync.firewall")) }

        // 它断开以后，只是超时。
        windows.cancel()
        try await Task.sleep(for: .milliseconds(300))
        a.center.pullNow()
        try await wait { a.center.links[idW] == .failed(LocalizedMessage("error.sync.timeout")) }
        try await a.center.leave()
    }

    /// 同一台机器用两个地址连：只有一个循环在拉，移除以后不会从另一个地址回来。
    @Test func twoAddressesShareOneConnection() async throws {
        let a = try Machine("a"), b = try Machine("b"), code = SyncCode.generate(), idB = String(repeating: "b", count: 32)
        try b.add(["1"])
        try await a.center.join(code)
        try await b.center.join(code)
        let target = try await address(of: b)
        for address in [target, target.replacingOccurrences(of: "127.0.0.1", with: "localhost")] {
            a.center.connect(to: address)
            try await wait { a.center.addresses.isEmpty && a.center.links[idB] == .online }
        }
        try await a.center.remove(idB)
        a.center.pullNow()
        try await Task.sleep(for: .milliseconds(500))
        #expect(a.center.devices.isEmpty && a.center.links.isEmpty)
        #expect(try a.received().isEmpty)
        try await a.center.leave()
        try await b.center.leave()
    }

    /// 改名和重启以后端口不变，别的机器手动输入的地址还能用，也能看到新名字。
    @Test func theAddressStaysTheSame() async throws {
        let a = try Machine("a"), b = try Machine("b"), code = SyncCode.generate(), idB = String(repeating: "b", count: 32)
        try await a.center.join(code)
        try await b.center.join(code)
        let target = try await address(of: b), port = b.center.port
        a.center.connect(to: target)
        try await wait { a.center.links[idB] == .online }
        b.center.deviceName = "改名了"
        try await wait {
            a.center.pullNow()
            return a.center.devices.map(\.name) == ["改名了"]
        }
        #expect(b.center.port == port)
        #expect(a.center.devices.map(\.address) == [target])
        // 同一台重新打开同步，仍用原来的端口。
        try await a.center.leave()
        try await a.center.join(code)
        _ = try await address(of: a)
        let before = a.center.port
        try await a.center.leave()
        try await Task.sleep(for: .milliseconds(200))
        try await a.center.join(code)
        _ = try await address(of: a)
        #expect(a.center.port == before)
        let taken = try Machine("c", suite: b.suite) // 端口被占着：换一个，不能起不来
        try await taken.center.join(code)
        try await wait { taken.center.port != nil }
        #expect(taken.center.port != port)
        try await taken.center.leave()
        try await a.center.leave()
        try await b.center.leave()
    }

    /// 打开同步以前的 Claude 快照没有账号标识，打开后马上补上。
    @Test func accountsAreAddedToOldSnapshots() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "pb-account-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try Data(#"{"oauthAccount":{"accountUuid":"A","organizationUuid":"B"}}"#.utf8).write(to: home.appending(path: ".claude.json"))
        let quota = QuotaStore(defaults: UserDefaults(suiteName: "pb-test-\(UUID().uuidString)")!, directory: home, historyStore: QuotaHistoryStore(databaseURL: home.appending(path: "h.sqlite")))
        let source = QuotaSource(id: UUID(), providerID: "claude", options: [:], root: home.path, addedAt: Date())
        try quota.add(source, secret: nil, snapshot: ProviderSnapshot(fetchedAt: Date()))
        #expect(quota.states[source.id]?.snapshot?.accountKey == nil)
        quota.identifyAccounts()
        #expect(quota.states[source.id]?.snapshot?.accountKey == SyncID.account(provider: "claude", site: "", account: "a/b"))
    }

    /// 对方移除了本机又恢复：不用重新输入，自己会连回来。
    @Test func aRestoredMachineComesBack() async throws {
        let a = try Machine("a"), b = try Machine("b"), code = SyncCode.generate(), idA = String(repeating: "a", count: 32), idB = String(repeating: "b", count: 32)
        try await a.center.join(code)
        try await b.center.join(code)
        b.center.connect(to: try await address(of: a))
        a.center.connect(to: try await address(of: b))
        try await wait { a.center.links[idB] == .online && b.center.links[idA] == .online }
        try await b.center.remove(idA)
        a.center.pullNow()
        try await wait { if case .failed = a.center.links[idB] { true } else { false } }
        try await b.center.restore(idA)
        try await wait {
            a.center.pullNow()
            return a.center.links[idB] == .online && b.center.links[idA] == .online // 两个方向都要恢复
        }
        #expect(b.center.devices.map(\.id) == [idA])
        try await a.center.leave()
        try await b.center.leave()
    }

    /// 正在看另一台的用量时，本机订阅的详情不受影响；移除那台后，和它有关的手动归卡也不留。
    @Test func theAppFollowsTheDevices() async throws {
        let machine = try Machine("a"), idB = String(repeating: "b", count: 32), now = Date()
        try machine.usage.db.run("INSERT INTO usage_events (source, log_id, event_id, ts, session_id, project, model, service_tier, input, output, reasoning, cache_read, cache_write_5m, cache_write_1h) VALUES ('claude','l','1',?,'s',NULL,'claude-opus-5-6',NULL,1,2,NULL,3,4,5)", [.int(now.milliseconds - 1000)])
        let defaults = UserDefaults(suiteName: "pb-test-\(UUID().uuidString)")!, quota = QuotaStore(defaults: defaults, directory: machine.home, historyStore: QuotaHistoryStore(databaseURL: machine.home.appending(path: "h.sqlite")))
        var snapshot = ProviderSnapshot(fetchedAt: now)
        snapshot.windows = [QuotaWindow(id: "weekly", label: LocalizedMessage("window.weekly"), usedPercent: 40, resetsAt: now + 86400, duration: 604_800)]
        snapshot.accountKey = "x"
        for _ in 0..<2 { try quota.add(QuotaSource(id: UUID(), providerID: "claude", options: [:], addedAt: now), secret: nil, snapshot: snapshot) }
        let devices = try DeviceStore(url: machine.home.appending(path: "devices.sqlite"))
        var batch = SyncBatch(from: SyncPull(state: nil, usage: .start, history: .start))
        batch.state = SyncState(scannedAt: nil, sources: [SyncState.Source(ref: "r", provider: "glm", site: "china", account: nil, title: nil, links: [], error: nil, snapshot: nil)], usage: [])
        try devices.apply(batch, from: SyncHello(id: idB, name: "B", os: "windows", app: "1", now: 0), clockOffset: 0, address: nil, now: now) { true }
        let state = AppState(defaults: defaults, quotaStore: quota, usageSources: UsageSourceConfig(), usageDatabaseURL: machine.home.appending(path: "usage.sqlite"), sync: machine.center)
        #expect(state.entries.count == 2) // 没打开同步：和以前一样
        try await state.sync.join(.generate())
        #expect(state.entries.map(\.source.providerID) == ["claude", "glm"]) // 同一台上的同一账号也只有一张

        state.usageScope = .device(idB)
        try await wait { state.usage.context != nil && state.usage.cells.isEmpty }
        await state.loadTrend(for: state.entries[0])
        #expect(state.trends[state.entries[0].id]?.usage[""]?.values.map(\.tokens) == [15])

        // 本机的一张归到它的卡上，另一张拆开。
        state.group(state.entries[0], with: nil)
        state.group(state.entries[0], with: state.entries.last)
        #expect(state.quotaGroups.count == 3 && state.quotaGroups.values.contains("\(idB) r"))
        try await state.sync.remove(idB)
        #expect(state.quotaGroups.count == 1 && state.quotaGroups.allSatisfy { $0.key.device == state.sync.me && !$0.value.contains(idB) })
        #expect(state.usageScope == .all)
        #expect(state.trends.isEmpty && state.statusUsage.cells.isEmpty) // 算好的数据里有它的
        try await state.sync.leave()
        #expect(state.quotaGroups.isEmpty)
    }

    @Test func aWrongCodeGetsNothing() async throws {
        let a = try Machine("a"), b = try Machine("b")
        try b.add(["1"])
        try await a.center.join(.generate())
        try await b.center.join(.generate())
        let target = try await address(of: b)
        a.center.connect(to: target)
        try await wait { if case .failed = a.center.addresses[target] { true } else { false } }
        #expect(a.center.devices.isEmpty)
        #expect(try a.received().isEmpty)
        try await a.center.leave()
        try await b.center.leave()
    }

    /// 被移除的一方再来连，会被拒绝；恢复后又能连上。
    @Test func aRemovedMachineIsRefused() async throws {
        let a = try Machine("a"), b = try Machine("b"), code = SyncCode.generate(), idA = String(repeating: "a", count: 32), idB = String(repeating: "b", count: 32)
        try await a.center.join(code)
        try await b.center.join(code)
        b.center.connect(to: try await address(of: a))
        try await wait { b.center.links[idA] == .online }
        try await b.center.remove(idA)
        let target = try await address(of: b)
        a.center.connect(to: target)
        try await wait { a.center.addresses[target] == .failed(SyncError.refused("removed").message) }
        // 反过来，自己也不会再连上它。
        let removed = try await address(of: a)
        b.center.connect(to: removed)
        try await wait { b.center.addresses[removed] == .failed(SyncError.refused("removed").message) }
        #expect(b.center.devices.isEmpty)
        try await b.center.restore(idA)
        a.center.pullNow()
        try await wait { a.center.links[idB] == .online }
        try await a.center.leave()
        try await b.center.leave()
    }

    private func lastAddresses(_ machine: Machine) throws -> [String: String] { try DeviceStore(url: machine.home.appending(path: "devices.sqlite")).lastAddresses() }

    /// 自动发现的机器连上过一次以后，广播收不到也能自己连回来：本机重开、移除再恢复、对方退出再打开都一样。
    @Test func theLastAddressIsEnough() async throws {
        let a = try Machine("a"), b = try Machine("b"), code = SyncCode.generate(), idB = String(repeating: "b", count: 32)
        try await a.center.join(code)
        try await b.center.join(code)
        let target = try await address(of: b)
        a.center.discovered([idB: try #require(SyncCenter.endpoint(target))])
        try await wait { a.center.links[idB] == .online }
        #expect(try lastAddresses(a) == [idB: target])
        #expect(a.center.devices.map(\.address) == [nil]) // 不当成手动输入的
        a.center.discovered([:]) // 从这里起再也收不到它的广播

        try await a.center.join(code)
        try await wait { a.center.links[idB] == .online }

        try await a.center.remove(idB)
        a.center.pullNow()
        try await Task.sleep(for: .milliseconds(300))
        #expect(a.center.devices.isEmpty && a.center.links.isEmpty)
        try await a.center.restore(idB)
        try await wait { a.center.links[idB] == .online }

        try await b.center.leave()
        a.center.pullNow()
        try await wait { a.center.links[idB] == nil } // 关着：算离线，不算出错
        #expect(a.center.devices.map(\.id) == [idB])
        try await b.center.join(code)
        try await wait {
            a.center.pullNow()
            return a.center.links[idB] == .online
        }
        try await a.center.leave()
        #expect(try lastAddresses(a).isEmpty)
        try await b.center.leave()
    }

    /// 断开后马上重连，不等下一个 30 秒。
    @Test func aDroppedConnectionIsRetriedAtOnce() async throws {
        let a = try Machine("a"), b = try Machine("b"), code = SyncCode.generate(), idB = String(repeating: "b", count: 32)
        try await a.center.join(code)
        try await b.center.join(code)
        a.center.discovered([idB: try #require(SyncCenter.endpoint(try await address(of: b)))])
        try await wait { a.center.links[idB] == .online }
        b.center.deviceName = "改名了" // 会断开所有连接
        try await Task.sleep(for: .milliseconds(300))
        let start = Date()
        a.center.pullNow() // 只叫醒一次：发现断了，接着自己重连
        try await wait { a.center.devices.map(\.name) == ["改名了"] }
        #expect(Date().timeIntervalSince(start) < SyncCenter.pullInterval - 5)
        try await a.center.leave()
        try await b.center.leave()
    }

    /// 上次的地址后来成了别的机器的：忘掉它，也不会自己去连那台；手动输入的另外存着。
    @Test func aLastAddressTakenByAnotherMachineIsForgotten() async throws {
        let a = try Machine("a"), b = try Machine("b"), code = SyncCode.generate(), idB = String(repeating: "b", count: 32)
        try await a.center.join(code)
        try await b.center.join(code)
        let target = try await address(of: b)
        a.center.discovered([idB: try #require(SyncCenter.endpoint(target))])
        try await wait { a.center.links[idB] == .online }
        a.center.discovered([:])
        try await b.center.leave()
        try await Task.sleep(for: .milliseconds(200))
        let c = try Machine("c", suite: b.suite) // 用同一个端口
        try await c.center.join(code)
        #expect(try await address(of: c) == target)
        try await wait {
            a.center.pullNow()
            return try lastAddresses(a).isEmpty
        }
        #expect(a.center.devices.map(\.id) == [idB])
        try await a.center.leave()
        try await c.center.leave()
    }

    /// 自动发现时连的多半是本地链路地址，网卡名要能存下来再读回去。
    @Test(arguments: ["[fe80::1%lo0]:52000", "[::1]:52000", "192.168.1.20:52000"]) func addressesSurviveBeingStored(address: String) throws {
        guard case let .hostPort(host, port) = try #require(SyncCenter.endpoint(address)) else { throw SyncError.closed }
        #expect((address.hasPrefix("[") ? "[\(host)]:\(port)" : "\(host):\(port)") == address)
    }

    /// 真的显示出来的设备页；`refresh` 让界面跟上变化，返回现在的画面。
    private func showDevices(_ machine: Machine) throws -> (state: AppState, refresh: () async throws -> Data) {
        let defaults = UserDefaults(suiteName: machine.suite)!
        let quota = QuotaStore(defaults: defaults, directory: machine.home, historyStore: QuotaHistoryStore(databaseURL: machine.home.appending(path: "h.sqlite")))
        let state = AppState(defaults: defaults, quotaStore: quota, usageSources: UsageSourceConfig(), usageDatabaseURL: machine.home.appending(path: "usage.sqlite"), sync: machine.center)
        let hosting = NSHostingView(rootView: DevicesPane(state: state))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 1000), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        return (state, {
            try await Task.sleep(for: .milliseconds(300))
            window.contentView!.layoutSubtreeIfNeeded()
            let rep = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            return try #require(rep.representation(using: .png, properties: [:]))
        })
    }

    /// 设备页开着时恢复一台：那一行消失，应用不能崩。
    @Test func restoringWhileThePaneIsOpen() async throws {
        let machine = try Machine("a"), idB = String(repeating: "b", count: 32)
        try DeviceStore(url: machine.home.appending(path: "devices.sqlite")).apply(
            SyncBatch(from: SyncPull(state: nil, usage: .start, history: .start)), from: SyncHello(id: idB, name: "B", os: "windows", app: "1", now: 0),
            clockOffset: 0, address: nil, now: Date()) { true }
        try await machine.center.join(.generate())
        try await machine.center.remove(idB)
        let (_, refresh) = try showDevices(machine), before = try await refresh()
        #expect(machine.center.removed == [idB: "B"])
        try await machine.center.restore(idB)
        #expect(try await refresh() != before)
        #expect(machine.center.removed.isEmpty)
        try await machine.center.leave()
    }

    /// 设备页开着时去掉一个连不上的手动地址。
    @Test func forgettingAnAddressWhileThePaneIsOpen() async throws {
        let a = try Machine("a"), b = try Machine("b")
        try await a.center.join(.generate())
        try await b.center.join(.generate())
        let target = try await address(of: b)
        a.center.connect(to: target)
        try await wait { if case .failed = a.center.addresses[target] { true } else { false } }
        let (_, refresh) = try showDevices(a), before = try await refresh()
        a.center.forget(address: target)
        #expect(try await refresh() != before)
        #expect(a.center.addresses.isEmpty)
        try await a.center.leave()
        try await b.center.leave()
    }

    /// 设备页开着时，发现了但还没同步过的电脑又消失了。
    @Test func aNearbyMachineLeavingWhileThePaneIsOpen() async throws {
        let a = try Machine("a"), b = try Machine("b"), idB = String(repeating: "b", count: 32)
        try await a.center.join(.generate())
        try await b.center.join(.generate())
        a.center.discovered([idB: try #require(SyncCenter.endpoint(try await address(of: b)))])
        try await wait { if case .failed = a.center.links[idB] { true } else { false } }
        let (_, refresh) = try showDevices(a), before = try await refresh()
        a.center.discovered([:])
        try await wait {
            a.center.pullNow()
            return a.center.links.isEmpty
        }
        #expect(try await refresh() != before)
        try await a.center.leave()
        try await b.center.leave()
    }

    /// 发出去的状态里没有目录、错误原文和用户起的来源 ID。
    @Test func theStateLeavesPrivateTextOut() throws {
        let source = QuotaSource(id: UUID(), providerID: "claude", nickname: "工作", regionID: nil, options: [:], toolPath: "/Users/someone/bin", root: "/Users/someone/.claude", addedAt: Date())
        var snapshot = ProviderSnapshot(plan: "MAX", fetchedAt: Date(milliseconds: 1_800_000_000_000))
        snapshot.account = "someone@example.com"
        snapshot.accountKey = "abc"
        snapshot.windows = [QuotaWindow(id: "weekly", label: LocalizedMessage("window.weekly"), usedPercent: 40, resetsAt: nil, duration: 604_800)]
        snapshot.notes = [LocalizedMessage("provider.claude.resetsMissing"), LocalizedMessage("provider.credit.unreadable", ["reason": "/Users/someone/x"])]
        var state = QuotaStore.SourceState(snapshot: snapshot, error: LocalizedMessage("provider.claude.notFoundIn", ["path": "~/.claude-work"]))
        state.failure = .setup
        var usage = UsageSourceConfig()
        usage.custom = [UsageSource(id: UUID().uuidString, kind: .claude, name: "GLM", brandID: "zai", root: "/Users/someone/.glm-claude")]
        usage.disabled = ["agy"]
        let result = SyncState(me: String(repeating: "a", count: 32), scannedAt: nil, sources: [source], states: [source.id: state], links: [source.id: ["claude", usage.custom[0].id]],
                               usage: usage, asOf: ["claude": Date(milliseconds: 5)])
        try result.check()
        let json = String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
        for secret in ["someone", "glm-claude", ".claude-work", source.id.uuidString, usage.custom[0].id] { #expect(!json.contains(secret), "\(secret)") }
        #expect(result.sources[0].error == .setup)
        #expect(result.sources[0].links == ["claude", result.usage.last!.ref])
        #expect(result.usage.filter { !$0.enabled }.map(\.ref) == ["agy"])
        #expect(result.sources[0].snapshot?.local.windows == snapshot.windows)
        #expect(result.sources[0].snapshot?.local.notes == [snapshot.notes[0]])
    }
}

/// 合并以后界面看到的内容。
@MainActor
struct MergedQuotaTests {
    private let now = Date(milliseconds: 1_800_000_000_000)
    private let me = String(repeating: "a", count: 32), other = String(repeating: "b", count: 32)

    private func snapshot(_ used: Double, at: Date, resetsAt: Date? = nil, account: String? = "x") -> ProviderSnapshot {
        var snapshot = ProviderSnapshot(plan: "MAX", fetchedAt: at)
        snapshot.windows = [QuotaWindow(id: "weekly", label: LocalizedMessage("window.weekly"), usedPercent: used, resetsAt: resetsAt, duration: 604_800)]
        snapshot.accountKey = account
        return snapshot
    }

    private func local(_ provider: String, _ state: QuotaStore.SourceState) -> QuotaStore.Entry {
        QuotaStore.Entry(source: QuotaSource(id: UUID(), providerID: provider, options: [:], addedAt: now), provider: ProviderRegistry.provider(provider)!, state: state, effectiveRefreshMinutes: 2)
    }

    private func remote(_ ref: String, _ provider: String, _ snapshot: ProviderSnapshot?, site: String = "", title: String? = nil, error: SyncState.Failure? = nil) -> SyncState.Source {
        SyncState.Source(ref: ref, provider: provider, site: site, account: snapshot?.accountKey, title: title, links: ["claude"], error: error, snapshot: snapshot.map(SyncState.Snapshot.init))
    }

    private func merge(_ locals: [QuotaStore.Entry], _ remotes: [SyncState.Source], overrides: [SyncMember: String] = [:], isOnline: Bool = true) -> [QuotaStore.Entry] {
        let device = SyncDevice(id: other, name: "Windows-PC", os: "windows", app: "1", clockOffset: 0, state: SyncState(scannedAt: nil, sources: remotes, usage: []))
        return QuotaMerger(me: me, localName: "Mac", devices: [device], links: isOnline ? [other: .online] : [:], overrides: overrides, now: now)
            .entries(locals, usageLinks: Dictionary(uniqueKeysWithValues: locals.map { ($0.id, ["claude"]) }))
    }

    /// 本机登录过期，另一台正常：显示另一台的结果，并说明本机读取失败。
    @Test func theNewerResultWinsAndTheLocalFailureIsMentioned() throws {
        let expired = LocalizedMessage("provider.claude.tokenExpired")
        let mine = local("claude", QuotaStore.SourceState(snapshot: snapshot(40, at: now - 3600), error: expired))
        let card = try #require(merge([mine], [remote("r1", "claude", snapshot(55, at: now - 60), title: "工作")]).first), merged = try #require(card.merged)
        #expect(card.id == mine.id)
        #expect(card.title == "工作") // 本机没起名字时用另一台的
        #expect(card.state.snapshot?.windows.map(\.usedPercent) == [55])
        #expect(card.state.error == nil)
        #expect(merged.localProblem == expired)
        #expect(merged.resultDevice?.title == "Windows-PC")
        #expect(merged.devices.map(\.isLocal) == [true, false])
        #expect(merged.links == [SyncMember(device: me, ref: "claude"), SyncMember(device: other, ref: "claude")])

        // 本机的更新时用本机的，本机的错误照常显示。
        let newer = local("claude", QuotaStore.SourceState(snapshot: snapshot(56, at: now), error: expired))
        let kept = try #require(merge([newer], [remote("r1", "claude", snapshot(55, at: now - 60))]).first)
        #expect(kept.state.error == expired)
        #expect(kept.merged?.resultDevice == nil)
    }

    @Test func cardsFromOtherMachinesComeLast() throws {
        let mine = [local("codex", .init(snapshot: snapshot(1, at: now))), local("claude", .init(snapshot: snapshot(2, at: now, account: nil)))]
        let cards = merge(mine, [remote("r1", "glm", snapshot(30, at: now), site: "china"), remote("r2", "claude", snapshot(3, at: now, account: nil)), remote("r3", "kimi", nil, error: .auth)])
        #expect(cards.map(\.source.providerID).prefix(2) == ["codex", "claude"])
        #expect(cards.count == 5) // 认不出账号的不合并
        let glm = try #require(cards.first { $0.source.providerID == "glm" })
        #expect(glm.merged?.isRemote == true)
        #expect(glm.regionName == LocalizedMessage("provider.glm.regionChina") || glm.regionName != nil)
        #expect(cards.first { $0.source.providerID == "kimi" }?.state.error == LocalizedMessage("sync.failure.auth"))
        #expect(merge(mine, [remote("r1", "glm", nil)]).last?.id == cards.first { $0.source.providerID == "glm" }?.id) // ID 不变，选中的卡不会跳
    }

    /// 离线机器的窗口已经重置过：旧的百分比不能再显示。
    @Test func windowsPastTheirResetAreHidden() throws {
        let card = try #require(merge([], [remote("r1", "claude", snapshot(97, at: now - 86400, resetsAt: now - 60))]).first)
        #expect(card.state.snapshot?.windows.isEmpty == true)
        #expect(card.merged?.expired.map(\.id) == ["weekly"])
        #expect(card.tightestRemaining(at: now) == nil)
        #expect(card.historyWindows.map(\.id) == ["weekly"]) // 历史还在
        #expect(card.merged?.devices.map(\.isRecent) == [true]) // 额度旧，但机器在线
        #expect(card.staleAt == nil)
        let gone = try #require(merge([], [remote("r1", "claude", snapshot(30, at: now - 7200))], isOnline: false).first)
        #expect(gone.staleAt == now - 7200)
    }

    /// 只在本机的卡不写电脑；几台合成的、只在别处的、离线的、和别的电脑上的卡重名的才写。
    @Test func onlyAmbiguousCardsSayWhereTheyAreFrom() throws {
        func labeled(_ cards: [QuotaStore.Entry]) -> [Bool] { cards.map { $0.needsOrigin(among: cards) } }
        let codex = local("codex", .init(snapshot: snapshot(1, at: now - 60, account: "c"))), claude = local("claude", .init(snapshot: snapshot(2, at: now)))
        #expect(labeled([codex, claude]) == [false, false]) // 没打开同步
        #expect(labeled(merge([codex, claude], [remote("r1", "codex", snapshot(1, at: now - 120, account: "c"))])) == [true, false]) // 合卡
        // 两个 Claude 账号分在两台：两张都写。
        #expect(labeled(merge([codex, claude], [remote("r1", "claude", snapshot(3, at: now, account: "y"))])) == [false, true, true])
        // 起了不同的名字就分得清，只有本机没有的那张写。
        #expect(labeled(merge([claude], [remote("r1", "claude", snapshot(3, at: now, account: "y"), title: "工作")])) == [false, true])
        // 同一台上的两个账号，写了也分不清。
        #expect(labeled(merge([claude, local("claude", .init(snapshot: snapshot(2, at: now, account: "z")))], [])) == [false, false])
        // 合卡的结果来自离线的那台。
        #expect(labeled(merge([codex], [remote("r1", "codex", snapshot(1, at: now, account: "c"))], isOnline: false)) == [true])
    }

    private func host(_ view: some View, width: CGFloat, height: CGFloat) -> NSHostingView<AnyView> {
        // 这组测试查的是滚动的字；系统开了“减弱动态效果”（GitHub 的 macOS 镜像默认开）时不滚动，所以固定成没开。
        let hosting = NSHostingView(rootView: AnyView(view.usesInterfaceTypesetting().environment(\._accessibilityReduceMotion, false)))
        hosting.frame = NSRect(x: 0, y: 0, width: width, height: height)
        hosting.layoutSubtreeIfNeeded()
        return hosting
    }

    private func pixels(_ hosting: NSView) throws -> NSBitmapImageRep {
        hosting.layoutSubtreeIfNeeded()
        let rep = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        return rep
    }

    private func labels(in view: NSView) -> [ScrollingTextView] { (view as? ScrollingTextView).map { [$0] } ?? view.subviews.flatMap(labels) }

    /// 两张图里不一样的像素。同样的内容每次渲染，抗锯齿可能差 1/255，不算变化。
    private func changes(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep) throws -> [(x: Int, y: Int)] {
        try #require(a.pixelsWide == b.pixelsWide && a.pixelsHigh == b.pixelsHigh && a.bitsPerPixel == b.bitsPerPixel)
        let dataA = try #require(a.bitmapData), dataB = try #require(b.bitmapData), step = a.bitsPerPixel / 8
        return (0..<a.pixelsHigh).flatMap { y in
            (0..<a.pixelsWide).compactMap { x in
                let atA = y * a.bytesPerRow + x * step, atB = y * b.bytesPerRow + x * step
                return (0..<step).contains { abs(Int(dataA[atA + $0]) - Int(dataB[atB + $0])) > 1 } ? (x, y) : nil
            }
        }
    }

    private func withResets(_ count: Int, _ base: ProviderSnapshot) -> ProviderSnapshot {
        var result = base
        if count > 0 { result.resetCredits = [ResetCredit(label: LocalizedMessage("window.weekly"), count: count, expiresAt: nil, refills: nil)] }
        return result
    }

    /// 左下角的字宽度固定：不管有没有重置卡都在同一处；放不下就滚动。没开同步、只有一台时什么都不加。
    @Test func originsSitInAFixedSlotInTheBottomCorner() throws {
        func tile(_ entry: QuotaStore.Entry, among cards: [QuotaStore.Entry]) -> NSHostingView<AnyView> {
            host(QuotaTile(entry: entry, now: now, showsOrigin: entry.needsOrigin(among: cards)).frame(width: 186, height: 130), width: 186, height: 130)
        }
        for resets in [0, 1] {
            let mine = local("claude", .init(snapshot: withResets(resets, snapshot(30, at: now, resetsAt: now + 86400))))
            #expect(labels(in: tile(mine, among: [mine])).isEmpty)
            let alone = merge([mine], [])
            #expect(labels(in: tile(alone[0], among: alone)).isEmpty)

            let merged = merge([mine], [remote("r1", "claude", snapshot(30, at: now - 60))])
            #expect(merged.count == 1)
            let page = tile(merged[0], among: merged), label = try #require(labels(in: page).first), frame = label.convert(label.bounds, to: page)
            #expect(frame.minX == 11 && abs(frame.midY - (130 - 11 - 8)) < 1.5) // 贴着左内边距，和重置卡同一行
            #expect(label.distance == 0)
        }

        // 同名的两张卡各写自己的电脑名，长的滚动，不挤重置卡。
        let long = String(repeating: "很长的电脑名", count: 6)
        let device = SyncDevice(id: other, name: long, os: "windows", app: "1", clockOffset: 0, state: SyncState(scannedAt: nil, sources: [remote("r1", "claude", withResets(1, snapshot(3, at: now, account: "y")))], usage: []))
        let mine = local("claude", .init(snapshot: snapshot(2, at: now)))
        let cards = QuotaMerger(me: me, localName: "Mac", devices: [device], links: [other: .online], overrides: [:], now: now).entries([mine], usageLinks: [:])
        #expect(cards.count == 2)
        let distances = try cards.map { card in
            let label = try #require(labels(in: tile(card, among: cards)).first)
            #expect(label.frame.width <= OriginLabel.width)
            return label.distance
        }
        #expect(distances[0] == 0 && distances[1] > 0)
    }

    private func balance(at: Date) -> ProviderSnapshot {
        var result = ProviderSnapshot(fetchedAt: at)
        result.balances = [Balance(label: .verbatim("CNY"), value: .verbatim("¥12.40"), detail: nil)]
        result.accountKey = "x"
        return result
    }

    /// 余额行的合卡也写台数；没开同步、只有一台时不写。
    @Test func sharedBalanceRowsSayHowManyMachines() throws {
        func count(_ cards: [QuotaStore.Entry]) -> Int {
            labels(in: host(BalanceRow(entry: cards[0], now: now, showsOrigin: cards[0].needsOrigin(among: cards)), width: 380, height: 48)).count
        }
        let mine = local("deepseek", .init(snapshot: balance(at: now)))
        #expect(count([mine]) == 0 && count(merge([mine], [])) == 0)
        #expect(count(merge([mine], [remote("r1", "deepseek", balance(at: now - 60))])) == 1)
    }

    /// 昵称太长时截昵称：台数照样看得全，金额和短昵称时在同一处、一样完整。
    @Test func longNicknamesDoNotSqueezeTheMachineCount() throws {
        func row(_ nickname: String) throws -> NSHostingView<AnyView> {
            var mine = local("deepseek", .init(snapshot: balance(at: now)))
            var source = mine.source
            source.nickname = nickname
            mine = QuotaStore.Entry(source: source, provider: mine.provider, state: mine.state, effectiveRefreshMinutes: 2)
            let cards = merge([mine], [remote("r1", "deepseek", balance(at: now - 60))])
            #expect(cards.count == 1 && cards[0].title == nickname)
            return host(BalanceRow(entry: cards[0], now: now, showsOrigin: cards[0].needsOrigin(among: cards)), width: 380, height: 48)
        }
        let short = try row("大"), long = try row(String(repeating: "大", count: 22))
        let label = try #require(labels(in: long).first), usual = try #require(labels(in: short).first)
        #expect(label.bounds.width > 0 && label.bounds.width == usual.bounds.width && label.distance == 0)
        let changed = try changes(pixels(short), pixels(long)), scale = CGFloat(try pixels(long).pixelsWide) / 380
        #expect(!changed.isEmpty && changed.allSatisfy { CGFloat($0.x) / scale < 310 }) // 右边的金额没有变
    }

    @Test func theTipListsEveryMachine() throws {
        let mine = local("codex", .init(snapshot: snapshot(1, at: now - 60, account: "c"))), theirs = [remote("r1", "codex", snapshot(1, at: now, account: "c"))]
        #expect(merge([mine], theirs).first?.merged?.originTip == "Mac · Windows-PC")
        // 显示的是离线那台的结果：卡上只写台数，悬停说明是哪台。
        #expect(merge([mine], theirs, isOnline: false).first?.merged?.originTip == "Mac · Windows-PC\nWindows-PC · \(t("devices.offline"))")
    }

    @Test func machineCountsReadNaturally() {
        let texts = Dictionary(uniqueKeysWithValues: Catalog.languages.map { ($0, LocalizedMessage("quota.devices", ["count": 2]).text(in: $0)) })
        #expect(texts["zh-CN"] == "2 台机器" && texts["zh-TW"] == "2 台機器" && texts["en-US"] == "2 machines")
        #expect(texts.values.allSatisfy { $0.contains("2") && !$0.contains("{") })
        // 旁边有重置卡时左边只剩 70 多点：台数要不滚动就能看全。
        for (language, text) in texts { #expect((text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 9.5)]).width <= 70, "\(language)") }
    }

    /// 气泡放在上方，放不下时放下方；左右都不出界。
    @Test func tipsStayInsideThePopover() {
        typealias Placement = HoverTip.Placement
        let page = CGSize(width: 408, height: 440), size = CGSize(width: 150, height: 26)
        #expect(Placement.frame(of: size, near: CGRect(x: 25, y: 200, width: 84, height: 12), in: page).origin == CGPoint(x: 25, y: 200 - 5 - 26))
        #expect(Placement.frame(of: size, near: CGRect(x: 25, y: 20, width: 84, height: 12), in: page).origin == CGPoint(x: 25, y: 32 + 5))
        #expect(Placement.frame(of: size, near: CGRect(x: 380, y: 200, width: 20, height: 12), in: page).origin == CGPoint(x: 250, y: 169))
    }

    /// 气泡画在滚动区上面，在字的上方，不会被裁掉。
    @Test func theTipIsDrawnAboveItsTargetAndNotClipped() throws {
        func page(_ tip: String?) throws -> NSBitmapImageRep {
            let target = Color.clear.frame(width: 84, height: 12).anchorPreference(key: HoverTip.Key.self, value: .bounds) { anchor in tip.map { HoverTip(text: $0, anchor: anchor) } }
            // 滚动区从 100 开始，气泡要伸到它外面。
            return try pixels(host(ScrollView { target }.padding(.top, 100).frame(width: 200, height: 200).showsHoverTips(), width: 200, height: 200))
        }
        let drawn = try changes(page(nil), page("Mac Mini · WORK")), scale = CGFloat(try page(nil).pixelsHigh) / 200
        let rows = drawn.map { CGFloat($0.y) / scale }
        #expect(try #require(rows.min()) < 80 && #require(rows.max()) < 100 + 4) // 只有淡淡的阴影碰到字
    }

    /// 名字又多又长时，气泡仍然整个在这一层里，不盖住下面的底栏；上下都放不下就省略末尾。
    @Test(arguments: [(5, 40.0), (5, 220), (5, 400), (40, 220)]) func tallTipsStayInsideThePage(machines: Int, targetY: Double) throws {
        let text = Array(repeating: SyncLimits.clipped(String(repeating: "会议室备用机-", count: 100)), count: machines).joined(separator: " · ")
        final class Shown { var frame = CGRect.zero }
        let shown = Shown()
        let bubble = HoverTip.Placement(target: CGRect(x: 230, y: targetY, width: 84, height: 12)) {
            HoverTip.Bubble(text: text).onGeometryChange(for: CGRect.self) { $0.frame(in: .named("page")) } action: { shown.frame = $0 }
        }
        _ = host(bubble.frame(width: 408, height: 440).coordinateSpace(.named("page")), width: 408, height: 440)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        #expect(shown.frame.height > 60)
        #expect(CGRect(x: 0, y: 0, width: 408, height: 440).insetBy(dx: 7.5, dy: 7.5).contains(shown.frame), "\(shown.frame)")
        #expect(shown.frame.maxY <= targetY || shown.frame.minY >= targetY + 12) // 也不盖住字
    }

    /// 真的额度页：应用没有激活时，移到“几台机器”上出现全部机器名，移开就没有。
    @Test func hoveringShowsTheTip() async throws {
        final class Shown { var tip: String? }
        let (machine, state) = try await quotasPage(), shown = Shown()
        let page = host(QuotasTabView(state: state).onPreferenceChange(HoverTip.Key.self) { tip in MainActor.assumeIsolated { shown.tip = tip?.text } }, width: 408, height: 440)
        // 不显示、不抢焦点的窗口：和菜单栏弹窗没有激活时一样。
        let window = NSWindow(contentRect: page.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = page
        func expect(_ tip: String?) async throws {
            let deadline = Date().addingTimeInterval(20)
            while shown.tip != tip, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
            #expect(shown.tip == tip)
        }
        try await Task.sleep(for: .milliseconds(300))
        page.layoutSubtreeIfNeeded()
        let all = labels(in: page)
        #expect(!NSApp.isActive && !window.isKeyWindow)
        #expect(all.count == 4) // Codex 合卡、两张 Claude、DeepSeek 合卡
        let codex = try #require(all.first { $0.convert($0.bounds, to: page).minX > 204 }) // 右边那一列只有它
        for label in [codex, all[3]] {
            try hover(page, at: label.convert(NSPoint(x: 5, y: 5), to: nil), enters: label === codex)
            try await expect("Mac Mini · WORK")
            try hover(page, at: NSPoint(x: 204, y: 2))
            try await expect(nil)
        }
        // 停在上面时弹窗关了：下次打开时气泡不能还在。
        try hover(page, at: codex.convert(NSPoint(x: 5, y: 5), to: nil))
        try await expect("Mac Mini · WORK")
        NotificationCenter.default.post(name: NSPopover.didCloseNotification, object: nil)
        try await expect(nil)
        // 重新打开时鼠标还在同一处：没有新的移入，动一下也要出现。
        try hover(page, at: codex.convert(NSPoint(x: 8, y: 6), to: nil))
        try await expect("Mac Mini · WORK")
        try await machine.center.leave()
    }

    /// 整个弹窗里每一处说明，把鼠标移上去都要出来：系统的 `.help` 在没有激活的弹窗里不显示。
    /// 设 `PB_REAL_POPOVER` 时放进真的 NSPopover（会在屏幕上闪一下）。
    @Test func everyTipInThePopoverShows() async throws {
        final class Shown { var tip: String? }
        let mine = QuotaSource(id: UUID(), providerID: "claude", options: [:], addedAt: now)
        var reading = snapshot(40, at: Date(), resetsAt: Date() + 300_000, account: "mine")
        reading.account = "someone@example.com"
        let (machine, state) = try await quotasPage(local: (mine, reading), syncedAt: Date() - 7200)

        func settle() { RunLoop.main.run(mode: .default, before: .now) } // 让界面处理完这次移动
        func tips(_ page: some View, scrolls: [CGFloat] = [0]) async throws -> Set<String> {
            let shown = Shown(), size = NSRect(x: 0, y: 0, width: 408, height: 560)
            let hosting = host(page.onPreferenceChange(HoverTip.Key.self) { tip in MainActor.assumeIsolated { shown.tip = tip?.text } }, width: 408, height: 560)
            let window = NSWindow(contentRect: size, styleMask: [.borderless], backing: .buffered, defer: false), popover = NSPopover()
            window.isReleasedWhenClosed = false
            if ProcessInfo.processInfo.environment["PB_REAL_POPOVER"] == nil {
                window.contentView = hosting
            } else {
                window.setContentSize(NSSize(width: 20, height: 20))
                window.setFrameTopLeftPoint(NSPoint(x: 600, y: 900))
                window.orderFrontRegardless()
                popover.contentViewController = NSViewController()
                popover.contentViewController!.view = hosting
                popover.contentSize = size.size
                popover.show(relativeTo: window.contentView!.bounds, of: window.contentView!, preferredEdge: .minY)
                #expect(popover.isShown)
            }
            defer { popover.close(); window.close() }
            #expect(!NSApp.isActive)
            try await Task.sleep(for: .milliseconds(400))
            var found = Set<String>()
            for offset in scrolls {
                func scroller(_ view: NSView) -> NSScrollView? { (view as? NSScrollView) ?? view.subviews.lazy.compactMap(scroller).first }
                let scroll = try #require(scroller(hosting))
                try hover(hosting, at: NSPoint(x: 1, y: 1), enters: true)
                // 最小的目标是快慢标记，10 × 20。
                for y in stride(from: 4, to: 560, by: 15) {
                    // 每行都重新滚到位：每日变化读好后，下面的内容会往下移。
                    scroll.contentView.scroll(to: NSPoint(x: 0, y: offset * max(0, scroll.documentView!.frame.height - scroll.contentView.bounds.height)))
                    scroll.reflectScrolledClipView(scroll.contentView)
                    settle()
                    for x in stride(from: 4, to: 408, by: 8) {
                        try hover(hosting, at: hosting.convert(NSPoint(x: x, y: y), to: nil))
                        settle()
                        if let tip = shown.tip { found.insert(tip) }
                    }
                }
            }
            return found
        }
        let header: Set = [t("popover.refresh"), t("popover.settingsHint")], ago = "\(t("devices.offline")) · \(QuotaFormat.ago(Date() - 7200, now: Date()))"
        let overview = try await tips(PopoverRootView(state: state))
        #expect(overview == header.union([ago, "Machine a", "Mac Mini", "WORK", "Mac Mini · WORK\nMac Mini · \(t("devices.offline"))", "Machine a · Mac Mini · WORK"]))
        let pace = t("quota.pace.expected", ["percent": Int((300_000.0 / 604_800 * 100).rounded())]) + "\n" + t("quota.paceLegend")
        let detail = try await tips(PopoverRootView(state: state, quotaSelection: mine.id), scrolls: [0, 1])
        #expect(detail == header.union(["Machine a", "someone@example.com", pace, t("quota.back"), t("quota.previous"), t("quota.next"), t("quota.group"), t("quota.refreshNow")]))
        let alone = AppState.isolated(try #require(UserDefaults(suiteName: machine.suite))) // 没有同步，用量不会中途重算
        alone.selectedTab = .usage
        alone.usage = UsageSummary(days: [], cells: [:], rates: UsageRates(asOf: Date()))
        alone.lastError = LocalizedMessage("usage.unpriced")
        let usage = try await tips(PopoverRootView(state: alone), scrolls: [0.4])
        #expect(usage == header.union([t("rates.asOfHint"), t("popover.dismissError")]))
        try await machine.center.leave()
    }

    /// 两台别的电脑：Codex 和 DeepSeek 是同一个账号，Claude 各用各的。`local`：本机的一个来源和它的额度。
    private func quotasPage(local: (source: QuotaSource, snapshot: ProviderSnapshot)? = nil, syncedAt now: Date = Date()) async throws -> (SyncCenterTests.Machine, AppState) {
        let machine = try SyncCenterTests.Machine("a")
        if let local {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode([local.source]).write(to: machine.home.appending(path: "quota-sources.json"))
            try encoder.encode([local.source.id: QuotaStore.SourceState(snapshot: local.snapshot)]).write(to: machine.home.appending(path: "quota-cache.json"))
        }
        let store = try DeviceStore(url: machine.home.appending(path: "devices.sqlite"))
        for (letter, name, os) in [("b", "Mac Mini", "macos"), ("c", "WORK", "windows")] {
            var batch = SyncBatch(from: SyncPull(state: nil, usage: .start, history: .start))
            batch.state = SyncState(scannedAt: nil, sources: [
                remote("r1", "codex", withResets(1, snapshot(38, at: now, resetsAt: now + 200_000, account: "c"))),
                remote("r2", "claude", snapshot(letter == "b" ? 20 : 61, at: now, resetsAt: now + 200_000, account: letter)),
                remote("r3", "deepseek", balance(at: now)),
            ], usage: [])
            batch.stateHash = "h"
            try store.apply(batch, from: SyncHello(id: String(repeating: letter, count: 32), name: name, os: os, app: "1", now: now.milliseconds), clockOffset: 0, address: nil, now: now) { true }
        }
        try await machine.center.join(.generate())
        let defaults = try #require(UserDefaults(suiteName: machine.suite))
        let quota = QuotaStore(defaults: defaults, directory: machine.home, historyStore: QuotaHistoryStore(databaseURL: machine.home.appending(path: "h.sqlite")))
        return (machine, AppState(defaults: defaults, quotaStore: quota, usageSources: UsageSourceConfig(), usageDatabaseURL: machine.home.appending(path: "usage.sqlite"), sync: machine.center))
    }

    /// 把鼠标移动交给界面，不动真的鼠标。`enters`：从外面进来。
    private func hover(_ page: NSView, at point: NSPoint, enters: Bool = false) throws {
        let time = ProcessInfo.processInfo.systemUptime, window = page.window?.windowNumber ?? 0
        if enters {
            page.updateTrackingAreas()
            let area = try #require(page.trackingAreas.first { $0.owner === page })
            page.mouseEntered(with: try #require(NSEvent.enterExitEvent(with: .mouseEntered, location: point, modifierFlags: [], timestamp: time, windowNumber: window, context: nil,
                                                                        eventNumber: 0, trackingNumber: Int(bitPattern: Unmanaged.passUnretained(area).toOpaque()), userData: nil)))
        }
        page.mouseMoved(with: try #require(NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [], timestamp: time, windowNumber: window,
                                                              context: nil, eventNumber: 0, clickCount: 0, pressure: 0)))
    }

    @Test func cardsCanBeGroupedByHand() throws {
        let mine = [local("glm", .init(snapshot: snapshot(1, at: now, account: "k1")))], remotes = [remote("r1", "glm", snapshot(1, at: now, account: "k2"))]
        let cards = merge(mine, remotes)
        #expect(cards.count == 2)
        #expect(merge(mine, remotes, overrides: [SyncMember(device: other, ref: "r1"): try #require(cards[0].merged?.key)]).count == 1)
        // 归过的卡再和别的合并时，用的是手动定的那个键。
        #expect(merge(mine, remotes, overrides: [SyncMember(device: other, ref: "r1"): "mine"]).map(\.merged?.key).contains("mine"))
    }

    /// 重置卡单独取最近一次读成功的那台，不跟着额度走。
    @Test func resetCreditsComeFromTheirOwnLatestReading() throws {
        func card(_ count: Int, _ used: Double, at: Date, resetsAt: Date) -> ProviderSnapshot {
            var result = snapshot(used, at: at)
            result.resetCredits = [ResetCredit(label: LocalizedMessage("window.weekly"), count: count, expiresAt: nil, refills: nil)]
            result.resetsReadAt = resetsAt
            return result
        }
        let mine = local("claude", .init(snapshot: card(1, 40, at: now, resetsAt: now - 7200)))
        let merged = try #require(merge([mine], [remote("r1", "claude", card(3, 30, at: now - 60, resetsAt: now - 60))]).first?.state.snapshot)
        #expect(merged.windows[0].usedPercent == 40)
        #expect(merged.resetCredits.map(\.count) == [3])
    }

    /// 两台的用量：同一请求只算一次，按范围先筛再去重，总合计和独立算出的一致。
    @Test func usageAddsUpAcrossMachines() async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "pb-merged-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let store = try UsageStore(url: home.appending(path: "usage.sqlite")), devices = try DeviceStore(url: home.appending(path: "devices.sqlite"))
        let ts = now.milliseconds - 3_600_000
        for (id, output) in [("1", 10), ("2", 20)] {
            try store.db.run("INSERT INTO usage_events (source, log_id, event_id, ts, session_id, project, model, service_tier, input, output, reasoning, cache_read, cache_write_5m, cache_write_1h) VALUES ('claude','l',?,?,'s',NULL,'claude-opus-5-6',NULL,0,?,NULL,0,0,0)", [.text(id), .int(ts), .int(Int64(output))])
        }
        var batch = SyncBatch(from: SyncPull(state: nil, usage: .start, history: .start))
        let usage = ["claude", "0123456789abcdef"].map {
            SyncState.Usage(ref: $0, kind: "claude", name: "GLM", brand: "zai", enabled: true, builtIn: $0 == "claude", wsl: false, asOf: ts)
        }
        batch.state = SyncState(scannedAt: ts, sources: [], usage: usage)
        batch.stateHash = "h"
        batch.usage.changes = [("claude", "2", 25), ("claude", "3", 30), ("0123456789abcdef", "1", 40)].map { source, id, output in
            .put(SyncUsageRow(source: source, event: UsageEvent(id: id, ts: ts, sessionID: "", model: "claude-opus-5-6", input: 0, output: output, cacheRead: 0, cacheWrite5m: 0, cacheWrite1h: 0)))
        }
        try devices.apply(batch, from: SyncHello(id: other, name: "Windows-PC", os: "windows", app: "1", now: now.milliseconds), clockOffset: 0, address: nil, now: now) { true }

        let builtIn = UsageSource.builtIn(home: home)
        var fleet = UsageFleet(me: me, local: builtIn)
        fleet.isSyncing = true
        fleet.add(try #require(try devices.devices().first), builtIn: builtIn)
        let reader = try UsageReader(databaseURL: home.appending(path: "usage.sqlite"), devicesURL: home.appending(path: "devices.sqlite"))
        func tokens(_ scope: UsageMerge.Scope) async throws -> Int {
            try await reader.summary(fleet, scope: scope, scannedAt: nil, now: now, calendar: .current).totals(last: 2).tokens
        }
        #expect(try await tokens(.all) == 10 + 25 + 30 + 40)
        #expect(try await tokens(.device(me)) == 30)
        #expect(try await tokens(.device(other)) == 95)
        #expect(try await tokens(.members([SyncMember(device: me, ref: "claude"), SyncMember(device: other, ref: "claude")])) == 65)
        #expect(try await reader.shares(fleet, scope: .all, since: 0) { _, _ in true } == [me: 10, other: 95])
        let rows = try await reader.summary(fleet, scope: .all, scannedAt: nil, now: now, calendar: .current).groups(last: 2)
        // 本机两份日志里的同一请求，时间分在边界两边：先去重再按时间筛。
        for (log, at, output) in [("x", ts - 100, 10), ("y", ts + 100, 20)] {
            try store.db.run("INSERT INTO usage_events (source, log_id, event_id, ts, session_id, project, model, service_tier, input, output, reasoning, cache_read, cache_write_5m, cache_write_1h) VALUES ('codex',?,'dup',?,'s',NULL,'gpt',NULL,0,?,NULL,0,0,0)", [.text(log), .int(at), .int(Int64(output))])
        }
        let codex = UsageMerge.Scope.members([SyncMember(device: me, ref: "codex")])
        let halves = try await reader.totals(of: [0..<ts, ts..<Int64.max].map { UsageStore.Span(range: $0) { _, _ in true } }, fleet, scope: codex)
        let early = try await reader.totals(of: [UsageStore.Span(range: 0..<ts) { _, _ in true }], fleet, scope: codex)
        #expect(halves.map(\.tokens) == [0, 20] && early.map(\.tokens) == [0])

        // 对方发来这一版不认识的窗口名：按时长起名。
        let cycle = SyncCycle(source: "r1", id: 1, window: "new", label: LocalizedMessage("window.fromTheFuture"), duration: 604_800, resetsAt: nil, first: 0, last: 1, total: 1, peak: 1, resets: 0, samples: 1, closed: true)
        let overview = HistoryMerge.overview([.init(member: SyncMember(device: other, ref: "r1"), cycles: [cycle])], curves: [:], entryID: UUID(), providerID: "claude", currentWindows: [], now: now)
        #expect(overview.summaries.map(\.windowLabel) == [WindowNaming.label(forDuration: 604_800)])
        #expect(rows.map(\.source.name).sorted() == ["Claude Code", "GLM · Windows-PC"]) // 同一种内置来源归到一行
    }
}
