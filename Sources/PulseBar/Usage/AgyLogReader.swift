import Foundation
import SQLite3

/// Antigravity CLI：每个对话一个 WAL 模式的 SQLite 库，用量在 protobuf 字段里。
/// 只读 `gen_metadata.data` 和 `steps.metadata`，不读对话正文；不能在它的目录里留下任何文件。
enum AgyLogReader {
    static func read(_ log: UsageLog) throws -> LogReadResult {
        let hasWal = FileManager.default.fileExists(atPath: log.path + "-wal")
        let hasShm = FileManager.default.fileExists(atPath: log.path + "-shm")
        // 只有 -wal 时，普通只读会在 agy 目录里新建 -shm。
        if hasWal, !hasShm { throw UsageError.walWithoutShm }

        let before = try FileSignature(path: log.path)
        var uri = URLComponents()
        uri.scheme = "file"
        uri.path = log.path
        uri.queryItems = [hasWal ? .init(name: "mode", value: "ro") : .init(name: "immutable", value: "1")]
        let db = try SQLiteConnection(uri: uri.string!, readOnly: true)
        let (events, badRows) = try db.transaction { try events(in: db, sessionID: log.id) }

        if !hasWal {
            // immutable 不加锁，读完要确认期间没有人写过。
            let walAppeared = FileManager.default.fileExists(atPath: log.path + "-wal")
            guard !walAppeared, try FileSignature(path: log.path) == before else { throw UsageError.changedWhileReading }
        }
        return LogReadResult(
            replacesAll: true, events: events,
            progress: LogProgress(
                path: log.path,
                // 正在使用的库，主文件的状态不能代表已提交的内容，所以每轮都重读。
                signature: hasWal ? nil : before,
                badLines: badRows, parserVersion: log.source.parserVersion
            )
        )
    }

    private struct Generation {
        let lastStep: Int
        let model: String?
    }

    private static func events(in db: SQLiteConnection, sessionID: String) throws -> ([UsageEvent], Int) {
        var stepTimes: [Int: Int64] = [:]
        var stepUsages: [(step: Int, usage: Proto)] = []
        var badRows = 0

        try db.query("SELECT idx, metadata FROM steps WHERE metadata IS NOT NULL ORDER BY idx") { row in
            do {
                let step = row.int(0)
                let meta = try Proto(row.blob(1))
                if let time = try meta.message(1) ?? meta.message(8), let seconds = time.int(1) {
                    stepTimes[step] = Int64(seconds) * 1000 + Int64(time.int(2) ?? 0) / 1_000_000
                }
                if let usage = try meta.message(9) { stepUsages.append((step, usage)) }
                for retry in try meta.messages(28) {
                    if let usage = try retry.message(2) { stepUsages.append((step, usage)) }
                }
            } catch { badRows += 1 }
        }

        var events: [String: UsageEvent] = [:]
        var generations: [Generation] = []
        try db.query("SELECT data FROM gen_metadata ORDER BY idx") { row in
            do {
                guard let chat = try Proto(row.blob(0)).message(1), let usage = try chat.message(4) else { return }
                let model = chat.string(19) ?? chat.string(21)
                let lastStep = try chat.messages(20).first { $0.string(1) == "last_step_index" }?.string(2).flatMap { Int($0) }
                if let lastStep { generations.append(Generation(lastStep: lastStep, model: model)) }
                guard let id = usage.string(11) else { return }
                guard let lastStep, let ts = stepTimes[lastStep] else { throw UsageError.malformed(LocalizedMessage("error.usage.agyRequestWithoutTime")) }
                events[id] = event(id: id, ts: ts, sessionID: sessionID, model: model, usage: usage)
            } catch { badRows += 1 }
        }

        // 步骤里大多是同一批请求；只补上生成记录里没有的（例如上下文压缩的重试）。
        for (step, usage) in stepUsages {
            guard let id = usage.string(11), events[id] == nil else { continue }
            guard let ts = stepTimes[step] else { badRows += 1; continue }
            // 步骤不写模型，沿用在它之前的最近一次生成。
            let model = generations.last { $0.lastStep <= step }?.model
            events[id] = event(id: id, ts: ts, sessionID: sessionID, model: model, usage: usage)
        }
        return (events.values.filter { !$0.isEmpty }, badRows)
    }

    private static func event(id: String, ts: Int64, sessionID: String, model: String?, usage: Proto) -> UsageEvent {
        UsageEvent(
            id: id, ts: ts, sessionID: sessionID, project: nil, model: model, serviceTier: nil,
            input: usage.int(2) ?? 0, output: usage.int(3) ?? 0, reasoning: usage.int(9),
            cacheRead: usage.int(5) ?? 0, cacheWrite5m: usage.int(4) ?? 0, cacheWrite1h: 0
        )
    }
}

/// 只够读用量字段的 protobuf 解码。
struct Proto {
    private var ints: [Int: Int] = [:]
    private var bytes: [Int: [Data]] = [:]

    init(_ data: Data) throws {
        var index = data.startIndex
        func varint() throws -> UInt64 {
            var value: UInt64 = 0, shift: UInt64 = 0
            while index < data.endIndex, shift < 64 {
                let byte = data[index]
                index += 1
                value |= UInt64(byte & 0x7F) << shift
                if byte < 0x80 { return value }
                shift += 7
            }
            throw UsageError.malformed(.verbatim("protobuf"))
        }
        func take(_ count: UInt64) throws -> Data {
            guard count <= UInt64(data.endIndex - index) else { throw UsageError.malformed(.verbatim("protobuf")) }
            defer { index += Int(count) }
            return data[index..<(index + Int(count))]
        }
        while index < data.endIndex {
            let key = try varint()
            let field = Int(key >> 3)
            switch key & 7 {
            case 0: ints[field] = Int(truncatingIfNeeded: try varint())
            case 1: _ = try take(8)
            case 2: bytes[field, default: []].append(try take(try varint()))
            case 5: _ = try take(4)
            default: throw UsageError.malformed(.verbatim("protobuf"))
            }
        }
    }

    func int(_ field: Int) -> Int? { ints[field] }
    func string(_ field: Int) -> String? { bytes[field]?.first.flatMap { String(data: $0, encoding: .utf8) } }
    func message(_ field: Int) throws -> Proto? { try bytes[field]?.first.map { try Proto($0) } }
    func messages(_ field: Int) throws -> [Proto] { try (bytes[field] ?? []).map { try Proto($0) } }
}
