import AppKit
import Carbon
import Foundation
import libzstd
import SQLite3
import SwiftUI
import Testing
@testable import PulseBar

extension AppState {
    /// 数据都放在临时目录，不碰真实的库：默认路径下，光是读一次用量就会升级它。
    static func isolated(_ defaults: UserDefaults) -> AppState {
        let home = FileManager.default.temporaryDirectory.appending(path: "pb-state-\(UUID().uuidString)")
        return AppState(defaults: defaults, quotaStore: QuotaStore(defaults: defaults, directory: home), usageSources: UsageSourceConfig(), usageDatabaseURL: home.appending(path: "usage.sqlite"))
    }
}

/// 每个测试在临时目录里搭一个假的家目录，跑真正的扫描器，再查去重后的结果。
struct UsageTests {
    final class Sandbox {
        let home = FileManager.default.temporaryDirectory.appending(path: "pb-usage-\(UUID().uuidString)")
        var database: URL { home.appending(path: "db/usage.sqlite") }

        init() throws { try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true) }
        deinit { try? FileManager.default.removeItem(at: home) }

        func url(_ path: String) throws -> URL {
            let url = home.appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            return url
        }

        func write(_ path: String, _ text: String) throws { try Data(text.utf8).write(to: url(path)) }

        /// 在原文件上追加，inode 不变。
        func append(_ path: String, _ text: String) throws {
            let handle = try FileHandle(forWritingTo: url(path))
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(text.utf8))
            try handle.close()
        }

        var config = UsageSourceConfig()

        @discardableResult
        func scan(rereadAll: Bool = false) async throws -> [String: LocalizedMessage] {
            try await UsageScanner(databaseURL: database).scan(config.enabled(home: home), rereadAll: rereadAll)
        }

        func summary(now: Date = Date(timeIntervalSince1970: 1_797_883_200), calendar: Calendar = .current) async throws -> UsageSummary { // 2026-12-21T20:00:00Z
            let reader = try UsageReader(databaseURL: database, devicesURL: home.appending(path: "db/devices.sqlite"))
            return try await reader.summary(UsageFleet(me: "me", local: config.enabled(home: home)), scannedAt: nil, now: now, calendar: calendar)
        }

        func add(_ path: String, name: String = "") throws {
            try config.add(path: home.appending(path: path).path, name: name, brandID: "zai", home: home)
        }

        func events() throws -> [String: UsageEvent] {
            var result: [String: UsageEvent] = [:]
            try UsageStore(url: database).forEachEvent(since: 0) { result[$1.id] = $1 }
            return result
        }

        func status(_ source: UsageSource.Kind) throws -> UsageStore.SourceStatus? { try UsageStore(url: database).status()[source.rawValue] }
    }

    // MARK: - 样本

    static func claude(_ id: String, output: Int = 5, read: Int = 100, session: String = "s1", at time: String = "2026-12-20T10:00:00.000Z") -> String {
        #"{"type":"assistant","timestamp":"\#(time)","sessionId":"\#(session)","cwd":"/p","message":{"id":"\#(id)","model":"claude-opus-5-5","usage":{"input_tokens":2,"output_tokens":\#(output),"cache_read_input_tokens":\#(read),"cache_creation_input_tokens":30,"cache_creation":{"ephemeral_5m_input_tokens":10,"ephemeral_1h_input_tokens":20}}}}"# + "\n"
    }

    static func turn(_ id: String, _ model: String, in directory: String = "/p") -> String {
        #"{"timestamp":"2026-12-20T10:00:00.000Z","type":"turn_context","payload":{"turn_id":"\#(id)","model":"\#(model)","cwd":"\#(directory)"}}"# + "\n"
    }

    static func codex(_ id: String, turn: String) -> String {
        #"{"timestamp":"2026-12-20T10:00:01.000Z","type":"token_usage_record","payload":{"response_id":"\#(id)","session_id":"s","turn_id":"\#(turn)","usage":{"input_tokens":100,"cached_input_tokens":80,"output_tokens":9,"reasoning_output_tokens":4}}}"# + "\n"
    }

    static func zstd(_ text: String) -> Data {
        let source = Array(text.utf8)
        var output = [UInt8](repeating: 0, count: ZSTD_compressBound(source.count))
        let size = ZSTD_compress(&output, output.count, source, source.count, 3)
        return Data(output.prefix(size))
    }

    static let claudeLog = ".claude/projects/p/a.jsonl"
    static let codexLog = ".codex/sessions/2026/12/20/rollout-1.jsonl"

    // MARK: - Claude

    @Test func claudeCountsEachRequestOnceAndSplitsCacheWrites() async throws {
        let box = try Sandbox()
        let empty = #"{"type":"assistant","timestamp":"2026-12-20T10:00:00.000Z","sessionId":"s1","message":{"id":"zero","model":"<synthetic>","usage":{"input_tokens":0,"output_tokens":0}}}"# + "\n"
        try box.write(Self.claudeLog, Self.claude("m1") + Self.claude("m1", output: 7, at: "2026-12-20T10:00:06.000Z") + empty)
        try await box.scan()
        let events = try box.events()
        #expect(events.keys.sorted() == ["m1"])
        let m1 = try #require(events["m1"])
        #expect(m1.output == 7) // 用量以最后一行为准
        #expect(m1.ts == 1_797_760_800_000) // 时间以第一行为准
        #expect((m1.input, m1.cacheRead, m1.cacheWrite5m, m1.cacheWrite1h) == (2, 100, 10, 20))
    }

    @Test func continuedSessionAddsOnlyNewRequests() async throws {
        let box = try Sandbox()
        try box.write(Self.claudeLog, Self.claude("m1"))
        try await box.scan()
        try box.append(Self.claudeLog, Self.claude("m2", at: "2026-12-21T10:00:00.000Z"))
        try await box.scan()
        #expect(try box.events().keys.sorted() == ["m1", "m2"])
    }

    @Test func halfWrittenLineIsReadOnceComplete() async throws {
        let box = try Sandbox()
        let second = Self.claude("m2")
        try box.write(Self.claudeLog, Self.claude("m1") + second.prefix(60))
        try await box.scan()
        #expect(try box.events().keys.sorted() == ["m1"])
        #expect(try box.status(.claude)?.badLines == 0)
        try box.append(Self.claudeLog, String(second.dropFirst(60)))
        try await box.scan()
        #expect(try box.events().keys.sorted() == ["m1", "m2"])
    }

    /// 分叉副本可能残缺；原件被清理、副本又被重读后，仍应保留完整的那份。
    @Test func completeCopySurvivesAfterOriginalIsDeleted() async throws {
        let box = try Sandbox()
        try box.write(".claude/projects/p/z-original.jsonl", Self.claude("m1", output: 900, read: 5000))
        try box.write(".claude/projects/p/a-fork.jsonl", Self.claude("m1", output: 0, read: 0, session: "s2"))
        try await box.scan()
        try FileManager.default.removeItem(at: box.url(".claude/projects/p/z-original.jsonl"))
        try await box.scan(rereadAll: true)
        let m1 = try #require(try box.events()["m1"])
        #expect(m1.output == 900)
        #expect(m1.sessionID == "s1")
    }

    @Test func rewrittenLogReplacesItsOldResults() async throws {
        let box = try Sandbox()
        try box.write(Self.claudeLog, Self.claude("m1") + Self.claude("m2"))
        try await box.scan()
        // 原地改写得更长：大小变大、inode 不变，只有续读点前的内容能看出来。
        let handle = try FileHandle(forWritingTo: box.url(Self.claudeLog))
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data((Self.claude("n1") + Self.claude("n2") + Self.claude("n3")).utf8))
        try handle.close()
        try await box.scan()
        #expect(try box.events().keys.sorted() == ["n1", "n2", "n3"])
    }

    @Test func badLinesAreCountedNotDropped() async throws {
        let box = try Sandbox()
        try box.write(Self.claudeLog, Self.claude("m1") + #"{"type":"assistant","message":{"usage":{}}}"# + "\n" + Self.claude("m2"))
        try await box.scan()
        #expect(try box.events().count == 2)
        #expect(try box.status(.claude)?.badLines == 1)
    }

    /// 读取期间追加的内容：保存的必须是打开那一刻的状态，下轮才会发现变化。
    @Test func appendDuringReadIsPickedUpNextRound() throws {
        let box = try Sandbox()
        try box.write(Self.claudeLog, Self.claude("m1"))
        let file = try JSONLReader.OpenFile(path: box.url(Self.claudeLog).path)
        try box.append(Self.claudeLog, Self.claude("m2"))
        var bytes = 0
        try file.read(from: 0) { bytes += $0.count }
        #expect(bytes == Self.claude("m1").utf8.count)
        #expect(try FileSignature(path: box.url(Self.claudeLog).path) != file.signature)
    }

    // MARK: - Codex

    @Test func codexInputExcludesCacheAndOutputIncludesReasoning() async throws {
        let box = try Sandbox()
        try box.write(Self.codexLog, Self.turn("t1", "gpt-6.2-sol") + Self.codex("r1", turn: "t1"))
        try await box.scan()
        let r1 = try #require(try box.events()["r1"])
        #expect((r1.input, r1.cacheRead, r1.output, r1.reasoning) == (20, 80, 9, 4))
        #expect(r1.model == "gpt-6.2-sol")
    }

    /// 压缩、归档、再解压继续，都是同一份日志。
    @Test func compressedThenContinuedSessionIsOneLog() async throws {
        let box = try Sandbox()
        let first = Self.turn("t1", "gpt-6.2-sol") + Self.codex("r1", turn: "t1")
        try box.write(Self.codexLog, first)
        try await box.scan()
        try FileManager.default.removeItem(at: box.url(Self.codexLog))
        try Self.zstd(first).write(to: box.url(".codex/archived_sessions/rollout-1.jsonl.zst"))
        try await box.scan()
        #expect(try box.events().keys.sorted() == ["r1"])
        #expect(try box.status(.codex)?.logs == 1)
        try FileManager.default.removeItem(at: box.url(".codex/archived_sessions/rollout-1.jsonl.zst"))
        try box.write(Self.codexLog, first + Self.codex("r2", turn: "t1"))
        try await box.scan()
        #expect(try box.events().keys.sorted() == ["r1", "r2"])
        #expect(try box.events()["r2"]?.model == "gpt-6.2-sol")
        #expect(try box.status(.codex)?.logs == 1)
    }

    /// 用量写在本轮模型信息之前，两次扫描又恰好从中间分开。
    @Test func modelArrivingLateIsCorrected() async throws {
        let box = try Sandbox()
        try box.write(Self.codexLog, Self.turn("t1", "gpt-6.1-sol") + Self.codex("r1", turn: "t1") + Self.codex("r2", turn: "t2"))
        try await box.scan()
        #expect(try box.events()["r2"]?.model == "gpt-6.1-sol") // 暂记
        try box.append(Self.codexLog, Self.turn("t2", "gpt-6-astra") + Self.codex("r3", turn: "t2"))
        try await box.scan()
        #expect(try box.events().mapValues(\.model) == ["r1": "gpt-6.1-sol", "r2": "gpt-6-astra", "r3": "gpt-6-astra"])
    }

    /// 用量先于这一轮的 `turn_context` 出现：目录和模型都等它来了再定，不管是同一次读到，还是下一轮才写进日志。
    /// 记录里自带模型的，只补目录。
    @Test(arguments: [false, true]) func codexWaitsForTheTurnsDirectory(hasModel: Bool) async throws {
        let old = Self.turn("t1", "gpt-6.1-sol", in: "/old") + Self.codex("r1", turn: "t1"), new = Self.turn("t2", "gpt-6-astra", in: "/new")
        var early = Self.codex("r2", turn: "t2")
        if hasModel { early = early.replacing(#""turn_id":"t2""#, with: #""turn_id":"t2","model":"own""#) }
        for isLater in [false, true] {
            let box = try Sandbox()
            try box.write(Self.codexLog, old + early + (isLater ? "" : new))
            try await box.scan()
            if isLater {
                try box.append(Self.codexLog, new)
                try await box.scan()
            }
            try box.append(Self.codexLog, Self.codex("r3", turn: "t2"))
            try await box.scan()
            let events = try box.events()
            #expect(events.mapValues(\.project) == ["r1": "/old", "r2": "/new", "r3": "/new"])
            #expect(events.mapValues(\.model) == ["r1": "gpt-6.1-sol", "r2": hasModel ? "own" : "gpt-6-astra", "r3": "gpt-6-astra"])
        }
    }

    /// 几轮交错着写：每条用量按自己的 `turn_id` 归项目和模型，不管分几次读到、上下文先后怎么到。
    @Test func codexTurnsDoNotMix() async throws {
        let c1 = Self.turn("t1", "m1", in: "/one"), c2 = Self.turn("t2", "m2", in: "/two"), c3 = Self.turn("t3", "m3", in: "/three")
        let r2 = Self.codex("r2", turn: "t2"), r3 = Self.codex("r3", turn: "t3"), r4 = Self.codex("r4", turn: "t2")
        for lines in [[c1, r2, c2, c3, r3, r4], [c1, r2, r3, c3, c2, r4], [c1, r2, c3, c2, r3, r4], [c1, c2, c3, r2, r3, r4], [r3, c2, r2, c1, r4, c3]] {
            for cut in 0...lines.count { // 等于总数时是一次读完
                let box = try Sandbox()
                try box.write(Self.codexLog, lines[..<cut].joined())
                try await box.scan()
                try box.append(Self.codexLog, lines[cut...].joined())
                try await box.scan()
                for rereadAll in [false, true] {
                    if rereadAll { try await box.scan(rereadAll: true) }
                    let events = try box.events()
                    #expect(events.mapValues(\.project) == ["r2": "/two", "r3": "/three", "r4": "/two"])
                    #expect(events.mapValues(\.model) == ["r2": "m2", "r3": "m3", "r4": "m2"])
                }
            }
        }
    }

    @Test func truncatedZstdFailsThenRecovers() async throws {
        let box = try Sandbox()
        let full = Self.zstd((0..<2000).map { Self.codex("r\($0)", turn: "t1") }.joined())
        let path = Self.codexLog + ".zst"
        try full.prefix(full.count - 5).write(to: box.url(path))
        try await box.scan()
        #expect(try box.events().isEmpty)
        #expect(try box.status(.codex)?.failures == 1)
        try full.write(to: box.url(path))
        try await box.scan()
        #expect(try box.events().count == 2000)
        #expect(try box.status(.codex)?.failures == 0)
    }

    /// 失败后即使文件本身没变，也要重试并清掉错误；期间旧结果保留。
    @Test func failedLogIsRetriedEvenIfUnchanged() async throws {
        let box = try Sandbox()
        try box.write(Self.claudeLog, Self.claude("m1"))
        try await box.scan()
        let path = try box.url(Self.claudeLog).path
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: path)
        try await box.scan(rereadAll: true)
        #expect(try box.status(.claude)?.failures == 1)
        #expect(try box.events().count == 1)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
        try await box.scan()
        #expect(try box.status(.claude)?.failures == 0)
    }

    // MARK: - 解析升级与事务

    @Test func newParserVersionRemovesResultsItNoLongerProduces() async throws {
        let box = try Sandbox()
        try box.write(Self.claudeLog, Self.claude("m1"))
        try await box.scan()
        // 模拟旧版解析器多算了一条。
        let db = try SQLiteConnection(uri: box.database.absoluteString, readOnly: false)
        try db.execute("""
        INSERT INTO usage_events SELECT source, log_id, 'ghost', ts, session_id, project, model, service_tier, input, output, reasoning,
            cache_read, cache_write_5m, cache_write_1h, channel, generation_ms FROM usage_events;
        UPDATE scan_logs SET parser_version = 0;
        """)
        #expect(try box.events().count == 2)
        try await box.scan()
        #expect(try box.events().keys.sorted() == ["m1"])
    }

    /// 写到一半失败，用量和进度都要撤回。
    @Test func failedCommitLeavesNothingBehind() async throws {
        let box = try Sandbox()
        try box.write(Self.claudeLog, Self.claude("m1") + Self.claude("m2"))
        _ = try UsageStore(url: box.database)
        let db = try SQLiteConnection(uri: box.database.absoluteString, readOnly: false)
        try db.execute("CREATE TRIGGER fail BEFORE INSERT ON usage_events WHEN new.event_id = 'm2' BEGIN SELECT RAISE(ABORT, 'x'); END")
        await #expect(throws: UsageError.self) { try await box.scan() }
        #expect(try box.events().isEmpty)
        try db.execute("DROP TRIGGER fail")
        try await box.scan()
        #expect(try box.events().count == 2)
    }

    // MARK: - Copilot CLI

    static let copilotLog = ".copilot/session-state/one/events.jsonl"

    /// 字段和官方 CLI 写出的一致：input 含缓存读写，output 含推理。`event` 是这一行自己的 ID，抄到别处会变。
    static func copilot(_ sequence: Int, event: String = "e1", session: String = "one") -> String {
        #"{"type":"session.usage_record","id":"\#(event)","parentId":null,"timestamp":"2026-12-20T10:00:0\#(sequence).000Z","data":{"usage":{"model":"claude-opus-4.6-1m","inputTokens":1200,"outputTokens":80,"cacheReadTokens":1000,"cacheWriteTokens":150,"reasoningTokens":20,"accounting":{"sourceSessionId":"\#(session)","sequence":\#(sequence),"usageId":"call"}}}}"# + "\n"
    }

    /// 累计值、分叉出来的副本都不能再算一遍；目录写在别的行里，续读时也要记得。
    @Test func copilotCountsEachCallOnce() async throws {
        let box = try Sandbox()
        let start = #"{"type":"session.start","id":"s","parentId":null,"timestamp":"2026-12-20T10:00:00.000Z","data":{"sessionId":"one","version":1,"context":{"cwd":"/p"}}}"# + "\n"
        let shutdown = #"{"type":"session.shutdown","id":"d","timestamp":"2026-12-20T11:00:00.000Z","data":{"modelMetrics":{"claude-opus-4.6-1m":{"requests":{"count":1},"usage":{"inputTokens":1200,"outputTokens":80,"cacheReadTokens":1000,"cacheWriteTokens":150}}},"usageAccountingWatermarks":{"one":1}}}"# + "\n"
        try box.write(Self.copilotLog, start + Self.copilot(1) + shutdown)
        try await box.scan()
        try box.append(Self.copilotLog, Self.copilot(2, event: "e2"))
        try box.write(".copilot/session-state/two/events.jsonl", Self.copilot(1, event: "copied"))
        try box.write(".copilot/session-state/one/files/copy/events.jsonl", Self.copilot(9, event: "attachment"))
        try await box.scan()
        let events = try box.events().values.sorted { $0.ts < $1.ts }
        #expect(events.count == 2)
        for e in events {
            #expect((e.input, e.output, e.cacheRead, e.cacheWrite5m, e.cacheWrite1h) == (50, 80, 1000, 150, 0))
            #expect((e.reasoning, e.project) == (20, "/p"))
        }
        #expect(try box.status(.copilot)?.badLines == 0)
        // 请求 ID 会同步出去，不能带会话 ID。
        #expect(events.allSatisfy { !$0.id.contains("one") && $0.id.count == 32 })
        #expect(try await box.summary().totals(last: 7).priceCoverage == .full)
    }

    // MARK: - Kimi Code

    static func kimiLog(_ session: String, _ agent: String = "main") -> String { ".kimi-code/sessions/wd_app_0123456789ab/\(session)/agents/\(agent)/wire.jsonl" }

    /// 字段和官方源码写出的一致。`time` 是秒数，写进日志时是毫秒。
    static func kimi(_ time: Int, scope: String = "turn", model: String = "kimi-code/k3", output: Int = 5) -> String {
        #"{"type":"usage.record","agentId":"main","model":"\#(model)","usage":{"inputOther":10,"output":\#(output),"inputCacheRead":300,"inputCacheCreation":20},"usageScope":"\#(scope)","time":\#(1_797_760_800_000 + time * 1000)}"# + "\n"
    }

    /// 三种范围都是单次请求（压缩上下文是 session，预测下一句是 prediction），不是累计；`step.end` 里的同一份用量不能再算。
    /// 分叉把记录连同时间原样抄到新会话，只算一次。
    @Test func kimiCountsEachRequestOnce() async throws {
        let box = try Sandbox()
        let request = #"{"type":"llm.request","agentId":"main","kind":"loop","provider":"kimi","model":"kimi-for-coding","modelAlias":"my-model","toolSelect":false,"messageCount":3,"time":1797760800000}"# + "\n"
        let step = #"{"type":"context.append_loop_event","event":{"type":"step.end","uuid":"s1","turnId":"t1","step":0,"usage":{"inputOther":10,"output":5,"inputCacheRead":300,"inputCacheCreation":20}},"time":1797760801000}"# + "\n"
        try box.write(Self.kimiLog("one").replacing("agents/main/wire.jsonl", with: "state.json"), #"{"id":"one","version":2,"cwd":"/p","createdAt":1}"#)
        try box.write(Self.kimiLog("one"), request + step + Self.kimi(1))
        try await box.scan()
        try box.append(Self.kimiLog("one"), Self.kimi(2, scope: "session", output: 6) + Self.kimi(3, scope: "prediction", model: "my-model", output: 7))
        try box.write(Self.kimiLog("one", "agent-0"), Self.kimi(4, output: 8))
        try box.write(Self.kimiLog("fork"), request + Self.kimi(1) + Self.kimi(2, scope: "session", output: 6))
        try await box.scan()
        let events = try box.events().values.sorted { $0.ts < $1.ts }
        #expect(events.map(\.output) == [5, 6, 7, 8])
        #expect(events.map(\.model) == ["k3", "k3", "kimi-for-coding", "k3"])
        for e in events { #expect((e.input, e.cacheRead, e.cacheWrite5m, e.cacheWrite1h) == (10, 300, 20, 0)) }
        #expect(events[3].project == "/p")
        #expect(try box.status(.kimi)?.badLines == 0)
        #expect(try await box.summary().totals(last: 7).tokens == 4 * 330 + 26)
    }

    /// 用量记录写的是用户起的别名，新版在随后的 `step.end` 里才有型号，两条可能不在同一批读到。
    @Test func kimiAliasTakesTheModelFromTheStepThatFollows() async throws {
        func step(_ model: String, output: Int) -> String {
            #"{"type":"context.append_loop_event","event":{"type":"step.end","uuid":"s","turnId":"0","step":1,"usage":{"inputOther":10,"output":\#(output),"inputCacheRead":300,"inputCacheCreation":20},"provider":"managed:kimi-code","model":"\#(model)"},"time":1797760801000}"# + "\n"
        }
        func record(_ time: Int, scope: String = "turn", model: String = "k3-max") -> String { Self.kimi(time, scope: scope, model: model, output: time) }
        let box = try Sandbox()
        func models() throws -> [String?] { try box.events().values.sorted { $0.ts < $1.ts }.map(\.model) }
        // 还没见过对应的型号：保留原名
        try box.write(Self.kimiLog("one"), record(1, scope: "session") + record(2))
        try await box.scan()
        #expect(try models() == ["k3-max", "k3-max"])
        // 分两批读到也能改过来；压缩上下文没有 `step.end`，沿用认出的型号
        try box.append(Self.kimiLog("one"), step("k3", output: 2) + record(3, scope: "session"))
        try await box.scan()
        #expect(try models() == ["k3-max", "k3", "k3"])
        // 用量对不上的不是同一次请求
        try box.append(Self.kimiLog("one"), record(4, model: "other") + step("k3.1-pro", output: 99))
        try await box.scan()
        #expect(try models() == ["k3-max", "k3", "k3", "other"])
        // 别名改指别的型号，以前的不变
        try box.append(Self.kimiLog("one"), record(5) + step("k3.1-pro", output: 5) + record(6, scope: "prediction"))
        try await box.scan()
        #expect(try models() == ["k3-max", "k3", "k3", "other", "k3.1-pro", "k3.1-pro"])
        #expect(try box.status(.kimi)?.badLines == 0)
    }

    // MARK: - OpenCode

    /// 表和字段照官方源码（`session/sql.ts`、1.x 的 `session.sql.ts`），只留用得到的列。
    final class OpenCode {
        let url: URL
        var db: SQLiteConnection?

        init(_ box: Sandbox) throws {
            url = try box.url(".local/share/opencode/opencode.db")
            db = try SQLiteConnection(uri: url.absoluteString, readOnly: false)
            try db!.execute("""
            PRAGMA journal_mode=WAL;
            CREATE TABLE project (id TEXT PRIMARY KEY, worktree TEXT NOT NULL);
            CREATE TABLE session_v2 (id TEXT PRIMARY KEY, project_id TEXT NOT NULL, fork_session_id TEXT, directory TEXT NOT NULL);
            CREATE TABLE session_message (id TEXT PRIMARY KEY, session_id TEXT NOT NULL REFERENCES session_v2(id) ON DELETE CASCADE, type TEXT NOT NULL, seq INTEGER NOT NULL, time_created INTEGER NOT NULL, time_updated INTEGER NOT NULL, data TEXT NOT NULL);
            INSERT INTO project VALUES ('p', '/p');
            """)
        }

        func session(_ id: String, directory: String = "/p") throws { try db!.execute("INSERT INTO session_v2 VALUES ('\(id)', 'p', NULL, '\(directory)')") }

        /// `time` 是秒数，也用作输出 token 数。没写完的消息没有 `completed`。
        func message(_ id: String, in session: String, _ time: Int, type: String = "assistant", provider: String = "zen", updated: Int? = nil, completed: Bool = true, tokens: Bool = true) throws {
            let created = 1_797_760_800_000 + time * 1000
            let end = completed ? #","completed":\#(created + 500)"# : ""
            let usage = tokens ? #","cost":9,"tokens":{"input":10,"output":\#(time),"reasoning":3,"cache":{"read":300,"write":20}}"# : ""
            let data = #"{"time":{"created":\#(created)\#(end)},"model":{"id":"glm-5.4","providerID":"\#(provider)"},"content":[]\#(usage)}"#
            try db!.execute("INSERT OR REPLACE INTO session_message VALUES ('\(id)', '\(session)', '\(type)', \(time), \(created), \(updated.map { 1_797_760_800_000 + $0 * 1000 } ?? created), '\(data)')")
        }

        /// 像官方那样退出：没有附属文件。
        func close() throws {
            db = nil
            for suffix in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
        }
    }

    @Test func openCodeReadsOnlyChangesAndKeepsWhatWasDeleted() async throws {
        let box = try Sandbox(), code = try OpenCode(box)
        func outputs() throws -> [Int] { try box.events().values.map(\.output).sorted() }
        try code.session("one")
        try code.message("m1", in: "one", 1)
        try code.message("m2", in: "one", 2, completed: false)
        try code.message("failed", in: "one", 3, tokens: false)
        try code.message("user", in: "one", 4, type: "user")
        try code.message("compact", in: "one", 5, type: "compaction", completed: false)
        try await box.scan()
        #expect(try outputs() == [4, 8]) // 推理另记，加进输出
        let first = try #require(box.events()["1797760801000:10:4:300:20"])
        #expect((first.input, first.output, first.reasoning, first.cacheRead, first.cacheWrite5m, first.cacheWrite1h) == (10, 4, 3, 300, 20, 0))
        #expect((first.model, first.project, first.sessionID, first.ts) == ("glm-5.4", "/p", "one", 1_797_760_801_000))
        // 写完了；期间没有写进主文件
        try code.message("m2", in: "one", 2, updated: 10)
        try await box.scan()
        #expect(try outputs() == [4, 5, 8])
        // 只看改过的：没动修改时间的行不会再读
        try code.db!.execute("UPDATE session_message SET data = json_set(data, '$.tokens.output', 90) WHERE id = 'm1'")
        try await box.scan()
        #expect(try outputs() == [4, 5, 8])
        // 坏行只数一次，不影响别的
        try code.db!.execute("INSERT INTO session_message VALUES ('bad', 'one', 'assistant', 9, 0, 1797760811000, 'broken')")
        try await box.scan()
        try code.db!.execute("UPDATE session_v2 SET directory = '/q'")
        try await box.scan()
        #expect(try box.status(.opencode)?.badLines == 1)
        // 用户删掉会话、退出、再打开接着用
        try code.db!.execute("PRAGMA foreign_keys=ON; DELETE FROM session_v2 WHERE id = 'one'")
        try code.close()
        try await box.scan()
        #expect(try FileManager.default.contentsOfDirectory(atPath: code.url.deletingLastPathComponent().path) == ["opencode.db"])
        code.db = try SQLiteConnection(uri: code.url.absoluteString, readOnly: false)
        try code.session("two")
        try code.message("m6", in: "two", 20)
        try await box.scan()
        #expect(try outputs() == [4, 5, 8, 23])
        try await box.scan(rereadAll: true)
        #expect(try outputs() == [4, 5, 8, 23])
        #expect(try await box.summary().totals(last: 7).tokens == 4 * 330 + 40)
    }

    /// 分叉换新的消息编号，时间和用量不变。Claude Agent 的对话已经在 Claude Code 的日志里，它的压缩没有。
    @Test func openCodeCountsForksAndClaudeAgentTurnsOnce() async throws {
        let box = try Sandbox(), code = try OpenCode(box)
        try code.session("one")
        try code.session("fork", directory: code.url.deletingLastPathComponent().path + "/worktree/p/fix")
        try code.message("m1", in: "one", 1)
        try code.message("evt_1", in: "fork", 1)
        try code.message("m2", in: "fork", 2)
        try code.message("m3", in: "one", 3, provider: "claude-agent")
        try code.message("m4", in: "one", 4, type: "compaction", provider: "claude-agent")
        try await box.scan()
        let events = try box.events().values.sorted { $0.ts < $1.ts }
        #expect(events.map(\.output) == [4, 5, 7])
        #expect(events[1].project == "/p") // OpenCode 自己建的工作树算进原项目
    }

    /// 1.x 的表。1.3.16 以前 `output` 已含推理；升级后两张表都有同一条消息，编号不变。
    @Test func openCodeOldTableAddsReasoningOnlyWhenItIsSeparate() async throws {
        let box = try Sandbox(), code = try OpenCode(box)
        try code.db!.execute("""
        CREATE TABLE session (id TEXT PRIMARY KEY, project_id TEXT NOT NULL, directory TEXT NOT NULL);
        CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT NOT NULL, time_created INTEGER NOT NULL, time_updated INTEGER NOT NULL, data TEXT NOT NULL);
        INSERT INTO session VALUES ('one', 'p', '/p');
        """)
        func old(_ id: String, at time: Int, output: Int, total: Int?, role: String = "assistant", input: Int = 10) throws {
            let sum = total.map { #""total":\#($0),"# } ?? ""
            try code.db!.execute(#"INSERT INTO message VALUES ('\#(id)', 'one', \#(time), \#(time), '{"role":"\#(role)","modelID":"glm-5.4","providerID":"zen","tokens":{\#(sum)"input":\#(input),"output":\#(output),"reasoning":3,"cache":{"read":300,"write":20}}}')"#)
        }
        try code.session("one")
        try old("m1", at: 1_797_760_801_000, output: 11, total: 341) // 含
        try old("m2", at: 1_797_760_802_000, output: 12, total: 345) // 不含
        try old("m3", at: 1_775_447_108_999, output: 13, total: nil) // 没有总数，1.3.16 发布前：含
        try old("m4", at: 1_775_447_109_000, output: 14, total: nil) // 发布后：不含
        try old("m5", at: 1_797_760_805_000, output: 15, total: nil, input: -5) // 早期写过负数
        try old("u", at: 1_797_760_806_000, output: 99, total: nil, role: "user")
        try code.message("m1", in: "one", 1)
        try code.message("new", in: "one", 50)
        try await box.scan()
        let events = try box.events().values.sorted { $0.ts < $1.ts }
        #expect(events.map(\.output) == [13, 17, 11, 15, 18, 53])
        #expect(events[4].input == 0)
        #expect(events.allSatisfy { $0.project == "/p" })
    }

    // MARK: - agy

    static func field(_ number: Int, _ value: Int) -> Data { varint(number << 3) + varint(value) }
    static func field(_ number: Int, _ value: Data) -> Data { varint(number << 3 | 2) + varint(value.count) + value }
    static func field(_ number: Int, _ value: String) -> Data { field(number, Data(value.utf8)) }
    static func varint(_ value: Int) -> Data {
        var rest = value, out = Data()
        repeat { out.append(UInt8(rest & 0x7F) | (rest > 0x7F ? 0x80 : 0)); rest >>= 7 } while rest > 0
        return out
    }

    static func agyUsage(_ id: String) -> Data { field(2, 10) + field(3, 7) + field(5, 90) + field(9, 3) + field(11, id) }

    /// 一次生成（g1）加一个只出现在步骤重试里的请求（retry）。
    static func makeAgyDatabase(at url: URL) throws -> SQLiteConnection {
        let db = try SQLiteConnection(uri: url.absoluteString, readOnly: false)
        let time = field(1, 1_797_760_800)
        let step = field(1, time) + field(9, agyUsage("g1")) + field(28, field(2, agyUsage("retry")))
        let attribute = field(1, "last_step_index") + field(2, "3")
        let generation = field(1, field(4, agyUsage("g1")) + field(19, "gemini-4-neon-h") + field(20, attribute))
        try db.execute("""
        PRAGMA journal_mode=WAL;
        CREATE TABLE steps (idx integer PRIMARY KEY, metadata blob);
        CREATE TABLE gen_metadata (idx integer PRIMARY KEY, data blob);
        INSERT INTO steps VALUES (3, x'\(hex(step))');
        INSERT INTO gen_metadata VALUES (0, x'\(hex(generation))');
        """)
        return db
    }

    static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    @Test func agyClosedDatabaseLeavesNoFilesBehind() async throws {
        let box = try Sandbox()
        let url = try box.url(".gemini/antigravity-cli/conversations/c.db")
        try Self.makeAgyDatabase(at: url).execute("PRAGMA wal_checkpoint(TRUNCATE)")
        // agy 退出后没有附属文件；系统 SQLite 关闭时会留下，这里手动删掉来还原。
        for suffix in ["-wal", "-shm"] { try FileManager.default.removeItem(atPath: url.path + suffix) }
        try await box.scan()
        let events = try box.events()
        #expect(events.keys.sorted() == ["g1", "retry"])
        #expect(events.values.allSatisfy { $0.model == "gemini-4-neon-h" && $0.ts == 1_797_760_800_000 && $0.output == 7 })
        #expect(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path) == ["c.db"])
    }

    /// 关着的时候读过，再打开后新内容先写进 -wal，主文件没变。
    @Test func agyReopenedDatabaseIsReadAgain() async throws {
        let box = try Sandbox()
        let url = try box.url(".gemini/antigravity-cli/conversations/c.db")
        try Self.makeAgyDatabase(at: url).execute("PRAGMA wal_checkpoint(TRUNCATE)")
        for suffix in ["-wal", "-shm"] { try FileManager.default.removeItem(atPath: url.path + suffix) }
        try await box.scan()
        #expect(try box.events().count == 2)
        let writer = try SQLiteConnection(uri: url.absoluteString, readOnly: false)
        try writer.execute("INSERT INTO steps VALUES (4, x'\(Self.hex(Self.field(1, Self.field(1, 1_797_760_900)) + Self.field(9, Self.agyUsage("new"))))')")
        try await box.scan()
        #expect(try box.events().count == 3)
        withExtendedLifetime(writer) {}
    }

    @Test func agyOpenDatabaseIsReadAfterEachWrite() async throws {
        let box = try Sandbox()
        let url = try box.url(".gemini/antigravity-cli/conversations/c.db")
        let writer = try Self.makeAgyDatabase(at: url)
        try await box.scan()
        #expect(try box.events().count == 2)
        try writer.execute("INSERT INTO steps VALUES (4, x'\(Self.hex(Self.field(1, Self.field(1, 1_797_760_900)) + Self.field(9, Self.agyUsage("new"))))')")
        try await box.scan() // 只写进了 -wal，主文件没变
        #expect(try box.events().count == 3)
    }

    @Test func agyWalWithoutShmIsSkippedWithoutCreatingIt() async throws {
        let box = try Sandbox()
        let live = try box.url("live/c.db")
        let writer = try Self.makeAgyDatabase(at: live)
        let url = try box.url(".gemini/antigravity-cli/conversations/c.db")
        for suffix in ["", "-wal"] { try FileManager.default.copyItem(atPath: live.path + suffix, toPath: url.path + suffix) }
        try await box.scan()
        #expect(try box.status(.agy)?.failures == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path).sorted() == ["c.db", "c.db-wal"])
        withExtendedLifetime(writer) {}
    }

    // MARK: - 汇总

    @MainActor @Test func daysFollowLocalMidnightAndUnpricedIsMarked() async throws {
        let box = try Sandbox()
        try box.write(Self.claudeLog,
            Self.claude("before", at: "2026-12-21T07:59:00.000Z") + Self.claude("after", at: "2026-12-21T08:01:00.000Z")
                + Self.claude("other", at: "2026-12-21T08:02:00.000Z").replacing("claude-opus-5-5", with: "mystery"))
        try await box.scan()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let now = try Date("2026-12-21T20:00:00Z", strategy: .iso8601)
        let summary = try await box.summary(now: now, calendar: calendar)
        let days = summary.daily(last: 2).map(\.totals)
        #expect(days[0].tokens == 137)
        #expect(days[1].tokens == 274)
        #expect(days[1].unpricedTokens == 137)
        #expect(MetricFormat.cost(days[1]).hasSuffix("+"))
        #expect(summary.models(last: 1).map(\.model) == ["claude-opus-5-5", "mystery"])
    }

    // MARK: - 自定义来源

    /// 同一请求出现在两个来源里各算各的，同名模型也分开列。
    @Test func customSourceIsCountedSeparatelyByModel() async throws {
        let box = try Sandbox()
        try box.write(Self.claudeLog, Self.claude("m1").replacing("claude-opus-5-5", with: "glm-5.3"))
        try box.write(".glm-claude/projects/p/a.jsonl",
            Self.claude("m1").replacing("claude-opus-5-5", with: "glm-5.3") + Self.claude("m2", output: 1).replacing("claude-opus-5-5", with: "glm-5.4"))
        try box.add(".glm-claude", name: " GLM ")
        try await box.scan()
        let groups = try await box.summary().groups(last: 7)
        #expect(groups.map(\.source.name) == ["GLM", "Claude Code"])
        #expect(groups.map { $0.models.map(\.model) } == [["glm-5.3", "glm-5.4"], ["glm-5.3"]])
        #expect(groups.map(\.totals.tokens) == [137 + 133, 137])
        #expect(try await box.summary().totals(last: 7).tokens == 137 * 2 + 133)
    }

    @Test func disabledSourceIsNeitherReadNorShownButKept() async throws {
        let box = try Sandbox()
        try box.write(Self.claudeLog, Self.claude("m1"))
        try await box.scan()
        box.config.disabled = ["claude"]
        try box.append(Self.claudeLog, Self.claude("m2"))
        try await box.scan()
        #expect(try box.events().count == 1)
        #expect(try await box.summary().groups(last: 7).isEmpty)
        box.config.disabled = []
        try await box.scan()
        #expect(try await box.summary().totals(last: 7).tokens == 274)
    }

    /// 演练版手动打开时也不读这台电脑的日志；用户在设置里打开的照常读。
    @Test(arguments: [("PulseBar", 6), ("PulseBarRehearsal", 0)])
    func onlyTheRealAppReadsBuiltInSourcesByDefault(dataName: String, count: Int) throws {
        let box = try Sandbox()
        let file = try box.url("config/usage-sources.json")
        #expect(UsageSourceConfig.load(from: file, dataName: dataName).enabled(home: box.home).count == count)
        try box.write("config/usage-sources.json", "{")
        #expect(UsageSourceConfig.load(from: file, dataName: dataName).enabled(home: box.home).count == count)
        try box.config.save(to: file)
        #expect(UsageSourceConfig.load(from: file, dataName: dataName) == box.config)
    }

    @Test func removingSourceDeletesOnlyItsOwnResults() async throws {
        let box = try Sandbox()
        try box.write(Self.claudeLog, Self.claude("m1"))
        try box.write("other/projects/p/a.jsonl", Self.claude("m2"))
        try box.add("other")
        try await box.scan()
        let id = box.config.custom[0].id
        box.config.remove(id)
        try await UsageScanner(databaseURL: box.database).delete(sourceID: id)
        #expect(try box.events().keys.sorted() == ["m1"])
        #expect(try UsageStore(url: box.database).status().keys.sorted() == ["claude"])
        #expect(FileManager.default.fileExists(atPath: try box.url("other/projects/p/a.jsonl").path))
    }

    @Test func addingChecksProjectsAndDuplicates() throws {
        let box = try Sandbox()
        try box.write(Self.claudeLog, "")
        try box.write("other/projects/a.jsonl", "")
        try box.write("wrong/a.jsonl", "")
        try FileManager.default.createSymbolicLink(at: box.url("link"), withDestinationURL: box.url("other"))
        #expect(throws: UsageSourceError.noProjects) { try box.add("wrong") }
        #expect(throws: UsageSourceError.duplicate("Claude Code")) { try box.add(".claude/") }
        try box.add("other")
        #expect(box.config.custom.map(\.name) == ["other"])
        #expect(throws: UsageSourceError.duplicate("other")) { try box.add("link") }
        let file = try box.url("config/usage-sources.json")
        try box.config.save(to: file)
        #expect(UsageSourceConfig.load(from: file) == box.config)
    }

    @Test func projectsMayBeASymbolicLink() async throws {
        let box = try Sandbox()
        try box.write("real/p/a.jsonl", Self.claude("m1"))
        try FileManager.default.createSymbolicLink(at: box.url("other/projects"), withDestinationURL: box.url("real"))
        try box.add("other")
        try await box.scan()
        #expect(try box.events().count == 1)
    }

    /// 用户指定的目录没了（盘没挂上、搬走了）：不能当成统计完整。
    @Test func missingCustomDirectoryIsReported() async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "pb-missing-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let custom = UsageSource(id: "c", kind: .claude, name: "GLM", brandID: "zai", root: home.path + "/gone")
        let result = try await UsageScanner(databaseURL: home.appending(path: "usage.sqlite")).scan(UsageSource.builtIn(home: home) + [custom])
        #expect(result == ["c": LocalizedMessage("usageSources.directoryMissing")])
    }

    @Test func unreadableDirectoryDoesNotStopOtherSources() async throws {
        let box = try Sandbox()
        try box.write("other/projects/p/a.jsonl", Self.claude("m2"))
        try box.add("other")
        try box.write(Self.claudeLog, Self.claude("m1"))
        let locked = try box.url(".claude/projects/p").path
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked) }
        let unreadable = try await box.scan()
        #expect(unreadable.keys.sorted() == ["claude"])
        #expect(try box.events().keys.sorted() == ["m2"])
    }

    /// 每列从每周第一天排起，今天落在最后一列对应的星期上，之后留空。
    @Test(arguments: [1, 2]) func heatmapAlignsWeekdays(firstWeekday: Int) async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")! // 期间跨夏令时
        calendar.firstWeekday = firstWeekday
        for offset in 0..<7 {
            let now = try Date("2026-12-20T20:00:00Z", strategy: .iso8601).addingTimeInterval(Double(offset) * 86400)
            let box = try Sandbox()
            let summary = try await box.summary(now: now, calendar: calendar)
            let weeks = summary.weeks(calendar: calendar)
            #expect(weeks.count == 18)
            for week in weeks {
                #expect(week.count == 7)
                for (row, day) in week.enumerated() {
                    if let day { #expect(calendar.component(.weekday, from: day.date) == (firstWeekday - 1 + row) % 7 + 1) }
                }
            }
            let shown = weeks.joined().compactMap { $0 }
            #expect(shown.last?.date == calendar.startOfDay(for: now))
            #expect(weeks.dropLast().joined().allSatisfy { $0 != nil })
        }
    }

    @Test func longPromptsAndTimedPrices() throws {
        func cost(_ model: String, input: Int, output: Int, ts: Int64 = 0) throws -> Double {
            try #require(UsagePricing.price(for: model)).cost(of: UsageEvent(
                id: "", ts: ts, sessionID: "", input: input, output: output, cacheRead: 0, cacheWrite5m: 0, cacheWrite1h: 0))
        }
        #expect(try cost("gpt-6.2-sol", input: 272_000, output: 1_000_000) == 0.544 + 10)
        #expect(try abs(cost("gpt-6.2-sol", input: 300_000, output: 1_000_000) - (1.2 + 15)) < 1e-9)
        #expect(try cost("gemini-4-carbon", input: 1_000_000, output: 0, ts: 1_796_083_199_999) == 2)
        #expect(try cost("gemini-4-carbon", input: 1_000_000, output: 0, ts: 1_796_083_200_000) == 4)
        #expect(try cost("gemini-3.8-flash", input: 1_000_000, output: 0, ts: 1_798_761_599_999) == 0.75)
        #expect(try cost("gemini-3.8-flash", input: 1_000_000, output: 0, ts: 1_798_761_600_000) == 1.5)
        #expect(try abs(cost("glm-5.4", input: 1_000_000, output: 1_000_000) - 5.8) < 1e-9)
        #expect(try cost("glm-4.7-flash", input: 1_000_000, output: 0) == 0) // 免费，不是未定价
        #expect(UsagePricing.price(for: "gemini-4-hydrogen-tiered-high") != nil)
        #expect(UsagePricing.price(for: "claude-haiku-4-5-20251001") != nil)
        #expect(UsagePricing.price(for: "codex-auto-review") == nil)
        // 转发工具加的前缀、末尾的渠道名不影响查价；短日期后缀不在规则里，不猜。
        #expect(try cost("Kimi-K3.1-Pro-hs", input: 1_000_000, output: 0) == cost("kimi-k3.1-pro", input: 1_000_000, output: 0))
        #expect(try cost("kimi-k3.1-pro-aliyun[1M]", input: 1_000_000, output: 0) == cost("kimi-k3.1-pro", input: 1_000_000, output: 0))
        #expect(try cost("ccs-claude-zhipu--glm-5.3[1M]", input: 1_000_000, output: 0) == cost("glm-5.3", input: 1_000_000, output: 0))
        #expect(try cost("relay/x--claude-opus-4.6-1m", input: 1_000_000, output: 0) == cost("claude-opus-4-6", input: 1_000_000, output: 0))
        #expect(UsagePricing.price(for: "ccs-claude-agw-dsv4--deepseek-v4.1-flash-1017-aliyun[1M]") == nil)
        // OpenCode、转发平台里的写法
        #expect(try cost("anthropic/claude-opus-5.6", input: 1_000_000, output: 0) == 4)
        #expect(try abs(cost("x-ai/grok-4.3", input: 200_001, output: 1_000_000) - 2 * (0.25000125 + 2.5)) < 1e-9)
    }

    /// 期望值照官方价格页（2026-12-25）手算，每次各 100 万：输入、输出、缓存读、5 分钟写、1 小时写。
    @Test func kimiMiniMaxDeepSeekPrices() throws {
        func cost(_ model: String, _ tokens: [Int], at time: String = "2026-12-21T00:00:00Z") throws -> Double {
            let ts = Int64(try Date(time, strategy: .iso8601).timeIntervalSince1970 * 1000)
            return try #require(UsagePricing.price(for: model), "\(model)").cost(of: UsageEvent(
                id: "", ts: ts, sessionID: "", input: tokens[0], output: tokens[1], cacheRead: tokens[2], cacheWrite5m: tokens[3], cacheWrite1h: tokens[4]))
        }
        func isClose(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 1e-9 }
        let m = 1_000_000
        #expect(try isClose(cost("kimi-k3.1-pro", [m, m, m, m, m]), 2 + 10 + 0.2 + 2 + 4))
        #expect(try isClose(cost("kimi-k3.1-pro-highspeed", [m, m, m, m, m]), 4 + 20 + 0.2 + 4 + 8))
        #expect(try isClose(cost("MiniMax-M4[1m]", [m, m, m, 0, 0]), 0.8 + 3.1 + 0.05))
        // MiniMax-M3 的分档看含缓存的输入，刚好 512k 还是低档
        #expect(try isClose(cost("MiniMax-M3", [500_000, m, 12_000, 0, 0]), 0.15 + 1.2 + 0.00072))
        #expect(try isClose(cost("MiniMax-M3", [500_000, m, 12_001, 0, 0]), 2 * (0.15 + 1.2 + 0.06 * 0.012001)))
        // DeepSeek 高峰：UTC 周一到周五 1–4 点、6–10 点
        for (time, factor) in [("2026-12-21T00:59:59Z", 1.0), ("2026-12-21T01:00:00Z", 2), ("2026-12-21T03:59:59Z", 2), ("2026-12-21T04:00:00Z", 1), ("2026-12-21T06:00:00Z", 2),
                               ("2026-12-21T10:00:00Z", 1), ("2026-12-25T09:59:59Z", 2), ("2026-12-26T02:00:00Z", 1), ("2026-12-27T02:00:00Z", 1)] {
            #expect(try isClose(cost("deepseek-v4-pro", [m, m, m, 0, 0], at: time), factor * (0.66 + 1.98 + 0.022)), "\(time)")
        }
        #expect(try cost("deepseek-v4-flash", [m, 0, 0, 0, 0]) == 0.15)
        // Kimi Code 里的型号 ID 和公开 API 的写法不同
        for (id, model) in [("k3.1-pro", "kimi-k3.1-pro"), ("k3.1-pro-highspeed", "kimi-k3.1-pro-highspeed"), ("k3", "kimi-k3"), ("k3-256k", "kimi-k3"), ("kimi-for-coding-highspeed", "kimi-k2.7-code-highspeed")] {
            #expect(try cost(id, [m, m, m, m, m]) == cost(model, [m, m, m, m, m]), "\(id)")
        }
        for unpublished in ["kimi-for-coding", "MiniMax-M2.7", "deepseek-chat"] { #expect(UsagePricing.price(for: unpublished) == nil, "\(unpublished)") }
    }
}

struct UsageRateTests {
    private let source = UsageSource.builtIn()[0]

    private func event(_ time: String, model: String = "m", output: Int = 10, read: Int = 90) throws -> UsageEvent {
        let ts = Int64(try Date("2026-12-21T\(time)Z", strategy: .iso8601).timeIntervalSince1970 * 1000)
        return UsageEvent(id: time, ts: ts, sessionID: "", model: model, input: 0, output: output, cacheRead: read, cacheWrite5m: 0, cacheWrite1h: 0)
    }

    /// 当前值跨过整 10 分钟也不归零；历史按固定窗口切。
    @Test func currentWindowRollsWhileHistoryIsFixed() throws {
        var rates = UsageRates(asOf: try Date("2026-12-21T10:02:00Z", strategy: .iso8601))
        for time in ["09:51:59", "09:52:00", "09:52:01", "09:59:59", "10:01:00", "10:02:01"] { rates.add(try event(time), source: source) }
        #expect(rates.current.requests == 3) // 09:52:00 刚好满 10 分钟，10:02:01 在截至时间之后
        #expect((rates.current.rpm, rates.current.tpm, rates.current.freshTPM) == (0.3, 30, 3))
        #expect(rates.buckets.suffix(2).map(\.totals.requests) == [4, 1])
        #expect(try rates.peak(by: \.rpm)?.start == Date("2026-12-21T09:50:00Z", strategy: .iso8601))
    }

    @Test func coversExactly24HoursAndListsActiveModels() throws {
        var rates = UsageRates(asOf: try Date("2026-12-21T23:59:00Z", strategy: .iso8601))
        #expect(rates.peak(by: \.rpm) == nil)
        #expect(rates.buckets.count == 144)
        #expect(try rates.buckets[0].start == Date("2026-12-21T00:00:00Z", strategy: .iso8601))
        var old = try event("00:00:00")
        rates.add(old, source: source)
        old.ts -= 1
        rates.add(old, source: source)
        #expect(rates.buckets.map(\.totals.requests).reduce(0, +) == 1)
        for (time, model) in [("23:55:00", "a"), ("23:56:00", "b"), ("23:57:00", "b")] { rates.add(try event(time, model: model), source: source) }
        #expect(rates.active.map(\.model) == ["b", "a"])
    }
}

@MainActor
struct HotKeyTests {
    private func press(_ code: Int, _ flags: NSEvent.ModifierFlags, _ characters: String = "") throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: UInt16(code)))
    }

    @Test func recordingRequiresCommandOrControl() throws {
        #expect(HotKey.standard.title == .verbatim("⌃⌥P"))
        #expect(try HotKey(recording: press(kVK_Space, [.command, .shift])).title.text(in: "zh-CN") == "⇧⌘空格")
        #expect(try HotKey(recording: press(kVK_F5, [])).title == .verbatim("F5"))
        #expect(throws: HotKeyError.needsModifier) { try HotKey(recording: press(kVK_ANSI_P, [.option, .shift], "p")) }
    }

    /// 换不成时保留原来的；清除后重启也不会又冒出默认值。
    @Test func changeFailureAndClearingArePersistedCorrectly() throws {
        let suite = "pb-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = AppState.isolated(defaults)
        #expect(state.hotKey == .standard)
        let rare = HotKey(keyCode: UInt32(kVK_F19), modifiers: UInt32(controlKey | optionKey | cmdKey), keyName: "F19")
        #expect(state.setHotKey(rare) == nil)
        let taken = HotKey(keyCode: UInt32(kVK_F18), modifiers: UInt32(controlKey | optionKey | cmdKey), keyName: "F18")
        var other: EventHotKeyRef?
        #expect(RegisterEventHotKey(taken.keyCode, taken.modifiers, EventHotKeyID(signature: 9, id: 9), GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &other) == noErr)
        defer { UnregisterEventHotKey(other) }
        #expect(state.setHotKey(taken) == HotKeyError.usedByOtherApp(taken).message)
        #expect(AppState.isolated(defaults).hotKey == rare)
        #expect(state.setHotKey(nil) == nil)
        #expect(AppState.isolated(defaults).hotKey == nil)
    }

    /// 系统真的把按键事件交给处理函数。
    @Test func pressReachesHandler() throws {
        let center = HotKeyCenter.shared
        var pressed = 0
        center.onPress = { pressed += 1 }
        defer { center.onPress = {} }
        try center.register(HotKey(keyCode: UInt32(kVK_F17), modifiers: UInt32(controlKey | optionKey | cmdKey), keyName: "F17"))
        defer { try? center.register(nil) }
        var event: EventRef?
        CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kEventHotKeyPressed), 0, 0, &event)
        SendEventToEventTarget(event, GetApplicationEventTarget())
        #expect(pressed == 1)
    }
}

@MainActor
struct StatusBarTests {
    @Test func combinationAndOrderArePersistedAndDrawn() throws {
        let suite = "pb-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = AppState.isolated(defaults)
        #expect(state.statusBarItems.map(\.kind) == [.quota, .tokens, .tpm, .rpm])
        #expect(state.statusBarItems == StatusBarItem.standard)

        state.statusBarItems = [
            StatusBarItem(kind: .rpm), StatusBarItem(kind: .quota, isOn: false), StatusBarItem(kind: .tokens), StatusBarItem(kind: .tpm, isOn: false),
        ]
        #expect(state.statusStrip == [.metric(value: "—", name: "RPM"), .metric(value: "—", name: t("statusBar.today"))]) // 还没统计
        #expect(AppState.isolated(defaults).statusBarItems == state.statusBarItems)

        state.statusBarItems = state.statusBarItems.map { StatusBarItem(kind: $0.kind, isOn: false) }
        #expect(state.statusStrip.isEmpty)
    }

    /// 数值和用量页同源。
    @Test func metricsMatchUsagePage() throws {
        let state = AppState.isolated(try #require(UserDefaults(suiteName: "pb-test-\(UUID().uuidString)")))
        let now = Date()
        var rates = UsageRates(asOf: now)
        let ts = Int64(now.timeIntervalSince1970 * 1000)
        for id in 0..<29 {
            rates.add(UsageEvent(id: "\(id)", ts: ts, sessionID: "", input: 0, output: 100, cacheRead: 249_900, cacheWrite5m: 0, cacheWrite1h: 0),
                      source: UsageSource.builtIn()[0])
        }
        let key = UsageSummary.Key(day: 1, source: UsageSource.builtIn()[0], model: "m")
        let yesterday = UsageSummary.Key(day: 0, source: UsageSource.builtIn()[0], model: "m")
        state.statusUsage = UsageSummary(days: [now.addingTimeInterval(-86400), now], cells: [
            key: UsageTotals(input: 1_000_000, cacheRead: 938_600_000), yesterday: UsageTotals(input: 5_000_000),
        ], rates: rates)
        #expect(state.statusBarMetric(.tokens) == "939.6M")
        #expect(state.statusBarMetric(.tpm) == "725.0K")
        #expect(state.statusBarMetric(.rpm) == "2.9")
    }
}

/// 图像里不透明的像素。
@MainActor
private func pixels(of image: NSImage, drawnIn appearance: NSAppearance.Name) throws -> [NSColor] {
    let rep = try #require(NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: Int(image.size.width), pixelsHigh: Int(image.size.height), bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
    try #require(NSAppearance(named: appearance)).performAsCurrentDrawingAppearance {
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(origin: .zero, size: image.size))
    }
    return (0..<rep.pixelsWide).flatMap { x in (0..<rep.pixelsHigh).compactMap { rep.colorAt(x: x, y: $0) } }.filter { $0.alphaComponent > 0.9 }
}

@MainActor
struct AppearanceTests {
    private func rgb(_ color: Color, _ appearance: NSAppearance.Name) throws -> [Double] {
        var result: [Double] = []
        try #require(NSAppearance(named: appearance)).performAsCurrentDrawingAppearance {
            let c = NSColor(color).usingColorSpace(.sRGB)!
            result = [c.redComponent, c.greenComponent, c.blueComponent]
        }
        return result
    }

    private func contrast(_ a: [Double], _ b: [Double]) -> Double {
        let light = [a, b].map { c in
            zip(c, [0.2126, 0.7152, 0.0722]).map { ($0 <= 0.03928 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4)) * $1 }.reduce(0, +)
        }.sorted()
        return (light[1] + 0.05) / (light[0] + 0.05)
    }

    /// 文字和强调色在卡片、底色，以及淡淡的同色底上都要看得清。
    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func textIsReadable(appearance: NSAppearance.Name) throws {
        let isDark = appearance == .darkAqua
        let colors: [(String, Color, Double)] = [
            ("primary", Theme.textPrimary, 4.5), ("secondary", Theme.textSecondary, 4.5),
            ("muted", Theme.textMuted, isDark ? 3.3 : 4.5), // 深色沿用原来的颜色，本来就偏淡
            ("cyan", Theme.cyan, 4.5), ("emerald", Theme.emerald, 4.5), ("amber", Theme.amber, 4.5),
            ("orange", Theme.orange, 4.5), ("coral", Theme.coral, 4.5), ("indigo", Theme.indigo, isDark ? 4 : 4.5),
        ]
        for (name, color, minimum) in colors {
            let text = try rgb(color, appearance)
            for (surface, background) in [("card", Theme.cardFill), ("top", Theme.canvasTop), ("bottom", Theme.canvasBottom)] {
                let ground = try rgb(background, appearance)
                #expect(contrast(text, ground) >= minimum, "\(name) 在 \(surface) 上")
                let tinted = zip(text, ground).map { $0 * 0.13 + $1 * 0.87 }
                if !isDark, !["muted", "secondary"].contains(name) { #expect(contrast(text, tinted) >= 4, "\(name) 在 \(surface) 的同色底上") }
            }
        }
    }

    @Test(arguments: ProviderBrands.ids) func logosAreVisibleOnBothBackgrounds(id: String) throws {
        for onDark in [true, false] {
            let image = try #require(ProviderBrands.logoImage(for: id, onDark: onDark))
            let ground = try rgb(Theme.cardFill, onDark ? .darkAqua : .aqua)
            let ratios = try pixels(of: image, drawnIn: .aqua).map { c -> Double in
                let c = c.usingColorSpace(.sRGB)!
                return contrast([c.redComponent, c.greenComponent, c.blueComponent], ground)
            }.sorted()
            #expect(ratios[ratios.count / 2] >= 2, "\(id) onDark=\(onDark)")
        }
    }

    @Test func modeDefaultsToSystemAndIsRemembered() throws {
        let suite = "pb-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = AppState.isolated(defaults)
        #expect(state.appearanceMode == .system)
        #expect(state.appearanceMode.appearance == nil)
        state.appearanceMode = .light
        #expect(AppState.isolated(defaults).appearanceMode == .light)
    }
}

struct MenuBarWindowTests {
    /// 字的黑白只看状态栏本身的深浅，和当时的系统外观无关。
    @Test(arguments: [true, false]) @MainActor func stripFollowsBarNotSystem(onDark: Bool) throws {
        let image = StatusStrip.draw([.quota(providerID: "none", remaining: 100), .metric(value: "8", name: "RPM")], onDark: onDark)
        let solid = try pixels(of: image, drawnIn: onDark ? .aqua : .darkAqua)
        let isWhite = { (c: NSColor) in c.brightnessComponent > 0.9 && c.saturationComponent < 0.1 }
        let isBlack = { (c: NSColor) in c.brightnessComponent < 0.1 }
        #expect(solid.contains(where: onDark ? isWhite : isBlack))
        #expect(!solid.contains(where: onDark ? isBlack : isWhite))
    }

    /// 轮换时始终显示所选个数，末尾不够从头补，每个来源都轮得到。
    @Test func rotationAlwaysShowsChosenCount() {
        var start = 0
        var shown: [[Int]] = []
        for _ in 0..<4 {
            shown.append(MenuBarWindow.indices(start: start, size: 3, total: 7))
            start = (start + 3) % 7
        }
        #expect(shown == [[0, 1, 2], [3, 4, 5], [6, 0, 1], [2, 3, 4]])
        #expect(MenuBarWindow.indices(start: 2, size: 5, total: 4) == [0, 1, 2, 3])
        #expect(MenuBarWindow.indices(start: 0, size: 1, total: 0).isEmpty)
    }
}

/// 给脚本读的 status.json。
@MainActor struct StatusFileTests {
    private func entry(_ state: QuotaStore.SourceState) -> QuotaStore.Entry {
        let source = QuotaSource(id: UUID(), providerID: "claude", nickname: "nick@example.com", regionID: nil, options: [:], root: "/Users/someone/.claude-work", addedAt: Date())
        return QuotaStore.Entry(source: source, provider: ProviderRegistry.provider("claude")!, state: state, effectiveRefreshMinutes: 2)
    }

    /// 刷新失败时沿用的旧额度要带着原来的读取时间；用户起的名字、账号、目录、错误原文、项目名都不能出现。
    @Test func leavesPrivateTextOutAndKeepsTheReadTime() throws {
        var snapshot = ProviderSnapshot(plan: "MAX", account: "me@example.com", fetchedAt: Date(timeIntervalSince1970: 1_797_000_000))
        snapshot.windows = [QuotaWindow(id: "5h", label: LocalizedMessage("window.fiveHour"), usedPercent: 38.4, resetsAt: Date(timeIntervalSince1970: 1_797_007_200), duration: 18_000)]
        snapshot.accountKey = "secret-key"
        snapshot.notes = [LocalizedMessage("provider.credit.unreadable", ["reason": "/Users/someone/x"])]
        var state = QuotaStore.SourceState(snapshot: snapshot, error: LocalizedMessage("provider.claude.notFoundIn", ["path": "/Users/someone/.claude-work"]))
        state.failure = .setup
        let source = UsageSource.builtIn()[0], day = Date(timeIntervalSince1970: 1_797_811_200), readAt = Date(timeIntervalSince1970: 1_797_830_000)
        let usage = UsageSummary(days: [day.addingTimeInterval(-86400), day], cells: [
            .init(day: 0, source: source, model: "old"): UsageTotals(input: 1000), .init(day: 1, source: source, model: "m"): UsageTotals(input: 7, cacheRead: 5),
        ], projectCells: [.init(day: 1, project: .path("/Users/someone/project")): UsageTotals(input: 7)])
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = .gmt
        let entry = entry(state), url = FileManager.default.temporaryDirectory.appending(path: "pb-status-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try StatusFile(me: "local", entries: [entry], usage: usage, usageReadAt: readAt, calendar: utc, now: readAt, includeBalances: false).write(to: url)
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(!text.contains("someone") && !text.contains("example.com") && !text.contains("secret-key"))
        let name = LocalizedMessage("window.fiveHour").short.text
        let expected = """
        {"version":1,"resultScoped":true,"writtenAt":1797830000,"today":{"date":"2026-12-21","tokens":12,"readAt":1797830000},
         "sources":[{"id":"\(entry.id)","provider":"claude","name":"Claude","machine":{"id":"mac-2fcb0b","local":true},"readAt":1797000000,"error":"setup","partial":true,"windows":[{"id":"5h","period":"5h","name":"\(name)","remaining":62,"resetsAt":1797007200}]}]}
        """
        #expect(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? NSDictionary == JSONSerialization.jsonObject(with: Data(expected.utf8)) as? NSDictionary)
        // 这次启动还没统计完，不能把不完整的数当成今日用量。
        #expect(StatusFile(me: "local", entries: [], usage: usage, usageReadAt: nil, calendar: utc, now: readAt, includeBalances: false).today == nil)
    }

    @Test func turningItOffDeletesTheFile() throws {
        let suite = "pb-status-\(UUID().uuidString)", defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = AppState.isolated(defaults), path = state.statusFileURL.path
        try FileManager.default.createDirectory(at: state.statusFileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        #expect(!state.writesStatusFile)
        state.quotaStore.onChange?()
        #expect(!FileManager.default.fileExists(atPath: path)) // 默认不写
        state.writesStatusFile = true
        #expect(FileManager.default.fileExists(atPath: path))
        state.writesStatusFile = false
        #expect(!FileManager.default.fileExists(atPath: path))
        #expect(state.statusFileError == nil)
    }
}

/// 用真实日志的副本核对；没设环境变量时跳过。
@Suite(.enabled(if: ProcessInfo.processInfo.environment["PB_SAMPLE_HOME"] != nil))
struct SampleScan {
    @Test func scan() async throws {
        let env = ProcessInfo.processInfo.environment
        let database = URL(filePath: try #require(env["PB_SAMPLE_DB"]))
        let sources = UsageSource.builtIn(home: URL(filePath: env["PB_SAMPLE_HOME"]!))
        let scanner = try UsageScanner(databaseURL: database)
        let clock = ContinuousClock()
        print("SAMPLE scan", try await clock.measure { _ = try await scanner.scan(sources) })
        print("SAMPLE unchanged", try await clock.measure { _ = try await scanner.scan(sources) })
        let store = try UsageStore(url: database)
        let reader = try UsageReader(databaseURL: database, devicesURL: database.appendingPathExtension("devices"))
        print("SAMPLE summary", try await clock.measure { _ = try await reader.summary(UsageFleet(me: "me", local: sources), scannedAt: nil, now: Date(), calendar: .current) })
        print("SAMPLE status", try store.status())
    }
}

/// 两端共用的导出样例。
@Test func exportedCSVMatchesTheSharedSample() throws {
    struct Sample: Decodable {
        struct Row: Decodable { let day: Date, device: String, source: String, model: String?, project: String?, input: Int, output: Int, cacheRead: Int, cacheWrite: Int, cost: Double? }
        let timeZone: String, header: [String], rows: [Row], csv: String, projects: [String: String]
    }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let sample = try decoder.decode(Sample.self, from: Data(contentsOf: URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../Fixtures/export/usage.json")))
    let rows = sample.rows.map { row in
        var totals = UsageTotals(input: row.input, output: row.output, cacheRead: row.cacheRead, cacheWrite: row.cacheWrite, cost: row.cost ?? 0)
        if row.cost == nil { totals.unpricedTokens = totals.tokens }
        return UsageExportRow(day: row.day, device: row.device, source: row.source, model: row.model, project: row.project, totals: totals)
    }
    let data = UsageExport.csv(rows, header: sample.header, timeZone: TimeZone(identifier: sample.timeZone)!)
    #expect(UsageProject.exportNames(Array(sample.projects.keys), home: "/Users/me") == sample.projects)
    #expect(data.prefix(3) == Data([0xEF, 0xBB, 0xBF]))
    #expect(String(decoding: data.dropFirst(3), as: UTF8.self) == sample.csv)
}
