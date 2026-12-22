import Foundation

/// Claude Code：`~/.claude/projects/**/*.jsonl`，每条 assistant 消息带一份用量。
/// 一次回复会拆成多行，ID 相同，由 `UsageStore` 合并。
enum ClaudeLogReader {
    /// 只有 assistant 行才继续解析其余字段。
    private struct Line: Decodable {
        struct Message: Decodable {
            let id: String
            let model: String
            let usage: Usage?
        }

        struct Usage: Decodable {
            struct CacheCreation: Decodable {
                let ephemeral_5m_input_tokens: Int?
                let ephemeral_1h_input_tokens: Int?
            }

            let input_tokens: Int?
            let output_tokens: Int?
            let cache_read_input_tokens: Int?
            let cache_creation_input_tokens: Int?
            let cache_creation: CacheCreation?
        }

        struct Assistant {
            let timestamp: String
            let sessionId: String
            let cwd: String?
            let message: Message
        }

        let assistant: Assistant?

        private enum Keys: String, CodingKey { case type, timestamp, sessionId, cwd, message }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            guard try c.decodeIfPresent(String.self, forKey: .type) == "assistant" else {
                assistant = nil
                return
            }
            assistant = Assistant(
                timestamp: try c.decode(String.self, forKey: .timestamp),
                sessionId: try c.decode(String.self, forKey: .sessionId),
                cwd: try c.decodeIfPresent(String.self, forKey: .cwd),
                message: try c.decode(Message.self, forKey: .message)
            )
        }
    }

    static func read(_ log: UsageLog, previous: LogProgress?) throws -> LogReadResult {
        let version = log.source.parserVersion
        let file = try JSONLReader.OpenFile(path: log.path)
        let resume = try previous.flatMap { try JSONLReader.canResume(file, path: log.path, from: $0, version: version) ? $0 : nil }
        var badLines = resume?.badLines ?? 0
        var events: [UsageEvent] = []
        var splitter = LineSplitter(start: resume?.offset ?? 0)
        let decoder = JSONDecoder()

        try file.read(from: splitter.consumed) { chunk in
            splitter.feed(chunk) { line, _ in
                guard line.contains("\"usage\""), line.contains("\"assistant\"") else { return }
                do {
                    if let event = try event(from: decoder.decode(Line.self, from: line.data)) { events.append(event) }
                } catch {
                    badLines += 1 // 计数并显示在设置页，其余行照常统计
                }
            }
        }
        return LogReadResult(
            replacesAll: resume == nil,
            events: events,
            progress: LogProgress(
                path: log.path, signature: file.signature, offset: splitter.consumed,
                tailHash: try file.tailHash(before: splitter.consumed),
                badLines: badLines, parserVersion: version
            )
        )
    }

    private static func event(from line: Line) throws -> UsageEvent? {
        guard let row = line.assistant, let usage = row.message.usage else { return nil }
        let oneHour = usage.cache_creation?.ephemeral_1h_input_tokens ?? 0
        let fiveMinutes = usage.cache_creation?.ephemeral_5m_input_tokens ?? 0
        // 总数和明细是同一批 token：有明细时按明细，明细没覆盖到的归入 5 分钟档。
        let unlabeled = max(0, (usage.cache_creation_input_tokens ?? 0) - oneHour - fiveMinutes)
        let event = UsageEvent(
            id: row.message.id, ts: try UsageTime.milliseconds(row.timestamp),
            sessionID: row.sessionId, project: row.cwd, model: row.message.model, serviceTier: nil,
            input: usage.input_tokens ?? 0, output: usage.output_tokens ?? 0, reasoning: nil,
            cacheRead: usage.cache_read_input_tokens ?? 0,
            cacheWrite5m: fiveMinutes + unlabeled, cacheWrite1h: oneHour
        )
        return event.isEmpty ? nil : event // `<synthetic>` 占位消息全为零，不是请求
    }
}
